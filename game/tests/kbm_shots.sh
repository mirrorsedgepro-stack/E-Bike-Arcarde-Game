#!/usr/bin/env bash
# Rendered screenshots of the keyboard + mouse layer (HUD prompts per device,
# six cameras, drone camera, pause / controls / remap screens, Spot Builder).
#
#   game/tests/kbm_shots.sh [out dir]      (default build/kbm_shots)
#
# Renders off-screen in a private `kwin_wayland --virtual` compositor (same
# method as scripts/record_demo.sh); EBIKE_USE_SESSION=1 uses the running
# desktop session instead. Log: <out dir>/game.log.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GODOT="${GODOT:-${ROOT}/tools/godot}"
[[ -x "${GODOT}" ]] || GODOT="godot"
# Private saves, config and compositor; no rumble (scripts/lib/safe_env.sh).
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"
OUT="$(ebike_abs "${1:-${ROOT}/build/kbm_shots}")"
RES="${RES:-1920x1080}"
mkdir -p "${OUT}"

ebike_start_kwin "kbm-shots" "${RES}" "${OUT}/kwin.log" || exit 2

timeout 240 "${GODOT}" --path "${ROOT}/game" --display-driver wayland --audio-driver Dummy --resolution "${RES}" \
    res://tests/kbm_shots.tscn -- --out="${OUT}" --no-spots --input-defaults > "${OUT}/game.log" 2>&1
rc=$?
grep -E "^(MOUSE|SHOT|KBM SHOTS|builder|drone|pause|resumed|after drone|camera after)" "${OUT}/game.log"
grep -E "ERROR|SCRIPT ERROR" "${OUT}/game.log" | head -20
grep -q "KBM SHOTS: DONE" "${OUT}/game.log" || { echo "kbm_shots: did not finish (exit ${rc})" >&2; exit 1; }
