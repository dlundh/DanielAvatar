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


def load_voice(model_id):
    from mlx_audio.tts.utils import load_model
    if STATE["voice_model"] != model_id:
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


def _voice_model(body, kwargs):
    model_id = body.get("model") or "mlx-community/chatterbox-turbo-8bit"
    model = load_voice(model_id)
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
            if hasattr(model, "stream_generate"):
                gen = model.stream_generate(chunk_size=int(body.get("chunk_size", 25)), **kwargs)
            else:
                gen = model.generate(**kwargs)
            for i, r in enumerate(gen):
                audio = np.array(r.audio, dtype=np.float32).reshape(-1)
                if audio.size == 0:
                    continue
                sr = getattr(r, "sample_rate", None) or getattr(model, "sample_rate", 24000)
                path = os.path.join(out_dir, f"stream-{tag}-{i}.wav")
                secs = write_wav(path, audio, sr)
                line = {"wav": path, "seconds": secs, "index": i, "elapsed": round(time.time() - started, 3)}
                if live is not None:
                    line.update(live.add_speech(_to16k(audio, sr)))
                emit(line)
            emit({"done": True, "elapsed": round(time.time() - started, 3)})
        except Exception as exc:
            traceback.print_exc()
            emit({"error": f"{type(exc).__name__}: {exc}"})
        finally:
            _throttle_live(False)


def _voice_say(body):
    import numpy as np
    kwargs = {"text": body["text"]}
    model = _voice_model(body, kwargs)
    if body.get("speed"):
        kwargs["speed"] = float(body["speed"])
    started = time.time()
    chunks, sample_rate = [], None
    try:
        results = model.generate(**kwargs)
    except TypeError:
        # Some models don't take speed / ref_text; retry with the essentials.
        kwargs.pop("speed", None)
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
        av = LiveAvatar(body["photo"], body["socket"], head_motion=float(body.get("head_motion", 1.0)))
        av.photo = body["photo"]
        av.write_base(os.path.join(os.path.dirname(body["socket"]), "live_base.jpg"))
        av.start()
        LIVE["avatar"] = av
        return av.info_dict()


def live_speak(body):
    av = LIVE["avatar"]
    if av is None or not av.running:
        raise RuntimeError("live avatar not started")
    return av.add_speech(_read_wav16k(body["wav"]))


def live_cancel(_body):
    av = LIVE["avatar"]
    if av is not None:
        av.cancel_speech()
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
    "/live/status": live_status,
    "/live/stop": live_stop,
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
            if self.path.startswith("/live/"):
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


def main():
    port = int(os.environ.get("DA_ENGINE_PORT", "47811"))
    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    sys.stderr.write(f"[engine] listening on 127.0.0.1:{port}\n")
    server.serve_forever()


if __name__ == "__main__":
    main()
