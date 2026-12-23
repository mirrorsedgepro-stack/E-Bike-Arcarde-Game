#!/usr/bin/env bash
# LAN multiplayer end to end on loopback: one headless dedicated server
# (map chosen by the first player) and 2-4 real game clients, each driven by
# input events (tests/e2e_player.gd, phase "lan"): menu -> save slot -> start
# map -> --join= -> map picker (first client) / wait message (the others) ->
# server-side map switch -> handling picker (each client its own mode) ->
# ride, grind a rail, bank combos -> scoreboard, spot records, server
# progression -> pause > Return to main menu -> quit.
#
#   game/tests/e2e_lan.sh [clients (2-4, default 3)] [--pick=tokyo] [--start=oran_park] [--gpu] [--out=DIR]
#
# Clients alternate keyboard / pad and arcade / realistic. --gpu renders the
# first client in a private virtual compositor (screenshots in the out folder);
# the others stay headless. Default out: build/e2e/lan. Needs the map data
# (prints SKIP and exits 0 without it). The player's saves are not touched.
set -u
export EBIKE_NO_HAPTICS=1      # automated runs never rumble a connected controller (game/feedback/haptics_gate.gd)
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GAME="${ROOT}/game"
GODOT="${GODOT:-${ROOT}/tools/godot}"
N=3; PICK="tokyo"; START="oran_park"; GPU=0; OUT="${ROOT}/build/e2e/lan"
for a in "$@"; do
    case "${a}" in
        [2-4]) N="${a}" ;;
        --pick=*) PICK="${a#*=}" ;;
        --start=*) START="${a#*=}" ;;
        --gpu) GPU=1 ;;
        --out=*) OUT="${a#*=}" ;;
        *) echo "unknown argument ${a}" >&2; exit 2 ;;
    esac
done
for f in "${GAME}/assets/models/maps/tokyo/tokyo_map.json" "${GAME}/assets/map_data/road_graph.bin"; do
    [[ -f "${f}" ]] || { echo "SKIP: map data not installed (${f})"; echo "E2E LAN: SKIPPED"; exit 0; }
done
rm -rf "${OUT}"; mkdir -p "${OUT}/state"
OUT="$(cd "${OUT}" && pwd)"

PIDS=(); KWIN_PID=""
cleanup() {
    local p
    for p in "${PIDS[@]:-}"; do [[ -n "${p}" ]] && kill -0 "${p}" 2>/dev/null && kill -KILL "${p}" 2>/dev/null; done
    [[ -n "${KWIN_PID}" ]] && kill "${KWIN_PID}" 2>/dev/null
    return 0
}
trap cleanup EXIT

port_free() { ! ss -Hlnu 2>/dev/null | awk '{print $4}' | grep -q ":$1\$"; }
PORT=0
for _ in $(seq 50); do
    p=$((43000 + (RANDOM % 5000) * 2))
    if port_free "${p}" && port_free "$((p + 1))"; then PORT=${p}; break; fi
done
[[ "${PORT}" == "0" ]] && { echo "no free port"; exit 2; }

"${GODOT}" --headless --display-driver headless --audio-driver Dummy --path "${GAME}" \
    res://server/server_main.tscn -- --port="${PORT}" --discovery-port="$((PORT + 1))" --beacon-targets=127.0.0.1 \
    --state-dir="${OUT}/state" --stats-interval-s=2 --quit-after-s=400 --name=E2EShed \
    --map-select=first_player --map="${START}" --lobby-grace-s=20 > "${OUT}/server.log" 2>&1 &
SERVER_PID=$!; PIDS+=("${SERVER_PID}")
for _ in $(seq 150); do
    grep -q "evt=server_listening" "${OUT}/server.log" 2>/dev/null && break
    kill -0 "${SERVER_PID}" 2>/dev/null || { echo "server died:"; tail -20 "${OUT}/server.log"; exit 2; }
    sleep 0.1
done
echo "== server 127.0.0.1:${PORT}, ${N} clients, first one picks '${PICK}', all start on '${START}'   (${OUT})"

NAMES=(Ana Bo Cy Di); DEVICES=(kbm pad kbm pad); MODES=(arcade realistic arcade arcade)
CLIENT_PIDS=()
# Every client looks at the board at the same wall-clock moment, then they all leave.
UNTIL=$(( $(date +%s) + 70 + N * 8 ))
for i in $(seq 0 $((N - 1))); do
    tag="c$((i + 1))_${NAMES[$i]}"
    mkdir -p "${OUT}/${tag}/xdg" "${OUT}/${tag}/saves"
    if [[ ${GPU} -eq 1 && ${i} -eq 0 ]]; then
        export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
        SOCKET="ebike-lan-$$"
        kwin_wayland --virtual --no-lockscreen --socket "${SOCKET}" --width 1920 --height 1080 > "${OUT}/kwin.log" 2>&1 &
        KWIN_PID=$!
        for _ in $(seq 50); do [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] && break; sleep 0.1; done
        run=(env -u DISPLAY WAYLAND_DISPLAY="${SOCKET}" "${GODOT}" --path "${GAME}" --display-driver wayland --audio-driver Dummy --resolution 1920x1080)
    else
        run=("${GODOT}" --headless --audio-driver Dummy --path "${GAME}")
    fi
    XDG_DATA_HOME="${OUT}/${tag}/xdg" EBIKE_PLAYER_NAME="${NAMES[$i]}" "${run[@]}" -s res://tests/e2e_play.gd -- \
        --save-dir="${OUT}/${tag}/saves" --no-spots --join="127.0.0.1:${PORT}" \
        --e2e-phase=lan --e2e-map="${START}" --e2e-device="${DEVICES[$i]}" --e2e-handling="${MODES[$i]}" \
        --e2e-out="${OUT}/${tag}" --e2e-slot=1 --lan-pick="${PICK}" --lan-players="${N}" --lan-until="${UNTIL}" \
        > "${OUT}/${tag}/game.log" 2>&1 &
    CLIENT_PIDS+=($!); PIDS+=($!)
    # The picker must be alone in the lobby first; the rest arrive while it chooses and after.
    if [[ ${i} -eq 0 ]]; then sleep 9; else sleep 3; fi
done

FAIL=0; PASSES=0; EXIT_NOISE=0
pass() { PASSES=$((PASSES + 1)); echo "PASS  $*"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL  $*"; }
for i in $(seq 0 $((N - 1))); do
    tag="c$((i + 1))_${NAMES[$i]}"; pid="${CLIENT_PIDS[$i]}"; log="${OUT}/${tag}/game.log"
    t0=${SECONDS}; verdict_at=0
    while kill -0 "${pid}" 2>/dev/null && (( SECONDS - t0 < 240 )); do
        if (( verdict_at == 0 )) && grep -q "^E2E PLAY" "${log}" 2>/dev/null; then verdict_at=${SECONDS}; fi
        (( verdict_at > 0 && SECONDS - verdict_at > 20 )) && break
        sleep 1
    done
    kill -0 "${pid}" 2>/dev/null && kill -KILL "${pid}" 2>/dev/null
    verdict="$(grep -m1 "^E2E PLAY" "${log}" || echo "no verdict")"
    # Errors up to the verdict count; what the engine prints while it shuts down is reported apart.
    errors="$(sed '/^E2E PLAY/q' "${log}" | grep -cE '(^|[^A-Z])(SCRIPT )?ERROR:')"
    at_exit="$(sed '1,/^E2E PLAY/d' "${log}" | grep -cE 'ERROR:')"
    [[ "${at_exit}" != "0" ]] && { EXIT_NOISE=$((EXIT_NOISE + 1)); echo "   note: ${tag} printed ${at_exit} engine error line(s) while quitting: $(sed '1,/^E2E PLAY/d' "${log}" | grep -m1 'ERROR:' | sed 's/ERROR: //' | cut -c1-110)"; }
    echo "-- ${tag} (${DEVICES[$i]}, ${MODES[$i]}): ${verdict}; engine errors ${errors}"
    grep -E "STEP (lan_|grind|return_to_menu)" "${log}" | sed -E 's/^e2e +[0-9.]+ +/     /' | cut -c1-420
    if [[ "${verdict}" == *": PASS"* && ${errors} -eq 0 ]]; then pass "client ${tag}"; else fail "client ${tag}"; grep -E "ERROR" -A3 "${log}" | head -8; fi
done

S="${OUT}/server.log"
chk() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then pass "${what}"; else fail "${what}"; fi; }
chk "server: the first player chose ${PICK}" grep -q "evt=map_selected.*map=${PICK}" "${S}"
chk "server: ${N} players joined" bash -c "[[ \$(grep 'evt=player_joined' '${S}' | grep -o 'name=[A-Za-z]*' | sort -u | wc -l) -ge ${N} ]]"
chk "server: the map was chosen once (nobody else was made the picker)" bash -c "[[ \$(grep -c 'evt=map_selected' '${S}') == 1 ]]"
chk "server: each player's own handling mode" bash -c "grep 'evt=player_joined.*name=Bo' '${S}' | grep -q 'mode=realistic' && grep 'evt=player_joined.*name=Ana' '${S}' | grep -q 'mode=arcade'"
for _ in $(seq 320); do grep -q "evt=map_unloaded" "${S}" && break; sleep 0.1; done
chk "server: back to the lobby when everyone left" grep -q "evt=map_unloaded" "${S}"
: > "${OUT}/state/shutdown.request"
for _ in $(seq 150); do kill -0 "${SERVER_PID}" 2>/dev/null || break; sleep 0.1; done
chk "server: clean shutdown" bash -c "! kill -0 ${SERVER_PID} 2>/dev/null"
chk "server: no errors in its log" bash -c "! grep -qE 'SCRIPT ERROR|Parse Error|ERROR:' '${S}'"
grep -E "evt=(map_selected|player_mode|spot_record|combo)" "${S}" | cut -c1-200 | head -12
echo "e2e_lan: ${PASSES} passed, ${FAIL} failed, ${EXIT_NOISE} client(s) with engine errors at exit"
[[ ${FAIL} -eq 0 ]] && echo "E2E LAN: PASS"
exit $(( FAIL > 0 ? 1 : 0 ))
