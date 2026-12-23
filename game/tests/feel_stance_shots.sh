#!/usr/bin/env bash
# Rendered screenshots of the five wheelie stances and the three grind
# stances (game/rider/README.md "Stances").
#
#   game/tests/feel_stance_shots.sh [out dir] [extra args for the scene, e.g. --mirror --pitch=55 --preset=2]
#
# Default out dir: build/feel_shots (stance_<id>.png, grind_<stance>.png).
# Renders off-screen in a private `kwin_wayland --virtual` compositor (the
# method of rail_shots.sh); EBIKE_USE_SESSION=1 uses the running desktop
# session instead. Log: <out dir>/logs/feel_stance_shots.log.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GODOT="${GODOT:-${ROOT}/tools/godot}"
# Private saves, config and compositor; no rumble (scripts/lib/safe_env.sh).
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"
OUT="$(realpath -m "${1:-${ROOT}/build/feel_shots}")"
shift || true
RES="${RES:-1920x1080}"
LOGS="${OUT}/logs"
mkdir -p "${LOGS}"

ebike_start_kwin "feel-stance" "${RES}" "${LOGS}/kwin.log" || exit 2
timeout "${SHOT_TIMEOUT:-300}" "${GODOT}" --path "${ROOT}/game" --display-driver wayland --audio-driver Dummy --resolution "${RES}" \
    res://tests/feel_stance_shots.tscn -- --out="${OUT}" "$@" > "${LOGS}/feel_stance_shots.log" 2>&1
rc=$?
grep -E "^stance |^grind |FEEL STANCE SHOTS|problem:|SCRIPT ERROR|Parse Error" -A1 "${LOGS}/feel_stance_shots.log" | head -60
echo "feel_stance_shots: exit ${rc}, images in ${OUT}"
exit "${rc}"
