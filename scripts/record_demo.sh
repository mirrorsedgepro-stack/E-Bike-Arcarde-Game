#!/usr/bin/env bash
# Record the scripted 30 s demo reel to an MP4 without a monitor.
#
#   scripts/record_demo.sh [output.mp4]
#
# Uses Godot's movie-maker mode (fixed 60 FPS, so the result is smooth however
# fast this machine renders) inside a private virtual KWin Wayland compositor.
# If a desktop session is already running, set EBIKE_USE_SESSION=1 to render
# in it instead. Env: GAME_DIR (default: <repo>/game), RES (default 1280x720).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GAME_DIR="${GAME_DIR:-${ROOT}/game}"
OUT="$(realpath -m "${1:-${ROOT}/build/demo/ebike_demo.mp4}")"
RES="${RES:-1280x720}"
GODOT="${GODOT:-}"
if [[ -z "$GODOT" ]]; then
    if command -v godot >/dev/null 2>&1; then GODOT=godot; else GODOT="${ROOT}/tools/godot"; fi
fi
command -v ffmpeg >/dev/null 2>&1 || { echo "ffmpeg is required" >&2; exit 1; }

WORK="$(mktemp -d)"
KWIN_PID=""
cleanup() {
    [[ -n "$KWIN_PID" ]] && kill "$KWIN_PID" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

if [[ "${EBIKE_USE_SESSION:-0}" != "1" ]]; then
    command -v kwin_wayland >/dev/null 2>&1 || { echo "kwin_wayland is required (or set EBIKE_USE_SESSION=1)" >&2; exit 1; }
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    SOCKET="ebike-demo-$$"
    kwin_wayland --virtual --no-lockscreen --socket "$SOCKET" \
        --width "${RES%x*}" --height "${RES#*x}" >"$WORK/kwin.log" 2>&1 &
    KWIN_PID=$!
    for _ in $(seq 50); do
        [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] && break
        sleep 0.1
    done
    [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] || { echo "virtual compositor did not start:" >&2; cat "$WORK/kwin.log" >&2; exit 1; }
    export WAYLAND_DISPLAY="$SOCKET"
    unset DISPLAY
fi

echo "==> rendering 30 s at ${RES}, 60 FPS"
timeout 900 "$GODOT" --path "$GAME_DIR" --display-driver wayland --resolution "$RES" \
    --write-movie "$WORK/demo.avi" --fixed-fps 60 res://demo/demo_reel.tscn >"$WORK/godot.log" 2>&1 \
    || { echo "godot failed:" >&2; tail -30 "$WORK/godot.log" >&2; exit 1; }

mkdir -p "$(dirname "$OUT")"
ffmpeg -y -loglevel error -i "$WORK/demo.avi" -c:v libx264 -preset medium -crf 20 \
    -pix_fmt yuv420p -c:a aac -b:a 160k -movflags +faststart "$OUT"
echo "==> wrote $OUT"
