#!/usr/bin/env bash
# End-to-end play session: the real game, started from its main scene, played
# with input events by tests/e2e_play.gd; then quit, started again on the same
# save folder, and the save verified.
#
#   game/tests/e2e_play.sh <map> <kbm|pad> <realistic|arcade> [options]
#   game/tests/e2e_play.sh tokyo kbm realistic
#   game/tests/e2e_play.sh oran_park pad arcade --veteran --venues=ride
#
# Options:
#   --veteran          start from a seeded save slot ($60,000, level cap XP) instead of a new rider:
#                      the run buys a bike in the main-menu garage and uses the next-bike control
#   --venues=ride|keys Oran Park: ride pump -> race -> MX pad along the streets, or use the debug
#                      quick-travel keys F6 / F7 / F8
#   --steps=a,b,c      only these ride steps (cruise,venues,wheelie,hop,builder,grind,crash,police,
#                      progress,garage,next_bike,pause,menu_garage)
#   --short            shorter cruise / chase
#   --headless         no window, --fixed-fps 120, faster than real time (no screenshots; bot debugging)
#   --out=DIR          default build/e2e/<map>_<device>_<handling>[_veteran]
#   --no-verify        skip the relaunch
#
# Rendered runs go into a private `kwin_wayland --virtual` compositor (never the
# desktop session); the player's saves and settings are not touched (scratch
# save folder, private XDG_DATA_HOME). Output: screenshots, game_<phase>.log,
# report_<phase>.json and summary.txt in the out folder.
# Exit 0 = both phases passed and the log has no engine errors.
set -u
export EBIKE_NO_HAPTICS=1      # automated runs never rumble a connected controller (game/feedback/haptics_gate.gd)
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GODOT="${GODOT:-${ROOT}/tools/godot}"
RES="${RES:-1920x1080}"
[[ $# -ge 3 ]] || { sed -n '2,26p' "${BASH_SOURCE[0]}"; exit 2; }
MAP="$1"; DEVICE="$2"; HANDLING="$3"; shift 3
VETERAN=0; HEADLESS=0; VERIFY=1; OUT=""; EXTRA=()
for arg in "$@"; do
    case "${arg}" in
        --veteran) VETERAN=1 ;;
        --headless) HEADLESS=1 ;;
        --no-verify) VERIFY=0 ;;
        --out=*) OUT="${arg#*=}" ;;
        --venues=*) EXTRA+=("--e2e-venues=${arg#*=}") ;;
        --steps=*) EXTRA+=("--e2e-steps=${arg#*=}") ;;
        --short) EXTRA+=("--e2e-short") ;;
        --verbose) EXTRA+=("--e2e-verbose") ;;
        *) echo "unknown option ${arg}" >&2; exit 2 ;;
    esac
done
case "${MAP}" in
    tokyo) need="${ROOT}/game/assets/models/maps/tokyo/tokyo_map.json" ;;
    oran_park) need="${ROOT}/game/assets/map_data/road_graph.bin" ;;
    *) need="" ;;
esac
if [[ -n "${need}" && ! -f "${need}" ]]; then
    echo "SKIP: map '${MAP}' is not installed on this machine (${need#"${ROOT}/"})"
    exit 0
fi
[[ -n "${OUT}" ]] || OUT="${ROOT}/build/e2e/${MAP}_${DEVICE}_${HANDLING}$([[ ${VETERAN} -eq 1 ]] && echo _veteran)"
rm -rf "${OUT}"; mkdir -p "${OUT}/saves" "${OUT}/xdg"
OUT="$(cd "${OUT}" && pwd)"      # the game resolves relative paths against its own folder
export XDG_DATA_HOME="${OUT}/xdg"

if [[ ${VETERAN} -eq 1 ]]; then
    # A rider who has played for a while: money and experience, nothing bought yet.
    cat > "${OUT}/saves/slot_2.json" <<'JSON'
{"wallet": {"cash": 60000, "lifetime_earned": 60000}, "progression": {"version": 1, "xp": 400000}}
JSON
fi

KWIN_PID=""; GAME_PID=""
cleanup() {
    [[ -n "${GAME_PID}" ]] && kill -0 "${GAME_PID}" 2>/dev/null && kill -KILL "${GAME_PID}" 2>/dev/null
    [[ -n "${KWIN_PID}" ]] && kill "${KWIN_PID}" 2>/dev/null
    return 0
}
trap cleanup EXIT

if [[ ${HEADLESS} -eq 1 ]]; then
    RUN=("${GODOT}" --headless --audio-driver Dummy --fixed-fps 120 --path "${ROOT}/game")
else
    command -v kwin_wayland >/dev/null 2>&1 || { echo "e2e_play: kwin_wayland is required for the rendered run (or use --headless)" >&2; exit 2; }
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    SOCKET="ebike-e2e-$$"
    kwin_wayland --virtual --no-lockscreen --socket "${SOCKET}" --width "${RES%x*}" --height "${RES#*x}" > "${OUT}/kwin.log" 2>&1 &
    KWIN_PID=$!
    for _ in $(seq 50); do [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] && break; sleep 0.1; done
    [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] || { echo "e2e_play: the virtual compositor did not start" >&2; cat "${OUT}/kwin.log" >&2; exit 2; }
    export WAYLAND_DISPLAY="${SOCKET}"; unset DISPLAY
    RUN=("${GODOT}" --path "${ROOT}/game" --display-driver wayland --audio-driver Dummy --resolution "${RES}")
fi

# run_phase <phase> <timeout s>: 0 = verdict PASS and the process ended by itself.
run_phase() {
    local phase="$1" limit="$2" log="${OUT}/game_$1.log" t0=${SECONDS} verdict_at=0
    "${RUN[@]}" -s res://tests/e2e_play.gd -- --e2e-map="${MAP}" --e2e-device="${DEVICE}" --e2e-handling="${HANDLING}" \
        --e2e-phase="${phase}" --e2e-out="${OUT}" --save-dir="${OUT}/saves" --input-defaults "${EXTRA[@]}" > "${log}" 2>&1 &
    GAME_PID=$!
    local exited=0 code=0
    while (( SECONDS - t0 < limit )); do
        if ! kill -0 "${GAME_PID}" 2>/dev/null; then wait "${GAME_PID}" 2>/dev/null; code=$?; exited=1; break; fi
        if (( verdict_at == 0 )) && grep -q "^E2E PLAY" "${log}" 2>/dev/null; then verdict_at=${SECONDS}; fi
        # Verdict printed, then the game is told to quit: give the engine 25 s to go.
        if (( verdict_at > 0 && SECONDS - verdict_at > 25 )); then break; fi
        sleep 0.5
    done
    if (( exited == 0 )); then
        kill -KILL "${GAME_PID}" 2>/dev/null; wait "${GAME_PID}" 2>/dev/null
        if (( verdict_at > 0 )); then
            echo "e2e_play: ${phase}: the game did not exit within 25 s of choosing Quit (killed)" | tee -a "${OUT}/summary.txt"
            code=97
        else
            echo "e2e_play: ${phase}: no verdict after ${limit} s (killed)" | tee -a "${OUT}/summary.txt"
            code=124
        fi
    fi
    GAME_PID=""
    PHASE_SECONDS=$(( SECONDS - t0 ))
    return "${code}"
}

# Exit code 0, or in a rendered run 137: the game's own exit watchdog ended it
# after the Wayland shutdown hang (docs/SHELL.md "Quitting"); counted, not failed.
WATCHDOG_EXITS=0
exit_ok() {
    [[ "$1" -eq 0 ]] && return 0
    if [[ "$1" -eq 137 && ${HEADLESS} -eq 0 ]]; then WATCHDOG_EXITS=$((WATCHDOG_EXITS + 1)); return 0; fi
    return 1
}

summarise() {
    local phase="$1" code="$2" log="${OUT}/game_$1.log"
    {
        echo "== ${phase}: exit ${code}, ${PHASE_SECONDS} s"
        grep -E "^E2E PLAY|STEP .* FAIL|NOTE " "${log}" | sed 's/^e2e *[0-9.]* *//'
        local errors warnings
        errors="$(grep -cE '(^|[^A-Z])(SCRIPT )?ERROR:' "${log}")"
        warnings="$(grep -cE 'WARNING:' "${log}")"
        echo "engine errors: ${errors}, warnings: ${warnings}"
        grep -E '(^|[^A-Z])(SCRIPT )?ERROR:|WARNING:' "${log}" | sed -E 's/[0-9]+(\.[0-9]+)?/N/g' | sort | uniq -c | sort -rn | head -15
    } | tee -a "${OUT}/summary.txt"
}

: > "${OUT}/summary.txt"
FAIL=0
run_phase play "${E2E_TIMEOUT:-2400}"; code=$?
summarise play "${code}"
exit_ok "${code}" && grep -q "^E2E PLAY PLAY: PASS" "${OUT}/game_play.log" || FAIL=1
if [[ ${VERIFY} -eq 1 && -s "${OUT}/expect.json" ]]; then
    run_phase verify 600; code=$?
    summarise verify "${code}"
    exit_ok "${code}" && grep -q "^E2E PLAY VERIFY: PASS" "${OUT}/game_verify.log" || FAIL=1
elif [[ ${VERIFY} -eq 1 ]]; then
    echo "e2e_play: no expect.json, the relaunch was skipped" | tee -a "${OUT}/summary.txt"
    FAIL=1
fi
if grep -qE '(^|[^A-Z])(SCRIPT )?ERROR:' "${OUT}"/game_*.log; then
    echo "e2e_play: engine errors in the log" | tee -a "${OUT}/summary.txt"
    FAIL=1
fi
[[ ${WATCHDOG_EXITS} -gt 0 ]] && echo "e2e_play: ${WATCHDOG_EXITS} of the game's exits were ended by its exit watchdog (exit code 137)" | tee -a "${OUT}/summary.txt"
echo "e2e_play ${MAP} ${DEVICE} ${HANDLING}: $([[ ${FAIL} -eq 0 ]] && echo PASS || echo FAIL)  (${OUT})" | tee -a "${OUT}/summary.txt"
[[ ${FAIL} -eq 0 ]] && echo "E2E PLAY: PASS"
exit "${FAIL}"
