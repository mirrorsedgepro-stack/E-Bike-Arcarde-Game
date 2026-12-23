#!/usr/bin/env bash
# Soak runs: long rides, map switches and menu <-> ride loops with memory, node
# and frame-time sampling (tests/soak_runner.gd).
#
#   game/tests/soak_test.sh --ci                      short, headless, no assets needed (in the manifest)
#   game/tests/soak_test.sh ride tokyo 1200           20 min headless ride
#   game/tests/soak_test.sh ride oran_park 600 --gpu  10 min rendered ride (private virtual compositor)
#   game/tests/soak_test.sh switch tokyo,oran_park 10 [--gpu]     10 map switches
#   game/tests/soak_test.sh menu tokyo 10 [--gpu]                 10 x main menu -> ride -> main menu
#   game/tests/soak_test.sh all [--gpu]               the full set of docs/KNOWN_ISSUES.md (about 45 min headless,
#                                                     25 min more with --gpu)
#
# Results: build/soak/<name>.json (every sample), <name>.log (game output), summary.txt.
# A run passes when the game prints "SOAK TEST: PASS" and its log has no engine error line.
# The player's saves are not touched (private XDG_DATA_HOME, scratch save folder).
set -u
export EBIKE_NO_HAPTICS=1      # automated runs never rumble a connected controller (game/feedback/haptics_gate.gd)
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GODOT="${GODOT:-${ROOT}/tools/godot}"
OUT="${SOAK_OUT:-${ROOT}/build/soak}"
RES="${RES:-1920x1080}"
GPU=0; ARGS=()
for a in "$@"; do if [[ "${a}" == "--gpu" ]]; then GPU=1; else ARGS+=("${a}"); fi; done
set -- "${ARGS[@]}"
[[ $# -ge 1 ]] || { sed -n '2,15p' "${BASH_SOURCE[0]}"; exit 2; }
mkdir -p "${OUT}"
OUT="$(cd "${OUT}" && pwd)"        # the game resolves relative paths against its own folder

KWIN_PID=""; GAME_PID=""
cleanup() {
    [[ -n "${GAME_PID}" ]] && kill -0 "${GAME_PID}" 2>/dev/null && kill -KILL "${GAME_PID}" 2>/dev/null
    [[ -n "${KWIN_PID}" ]] && kill "${KWIN_PID}" 2>/dev/null
    return 0
}
trap cleanup EXIT

start_compositor() {
    [[ -n "${KWIN_PID}" ]] && return 0
    command -v kwin_wayland >/dev/null 2>&1 || { echo "soak_test: kwin_wayland is required for --gpu" >&2; exit 2; }
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    SOCKET="ebike-soak-$$"
    kwin_wayland --virtual --no-lockscreen --socket "${SOCKET}" --width "${RES%x*}" --height "${RES#*x}" > "${OUT}/kwin.log" 2>&1 &
    KWIN_PID=$!
    for _ in $(seq 50); do [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] && break; sleep 0.1; done
    [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] || { echo "soak_test: the virtual compositor did not start" >&2; exit 2; }
    export WAYLAND_DISPLAY="${SOCKET}"; unset DISPLAY
}

FAIL=0
# one <name> <wall limit s> <runner args...>
one() {
    local name="$1" limit="$2"; shift 2
    local log="${OUT}/${name}.log" json="${OUT}/${name}.json" run
    rm -f "${json}"
    rm -rf "${OUT}/xdg_${name}"; mkdir -p "${OUT}/xdg_${name}/saves"
    if [[ ${GPU} -eq 1 ]]; then
        start_compositor
        run=("${GODOT}" --path "${ROOT}/game" --display-driver wayland --audio-driver Dummy --resolution "${RES}")
    else
        run=("${GODOT}" --headless --audio-driver Dummy --path "${ROOT}/game")
    fi
    XDG_DATA_HOME="${OUT}/xdg_${name}" "${run[@]}" -s res://tests/soak_test.gd -- --no-first-run --no-spots \
        --save-dir="${OUT}/xdg_${name}/saves" --soak-out="${json}" "$@" > "${log}" 2>&1 &
    GAME_PID=$!
    local t0=${SECONDS} verdict_at=0 code=124
    while (( SECONDS - t0 < limit )); do
        if ! kill -0 "${GAME_PID}" 2>/dev/null; then wait "${GAME_PID}" 2>/dev/null; code=$?; break; fi
        if (( verdict_at == 0 )) && grep -q "^SOAK TEST:" "${log}" 2>/dev/null; then verdict_at=${SECONDS}; fi
        # Verdict printed: do not wait on a slow engine shutdown (docs/PERFORMANCE.md, hang at exit).
        if (( verdict_at > 0 && SECONDS - verdict_at > 20 )); then code=0; break; fi
        sleep 1
    done
    kill -0 "${GAME_PID}" 2>/dev/null && { kill -KILL "${GAME_PID}" 2>/dev/null; wait "${GAME_PID}" 2>/dev/null; }
    GAME_PID=""
    local verdict errors
    verdict="$(grep -m1 "^SOAK TEST:" "${log}" || echo "SOAK TEST: NO VERDICT (exit ${code}, limit ${limit} s)")"
    errors="$(grep -cE '(^|[^A-Z])(SCRIPT )?ERROR:' "${log}")"
    {
        echo "== ${name}$([[ ${GPU} -eq 1 ]] && echo ' (rendered)' || echo ' (headless)'): ${verdict}"
        echo "   engine errors: ${errors}, warnings: $(grep -cE 'WARNING:' "${log}"), wall $(( SECONDS - t0 )) s"
        grep -E '(^|[^A-Z])(SCRIPT )?ERROR:|WARNING:' "${log}" | sed -E 's/[0-9]+(\.[0-9]+)?/N/g' | sort | uniq -c | sort -rn | head -8 | sed 's/^/   /'
        grep "^FAIL" "${log}" | sed 's/^/   /'
    } | tee -a "${OUT}/summary.txt"
    grep -q "^SKIP" "${log}" && { grep -m1 "^SKIP" "${log}"; return 0; }
    [[ "${verdict}" == "SOAK TEST: PASS"* && ${errors} -eq 0 ]] || FAIL=1
}

sfx="$([[ ${GPU} -eq 1 ]] && echo _gpu || echo _headless)"
case "$1" in
    --ci)
        # Short and asset-free: the testbed and a procedural venue.
        OUT="${SOAK_OUT:-${TEST_TMP:-${ROOT}/build/soak}/soak_ci}"; mkdir -p "${OUT}"; OUT="$(cd "${OUT}" && pwd)"; : > "${OUT}/summary.txt"
        one ci_ride 240 --soak=ride --soak-map=testbed --soak-seconds=45 --soak-sample=5
        one ci_switch 300 --soak=switch --soak-maps=testbed,testbed --soak-loops=6 --soak-dwell=3
        one ci_menu 300 --soak=menu --soak-map=testbed --soak-loops=6 --soak-dwell=3
        ;;
    ride) one "ride_$2${sfx}" $(( ${3:-600} + 400 )) --soak=ride --soak-map="$2" --soak-seconds="${3:-600}" ;;
    switch) one "switch${sfx}" $(( ${3:-10} * 240 + 300 )) --soak=switch --soak-maps="${2:-tokyo,oran_park}" --soak-loops="${3:-10}" ;;
    menu) one "menu_${2:-tokyo}${sfx}" $(( ${3:-10} * 240 + 300 )) --soak=menu --soak-map="${2:-tokyo}" --soak-loops="${3:-10}" ;;
    all)
        : > "${OUT}/summary.txt"
        if [[ ${GPU} -eq 1 ]]; then
            one ride_tokyo_gpu 1000 --soak=ride --soak-map=tokyo --soak-seconds=600
            one ride_oran_park_gpu 1000 --soak=ride --soak-map=oran_park --soak-seconds=600
            one switch_gpu 2700 --soak=switch --soak-maps=tokyo,oran_park --soak-loops=10
            one menu_tokyo_gpu 2700 --soak=menu --soak-map=tokyo --soak-loops=10
        else
            one ride_tokyo_headless 1600 --soak=ride --soak-map=tokyo --soak-seconds=1200
            one ride_oran_park_headless 1600 --soak=ride --soak-map=oran_park --soak-seconds=1200
            one switch_headless 2700 --soak=switch --soak-maps=tokyo,oran_park --soak-loops=10
            one menu_tokyo_headless 2700 --soak=menu --soak-map=tokyo --soak-loops=10
        fi
        ;;
    *) echo "unknown mode $1" >&2; exit 2 ;;
esac
echo "soak_test: $([[ ${FAIL} -eq 0 ]] && echo PASS || echo FAIL)  (${OUT})"
[[ ${FAIL} -eq 0 ]] && echo "SOAK: PASS"
exit "${FAIL}"
