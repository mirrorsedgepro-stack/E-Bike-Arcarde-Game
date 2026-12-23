#!/usr/bin/env bash
# test_headless.sh — run the Godot-side integration test without a display.
#
# 1. headless ride: loads the testbed (bike, HUD, camera, VFX director), rides
#    ~20 simulated seconds on scripted inputs and checks the binding
#    (game/tests/headless_ride.gd).
# 2. vfx logic: game/tests/vfx_logic_test.gd (effect triggers, budgets, pools).
# Fails on a failed assertion, a non-zero exit, OR any ERROR / SCRIPT ERROR
# line printed by the engine.
# Needs the debug extension: scripts/build.sh (or scripts/build.sh debug).
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
GODOT="${GODOT:-}"
if [[ -z "${GODOT}" ]]; then
    if [[ -x "${ROOT}/tools/godot" ]]; then GODOT="${ROOT}/tools/godot"; else GODOT="godot"; fi
fi
export GODOT

LOG="$(mktemp)"
trap 'rm -f "${LOG}"' EXIT

"${ROOT}/scripts/import_project.sh"

status=0

run_case() {   # $1 = label, $2 = pass marker (regex), rest = godot arguments
    local label="$1" marker="$2" rc=0
    shift 2
    echo "==> ${label}"
    timeout 300 "${GODOT}" --headless --path "${ROOT}/game" "$@" >"${LOG}" 2>&1 || rc=$?
    cat "${LOG}"
    if [[ ${rc} -ne 0 ]]; then
        echo "test_headless: ${label} exited with ${rc}" >&2
        status=1
    fi
    if grep -Eq '(^|[^A-Z])(SCRIPT )?ERROR:' "${LOG}"; then
        echo "test_headless: ${label} printed engine errors" >&2
        status=1
    fi
    if [[ -n "${marker}" ]] && ! grep -Eq "${marker}" "${LOG}"; then
        echo "test_headless: ${label} did not report success" >&2
        status=1
    fi
}

run_case "headless ride" 'HEADLESS RIDE: PASS' --fixed-fps 120 res://tests/headless_ride.tscn
if [[ -f "${ROOT}/game/tests/vfx_logic_test.gd" ]]; then
    run_case "vfx logic" '' -s res://tests/vfx_logic_test.gd
fi

exit "${status}"
