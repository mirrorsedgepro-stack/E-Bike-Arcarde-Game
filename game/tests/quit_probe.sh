#!/usr/bin/env bash
# Counts hangs at exit: runs tests/quit_probe.gd N times in a private
# `kwin_wayland --virtual` compositor (EBIKE_USE_SESSION=1: the running
# desktop session) and reports the runs that had not exited WAIT seconds
# after the quit call.
#
#   game/tests/quit_probe.sh [runs=12] [extra user args, e.g. --ride=tokyo]
#
# STACKS=1 runs the game under gdb and writes the thread stacks of a hung run
# to build/quit_probe/hang_<n>.txt. Exit code: number of hung runs.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GODOT="${GODOT:-${ROOT}/tools/godot}"
# Private saves, config and compositor; no rumble (scripts/lib/safe_env.sh).
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"
RUNS="${1:-12}"; shift || true
WAIT="${WAIT:-12}"
OUT="$(ebike_abs "${OUT:-${ROOT}/build/quit_probe}")"
mkdir -p "${OUT}/saves"
ebike_start_kwin "quit" 1920x1080 /dev/null || exit 2
CMD=("${GODOT}" --path "${ROOT}/game" --display-driver wayland --audio-driver "${AUDIO:-Dummy}" --resolution 1920x1080
     -s res://tests/quit_probe.gd -- --save-dir="${OUT}/saves" --no-first-run --no-spots "$@")
hung=0
for run in $(seq "${RUNS}"); do
    log="${OUT}/run_${run}.log"
    if [[ "${STACKS:-0}" == "1" ]]; then
        gdb -q -batch -ex "handle SIGINT stop nopass" -ex run -ex "thread apply all bt 25" --args "${CMD[@]}" >"${log}" 2>&1 &
    else
        "${CMD[@]}" >"${log}" 2>&1 &
    fi
    pid=$!
    state="timeout"
    for _ in $(seq 1200); do
        kill -0 "${pid}" 2>/dev/null || { state="exited"; break; }
        if grep -q "QUIT PROBE: quitting" "${log}" 2>/dev/null; then state="quitting"; break; fi
        sleep 0.1
    done
    if [[ "${state}" == "quitting" ]]; then
        t0=$(date +%s%N)
        for _ in $(seq $((WAIT * 20))); do kill -0 "${pid}" 2>/dev/null || { state="exited"; break; }; sleep 0.05; done
        took=$(( ($(date +%s%N) - t0) / 1000000 ))
    fi
    if [[ "${state}" == "exited" ]]; then
        wait "${pid}"; echo "run ${run}: exited (code $?, ${took:-?} ms after quit)"
    else
        hung=$((hung + 1))
        echo "run ${run}: HUNG (${state})"
        if [[ "${STACKS:-0}" == "1" ]]; then
            gpid=$(pgrep -P "${pid}" | head -1)
            [[ -n "${gpid}" ]] && kill -INT "${gpid}"
            sleep 4
            cp "${log}" "${OUT}/hang_${run}.txt"
            [[ -n "${gpid}" ]] && kill -KILL "${gpid}" 2>/dev/null
        fi
        kill -KILL "${pid}" 2>/dev/null
        wait "${pid}" 2>/dev/null
    fi
done
echo "QUIT PROBE: ${hung} of ${RUNS} runs hung"
exit "${hung}"
