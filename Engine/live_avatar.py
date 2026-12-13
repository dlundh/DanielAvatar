"""Live, continuous talking-head stream for DanielAvatar.

Instead of rendering each sentence to a file, this keeps ONE unbroken timeline running at 25 fps:
- silence on the timeline produces natural idle motion (head micro-movement, breathing, blinks),
- speech audio is spliced into the timeline a moment ahead of the playhead,
- motion is generated online, 10 frames (0.4 s) at a time, from the audio up to that frame,
- frames are rendered just ahead of real time and streamed to the app over a Unix socket.

If the Mac can't render every frame in time, it skips frames rather than falling behind; the app
blends between the frames it receives, so motion stays smooth and audio stays in sync.

Built on ampixa-talkinghead (Apache-2.0; derived from Ditto and LivePortrait).
"""
import json
import logging
import os
import queue
import socket
import struct
import threading
import time

import cv2
import numpy as np

from ampixa_talkinghead import renderers
from ampixa_talkinghead.avatar import Avatar, FPS, SR, HOP25, _emotion, _TorchOneStepMotion
from ampixa_talkinghead.gestures import gesture_offsets
from ampixa_talkinghead._compositor import PutBack
from ampixa_talkinghead.ops.audio2motion import Audio2Motion, _cvt_LP_motion_info
from ampixa_talkinghead.ops.condition_handler import ConditionHandler
from ampixa_talkinghead.ops import motion_stitch as _msmod
from ampixa_talkinghead.ops.motion_stitch import MotionStitch

log = logging.getLogger("live")

SEQ = 80             # motion model window (frames)
STEP = 10            # new frames per motion step (online mode)
FINAL_LAG = 8        # frames at the end of the motion buffer that can still be smoothed; render behind them
MIN_LEAD = 9         # never start rendering a frame due sooner than this (a batch takes ~0.2 s)
RENDER_LEAD = 16     # don't render further ahead than this

# Head poses the avatar can hold (degrees; yaw < 0 turns to its left, pitch < 0 looks up).
POSES = {
    "look_left": {"yaw": -11.0}, "look_right": {"yaw": 11.0},
    "look_up": {"pitch": -8.0}, "look_down": {"pitch": 8.0},
    "look_up_left": {"yaw": -8.0, "pitch": -6.0}, "look_up_right": {"yaw": 8.0, "pitch": -6.0},
    "tilt_left": {"roll": -10.0}, "tilt_right": {"roll": 10.0},
    "look_center": {},
    "attentive": {"roll": 3.5, "pitch": 1.5},       # a small, interested tilt while someone asks something
}
MOVES = {"nod": ("nod", 0.9, 9.0), "double_nod": ("double_nod", 1.2, 8.0), "shake": ("shake", 1.2, 11.0)}
EMOTION_NAMES = ("angry", "disgust", "fear", "happy", "neutral", "sad", "surprise", "contempt")
HOLD_SECONDS = 7.0   # a pose drifts back to the camera after this unless asked to hold
MODEL_LIMITS = {"yaw": 15.0, "pitch": 11.0, "roll": 12.0}   # beyond this the single-photo warp smears


def poses_from_range(r):
    """Uses the owner's own measured movement (Face Lab) instead of guessed angles, within what the model
    can render cleanly. Returns POSES-shaped dict, or None to keep the defaults."""
    if not r:
        return None
    def c(v, lim, lo=3.0):
        return float(min(lim, max(lo, v)))
    yaw = c(r.get("yaw", 0), MODEL_LIMITS["yaw"])
    yl = c(r.get("yaw_left", r.get("yaw", 0)), MODEL_LIMITS["yaw"])
    yr = c(r.get("yaw_right", r.get("yaw", 0)), MODEL_LIMITS["yaw"])
    up = c(r.get("pitch_up", 0), MODEL_LIMITS["pitch"])
    down = c(r.get("pitch_down", 0), MODEL_LIMITS["pitch"])
    roll = c(r.get("roll", 0), MODEL_LIMITS["roll"], lo=2.0)
    return {
        "look_left": {"yaw": -yl}, "look_right": {"yaw": yr},
        "look_up": {"pitch": -up}, "look_down": {"pitch": down},
        "look_up_left": {"yaw": -0.7 * yaw, "pitch": -0.7 * up}, "look_up_right": {"yaw": 0.7 * yaw, "pitch": -0.7 * up},
        "tilt_left": {"roll": -roll}, "tilt_right": {"roll": roll},
        "look_center": {}, "attentive": {"roll": 0.35 * roll, "pitch": 1.5},
    }
CONTEXT = 25         # left audio context for audio features (frames)

# --- natural behaviour ---
# Lip keypoints in the 21-point implicit face model (same indices the model uses internally).
_LIP = [6, 12, 14, 17, 19, 20]
_LIP_MASK = np.zeros((21, 3), dtype=np.float32)
_LIP_MASK[_LIP] = 1
_LIP_MASK = _LIP_MASK.reshape(1, -1)


def _lip_blend(x_d_info, x_s_info, alpha):
    """Moves only the lips toward the source photo (recorded with the mouth closed): alpha 1 = as the
    model drives them, 0 = closed and relaxed. The packaged version blended the whole face."""
    a = 1 - (1 - alpha) * _LIP_MASK
    x_d_info["exp"] = x_d_info["exp"] * a + x_s_info["exp"] * (1 - a)
    return x_d_info


_msmod.ctrl_vad = _lip_blend

# A blink, frame by frame at 25 fps, as steps of the model's own blink template (15 eyelid offsets, 0 = open,
# 6-7 = closed): a quick close, a brief hold, a slower open — about 0.35 s, like a real blink. The packaged
# player stepped through the template once per *rendered* frame, so with skipped frames a blink dragged on
# for over a second and the app blended it into a slow fade.
BLINK_SEQ = [5, 6, 7, 7, 8, 9, 10, 11, 13]
LIP_GAIN = 0.9          # mouth movement strength while speaking (1 = model as is; a touch less looks natural)
SPEECH_RMS = 0.012      # audio level above which a frame counts as speech
IDLE_POSE_GAIN = 0.55   # head motion while listening, relative to speaking: people hold still when they listen


def _inhale_offsets():
    """A breath before speaking: the head lifts ~1.2° over 0.3 s and settles back as the words start."""
    n = int(0.6 * FPS)
    out = []
    for i in range(n):
        t = i / (n - 1)
        out.append({"delta_pitch": -1.2 * np.sin(np.pi * t)})
    return out


def _stress_points(wav, rng, spacing=1.6):
    """Frames (25 fps) of the clearly stressed syllables in a phrase, with a nod size for each: local loudness
    peaks well above the phrase's typical level, at least `spacing` s apart, not at the very start or end,
    and not every one (people don't nod on every stress)."""
    m = len(wav) // HOP25
    if m < int(1.2 * FPS):
        return []
    lv = np.sqrt(np.mean(wav[: m * HOP25].reshape(m, HOP25) ** 2, axis=1))
    voiced = lv[lv > SPEECH_RMS]
    if len(voiced) < 10:
        return []
    ref = float(np.median(voiced))
    smooth = np.convolve(lv, np.ones(3) / 3, mode="same")
    picks, last = [], -10 ** 6
    for i in range(int(0.4 * FPS), m - int(0.3 * FPS)):
        if smooth[i] > 1.55 * ref and smooth[i] >= smooth[max(0, i - 3): i + 4].max() and i - last >= spacing * FPS:
            last = i
            if rng.random() < 0.65:
                picks.append((i, float(np.clip(1.6 + 2.0 * (smooth[i] / ref - 1.55), 1.6, 3.2))))
    return picks


class LiveAvatar:
    def __init__(self, photo, sock_path, head_motion=1.0, jpeg_quality=88, pose_range=None, library=None):
        self.poses = poses_from_range(pose_range) or dict(POSES)
        self.av = Avatar(photo)
        self.kw = self.av.kw
        self.info = self.av.info
        self.sock_path = sock_path
        self.jpeg_quality = jpeg_quality
        self.lock = threading.Lock()
        # Held while motion is generated and turned into keypoints; speech arriving may roll motion back.
        self.motion_lock = threading.RLock()
        self.committed = -1      # last frame whose motion has been handed to the renderer (can't change)
        self.running = False
        self.throttle = False   # set while the voice model is generating, to give it the GPU
        self.paused = False     # nobody is watching (app hidden, no meeting): render nothing

        av, kw = self.av, self.kw
        rng = np.random.default_rng(int(time.time()) % 100000)
        av._noise = lambda: rng.standard_normal((1, 80, 265), dtype=np.float32)
        if av.network_backend == "onnx":
            from ampixa_talkinghead.onnx_runtime import OneStepMotion
            av._motion = OneStepMotion(av._onnx_networks(), lambda: av._noise())
        else:
            av._motion = _TorchOneStepMotion(lambda: av._noise())

        self.ch = ConditionHandler(use_emo=True, use_sc=True, use_eye_open=True, use_eye_ball=True, seq_frames=SEQ)
        self.ch.setup(self.info, _emotion(None, kw["emo"]), eye_f0_mode=kw["eye_f0_mode"], ch_info=kw["ch_info"])
        self.a2m = Audio2Motion(av._motion)
        self.a2m.setup(self.ch.x_s_info_0, overlap_v2=SEQ - STEP, fix_kp_cond=kw["fix_kp_cond"],
                       fix_kp_cond_dim=kw["fix_kp_cond_dim"], sampling_timesteps=1, online_mode=True,
                       v_min_max_for_clip=kw["v_min_max_for_clip"], smo_k_d=kw["smo_k_d"])

        av._render, av.backend = renderers.create(av.renderer_choice)
        self.render = av._render
        if av.network_backend == "onnx":
            stitch = av._onnx_networks().stitch
        else:
            stitch = self._torch_stitch()
        ctrl = dict(kw["overall_ctrl_info"])
        ctrl["pose_gain"] = float(head_motion)
        self.ms = MotionStitch(stitch)
        self.ms.setup(N_d=-1, use_d_keys=kw["use_d_keys"], relative_d=kw["relative_d"], drive_eye=kw["drive_eye"],
                      delta_eye_arr=kw["delta_eye_arr"], delta_eye_open_n=kw["delta_eye_open_n"],
                      fade_out_keys=tuple(kw["fade_out_keys"]), fade_type=kw["fade_type"], flag_stitching=kw["flag_stitching"],
                      is_image_flag=True, x_s_info=self.info["x_s_info_lst"][0], d0=None, ch_info=kw["ch_info"],
                      overall_ctrl_info=ctrl)
        self.putback = PutBack()
        self.base = self.info["img_rgb_lst"][0]
        self.M = self.info["M_c2o_lst"][0]

        # timeline
        self.audio = np.zeros(0, dtype=np.float32)   # 16 kHz, frame k = samples [k*640, (k+1)*640)
        self.speech_end = 0                          # first frame after the last scheduled speech
        self.speech_end_sample = 0                   # same, in 16 kHz samples (keeps streamed chunks gapless)
        self.res = None                              # motion buffer (1, n, dim)
        self.res_base = 0                            # absolute frame index of res[:, 0]
        self.t0 = None
        self.last_rendered = -1
        self.stats = {"rendered": 0, "skipped": 0, "ms_per_frame": 0.0}

        # body language
        self.pose = {"yaw": 0.0, "pitch": 0.0, "roll": 0.0}    # current offset (eased)
        self.pose_events = []    # (frame, target dict, hold_until_frame or None)
        self.pose_target = {"yaw": 0.0, "pitch": 0.0, "roll": 0.0}
        self.pose_release = None
        self.moves = []          # (start_frame, per-frame offset dicts)
        self.last_pose_frame = None

        # natural behaviour: scheduled blinks (drive the model's eye-openness input), closed mouth in silence,
        # quieter head while listening
        self.rng = np.random.default_rng(int(time.time() * 1000) % 2**31)
        self.blinks = []            # start frames, ascending
        self._next_blink = int(1.2 * FPS)
        self.pose_gain = IDLE_POSE_GAIN
        self.head_motion = float(head_motion)
        self.rms = np.zeros(0, dtype=np.float32)   # per-frame audio level cache
        self.blink_mean = 3.8                        # seconds between blinks (owner's own rate once learned)
        self.talk_w = 0.0
        self.economy = 0          # 0 normal; 1-2 render fewer (evenly spaced) frames when the Mac is overloaded
        self.library = None
        if library:
            try:
                self.load_library(library)
            except Exception:
                log.exception("live: couldn't load the motion library")

        self.out_q = queue.Queue(maxsize=16)
        self.client = None

    thinking = False

    def _torch_stitch(self):
        import torch
        from ampixa_talkinghead import weights
        from ampixa_talkinghead.nets.stitching_network import StitchingNetwork
        st = StitchingNetwork()
        sd = torch.load(weights.path("common/stitch_network.pth"), map_location="cpu", weights_only=True)["retarget_shoulder"]
        st.load_state_dict({k.replace("module.", ""): v.float() for k, v in sd.items()})
        st.eval()

        def stitch(kp_s, kp_d):
            with torch.no_grad():
                return st(torch.from_numpy(kp_s), torch.from_numpy(kp_d)).numpy()
        return stitch

    # ---------- timeline ----------

    @property
    def n_motion(self):
        return 0 if self.res is None else self.res_base + self.res.shape[1]

    def playhead(self):
        return int((time.time() - self.t0) * FPS)

    def _ensure_audio(self, frames):
        need = frames * HOP25
        if len(self.audio) < need:
            self.audio = np.concatenate([self.audio, np.zeros(need - len(self.audio), dtype=np.float32)])

    def add_speech(self, wav, not_before=None):
        """Splices speech into the timeline right after anything already scheduled (sample-exact, so
        streamed chunks join without gaps), or as soon as possible if nothing is. Returns the wall-clock
        time its first sample is due and whether it directly continues the previous chunk."""
        with self.motion_lock, self.lock:
            # As soon as possible: just after the frames already handed to the renderer. Motion generated
            # beyond that (idle motion) is regenerated with the new audio, so a reply doesn't wait for it.
            cut = max(self.committed + 3, self.playhead() + MIN_LEAD)
            earliest = cut * HOP25
            if not_before:
                earliest = max(earliest, int((not_before - self.t0) * SR))
            start = max(earliest, self.speech_end_sample)
            self._rollback(start // HOP25)
            contiguous = start == self.speech_end_sample and start > 0
            end = start + len(wav)
            self._ensure_audio(int(np.ceil(end / HOP25)) + SEQ)
            self.audio[start:end] = wav
            self.speech_end_sample = end
            self.speech_end = int(np.ceil(end / HOP25))
            self.rms = self.rms[: start // HOP25]     # recompute levels from here on
            # People tend to blink as they finish a phrase.
            if len(wav) > SR and self.rng.random() < 0.6:
                self._add_blink(self.speech_end + int(self.rng.integers(-3, 4)))
            f_start = start // HOP25
            if not contiguous:
                # Getting ready to speak: stop "thinking" (eyes back to the camera) and take a small breath —
                # a slight lift of the head just before the first word.
                self.thinking = False
                self.pose_events.append((max(cut, f_start - 8), {"yaw": 0.0, "pitch": 0.0, "roll": 0.0}, None))
                self.moves.append((max(cut, f_start - 9), _inhale_offsets()))
            # Emphasis: a small nod on the stressed words, timed to the voice itself.
            for i, amp in _stress_points(wav, self.rng):
                self.moves.append((f_start + i - 2, gesture_offsets([{"t": 0, "type": "nod", "dur": 0.45, "amp": amp}], int(0.45 * FPS) + 2)))
            return {"start_time": self.t0 + start / SR, "start_frame": start // HOP25,
                    "frames": int(np.ceil(len(wav) / HOP25)), "contiguous": contiguous}

    def _rollback(self, frame):
        """Drops generated motion from `frame` on so it's regenerated with the audio now there (call with both
        locks held). Keeps the online model's state consistent with the shortened buffer."""
        if self.res is None:
            return
        keep = frame - self.res_base
        overlap = SEQ - STEP
        if keep >= self.res.shape[1] or keep <= overlap + 1:
            return
        self.res = self.res[:, :keep].copy()
        self.a2m.kp_cond = self.res[:, keep - overlap - 1].copy()

    def cancel_speech(self):
        """Silences everything not yet turned into motion (used when the person interrupts)."""
        with self.lock:
            cut = (self.n_motion + 1) * HOP25
            if len(self.audio) > cut:
                self.audio[cut:] = 0
            self.speech_end_sample = min(self.speech_end_sample, cut)
            self.speech_end = int(np.ceil(self.speech_end_sample / HOP25))
            self.rms = self.rms[: cut // HOP25]

    # ---------- natural behaviour ----------

    def load_library(self, path):
        """Uses the owner's own recorded motion (see training.py) for listening, talking and reactions."""
        from training import MotionLibrary
        lib = MotionLibrary(path, self.rng)
        with self.lock:
            self.library = lib if lib.usable else None
            bpm = lib.meta.get("blinks_per_minute")
            if bpm:
                self.blink_mean = float(np.clip(60.0 / bpm, 2.0, 8.0))
        log.warning("live: motion library %s (%s)", "loaded" if self.library else "has no listening clips yet",
                    json.dumps(lib.meta.get("clips", {})))
        return {"loaded": self.library is not None, **lib.meta}

    def react(self, kind="ack"):
        """A small listening reaction (a nod of acknowledgement) a moment from now."""
        with self.lock:
            f = max(self.last_rendered + 1, self.playhead() + MIN_LEAD)
            if self.library is not None and self.library.play_overlay("react", f, 0.8):
                return {"done": "library", "frame": f}
            n = int(0.8 * FPS) + 2
            self.moves.append((f, gesture_offsets([{"t": 0, "type": "nod", "dur": 0.8, "amp": 4.0}], n)))
            return {"done": "nod", "frame": f}

    def think(self, on=True):
        """While an answer is being worked out: look slightly up and away, as people do when thinking, until the
        first word (or `on=False`). A different side each time."""
        with self.lock:
            f = max(self.last_rendered + 1, self.playhead() + MIN_LEAD)
            if on and not self.thinking and self.speech_end < f:
                self.thinking = True
                side = "look_up_left" if self.rng.random() < 0.5 else "look_up_right"
                look = {k: 0.55 * v for k, v in self.poses[side].items()}
                self.pose_events.append((f, {"yaw": 0.0, "pitch": 0.0, "roll": 0.0, **look}, f + int(6 * FPS)))
                if self.rng.random() < 0.5:
                    self._add_blink(f + 2)          # a glance away often comes with a blink
                return {"thinking": True, "frame": f}
            if not on and self.thinking:
                self.thinking = False
                self.pose_events.append((f, {"yaw": 0.0, "pitch": 0.0, "roll": 0.0}, None))
            return {"thinking": self.thinking}

    def _add_blink(self, f):
        """Adds a blink at frame f unless one is already close by (motion before f may be final)."""
        if f <= self.last_rendered + MIN_LEAD:
            return
        if any(abs(b - f) < 2 * FPS for b in self.blinks):
            return
        self.blinks.append(f)
        self.blinks.sort()

    def _schedule_blinks(self, upto):
        """Keeps random blinks scheduled ahead of the motion model: every 2-6 s, sometimes a double blink."""
        while self._next_blink < upto:
            f = self._next_blink
            if f > self.last_rendered + MIN_LEAD and not any(abs(b - f) < FPS for b in self.blinks):
                self.blinks.append(f)
                if self.rng.random() < 0.12:
                    self.blinks.append(f + len(BLINK_SEQ) + 2)   # double blink
                self.blinks.sort()
            m = self.blink_mean
            self._next_blink = f + int(FPS * float(np.clip(self.rng.gamma(4.0, m / 4), 0.5 * m, 2.0 * m)))
        horizon = self.last_rendered - 2 * FPS
        self.blinks = [b for b in self.blinks if b > horizon]

    def _blink_step(self, k):
        """Blink-template step for frame k (0 = eyes open)."""
        for b in self.blinks:
            if b <= k < b + len(BLINK_SEQ):
                return BLINK_SEQ[k - b]
        return 0

    def _blink_frames(self, lo, hi):
        """Frames in [lo, hi) that belong to a blink; these are always rendered, never skipped or blended."""
        out = set()
        for b in self.blinks:
            for j in range(b - 1, b + len(BLINK_SEQ)):
                if lo <= j < hi:
                    out.add(j)
        return out

    def _level(self, k):
        """Audio level of frame k (cached)."""
        n = len(self.rms)
        if k >= n:
            hi = k + 64
            seg = self.audio[n * HOP25: hi * HOP25]
            m = len(seg) // HOP25
            lv = np.sqrt(np.mean(seg[: m * HOP25].reshape(m, HOP25) ** 2, axis=1)) if m else np.zeros(0)
            self.rms = np.concatenate([self.rms, lv.astype(np.float32)])
            if k >= len(self.rms):
                return 0.0
        return float(self.rms[k]) if k >= 0 else 0.0

    def _mouth_alpha(self, k):
        """How much the model may move the lips at frame k: 1 around speech, easing to 0 (mouth closed)
        within ~0.25 s after speech and opening ~0.1 s before it."""
        best = 0.0
        with self.lock:
            for j in range(k - 6, k + 4):
                if self._level(j) > SPEECH_RMS:
                    w = 1 - (k - j) / 7 if j <= k else 1 - (j - k) / 7
                    best = max(best, w)
        return best

    def _behaviour_for(self, k, steps):
        """Per-frame controls: lip openness and head-motion strength."""
        mouth = self._mouth_alpha(k)
        talking = mouth > 0 or self.speech_end > k - FPS
        lib = self.library
        # With the owner's own motion library the model's generic head motion is mostly replaced by theirs.
        target = (0.75 if talking else 0.12) if lib is not None else (1.0 if talking else IDLE_POSE_GAIN)
        a = 1 - (1 - 0.06) ** steps          # ~0.7 s to ease between listening and speaking
        self.pose_gain += (target - self.pose_gain) * a
        self.talk_w += ((1.0 if talking else 0.0) - self.talk_w) * a
        out = {"pose_gain": self.head_motion * self.pose_gain}
        lip = mouth * LIP_GAIN
        if lip < 0.999:
            out["vad_alpha"] = max(0.0, lip)
        if lib is not None:
            with self.lock:
                dpose, dexp, dlips = lib.offsets(k, self.talk_w)
            g = self.head_motion
            out["delta_pitch"], out["delta_yaw"], out["delta_roll"] = (float(dpose[0]) * g, float(dpose[1]) * g, float(dpose[2]) * g)
            out["delta_exp"] = (dexp + dlips * (1 - mouth))[None].astype(np.float32)
        return out

    # ---------- body language ----------

    def gesture(self, actions, at=None, hold=False):
        """Queues head poses, nods/shakes and expressions. `at` is a wall-clock time (e.g. when a sentence
        starts); default is as soon as possible."""
        with self.lock:
            soonest = max(self.last_rendered + 1, self.playhead() + MIN_LEAD)
            f = soonest if at is None else max(soonest, int((at - self.t0) * FPS))
            done = []
            for a in actions:
                a = a.strip().lower().replace(" ", "_").replace("-", "_")
                if a in self.poses:
                    target = {"yaw": 0.0, "pitch": 0.0, "roll": 0.0, **self.poses[a]}
                    release = None if (hold or a == "look_center") else f + int(HOLD_SECONDS * FPS)
                    self.pose_events.append((f, target, release))
                    done.append(a)
                elif self.library is not None and self.library.play_overlay(a, f):
                    done.append(a)   # the owner's own recorded nod, smile, thinking face...
                elif a in MOVES:
                    kind, dur, amp = MOVES[a]
                    n = int(dur * FPS) + 2
                    self.moves.append((f, gesture_offsets([{"t": 0, "type": kind, "dur": dur, "amp": amp}], n)))
                    done.append(a)
                elif a in EMOTION_NAMES or a in ("smile", "serious", "surprised", "thinking"):
                    emo = {"smile": "happy", "serious": "neutral", "surprised": "surprise", "thinking": "neutral"}.get(a, a)
                    self._set_emotion(emo)
                    if a == "thinking":
                        look = self.poses["look_up_left"]
                        self.pose_events.append((f, {"yaw": 0.0, "pitch": 0.0, "roll": 0.0, **look}, f + int(3 * FPS)))
                    done.append(a)
            return {"done": done, "frame": f}

    def _set_emotion(self, emo):
        ch = ConditionHandler(use_emo=True, use_sc=True, use_eye_open=True, use_eye_ball=True, seq_frames=SEQ)
        ch.setup(self.info, _emotion(emo, self.kw["emo"]), eye_f0_mode=self.kw["eye_f0_mode"], ch_info=self.kw["ch_info"])
        self.ch = ch   # takes effect on the next motion step (within ~0.4 s)

    def _pose_for(self, k):
        """Head offset for frame k: eases toward the current target, plus any nod/shake in progress."""
        with self.lock:
            due = [e for e in self.pose_events if e[0] <= k]
            if due:
                self.pose_events = [e for e in self.pose_events if e[0] > k]
                _, self.pose_target, self.pose_release = due[-1]
            if self.pose_release is not None and k >= self.pose_release:
                self.pose_target = {"yaw": 0.0, "pitch": 0.0, "roll": 0.0}
                self.pose_release = None
            steps = 1 if self.last_pose_frame is None else max(1, k - self.last_pose_frame)
            self.last_pose_frame = k
            a = 1 - (1 - 0.11) ** steps      # ~0.5 s to settle, independent of skipped frames
            for key in self.pose:
                self.pose[key] += (self.pose_target[key] - self.pose[key]) * a
            out = {f"delta_{key}": v for key, v in self.pose.items() if abs(v) > 0.05}
            keep = []
            for start, offs in self.moves:
                i = k - start
                if 0 <= i < len(offs):
                    for key, v in offs[i].items():
                        out[key] = out.get(key, 0.0) + v
                if i < len(offs):
                    keep.append((start, offs))
            self.moves = keep
        return out

    def _step_motion(self):
        """Generates the next STEP frames of motion from the audio up to them."""
        av = self.av
        if self.res is None:
            f0, f1 = 0, SEQ
        else:
            n = self.n_motion
            f0, f1 = n - (SEQ - STEP), n + STEP
        with self.lock:
            self._ensure_audio(f1 + 1)
            a0 = max(0, f0 - CONTEXT)
            wav = self.audio[a0 * HOP25:f1 * HOP25].copy()
        feat = av._audio_features(wav, f1 - a0)[f0 - a0:]
        with self.lock:
            self._schedule_blinks(f1 + STEP)
        cond = self.ch(feat, f0)[None]
        if self.res is None:
            self.res = self.a2m(cond, None)
        else:
            local = self.res
            self.res = self.a2m(cond, local)
            # keep the buffer short: drop frames that are long final
            if self.res.shape[1] > 240:
                drop = self.res.shape[1] - 160
                self.res = self.res[:, drop:]
                self.res_base += drop

    def _motion_at(self, k):
        arr = self.res[0, k - self.res_base]
        if self.a2m.v_min_max_for_clip is not None:
            arr = np.clip(arr, self.a2m.v_min[0], self.a2m.v_max[0])
        return _cvt_LP_motion_info(arr, "arr2dic")

    # ---------- loop ----------

    def start(self):
        self.t0 = time.time() + 1.5   # first frame due in 1.5 s
        self.running = True
        threading.Thread(target=self._loop, daemon=True).start()
        threading.Thread(target=self._sender, daemon=True).start()
        threading.Thread(target=self._accept, daemon=True).start()

    def stop(self):
        self.running = False
        try:
            self.out_q.put_nowait(None)
        except queue.Full:
            pass

    def _loop(self):
        try:
            batch = int(self.render.batch) or 4
        except Exception:
            batch = 4
        x_s = self.info["x_s_info_lst"][0]
        f_s0 = self.info["f_s_lst"][0]
        while self.running:
            try:
                if self.paused:
                    time.sleep(0.1)
                    continue
                p = max(0, self.playhead())
                # motion must stay ahead of what we render, plus the frames that may still be smoothed
                # Even cadence: every frame if the Mac keeps up with 25 fps, otherwise every other frame
                # (12.5 fps, evenly spaced, which the app blends smoothly). Uneven skipping looked choppy.
                ms = self.stats["ms_per_frame"]
                speaking_soon = self.speech_end_sample > (p - FPS) * HOP25
                stride = 1 if (ms and ms < 36) else 2
                if not speaking_soon:
                    stride += 1   # idle motion is slow: render even fewer frames, still evenly spaced
                stride += self.economy   # the app asks for this when the Mac can't keep up
                # Keep motion only as far ahead as rendering needs: new speech is spliced in after it, so a
                # long lead would delay the start of every reply. While idle (or in economy) frames are sparse, so
                # render them two at a time and keep less smoothing tail: that keeps the lead under a second.
                self.motion_lock.acquire()
                try:
                    b = batch if stride <= 2 else 2
                    lag = FINAL_LAG if speaking_soon else 4
                    while self.n_motion < max(p + MIN_LEAD, self.last_rendered + 1) + b * stride + lag:
                        self._step_motion()
                    final_limit = self.n_motion - lag
                    first = max(self.last_rendered + stride, p + MIN_LEAD)
                    if first % stride:
                        first += stride - first % stride
                    # Blinks are rendered frame by frame (a blink blended between two frames looks like a fade).
                    lo = max(self.last_rendered + 1, p + MIN_LEAD)
                    with self.lock:
                        dense = self._blink_frames(lo, first + b * stride + 1)
                    ids = []
                    k = min([first] + sorted(dense)[:1])
                    while len(ids) < b:
                        if k in dense or (k >= first and k % stride == 0):
                            ids.append(k)
                        k += 1
                    if first > p + RENDER_LEAD or ids[-1] >= final_limit:
                        ids = None
                    if ids is not None:
                        skipped = first - (self.last_rendered + 1)
                        if skipped > 0 and self.last_rendered >= 0:
                            self.stats["skipped"] += skipped
                        t = time.perf_counter()
                        kp = []
                        prev = self.last_rendered
                        for k in ids:
                            ctl = self._pose_for(k)
                            for key, v in self._behaviour_for(k, max(1, k - prev)).items():
                                ctl[key] = ctl[key] + v if key.startswith("delta_") and key in ctl else v
                            prev = k
                            with self.lock:
                                step = self._blink_step(k)
                            if self.ms.delta_eye_arr is not None:
                                self.ms.delta_eye_idx_list = [step]   # drive the blink by frame, not by render call
                                self.ms.idx = 0
                            kp.append(self.ms(x_s, self._motion_at(k), **ctl))
                        self.committed = ids[-1]
                finally:
                    self.motion_lock.release()
                if ids is None:
                    time.sleep(0.004)
                    continue
                imgs = self.render([f_s0] * len(ids), np.concatenate([k[0] for k in kp]).astype(np.float32),
                                   np.concatenate([k[1] for k in kp]).astype(np.float32))
                dt = (time.perf_counter() - t) * 1000 / len(ids)
                self.stats["ms_per_frame"] = round(0.8 * self.stats["ms_per_frame"] + 0.2 * dt, 1) if self.stats["rendered"] else round(dt, 1)
                self.stats["rendered"] += len(ids)
                self.last_rendered = ids[-1]
                for k, img in zip(ids, imgs):
                    try:
                        self.out_q.put_nowait((k, img))
                    except queue.Full:
                        pass
            except Exception:
                log.exception("live loop error")
                time.sleep(0.2)

    def _sender(self):
        while self.running:
            item = self.out_q.get()
            if item is None:
                break
            k, chw = item
            if self.client is None:
                continue
            # Send only the 512x512 face crop; the app pastes it onto the photo on the GPU.
            crop = (np.transpose(np.asarray(chw, dtype=np.float32), (1, 2, 0)).clip(0, 1) * 255).astype(np.uint8)
            ok, jpg = cv2.imencode(".jpg", cv2.cvtColor(crop, cv2.COLOR_RGB2BGR), [cv2.IMWRITE_JPEG_QUALITY, self.jpeg_quality])
            if not ok:
                continue
            header = json.dumps({"i": k, "t": self.t0 + k / FPS}).encode()
            data = jpg.tobytes()
            try:
                self.client.sendall(struct.pack(">I", len(header)) + header + struct.pack(">I", len(data)) + data)
            except OSError:
                self.client = None

    def _accept(self):
        try:
            os.unlink(self.sock_path)
        except FileNotFoundError:
            pass
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        srv.bind(self.sock_path)
        os.chmod(self.sock_path, 0o600)
        srv.listen(1)
        srv.settimeout(1.0)
        while self.running:
            try:
                conn, _ = srv.accept()
            except socket.timeout:
                continue
            except OSError:
                log.exception("live: accept failed")
                time.sleep(0.5)
                continue
            for size in (2 * 1024 * 1024, 1024 * 1024, 512 * 1024):
                try:
                    conn.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, size)   # macOS caps this; take what fits
                    break
                except OSError:
                    continue
            log.warning("live: app connected")
            self.client = conn
        srv.close()

    def write_base(self, path):
        cv2.imwrite(path, cv2.cvtColor(self.base, cv2.COLOR_RGB2BGR), [cv2.IMWRITE_JPEG_QUALITY, 95])
        self.base_path = path

    def set_quality(self, economy=None, jpeg=None):
        if economy is not None:
            self.economy = int(max(0, min(2, economy)))
        if jpeg is not None:
            self.jpeg_quality = int(max(60, min(95, jpeg)))
        return {"economy": self.economy, "jpeg": self.jpeg_quality}

    def info_dict(self):
        h, w = self.base.shape[:2]
        return {"poses": {k: v for k, v in self.poses.items() if v}, "t0": self.t0, "fps": FPS, "socket": self.sock_path, "width": w, "height": h,
                "base": getattr(self, "base_path", ""), "M": np.asarray(self.M, dtype=float)[:2, :].tolist(),
                "backend": self.av.backend, **self.stats, "economy": self.economy, "playhead": self.playhead() if self.t0 else 0}
