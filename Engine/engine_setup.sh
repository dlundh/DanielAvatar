#!/bin/bash
# Installs DanielAvatar's optional local engine into a private Python environment.
#   engine_setup.sh <venv-dir> [voice] [avatar]
# Everything is free and runs on this Mac. Model weights download on first use (Hugging Face).
set -euo pipefail
VENV="$1"; shift || true
WANT="${*:-voice avatar}"

PY=""
for c in /opt/homebrew/bin/python3.12 /opt/homebrew/bin/python3.13 /opt/homebrew/bin/python3.11 /usr/local/bin/python3.12 python3.12 python3.11; do
  if command -v "$c" >/dev/null 2>&1; then PY="$(command -v "$c")"; break; fi
done
if [ -z "$PY" ]; then
  echo "Python 3.11+ is needed. Install it with: brew install python@3.12" >&2
  exit 2
fi
command -v ffmpeg >/dev/null 2>&1 || echo "note: ffmpeg not found on PATH; the talking-head model needs it (brew install ffmpeg)"

echo "Using $PY"
[ -d "$VENV" ] || "$PY" -m venv "$VENV"
"$VENV/bin/python" -m pip install --upgrade pip wheel >/dev/null
"$VENV/bin/pip" install numpy

if [[ " $WANT " == *" voice "* ]]; then
  echo "Installing voice cloning (mlx-audio)…"
  "$VENV/bin/pip" install -U mlx-audio
  # Voice cloning in some mlx-audio models needs these too.
  "$VENV/bin/pip" install -U torchaudio transformers soundfile || true
  "$VENV/bin/pip" install -U audiotsm   # pitch-preserving pace control
fi
if [[ " $WANT " == *" avatar "* ]]; then
  echo "Installing the talking-head model (ampixa-talkinghead)…"
  "$VENV/bin/pip" install -U "git+https://github.com/Ampixa/talkinghead.git"
fi
echo "Engine ready in $VENV"
