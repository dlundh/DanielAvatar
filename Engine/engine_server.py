#!/usr/bin/env python3
"""DanielAvatar local engine.

A small HTTP server on 127.0.0.1 that the DanielAvatar app starts in the background.
It hosts the two optional neural models, both free and running on this Mac:

  * voice cloning  - mlx-audio (default model: Chatterbox, MIT), cloned from a reference clip
  * talking head   - ampixa-talkinghead (Ditto/LivePortrait-derived, Apache-2.0), one photo + audio -> mp4

Nothing leaves the machine. Only the app talks to it (it binds to localhost and checks a token).
"""
import json
import os
sys_path_dir = os.path.dirname(os.path.abspath(__file__))
import sys
import threading
import time
import traceback
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, sys_path_dir)

TOKEN = os.environ.get("DA_ENGINE_TOKEN", "")
LOCK = threading.Lock()
STATE = {"avatar": None, "avatar_photo": None, "voice": None, "voice_model": None}


def write_wav(path, samples, sample_rate):
    import numpy as np
    data = np.asarray(samples, dtype=np.float32).reshape(-1)
    data = np.clip(data, -1.0, 1.0)
    pcm = (data * 32767.0).astype("<i2").tobytes()
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(int(sample_rate))
        w.writeframes(pcm)
    return len(data) / float(sample_rate)


def _mlx_trim():
    """Keeps MLX's GPU buffer cache small so the engine doesn't grow into swap on 16-18 GB Macs."""
    try:
        import mlx.core as mx
        try:
            mx.set_cache_limit(512 * 1024 * 1024)
        except AttributeError:
            mx.metal.set_cache_limit(512 * 1024 * 1024)
        try:
            mx.clear_cache()
        except AttributeError:
            mx.metal.clear_cache()
    except Exception:
        pass


def load_voice(model_id):
    from mlx_audio.tts.utils import load_model
    if STATE["voice_model"] != model_id:
        STATE["voice"] = None
        import gc
        gc.collect()
        _mlx_trim()
        STATE["voice"] = load_model(model_id)
        STATE["voice_model"] = model_id
        STATE["conds_key"] = None
    return STATE["voice"]


def _throttle_live(on):
    av = LIVE.get("avatar") if "LIVE" in globals() else None
    if av is not None:
        av.throttle = on


def voice_warm(body):
    """Loads the voice model and runs one tiny generation so the first real sentence isn't slow."""
    t = time.time()
    voice_say({**body, "text": body.get("text") or "Okay.", "out": "/tmp/da_warm.wav"})
    return {"ok": True, "elapsed": time.time() - t}


def voice_say(body):
    _throttle_live(True)
    try:
        return _voice_say(body)
    finally:
        _throttle_live(False)
        _mlx_trim()


# Steadier delivery: a little less randomness than the model's default (0.8) means fewer sudden pitch jumps
# copied from a lively moment in the reference clip. Costs nothing in speed.
VOICE_TEMPERATURE = float(os.environ.get("DA_VOICE_TEMPERATURE", "0.65"))
VOICE_TOP_P = float(os.environ.get("DA_VOICE_TOP_P", "0.9"))
# The first streamed chunk is made small so the voice starts sooner; later chunks are bigger so speech never gaps.
FIRST_CHUNK_TOKENS = int(os.environ.get("DA_FIRST_CHUNK_TOKENS", "18"))   # 12 started 0.1 s sooner but left a 0.17 s gap


def _fast_first_chunk(model):
    t3 = getattr(model, "t3", None)
    if t3 is None or getattr(t3, "_da_fast_first", False) or not hasattr(t3, "inference_turbo_stream"):
        return
    import mlx.core as mx
    orig = t3.inference_turbo_stream

    def regrouped(*a, chunk_size=25, **k):
        buf, n, first = [], 0, True
        for tokens, is_final in orig(*a, chunk_size=min(FIRST_CHUNK_TOKENS, chunk_size), **k):
            if first:
                first = False
                yield tokens, is_final
                continue
            buf.append(tokens)
            n += tokens.shape[1]
            if is_final or n >= chunk_size:
                yield (buf[0] if len(buf) == 1 else mx.concatenate(buf, axis=1)), is_final
                buf, n = [], 0

    t3.inference_turbo_stream = regrouped
    t3._da_fast_first = True


def _voice_model(body, kwargs):
    model_id = body.get("model") or "mlx-community/chatterbox-turbo-8bit"
    model = load_voice(model_id)
    if "chatterbox" in model_id:
        kwargs.setdefault("temperature", float(body.get("temperature") or VOICE_TEMPERATURE))
        kwargs.setdefault("top_p", float(body.get("top_p") or VOICE_TOP_P))
        _fast_first_chunk(model)
    ref = body.get("ref_audio")
    if ref and hasattr(model, "prepare_conditionals"):
        # Analyze the voice sample once and reuse it for every sentence (saves ~1.3 s per sentence).
        key = (model_id, ref, os.path.getmtime(ref) if os.path.exists(ref) else 0)
        if STATE.get("conds_key") != key:
            model.prepare_conditionals(ref)
            STATE["conds_key"] = key
    else:
        if ref:
            kwargs["ref_audio"] = ref
        if body.get("ref_text"):
            kwargs["ref_text"] = body["ref_text"]
    return model


def _to16k(audio, sr):
    import numpy as np
    if sr == 16000:
        return audio.astype(np.float32)
    try:
        import soxr
        return soxr.resample(audio, sr, 16000).astype(np.float32)
    except Exception:
        n = int(round(len(audio) * 16000 / sr))
        return np.interp(np.linspace(0, len(audio) - 1, n), np.arange(len(audio)), audio).astype(np.float32)


def _stretch(audio, speed, sr):
    """Changes speaking pace without changing pitch (WSOLA, made for speech). speed > 1 = faster."""
    import numpy as np
    if abs(speed - 1.0) < 0.02 or audio.size < sr // 10:
        return audio
    try:
        from audiotsm import wsola
        from audiotsm.io.array import ArrayReader, ArrayWriter
        reader = ArrayReader(audio.reshape(1, -1).astype(np.float32))
        writer = ArrayWriter(channels=1)
        wsola(channels=1, speed=float(speed), frame_length=int(sr * 0.032), synthesis_hop=int(sr * 0.016)).run(reader, writer)
        return writer.data.reshape(-1).astype(np.float32)
    except Exception:
        import librosa
        return librosa.effects.time_stretch(audio.astype(np.float32), rate=float(speed))


def voice_stream(handler, body):
    """Streams speech as it's generated: one JSON line per audio chunk ({"wav", "seconds", and with
    "live": the time it's due on the live avatar and whether it continues the previous chunk})."""
    import numpy as np
    import uuid
    handler.send_response(200)
    handler.send_header("Content-Type", "application/x-ndjson")
    handler.send_header("Connection", "close")
    handler.end_headers()

    def emit(obj):
        handler.wfile.write((json.dumps(obj) + "\n").encode())
        handler.wfile.flush()

    live = LIVE["avatar"] if body.get("live") and LIVE.get("avatar") is not None and LIVE["avatar"].running else None
    out_dir = body.get("out_dir") or "/tmp"
    tag = uuid.uuid4().hex[:8]
    started = time.time()
    with LOCK:
        _throttle_live(True)
        try:
            kwargs = {"text": body["text"]}
            model = _voice_model(body, kwargs)
            # Whole sentences by default: this model's streaming mode re-processes the sentence for every
            # chunk, which falls behind real time on long sentences and leaves gaps in the speech.
            if body.get("stream") and hasattr(model, "stream_generate"):
                gen = model.stream_generate(chunk_size=int(body.get("chunk_size", 25)), **kwargs)
            else:
                gen = model.generate(**kwargs)
            for i, r in enumerate(gen):
                audio = np.array(r.audio, dtype=np.float32).reshape(-1)
                if audio.size == 0:
                    continue
                sr = getattr(r, "sample_rate", None) or getattr(model, "sample_rate", 24000)
                audio = _stretch(audio, float(body.get("speed") or 1.0), sr)
                path = os.path.join(out_dir, f"stream-{tag}-{i}.wav")
                secs = write_wav(path, audio, sr)
                line = {"wav": path, "seconds": secs, "index": i, "elapsed": round(time.time() - started, 3)}
                if live is not None:
                    line.update(live.add_speech(_to16k(audio, sr)))
                emit(line)
            emit({"done": True, "elapsed": round(time.time() - started, 3)})
            _mlx_trim()
        except Exception as exc:
            traceback.print_exc()
            emit({"error": f"{type(exc).__name__}: {exc}"})
        finally:
            _throttle_live(False)


def _voice_say(body):
    import numpy as np
    kwargs = {"text": body["text"]}
    model = _voice_model(body, kwargs)
    started = time.time()
    chunks, sample_rate = [], None
    speed_handled = False   # models like Chatterbox Turbo accept but ignore "speed"; pace is applied afterwards
    try:
        results = model.generate(**kwargs)
    except TypeError:
        # Some models don't take speed / ref_text; retry with the essentials (pace is applied afterwards).
        kwargs.pop("speed", None)
        speed_handled = False
        try:
            results = model.generate(**kwargs)
        except TypeError:
            kwargs.pop("ref_text", None)
            results = model.generate(**kwargs)
    for r in results:
        chunks.append(np.array(r.audio, dtype=np.float32).reshape(-1))
        sample_rate = getattr(r, "sample_rate", None) or sample_rate
    sample_rate = sample_rate or getattr(model, "sample_rate", 24000)
    audio = np.concatenate(chunks) if chunks else np.zeros(1, dtype=np.float32)
    if not speed_handled:
        audio = _stretch(audio, float(body.get("speed") or 1.0), sample_rate)
    seconds = write_wav(body["out"], audio, sample_rate)
    return {"out": body["out"], "sample_rate": sample_rate, "seconds": seconds, "elapsed": time.time() - started}


def avatar_load(body):
    from ampixa_talkinghead import Avatar
    import ampixa_talkinghead
    photo = body["photo"]
    if STATE["avatar_photo"] != photo or STATE["avatar"] is None:
        STATE["avatar"] = Avatar(photo)
        STATE["avatar_photo"] = photo
    report = {}
    try:
        report = ampixa_talkinghead.device_report()
    except Exception:
        pass
    return {"ok": True, "device": report}


def avatar_render(body):
    if STATE["avatar"] is None:
        raise RuntimeError("avatar not loaded")
    started = time.time()
    kwargs = {}
    for key in ("emotion", "head_motion", "gestures", "seed"):
        if body.get(key) is not None:
            kwargs[key] = body[key]
    out = STATE["avatar"].speak(body["wav"], body["out"], **kwargs)
    stats = getattr(STATE["avatar"], "last_stats", None)
    return {"out": str(out), "elapsed": time.time() - started, "stats": str(stats) if stats is not None else None}


def health(_body=None):
    def has(mod):
        try:
            __import__(mod)
            return True
        except Exception:
            return False
    return {
        "ok": True,
        "voice_available": has("mlx_audio"),
        "avatar_available": has("ampixa_talkinghead"),
        "voice_model": STATE["voice_model"],
        "avatar_photo": STATE["avatar_photo"],
        "python": sys.version.split()[0],
    }


LIVE = {"avatar": None, "lock": threading.Lock()}


def _read_wav16k(path):
    import numpy as np
    with wave.open(path, "rb") as w:
        sr, n, ch, width = w.getframerate(), w.getnframes(), w.getnchannels(), w.getsampwidth()
        raw = w.readframes(n)
    if width != 2:
        raise ValueError("expected 16-bit wav")
    data = np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768.0
    if ch > 1:
        data = data.reshape(-1, ch).mean(axis=1)
    if sr != 16000:
        import librosa
        data = librosa.resample(data, orig_sr=sr, target_sr=16000)
    return data


def live_start(body):
    from live_avatar import LiveAvatar
    with LIVE["lock"]:
        cur = LIVE["avatar"]
        if cur is not None and cur.running and not body.get("restart") and body.get("photo") == getattr(cur, "photo", None):
            return cur.info_dict()
        if cur is not None:
            cur.stop()
        lib = body.get("library")
        av = LiveAvatar(body["photo"], body["socket"], head_motion=float(body.get("head_motion", 1.0)),
                        pose_range=body.get("pose_range"), library=lib if lib and os.path.exists(lib) else None)
        av.photo = body["photo"]
        av.write_base(os.path.join(os.path.dirname(body["socket"]), "live_base.jpg"))
        av.start()
        LIVE["avatar"] = av
        return av.info_dict()


def live_speak(body):
    av = LIVE["avatar"]
    if av is None or not av.running:
        raise RuntimeError("live avatar not started")
    return av.add_speech(_read_wav16k(body["wav"]), not_before=body.get("not_before"))


EMBED = {"model": None, "tok": None, "dev": None, "lock": threading.Lock(), "last": 0.0}


def _embed_reaper():
    """Frees the search model a minute after its last use (it's only needed while indexing or searching)."""
    while True:
        time.sleep(20)
        with EMBED["lock"]:
            if EMBED["model"] is not None and time.time() - EMBED["last"] > 60:
                EMBED["model"] = EMBED["tok"] = None
                import gc
                gc.collect()
                try:
                    import torch
                    if torch.backends.mps.is_available():
                        torch.mps.empty_cache()
                except Exception:
                    pass


threading.Thread(target=_embed_reaper, daemon=True).start()


def embed(body):
    """Embeds a batch of texts on the GPU (all-MiniLM-L6-v2, 384 dims, normalized). Returns base64 float32."""
    import base64
    import numpy as np
    import torch
    with EMBED["lock"]:
        if EMBED["model"] is None:
            from transformers import AutoModel, AutoTokenizer
            dev = "mps" if torch.backends.mps.is_available() else "cpu"
            name = "sentence-transformers/all-MiniLM-L6-v2"
            EMBED["tok"] = AutoTokenizer.from_pretrained(name)
            m = AutoModel.from_pretrained(name).to(dev).eval()
            EMBED["model"] = m.half() if dev == "mps" else m
            EMBED["dev"] = dev
        EMBED["last"] = time.time()
        tok, m, dev = EMBED["tok"], EMBED["model"], EMBED["dev"]
        texts = [t[:1200] for t in body.get("texts", [])]
        vecs = []
        with torch.no_grad():
            for i in range(0, len(texts), 256):
                b = tok(texts[i:i + 256], padding=True, truncation=True, max_length=256, return_tensors="pt").to(dev)
                out = m(**b).last_hidden_state
                mask = b["attention_mask"].unsqueeze(-1).to(out.dtype)
                v = (out * mask).sum(1) / mask.sum(1).clamp(min=1)
                vecs.append(torch.nn.functional.normalize(v.float(), dim=-1).cpu().numpy())
    arr = np.concatenate(vecs).astype("<f4") if vecs else np.zeros((0, 384), dtype="<f4")
    return {"dim": int(arr.shape[1]) if arr.ndim == 2 else 384, "count": int(arr.shape[0]),
            "vectors": base64.b64encode(arr.tobytes()).decode()}


def pose_measure(body):
    """Measures the owner's head movement in the Face Lab video with the avatar model's own pose estimator
    (degrees, same convention the avatar moves in). Returns the spread around their resting pose."""
    import numpy as np
    import cv2
    import imageio
    from ampixa_talkinghead.detector import FaceLandmarks
    from ampixa_talkinghead.ops.crop import crop_image
    from ampixa_talkinghead.ops.motion_stitch import bin66_to_degree
    av = LIVE["avatar"].av if LIVE.get("avatar") is not None else None
    if av is None:
        from ampixa_talkinghead import Avatar
        av = Avatar(body["photo"]) if body.get("photo") else None
    if av is None or av.network_backend != "onnx":
        raise RuntimeError("pose measurement needs the live avatar's networks")
    kw = av.kw
    nets = av._onnx_networks()
    reader = imageio.get_reader(body["video"], "ffmpeg")
    step = int(body.get("step", 4))
    yaws, pitches, rolls = [], [], []
    face = FaceLandmarks()
    try:
        for j, img in enumerate(reader):
            if j % step:
                continue
            lmk = face.crop_landmarks(img)
            if lmk is None or not len(lmk):
                continue
            crop = crop_image(img, np.asarray(lmk, dtype=np.float32), dsize=512, scale=kw["crop_scale"], vx_ratio=kw["crop_vx_ratio"],
                              vy_ratio=kw["crop_vy_ratio"], flag_do_rot=kw["crop_flag_do_rot"], pt_crop_flag=False)
            rgb256 = cv2.resize(crop["img_crop"], (256, 256), interpolation=cv2.INTER_AREA).astype(np.float32) / 255.0
            kp, _ = nets.extract_source(rgb256.transpose(2, 0, 1)[None].copy())
            yaws.append(float(bin66_to_degree(kp["yaw"]).item()))
            pitches.append(float(bin66_to_degree(kp["pitch"]).item()))
            rolls.append(float(bin66_to_degree(kp["roll"]).item()))
    finally:
        reader.close()
        face.close()
    if len(yaws) < 10:
        raise RuntimeError("not enough face frames in the video")
    y, p, r = np.array(yaws), np.array(pitches), np.array(rolls)
    dy, dp, dr = y - np.median(y), p - np.median(p), r - np.median(r)
    q = lambda a: float(np.percentile(a, 95)) if a.size else 0.0
    return {"yaw": q(np.abs(dy)), "yaw_left": q(-dy[dy < 0]), "yaw_right": q(dy[dy > 0]),
            "pitch_up": q(-dp[dp < 0]), "pitch_down": q(dp[dp > 0]), "roll": q(np.abs(dr)), "frames": int(len(y))}


def live_gesture(body):
    av = LIVE["avatar"]
    if av is None or not av.running:
        raise RuntimeError("live avatar not started")
    return av.gesture(body.get("actions", []), at=body.get("at"), hold=bool(body.get("hold")))


def live_react(body):
    av = LIVE["avatar"]
    if av is None or not av.running:
        return {"done": None}
    return av.react(body.get("kind", "ack"))


def live_think(body):
    av = LIVE["avatar"]
    if av is None or not av.running:
        return {"thinking": False}
    return av.think(bool(body.get("on", True)))


def live_quality(body):
    av = LIVE["avatar"]
    if av is None or not av.running:
        return {"ok": False}
    return av.set_quality(economy=body.get("economy"), jpeg=body.get("jpeg"))


def live_library(body):
    av = LIVE["avatar"]
    if av is None or not av.running:
        return {"loaded": False}
    return av.load_library(body["path"])


# ---------- training: learning from the owner's recordings ----------

TRAIN = {"jobs": {}, "lock": threading.Lock(), "queue": [], "worker": None, "proc": None}


def _train_worker():
    """Processes queued recordings one at a time in a separate, lower-priority process, so the live avatar and
    the rest of the Mac stay responsive, and all of its memory is returned when it finishes."""
    import subprocess
    here = os.path.dirname(os.path.abspath(__file__))
    while True:
        with TRAIN["lock"]:
            if not TRAIN["queue"]:
                TRAIN["worker"] = None
                return
            job = TRAIN["queue"].pop(0)
        st = TRAIN["jobs"][job["id"]]
        if st.get("state") == "cancelled":
            continue
        st.update(state="processing", started=time.time(), frames=0, total=0, progress=0.0, eta=None, stage="Reading your recording")
        arg = json.dumps({k: job.get(k) for k in ("video", "out", "kind", "segments")})
        cmd = [sys.executable, os.path.join(here, "training.py"), arg]
        if os.path.exists("/usr/sbin/taskpolicy"):
            cmd = ["/usr/sbin/taskpolicy", "-c", "utility"] + cmd
        env = dict(os.environ, OMP_NUM_THREADS="3")
        try:
            proc = subprocess.Popen(cmd, cwd=here, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, env=env)
        except Exception as exc:
            st.update(state="failed", error=f"couldn't start: {exc}")
            continue
        TRAIN["proc"] = (job["id"], proc)
        first = None
        for line in proc.stdout:
            try:
                msg = json.loads(line)
            except ValueError:
                continue
            if "frame" in msg:
                i, n = int(msg["frame"]), int(msg["total"] or 0)
                now = time.time()
                st.update(frames=i, total=n, stage="Learning your movement")
                if n:
                    st["progress"] = round(min(0.99, i / n), 3)
                if first is None:
                    first = (i, now)
                elif now - first[1] > 3 and i > first[0]:
                    st["rate"] = round((i - first[0]) / (now - first[1]), 2)   # frames per second, averaged
                    if n:
                        st["eta"] = round((n - i) / st["rate"] + 4, 1)       # + saving and voice extraction
            elif "summary" in msg:
                st["summary"] = msg["summary"]
            elif "error" in msg:
                st["error"] = msg["error"]
        proc.wait()
        TRAIN["proc"] = None
        if st.get("state") == "cancelled":
            continue
        if proc.returncode == 0 and st.get("summary"):
            st.update(state="done", progress=1.0, eta=0)
        else:
            st.update(state="failed", error=st.get("error") or f"processing stopped (code {proc.returncode})")
        st["finished"] = time.time()


def train_process(body):
    """Queues a recording for processing (runs in the background; poll /train/status)."""
    jid = body.get("id") or str(int(time.time() * 1000))
    with TRAIN["lock"]:
        cur = TRAIN["jobs"].get(jid)
        if cur and cur.get("state") in ("queued", "processing"):
            return cur
        TRAIN["jobs"][jid] = {"id": jid, "state": "queued", "out": body["out"]}
        TRAIN["queue"].append({**body, "id": jid})
        if TRAIN["worker"] is None:
            TRAIN["worker"] = threading.Thread(target=_train_worker, daemon=True)
            TRAIN["worker"].start()
    return {"id": jid, "state": "queued"}


def train_cancel(body):
    """Stops processing a recording (it can be queued again later)."""
    jid = body.get("id")
    with TRAIN["lock"]:
        TRAIN["queue"] = [j for j in TRAIN["queue"] if jid and j["id"] != jid] if jid else []
        for j in TRAIN["jobs"].values():
            if (not jid or j["id"] == jid) and j.get("state") in ("queued", "processing"):
                j["state"] = "cancelled"
        cur = TRAIN["proc"]
    if cur is not None and (not jid or cur[0] == jid):
        try:
            cur[1].terminate()
        except Exception:
            pass
    return {"ok": True}


def train_status(body):
    jid = body.get("id")
    if jid:
        return TRAIN["jobs"].get(jid, {"id": jid, "state": "unknown"})
    return {"jobs": list(TRAIN["jobs"].values())}


def train_build(body):
    import training
    meta = training.build_library(body["dir"], body["out"])
    av = LIVE["avatar"]
    if av is not None and av.running and body.get("reload", True):
        try:
            meta["live"] = av.load_library(body["out"])
        except Exception as exc:
            meta["live_error"] = str(exc)
    return meta


def live_cancel(_body):
    av = LIVE["avatar"]
    if av is not None:
        av.cancel_speech()
    return {"ok": True}


def live_pause(body):
    av = LIVE["avatar"]
    if av is not None:
        av.paused = bool(body.get("paused", True))
    return {"ok": True}


def live_status(_body=None):
    av = LIVE["avatar"]
    return av.info_dict() if av is not None and av.running else {"running": False}


def live_stop(_body):
    av = LIVE["avatar"]
    if av is not None:
        av.stop()
    LIVE["avatar"] = None
    return {"ok": True}


ROUTES = {
    "/live/start": live_start,
    "/live/speak": live_speak,
    "/live/cancel": live_cancel,
    "/live/gesture": live_gesture,
    "/live/pause": live_pause,
    "/pose/measure": pose_measure,
    "/embed": embed,
    "/live/status": live_status,
    "/live/stop": live_stop,
    "/live/react": live_react,
    "/live/think": live_think,
    "/live/library": live_library,
    "/live/quality": live_quality,
    "/train/process": train_process,
    "/train/status": train_status,
    "/train/cancel": train_cancel,
    "/train/build": train_build,
    "/health": health,
    "/voice/say": voice_say,
    "/voice/warm": voice_warm,
    "/voice/stream": None,
    "/avatar/load": avatar_load,
    "/avatar/render": avatar_render,
}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        sys.stderr.write("[engine] " + (fmt % args) + "\n")

    def _reply(self, code, obj):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _handle(self, body):
        if TOKEN and self.headers.get("X-DA-Token") != TOKEN:
            return self._reply(403, {"error": "bad token"})
        route = ROUTES.get(self.path)
        if route is None and self.path != "/voice/stream":
            return self._reply(404, {"error": "not found"})
        try:
            if route is health:
                return self._reply(200, health())
            if self.path == "/voice/stream":
                return voice_stream(self, body)
            if self.path.startswith("/live/") or self.path.startswith("/train/") or self.path == "/embed":
                return self._reply(200, route(body))   # the live stream has its own locking
            with LOCK:
                return self._reply(200, route(body))
        except Exception as exc:
            traceback.print_exc()
            return self._reply(500, {"error": f"{type(exc).__name__}: {exc}"})

    def do_GET(self):
        self._handle({})

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b"{}"
        try:
            body = json.loads(raw or b"{}")
        except json.JSONDecodeError:
            return self._reply(400, {"error": "bad json"})
        self._handle(body)


def _shutdown(signum, _frame):
    cur = TRAIN.get("proc")
    if cur is not None:
        try:
            cur[1].terminate()   # don't leave a learning job running after the app quits
        except Exception:
            pass
    sys.exit(0)


def main():
    import signal
    signal.signal(signal.SIGTERM, _shutdown)
    signal.signal(signal.SIGINT, _shutdown)
    _mlx_trim()
    port = int(os.environ.get("DA_ENGINE_PORT", "47811"))
    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    sys.stderr.write(f"[engine] listening on 127.0.0.1:{port}\n")
    server.serve_forever()


if __name__ == "__main__":
    main()
