"""Learns the owner's own way of moving from recordings they choose to provide.

Every recording (a guided Training session in the app, or an imported video) is processed once into a
compact motion file: per frame (25 fps) head angles, the 63 face-expression offsets the avatar model uses,
audio level, whether the person is speaking, and blinks. All sessions are then combined into one motion
library the live avatar plays from:

- listening clips  : how the owner holds still, sways, nods and reacts while someone else talks,
- talking clips    : brow raises, head emphasis and expression while speaking (lips stay audio-driven),
- expression clips : labelled smiles, thinking, agreeing, disagreeing, surprise... from the guided session,
- reactions        : short nods found in the listening material (played when the other person pauses),
- statistics       : blink rate and head-movement range, so the defaults match the owner.

Nothing leaves the Mac; the raw recordings stay where the app stored them, and the derived files are small
(a few MB) and model-agnostic (angles + keypoint offsets), so future avatar models can reuse them.
"""
import json
import os
import subprocess
import time

import numpy as np

FPS = 25
HOP = 640                     # 16 kHz samples per frame
EYE = [11, 13, 15, 16, 18]    # implicit-keypoint indices of the eyes
LIP = [6, 12, 14, 17, 19, 20] # ... and of the lips
FORMAT = 1


def _mask(idx):
    m = np.zeros((21, 3), dtype=np.float32)
    m[idx] = 1
    return m.reshape(-1)


EYE_MASK, LIP_MASK = _mask(EYE), _mask(LIP)


def _ffmpeg():
    import imageio_ffmpeg
    return imageio_ffmpeg.get_ffmpeg_exe()


def _audio(video, sr=16000):
    """Mono float32 audio of a video/audio file (empty if it has none)."""
    cmd = [_ffmpeg(), "-v", "error", "-i", video, "-vn", "-ac", "1", "-ar", str(sr), "-f", "f32le", "-"]
    p = subprocess.run(cmd, capture_output=True)
    return np.frombuffer(p.stdout, dtype=np.float32).copy() if p.returncode == 0 else np.zeros(0, dtype=np.float32)


def _smooth(x, sigma=1.2):
    if len(x) < 5:
        return x
    r = int(3 * sigma)
    k = np.exp(-0.5 * (np.arange(-r, r + 1) / sigma) ** 2)
    k /= k.sum()
    pad = np.pad(x, [(r, r)] + [(0, 0)] * (x.ndim - 1), mode="edge")
    return np.stack([np.convolve(pad[:, i], k, mode="valid") for i in range(x.shape[1])], 1) if x.ndim == 2 \
        else np.convolve(pad, k, mode="valid")


def _runs(mask, min_len):
    """(start, end) of runs of True at least min_len long."""
    out, s = [], None
    for i, v in enumerate(list(mask) + [False]):
        if v and s is None:
            s = i
        elif not v and s is not None:
            if i - s >= min_len:
                out.append((s, i))
            s = None
    return out


def extract(video, out_dir, kind="mixed", segments=None, progress=None, kw=None):
    """Processes one recording into out_dir/motion.npz (+ voice.wav when it has speech)."""
    import cv2
    import imageio
    from ampixa_talkinghead.avatar import load_defaults
    from ampixa_talkinghead.detector import FaceLandmarks
    from ampixa_talkinghead.ops.crop import crop_image
    from ampixa_talkinghead.ops.motion_stitch import bin66_to_degree
    from ampixa_talkinghead.onnx_runtime import Networks

    os.makedirs(out_dir, exist_ok=True)
    kw = kw or load_defaults()
    nets = Networks()
    t_start = time.time()

    # Audio first: speech activity per frame, and a clean copy for voice cloning.
    wav = _audio(video)
    reader = imageio.get_reader(video, "ffmpeg", fps=FPS, output_params=["-vf", "scale='min(960,iw)':-2"])
    try:
        n_est = int(float(reader.get_meta_data().get("duration") or 0) * FPS)
    except Exception:
        n_est = 0
    if progress:
        progress(0, n_est)
    rows, valid = [], []
    face = FaceLandmarks()
    lmk = None
    try:
        for j, img in enumerate(reader):
            found = face.crop_landmarks(img)
            ok = found is not None and len(found)
            if ok:
                lmk = np.asarray(found, dtype=np.float32)
            if lmk is None:
                rows.append(None)
                valid.append(False)
                continue
            crop = crop_image(img, lmk, dsize=512, scale=kw["crop_scale"], vx_ratio=kw["crop_vx_ratio"],
                              vy_ratio=kw["crop_vy_ratio"], flag_do_rot=kw["crop_flag_do_rot"], pt_crop_flag=False)
            rgb = cv2.resize(crop["img_crop"], (256, 256), interpolation=cv2.INTER_AREA).astype(np.float32) / 255.0
            m = nets._run("motion_extractor", {"img256": rgb.transpose(2, 0, 1)[None].copy()})
            rows.append((float(bin66_to_degree(np.asarray(m["pitch"])).item()),
                         float(bin66_to_degree(np.asarray(m["yaw"])).item()),
                         float(bin66_to_degree(np.asarray(m["roll"])).item()),
                         np.asarray(m["exp"], dtype=np.float32).reshape(-1),
                         np.asarray(m["t"], dtype=np.float32).reshape(-1)[:3],
                         float(np.asarray(m["scale"]).reshape(-1)[0])))
            valid.append(bool(ok))
            if progress and j % 10 == 0:
                progress(j, n_est)
    finally:
        reader.close()
        face.close()

    n = len(rows)
    if n < FPS * 3 or sum(valid) < FPS * 2:
        raise RuntimeError("not enough frames with a clear face (need a few seconds facing the camera)")
    first = next(r for r in rows if r is not None)
    rows = [r if r is not None else first for r in rows]
    pose = np.array([[r[0], r[1], r[2]] for r in rows], dtype=np.float32)
    exp = np.stack([r[3] for r in rows]).astype(np.float32)
    t = np.stack([r[4] for r in rows]).astype(np.float32)
    scale = np.array([r[5] for r in rows], dtype=np.float32)
    valid = np.array(valid)

    # speech activity (adaptive to the microphone's level and the room's noise floor)
    rms = np.zeros(n, dtype=np.float32)
    if len(wav) >= HOP:
        m = min(n, len(wav) // HOP)
        rms[:m] = np.sqrt(np.mean(wav[: m * HOP].reshape(m, HOP) ** 2, axis=1))
    speaking = _speaking(rms, kind)

    # blinks: the upper-lid keypoints move down sharply for a few frames
    lid = exp[:, 11 * 3 + 1] + exp[:, 15 * 3 + 1]
    base = np.array([np.median(lid[max(0, i - 50): i + 50]) for i in range(n)])
    closed = (lid - base) > 0.012
    blinks = [s for s, e in _runs(closed, 1) if e - s <= 12]

    labels = np.array([""] * n, dtype=object)
    for seg in segments or []:
        a, b = int(seg["start"] * FPS), int(seg["end"] * FPS)
        labels[max(0, a): min(n, b)] = seg["label"]

    np.savez_compressed(os.path.join(out_dir, "motion.npz"), pose=pose, exp=exp, t=t, scale=scale, valid=valid,
                        rms=rms, speaking=speaking, blinks=np.array(blinks, dtype=np.int32),
                        labels=labels.astype(str), kind=kind, format=FORMAT)

    voice_seconds = 0.0
    if speaking.sum() > FPS * 5 and kind != "listening":
        voice = _audio(video, sr=24000)
        if len(voice):
            import soundfile as sf
            sf.write(os.path.join(out_dir, "voice.wav"), voice, 24000)
            voice_seconds = float(speaking.sum()) / FPS

    summary = {"format": FORMAT, "kind": kind, "frames": int(n), "seconds": round(n / FPS, 1),
               "face_share": round(float(valid.mean()), 3), "speaking_seconds": round(float(speaking.sum()) / FPS, 1),
               "blinks": len(blinks), "blinks_per_minute": round(len(blinks) / max(1e-6, n / FPS / 60), 1),
               "voice_seconds": round(voice_seconds, 1), "processing_seconds": round(time.time() - t_start, 1)}
    with open(os.path.join(out_dir, "summary.json"), "w") as f:
        json.dump(summary, f, indent=1)
    return summary


def _speaking(rms, kind):
    """Frames where the owner is talking. Mic levels vary a lot (a quiet built-in mic peaks around 0.01), so
    the threshold sits between the room's quiet level and the loud end of the recording, in log terms."""
    if kind == "listening" or not rms.any():
        return np.zeros(len(rms), dtype=bool)   # the guided listening session plays the app's own voice
    lo, hi = float(np.percentile(rms, 10)), float(np.percentile(rms, 95))
    if hi < 4 * max(lo, 1e-5):
        return np.zeros(len(rms), dtype=bool)   # no clear speech in it
    thresh = max(0.0008, (max(lo, 1e-5) * hi) ** 0.5)
    sp = rms > thresh
    # bridge the short gaps between words and phrases (up to ~0.5 s), then drop isolated clicks
    sp = np.convolve(sp.astype(float), np.ones(13), mode="same") > 0
    sp = np.convolve(sp.astype(float), np.ones(7), mode="same") >= 4
    return sp


def _deltas(d, idx_ok):
    """Pose and expression offsets of a session relative to its own resting state (so different camera
    positions and days combine cleanly)."""
    rest = idx_ok & ~d["speaking"] if (idx_ok & ~d["speaking"]).sum() > FPS else idx_ok
    pose0 = np.median(d["pose"][rest], axis=0)
    exp0 = np.median(d["exp"][rest], axis=0)
    dpose = _smooth(d["pose"] - pose0, 1.0)
    dexp = _smooth(d["exp"] - exp0, 1.0)
    return dpose.astype(np.float32), dexp.astype(np.float32)


def build_library(train_dir, out_path):
    """Combines every processed session into one motion library for the live avatar."""
    sessions = []
    for name in sorted(os.listdir(train_dir)):
        p = os.path.join(train_dir, name, "motion.npz")
        if os.path.exists(p) and not os.path.exists(os.path.join(train_dir, name, "excluded")):
            sessions.append((name, dict(np.load(p, allow_pickle=False))))
    clips = {"listen": [], "talk": [], "react": []}
    expr = {}
    blink_rates, ranges, total = [], [], 0.0
    for name, d in sessions:
        n = len(d["pose"])
        total += n / FPS
        kind = str(d["kind"])
        speaking = _speaking(d["rms"], kind)   # re-derived, so improvements apply to old recordings too
        d["speaking"] = speaking
        ok = d["valid"].astype(bool)
        # treat frames near a face miss as unusable
        ok = np.convolve(ok.astype(float), np.ones(7), mode="same") >= 7
        dpose, dexp = _deltas(d, ok)
        # drop outliers (looking away from the camera, reaching for something)
        ok &= (np.abs(dpose[:, 1]) < 14) & (np.abs(dpose[:, 0]) < 11) & (np.abs(dpose[:, 2]) < 10)
        labels = d["labels"].astype(str)
        blink_rates.append((len(d["blinks"]), n / FPS))
        for s, e in _runs(ok & ~speaking & np.isin(labels, ["", "listening", "relaxed"]), 2 * FPS):
            clips["listen"].append((dpose[s:e], dexp[s:e]))
        for s, e in _runs(ok & speaking, 2 * FPS):
            clips["talk"].append((dpose[s:e], dexp[s:e]))
        for lab in set(labels) - {"", "listening", "talking", "relaxed"}:
            for s, e in _runs(ok & (labels == lab), FPS):
                # the prompt appears at the start of the segment; skip the first 0.6 s of reading it
                s2 = min(e - FPS // 2, s + 15)
                expr.setdefault(lab, []).append((dpose[s2:e], dexp[s2:e]))
        # reactions: nods while listening — the head dips (pitch rises) by a degree or more and comes back
        # within about a second. Small nods count; most people nod subtly on camera.
        if kind == "listening" or (~speaking).sum() > 10 * FPS:
            pitch = _smooth(dpose[:, 0], 1.5)
            last = -100
            for i in range(FPS, n - FPS):
                if i - last < 20 or not ok[i] or speaking[i]:
                    continue
                w = pitch[i - 10:i + 11]
                base = np.median(pitch[max(0, i - 25):i + 26])
                if pitch[i] == w.max() and pitch[i] - base > 1.0 and pitch[i] - w[0] > 0.9 and pitch[i] - w[-1] > 0.9:
                    clips["react"].append((dpose[i - 12:i + 18], dexp[i - 12:i + 18]))
                    last = i
        q = ok & ~speaking
        if q.sum() > FPS * 5:
            ranges.append(np.percentile(np.abs(dpose[q]), 95, axis=0))

    if not sessions:
        raise RuntimeError("no processed recordings yet")

    arrays, meta = {}, {"format": FORMAT, "built": time.time(), "sessions": len(sessions),
                        "total_seconds": round(total, 1), "clips": {}, "expressions": {}}
    for k, lst in clips.items():
        for i, (p, e) in enumerate(lst):
            arrays[f"{k}_{i}_pose"], arrays[f"{k}_{i}_exp"] = p, e
        meta["clips"][k] = {"count": len(lst), "seconds": round(sum(len(p) for p, _ in lst) / FPS, 1)}
    for lab, lst in expr.items():
        for i, (p, e) in enumerate(lst):
            arrays[f"expr:{lab}_{i}_pose"], arrays[f"expr:{lab}_{i}_exp"] = p, e
        meta["expressions"][lab] = len(lst)
    b, s = sum(x for x, _ in blink_rates), sum(y for _, y in blink_rates)
    meta["blinks_per_minute"] = round(b / max(1e-6, s / 60), 1) if s > 30 else None
    if ranges:
        r = np.median(np.stack(ranges), axis=0)
        meta["listening_range_deg"] = {"pitch": round(float(r[0]), 1), "yaw": round(float(r[1]), 1), "roll": round(float(r[2]), 1)}
    np.savez_compressed(out_path, **arrays)
    with open(os.path.splitext(out_path)[0] + ".json", "w") as f:
        json.dump(meta, f, indent=1)
    return meta


class MotionLibrary:
    """Plays the owner's recorded motion as offsets on top of the audio-driven model."""

    XFADE = 12   # frames to cross-fade between clips

    def __init__(self, path, rng):
        z = np.load(path)
        self.rng = rng
        self.clips = {"listen": [], "talk": [], "react": []}
        self.expr = {}
        names = {}
        for key in z.files:
            base, part = key.rsplit("_", 1)
            names.setdefault(base, {})[part] = z[key]
        for base, d in names.items():
            kind = base.rsplit("_", 1)[0]
            clip = (d["pose"].astype(np.float32), d["exp"].astype(np.float32))
            if kind.startswith("expr:"):
                self.expr.setdefault(kind[5:], []).append(clip)
            elif kind in self.clips:
                self.clips[kind].append(clip)
        meta_path = os.path.splitext(path)[0] + ".json"
        self.meta = json.load(open(meta_path)) if os.path.exists(meta_path) else {}
        self.players = {"listen": None, "talk": None}
        self.overlays = []     # (start_frame, pose, exp, weight)

    @property
    def usable(self):
        return bool(self.clips["listen"])

    def _pick(self, kind, avoid=None):
        lst = self.clips[kind]
        if not lst:
            return None
        i = int(self.rng.integers(len(lst)))
        if avoid is not None and len(lst) > 1 and i == avoid:
            i = (i + 1) % len(lst)
        return i

    def _player(self, kind, k):
        """(pose, exp) offset of the continuous player for this kind at frame k, cross-fading between
        randomly chosen clips (and random start points) so nothing visibly loops."""
        st = self.players[kind]
        if st is None or k < st["start"]:
            i = self._pick(kind)
            if i is None:
                return None
            off = int(self.rng.integers(max(1, len(self.clips[kind][i][0]) - 2 * FPS)))
            st = self.players[kind] = {"i": i, "start": k, "off": off, "prev": None}
        p, e = self.clips[kind][st["i"]]
        pos = st["off"] + (k - st["start"])
        if pos >= len(p) - self.XFADE:
            j = self._pick(kind, avoid=st["i"])
            pj = self.clips[kind][j][0]
            st = self.players[kind] = {"i": j, "start": k, "off": int(self.rng.integers(max(1, len(pj) - 2 * FPS))),
                                       "prev": (st["i"], pos)}
            p, e = self.clips[kind][j]
            pos = st["off"]
        out_p, out_e = p[pos], e[pos]
        if st["prev"] is not None:
            age = k - st["start"]
            if age < self.XFADE:
                pi, ppos = st["prev"]
                pp, pe = self.clips[kind][pi]
                q = min(len(pp) - 1, ppos + age)
                w = (age + 1) / (self.XFADE + 1)
                w = w * w * (3 - 2 * w)
                out_p = pp[q] * (1 - w) + out_p * w
                out_e = pe[q] * (1 - w) + out_e * w
            else:
                st["prev"] = None
        return out_p, out_e

    def play_overlay(self, kind_or_label, at, weight=1.0):
        """Queues a reaction (kind 'react') or a labelled expression clip at frame `at`. Returns True if
        the library has one."""
        lst = self.clips.get(kind_or_label) if kind_or_label == "react" else self.expr.get(kind_or_label)
        if not lst:
            return False
        p, e = lst[int(self.rng.integers(len(lst)))]
        self.overlays.append((at, p, e, weight))
        return True

    def offsets(self, k, talk_w):
        """Head offset (pitch, yaw, roll degrees), expression offset (63) and the lip part of any expression
        overlay, for frame k. talk_w: 0 listening ... 1 speaking."""
        pose = np.zeros(3, dtype=np.float32)
        exp = np.zeros(63, dtype=np.float32)
        lips = np.zeros(63, dtype=np.float32)
        if talk_w < 1:
            r = self._player("listen", k)
            if r is not None:
                pose += r[0] * (1 - talk_w)
                exp += r[1] * (1 - talk_w)
        if talk_w > 0 and self.clips["talk"]:
            r = self._player("talk", k)
            if r is not None:
                pose += r[0] * talk_w * 0.5          # the model adds its own speech-synced head motion
                exp += r[1] * talk_w
        keep = []
        for start, p, e, w in self.overlays:
            i = k - start
            if i < len(p):
                keep.append((start, p, e, w))
            if 0 <= i < len(p):
                env = min(1.0, (i + 1) / 6, (len(p) - i) / 8) * w
                pose += p[i] * env
                exp += e[i] * env * (1 - LIP_MASK)
                lips += e[i] * env * LIP_MASK
        self.overlays = keep
        # lips stay audio-driven and blinks stay frame-accurate; everything else is the owner's own motion
        exp *= (1 - LIP_MASK) * (1 - EYE_MASK)
        return pose, exp, lips


if __name__ == "__main__":
    # Run as a separate low-priority process by the engine: one JSON job on argv, progress as JSON lines.
    import sys
    job = json.loads(sys.argv[1])

    def _progress(i, n):
        print(json.dumps({"frame": i, "total": n}), flush=True)
    try:
        out = extract(job["video"], job["out"], kind=job.get("kind", "mixed"), segments=job.get("segments"), progress=_progress)
        print(json.dumps({"summary": out}), flush=True)
    except Exception as exc:
        print(json.dumps({"error": f"{type(exc).__name__}: {exc}"}), flush=True)
        sys.exit(1)
