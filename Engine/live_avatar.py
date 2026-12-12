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
from ampixa_talkinghead._compositor import PutBack
from ampixa_talkinghead.ops.audio2motion import Audio2Motion, _cvt_LP_motion_info
from ampixa_talkinghead.ops.condition_handler import ConditionHandler
from ampixa_talkinghead.ops.motion_stitch import MotionStitch

log = logging.getLogger("live")

SEQ = 80             # motion model window (frames)
STEP = 10            # new frames per motion step (online mode)
FINAL_LAG = 12       # frames at the end of the motion buffer that can still be smoothed; render behind them
MIN_LEAD = 9         # never start rendering a frame due sooner than this (a batch takes ~0.2 s)
RENDER_LEAD = 18     # don't render further ahead than this
CONTEXT = 25         # left audio context for audio features (frames)


class LiveAvatar:
    def __init__(self, photo, sock_path, head_motion=1.0, jpeg_quality=88):
        self.av = Avatar(photo)
        self.kw = self.av.kw
        self.info = self.av.info
        self.sock_path = sock_path
        self.jpeg_quality = jpeg_quality
        self.lock = threading.Lock()
        self.running = False
        self.throttle = False   # set while the voice model is generating, to give it the GPU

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

        self.out_q = queue.Queue(maxsize=16)
        self.client = None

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

    def add_speech(self, wav):
        """Splices speech into the timeline right after anything already scheduled (sample-exact, so
        streamed chunks join without gaps), or as soon as possible if nothing is. Returns the wall-clock
        time its first sample is due and whether it directly continues the previous chunk."""
        with self.lock:
            earliest = (self.n_motion + 1) * HOP25
            start = max(earliest, self.speech_end_sample)
            contiguous = start == self.speech_end_sample and start > 0
            end = start + len(wav)
            self._ensure_audio(int(np.ceil(end / HOP25)) + SEQ)
            self.audio[start:end] = wav
            self.speech_end_sample = end
            self.speech_end = int(np.ceil(end / HOP25))
            return {"start_time": self.t0 + start / SR, "start_frame": start // HOP25,
                    "frames": int(np.ceil(len(wav) / HOP25)), "contiguous": contiguous}

    def cancel_speech(self):
        """Silences everything not yet turned into motion (used when the person interrupts)."""
        with self.lock:
            cut = (self.n_motion + 1) * HOP25
            if len(self.audio) > cut:
                self.audio[cut:] = 0
            self.speech_end_sample = min(self.speech_end_sample, cut)
            self.speech_end = int(np.ceil(self.speech_end_sample / HOP25))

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
                p = max(0, self.playhead())
                # motion must stay ahead of what we render, plus the frames that may still be smoothed
                while self.n_motion < max(p, self.last_rendered) + RENDER_LEAD + FINAL_LAG + batch:
                    self._step_motion()
                final_limit = self.n_motion - FINAL_LAG
                first = max(self.last_rendered + 1, p + MIN_LEAD)
                if first > p + RENDER_LEAD or first + batch > final_limit:
                    time.sleep(0.004)
                    continue
                skipped = first - (self.last_rendered + 1)
                if skipped > 0 and self.last_rendered >= 0:
                    self.stats["skipped"] += skipped
                ids = list(range(first, first + batch))
                t = time.perf_counter()
                kp = [self.ms(x_s, self._motion_at(k)) for k in ids]
                imgs = self.render([f_s0] * len(ids), np.concatenate([k[0] for k in kp]).astype(np.float32),
                                   np.concatenate([k[1] for k in kp]).astype(np.float32))
                dt = (time.perf_counter() - t) * 1000 / len(ids)
                self.stats["ms_per_frame"] = round(0.8 * self.stats["ms_per_frame"] + 0.2 * dt, 1) if self.stats["rendered"] else round(dt, 1)
                self.stats["rendered"] += len(ids)
                self.last_rendered = ids[-1]
                if self.throttle:
                    time.sleep(0.12)   # render about half as many frames; the app blends between them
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

    def info_dict(self):
        h, w = self.base.shape[:2]
        return {"t0": self.t0, "fps": FPS, "socket": self.sock_path, "width": w, "height": h,
                "base": getattr(self, "base_path", ""), "M": np.asarray(self.M, dtype=float)[:2, :].tolist(),
                "backend": self.av.backend, **self.stats, "playhead": self.playhead() if self.t0 else 0}
