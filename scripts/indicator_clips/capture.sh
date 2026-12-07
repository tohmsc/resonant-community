#!/bin/zsh
# Film the indicator clips for Settings › Indicators and encode them.
#
#   scripts/indicator_clips/capture.sh            # every clip, dark and light
#   scripts/indicator_clips/capture.sh idle,error-fix
#
# Builds the tests, then runs IndicatorClipCaptureTests, which puts each real
# indicator view on screen in a borderless window (top left of the main
# display, about 3 minutes in all) and reads it back through the window server
# so Liquid Glass composites for real. The Mac must be awake; a locked screen
# is fine. `caffeinate -d -u` keeps the window server compositing while the
# display would otherwise be asleep (it lights the display for the run).
# Then encode.py writes Sources/Resonant/WebUIBundle/indicators/ and
# WebUI/src/indicator-clips.json. Commit both, then `npm --prefix WebUI run build`.
#
# Two passes: the default dark glass (RESONANT_GLASS_CLEAR=0), then the clear
# glass Labs clip (RESONANT_GLASS_CLEAR=1), since the surface is read at launch.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
ONLY="${1:-}"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/indicator-clips.XXXXXX")"
trap 'kill ${CAFFEINATE_PID:-} 2>/dev/null || true; rm -rf "$OUT"' EXIT

command -v /opt/homebrew/bin/ffmpeg >/dev/null || command -v ffmpeg >/dev/null || { echo "ffmpeg is required (brew install ffmpeg)" >&2; exit 1; }
python3 -c "import PIL" 2>/dev/null || { echo "Pillow is required (python3 -m pip install Pillow)" >&2; exit 1; }

echo "Building tests…"
swift build --build-tests 2>&1 | grep -E " error: |Build complete" | grep -v "&error" || true

caffeinate -d -u -i -t 1800 &
CAFFEINATE_PID=$!

film() {
  local clear="$1" only="$2"
  RESONANT_GLASS_CLEAR="$clear" \
  RESONANT_INDICATOR_CAPTURE_DIR="$OUT" \
  RESONANT_INDICATOR_CAPTURE_ONLY="$only" \
    swift test --skip-build --filter "IndicatorClipCaptureTests/testCaptureIndicatorClips" 2>&1 \
    | grep -E "INDICATOR_CLIP|error: |failed|Executed" || true
}

echo "Filming (dark glass)…"
film 0 "$ONLY"
if [[ -z "$ONLY" || ",$ONLY," == *",clear-glass,"* ]]; then
  echo "Filming (clear glass)…"
  film 1 "clear-glass"
fi

echo "Encoding…"
python3 "$ROOT/scripts/indicator_clips/encode.py" --capture-dir "$OUT"
