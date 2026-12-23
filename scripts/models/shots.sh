#!/usr/bin/env bash
# shots.sh — screenshots + frame-time sample of a map without a monitor.
#
#   scripts/models/shots.sh <map id> <out dir> [extra args for models_shots.gd ...]
#
# Runs game/tests/models_shots.gd at 1920x1080 inside a private virtual KWin
# Wayland compositor (set EBIKE_USE_SESSION=1 to use the running desktop).
# Env: GAME_DIR (default <repo>/game), RES (default 1920x1080), GODOT.
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
GAME_DIR="${GAME_DIR:-${ROOT}/game}"
MAP="${1:?map id}"; OUT="$(realpath -m "${2:?output dir}")"; shift 2
RES="${RES:-1920x1080}"
GODOT="${GODOT:-godot}"
# Private saves, config and compositor; no rumble (scripts/lib/safe_env.sh).
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"
ebike_start_kwin "shots" "${RES}" /dev/null || exit 2
mkdir -p "$OUT"
timeout 600 "$GODOT" --path "$GAME_DIR" --display-driver wayland --resolution "$RES" \
    -s res://tests/models_shots.gd -- "--map=${MAP}" "--out=${OUT}" "$@" 2>&1 | grep -E "SHOTS|ERROR|WARNING|error" || true
