#!/usr/bin/env bash
# net_integration.sh — end-to-end multiplayer test with real processes.
#
#   game/tests/net_integration.sh            # all scenarios
#   game/tests/net_integration.sh bench      # 8 scripted players + 120 demo NPCs, prints measurements
#
# Starts a real headless dedicated server and several headless scripted
# clients (tests/net_test_client.tscn) over loopback, then asserts on the
# clients' RESULT lines and the server's structured log. Only processes
# started here are stopped (by pid). Ports are picked at random and checked
# to be free. Logs are kept in $NET_TEST_DIR (default: a mktemp directory).
#
# Environment: GODOT (default godot), NET_TEST_DIR, NET_TEST_KEEP=1 (keep logs on success).
set -u

GAME_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
GODOT="${GODOT:-godot}"
# Private saves and config; no rumble (scripts/lib/safe_env.sh).
# shellcheck source=scripts/lib/safe_env.sh
source "${GAME_DIR}/../scripts/lib/safe_env.sh"
MODE="${1:-all}"
OUT="${NET_TEST_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/ebike-net-test.XXXXXX")}"
mkdir -p "${OUT}"

PIDS=()
FAILS=0
PASSES=0

pass() { PASSES=$((PASSES + 1)); echo "PASS  $*"; }
fail() { FAILS=$((FAILS + 1)); echo "FAIL  $*"; }
check() { # check <description> <command...>
    local what="$1"; shift
    if "$@" >/dev/null 2>&1; then pass "${what}"; else fail "${what}"; fi
}

cleanup() {
    local p
    for p in "${PIDS[@]:-}"; do
        [[ -n "${p}" ]] && kill -0 "${p}" 2>/dev/null && kill -TERM "${p}" 2>/dev/null
    done
    sleep 0.3
    for p in "${PIDS[@]:-}"; do
        [[ -n "${p}" ]] && kill -0 "${p}" 2>/dev/null && kill -KILL "${p}" 2>/dev/null
    done
}
trap 'cleanup; ebike_safe_cleanup' EXIT
trap 'echo "interrupted"; exit 130' INT TERM

port_free() { ! ss -Hlnu 2>/dev/null | awk '{print $4}' | grep -q ":$1\$"; }
pick_ports() { # sets PORT and DPORT
    local i p
    for i in $(seq 1 50); do
        p=$((43000 + (RANDOM % 5000) * 2))
        if port_free "${p}" && port_free "$((p + 1))"; then PORT=${p}; DPORT=$((p + 1)); return 0; fi
    done
    echo "no free port found"; exit 2
}

start_server() { # start_server <tag> [server args...]; sets SERVER_PID, SERVER_LOG, STATE
    local tag="$1"; shift
    STATE="${OUT}/${tag}-state"
    SERVER_LOG="${OUT}/${tag}-server.log"
    rm -rf "${STATE}"; mkdir -p "${STATE}"
    "${GODOT}" --headless --display-driver headless --audio-driver Dummy --path "${GAME_DIR}" \
        res://server/server_main.tscn -- --port="${PORT}" --discovery-port="${DPORT}" \
        --beacon-targets=127.0.0.1 --state-dir="${STATE}" --stats-interval-s=1 --quit-after-s=120 --map-select=fixed "$@" ${NET_TEST_SERVER_ARGS:-} \
        > "${SERVER_LOG}" 2>&1 &
    SERVER_PID=$!
    PIDS+=("${SERVER_PID}")
    local i
    for i in $(seq 1 100); do
        grep -q "evt=server_listening" "${SERVER_LOG}" 2>/dev/null && return 0
        kill -0 "${SERVER_PID}" 2>/dev/null || break
        sleep 0.1
    done
    echo "server did not start:"; cat "${SERVER_LOG}"; exit 2
}

start_client() { # start_client <tag> [client args...]; sets CLIENT_PID
    local tag="$1"; shift
    "${GODOT}" --headless --display-driver headless --audio-driver Dummy --path "${GAME_DIR}" \
        res://tests/net_test_client.tscn -- --port="${PORT}" "$@" > "${OUT}/${tag}.log" 2>&1 &
    CLIENT_PID=$!
    PIDS+=("${CLIENT_PID}")
}

wait_pid() { # wait_pid <pid> <timeout s>; returns the exit code, 124 on timeout
    local pid="$1" limit="$2" i
    for i in $(seq 1 $((limit * 10))); do
        if ! kill -0 "${pid}" 2>/dev/null; then wait "${pid}" 2>/dev/null; return $?; fi
        sleep 0.1
    done
    kill -KILL "${pid}" 2>/dev/null
    return 124
}

stop_server() { # graceful: via the shutdown.request file. Returns the server's exit code.
    : > "${STATE}/shutdown.request"
    wait_pid "${SERVER_PID}" 10
}

field() { # field <file> <key>: value of key= in the RESULT line
    grep "evt=RESULT" "$1" 2>/dev/null | tail -1 | grep -o " $2=[^ ]*" | head -1 | cut -d= -f2
}
result_line() { grep "evt=RESULT" "$1" 2>/dev/null | tail -1; }
client_ok() { # client_ok <tag> <exit code> <description>
    local tag="$1" code="$2" what="$3"
    if [[ "${code}" == "0" && "$(field "${OUT}/${tag}.log" ok)" == "true" ]]; then
        pass "${what}"
    else
        fail "${what} (exit ${code}): $(grep -o 'failures="[^"]*"' "${OUT}/${tag}.log" | tail -1)"
        grep -E "ERROR|SCRIPT" -A3 "${OUT}/${tag}.log" | head -12
    fi
}
stat_max() { grep "evt=stats" "$1" | grep -o " $2=[^ ]*" | cut -d= -f2 | sort -g | tail -1; }
stat_last() { grep "evt=stats" "$1" | tail -1 | grep -o " $2=[^ ]*" | cut -d= -f2; }
no_script_errors() { ! grep -qE "SCRIPT ERROR|Parse Error|ERROR:" "$1"; }
fle() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a+0 <= b+0)}'; }
within() { awk -v v="$1" -v lo="$2" -v hi="$3" 'BEGIN{exit !(v+0 >= lo+0 && v+0 <= hi+0)}'; }

echo "logs: ${OUT}"

# ───────────────────────────────────────────────────────── scenario 1 ──────
scenario_main() {
    echo "== scenario 1: in-process NPCs, 4 players, interest, radar, interpolation, events, shutdown"
    pick_ports
    start_server s1 --name=TestShed --npc-mode=inprocess --npc-per-chunk=5 --npc-linger-s=1 --debug-commands
    start_client s1-A --name=A --run-s=21 --npc-per-chunk=5 --discovery-port="${DPORT}" --expect-server-name=TestShed; local pa=${CLIENT_PID}
    start_client s1-B --name=B --run-s=21 --npc-per-chunk=5 --until-shutdown; local pb=${CLIENT_PID}
    start_client s1-C --name=C --run-s=21 --npc-per-chunk=5; local pc=${CLIENT_PID}
    start_client s1-D --name=D --run-s=21 --npc-per-chunk=5; local pd=${CLIENT_PID}
    sleep 1
    start_client s1-old --name=Old --proto=99 --run-s=8; local pold=${CLIENT_PID}
    wait_pid "${pold}" 20; client_ok s1-old $? "wrong protocol version is rejected with REJECT_PROTOCOL"
    check "server logged the handshake rejection" grep -q "evt=handshake_rejected.*protocol version mismatch" "${SERVER_LOG}"

    wait_pid "${pa}" 40; client_ok s1-A $? "client A: handshake, sees B, C only while near, radar otherwise, NPCs in bubble, events, beacon"
    wait_pid "${pc}" 40; client_ok s1-C $? "client C: sees A/B only while inside their 3x3, radar otherwise"
    wait_pid "${pd}" 40; client_ok s1-D $? "client D: parked bike uploads at the idle rate, sees A"

    local a="${OUT}/s1-A.log"
    echo "      A: $(result_line "${a}" | grep -o 'err_max_m=.*npc_jump=[^ ]*')"
    echo "      A: $(result_line "${a}" | grep -o 'upload_hz=.*beacon=[^ ]*')"
    check "beacon received and parsed (name, game port, player count)" grep -q 'beacon="TestShed|127.0.0.1:'"${PORT}"'|[1-4]/8|' "${a}"
    check "interpolated remote position error <= 0.25 m (A: $(field "${a}" err_max_m) m)" fle "$(field "${a}" err_max_m)" 0.25
    check "A interpolated (not extrapolated) nearly always" fle "$(field "${a}" extrap_frames)" "$(( $(field "${a}" interp_frames) / 20 ))"

    # Bandwidth vs. docs/NETWORK.md §7: upload = hz x (68 B payload + 13 B ENet/Godot framing), +28 B IP/UDP not counted by ENet.
    local hz up; hz="$(field "${a}" upload_hz)"; up="$(field "${a}" wire_out_bps)"
    check "upload bytes/s matches the documented estimate (measured ${up} B/s at ${hz} Hz, doc: 81 B/packet + ping)" \
        within "${up}" "$(awk -v h="${hz}" 'BEGIN{print h*81*0.95}')" "$(awk -v h="${hz}" 'BEGIN{print h*81*1.15+60}')"

    # Active chunks: (A,B,D) 12 + C far away 9 = 21 -> 105 NPCs. While C's old
    # chunks linger (1 s) after it teleports next to A, its 3 new ones add 15.
    check "server only simulates NPCs in player bubbles (max awake $(stat_max "${SERVER_LOG}" npcs_awake) <= 120, max active chunks $(stat_max "${SERVER_LOG}" active_chunks) <= 21)" \
        test "$(stat_max "${SERVER_LOG}" npcs_awake)" -le 120 -a "$(stat_max "${SERVER_LOG}" active_chunks)" -le 21
    check "server saw no sanity violations from honest clients" test "$(grep -c "evt=sanity_violation" "${SERVER_LOG}")" = "0"
    check "absurd combo from B was refused" grep -q "evt=combo_rejected" "${SERVER_LOG}"

    # Only B is left: its bubble is 9 chunks -> 45 NPCs after the linger time.
    sleep 2.5
    check "NPCs of departed players hibernate (awake now $(stat_last "${SERVER_LOG}" npcs_awake), want 45)" \
        test "$(stat_last "${SERVER_LOG}" npcs_awake)" = "45"

    stop_server; local sc=$?
    check "server exits 0 on shutdown.request" test "${sc}" = "0"
    wait_pid "${pb}" 15; client_ok s1-B $? "client B: got the shutdown notice and was disconnected by the server"
    check "server logged a clean stop" grep -q "evt=server_stopped" "${SERVER_LOG}"
    check "leaderboards were persisted to JSON" grep -q '"A"' "${STATE}/leaderboards.json"
    check "no script errors in the server log" no_script_errors "${SERVER_LOG}"
    check "no script errors in client logs" no_script_errors "${a}"
}

# ───────────────────────────────────────────────────────── scenario 2 ──────
scenario_agent() {
    echo "== scenario 2: NPCs simulated by a loopback agent client (same replication path)"
    pick_ports
    start_server s2 --name=AgentShed --npc-mode=agent --spawn-agent --npc-per-chunk=5 --npc-linger-s=1
    start_client s2-X --name=X --run-s=9 --npc-per-chunk=5; local px=${CLIENT_PID}
    wait_pid "${px}" 30; client_ok s2-X $? "client X: receives 45 agent-simulated NPCs, all inside its bubble, moving smoothly"
    echo "      X: $(result_line "${OUT}/s2-X.log" | grep -o 'npc_max=.*npc_jump=[^ ]*')"
    check "agent joined from loopback with role=1" grep -q "evt=player_joined.*role=1.*addr=127.0.0.1" "${SERVER_LOG}"
    check "server held the puppets (max awake $(stat_max "${SERVER_LOG}" npcs_awake), want 45)" test "$(stat_max "${SERVER_LOG}" npcs_awake)" = "45"
    sleep 3.5
    check "NPCs hibernate when every player has left (awake now $(stat_last "${SERVER_LOG}" npcs_awake))" \
        test "$(stat_last "${SERVER_LOG}" npcs_awake)" = "0"
    check "no active chunks on an empty server" test "$(stat_last "${SERVER_LOG}" active_chunks)" = "0"
    stop_server; check "server (and its agent child) exit cleanly" test "$?" = "0"
    check "no script errors in the server log" no_script_errors "${SERVER_LOG}"
}

# ───────────────────────────────────────────────────────── scenario 3 ──────
scenario_non_lan() {
    echo "== scenario 3: a real connection from a non-RFC 1918 source address"
    # Needs a local interface with a non-private IPv4 (e.g. a CGNAT / VPN
    # address): connecting to ourselves through it makes the source address
    # non-LAN. Without one, this path is covered only by the unit test.
    local ip
    ip="$(ip -4 -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 \
        | grep -vE '^(10\.|127\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|169\.254\.)' | head -1)"
    if [[ -z "${ip}" ]]; then
        echo "SKIP  no non-private local address on this machine (unit test net_server_logic_test covers it)"
        return
    fi
    pick_ports
    start_server s3 --name=FilterShed --npc-mode=off
    start_client s3-N --name=N --host="${ip}" --no-lan-only --expect-fail --run-s=8; local pn=${CLIENT_PID}
    wait_pid "${pn}" 25; client_ok s3-N $? "connection from a non-LAN source address never completes"
    check "server dropped it at connect time (reason=not_lan)" grep -q "evt=peer_rejected.*reason=not_lan" "${SERVER_LOG}"
    check "no handshake was processed for it" test "$(grep -c "evt=player_joined" "${SERVER_LOG}")" = "0"
    start_client s3-L --name=L --host="${ip}" --expect-fail --run-s=3; pn=${CLIENT_PID}
    wait_pid "${pn}" 15; client_ok s3-L $? "NetClient itself refuses to dial a non-LAN address"
    stop_server >/dev/null
}

# ───────────────────────────────────────────────────────── scenario 4 ──────
scenario_bind() {
    echo "== scenario 4: bind_ip=auto on a multi-homed machine (LAN address only)"
    pick_ports
    start_server s4 --name=BindShed --npc-mode=off --bind-ip=auto
    local lan
    lan="$(grep "evt=server_listening" "${SERVER_LOG}" | grep -o " bind=[^ ]*" | cut -d= -f2)"
    if [[ -z "${lan}" || "${lan}" == "*" ]]; then
        echo "SKIP  this machine has no LAN interface (bind fell back to *)"
        stop_server >/dev/null; return
    fi
    echo "      server bound to ${lan}; LAN networks: $(grep "evt=lan_network" "${SERVER_LOG}" | grep -o "iface=.*" | tr '\n' ';')"
    check "bind address is RFC 1918 and not a container/VPN address" \
        bash -c "echo ${lan} | grep -qE '^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)' && ! ip -4 -o addr show | grep -E 'docker|tailscale|veth|br-' | grep -q ' ${lan}/'"
    check "beacon targets exclude docker / tailscale broadcasts" \
        bash -c "! grep 'evt=discovery_started' '${SERVER_LOG}' | grep -qE 'targets=[^ ]*(172\.17\.|100\.)'"
    start_client s4-lan --name=L --host="${lan}" --bench --run-s=4; local p1=${CLIENT_PID}
    start_client s4-lo --name=N --host=127.0.0.1 --expect-fail --run-s=8; local p2=${CLIENT_PID}
    wait_pid "${p1}" 20; client_ok s4-lan $? "client connects through the LAN address"
    wait_pid "${p2}" 25; client_ok s4-lo $? "nothing listens on loopback when bound to the LAN address"
    local other
    other="$(ip -4 -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -E '^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.' | head -1)"
    if [[ -n "${other}" ]]; then
        start_client s4-ts --name=T --host="${other}" --no-lan-only --expect-fail --run-s=8; local p3=${CLIENT_PID}
        wait_pid "${p3}" 25; client_ok s4-ts $? "nothing listens on the Tailscale address (${other})"
        start_client s4-ts2 --name=T --host="${other}" --expect-fail --run-s=3; p3=${CLIENT_PID}
        wait_pid "${p3}" 15; client_ok s4-ts2 $? "client refuses a 100.x address outright"
        check "client tells the player to use the 192.168.x address" grep -q "not a LAN address (100.64.0.0/10.*192.168" "${OUT}/s4-ts2.log"
    else
        echo "SKIP  no Tailscale address on this machine"
    fi
    check "only the LAN client ever joined" test "$(grep -c "evt=player_joined" "${SERVER_LOG}")" = "1"
    stop_server; check "server exits cleanly" test "$?" = "0"
}

# ───────────────────────────────────────────────────────────── bench ───────
scenario_bench() {
    echo "== bench: 8 scripted players in one chunk + 120 demo NPCs (in-process), 60 Hz tick, 30 Hz NPC"
    pick_ports
    start_server bench --name=Bench --npc-mode=inprocess --npc-per-chunk=14 --npc-global-cap=120 "${@}"
    local pids=() i
    for i in 0 1 2 3 4 5 6 7; do
        start_client "bench-P${i}" --name="P${i}" --bench --run-s=24
        pids+=("${CLIENT_PID}")
    done
    for i in "${pids[@]}"; do wait_pid "${i}" 45 >/dev/null; done
    # Steady state: stats lines with 8 players, skipping the first 6 s.
    grep "evt=stats" "${SERVER_LOG}" | grep " players=8 " | tail -n +7 | awk '
        function val(k,   i, kv) { for (i = 1; i <= NF; i++) { split($i, kv, "="); if (kv[1] == k) return kv[2] } return 0 }
        { n++; tick += val("tick_ms_avg"); if (val("tick_ms_max") > tmax) tmax = val("tick_ms_max");
          cpu += val("cpu_pct"); out += val("wire_out_bps"); inn += val("wire_in_bps"); npcs = val("npcs_awake"); mem = val("mem_mb") }
        END { if (n == 0) { print "BENCH no samples"; exit }
              printf "BENCH samples=%d players=8 npcs_awake=%d tick_ms_avg=%.3f tick_ms_max=%.3f cpu_pct_of_one_core=%.1f wire_out_bps=%.0f wire_in_bps=%.0f out_per_player_bps=%.0f mem_mb=%.0f\n",
                     n, npcs, tick / n, tmax, cpu / n, out / n, inn / n, out / n / 8, mem }'
    for i in 0 7; do
        echo "      P${i}: $(result_line "${OUT}/bench-P${i}.log" | grep -o 'upload_hz=.*wire_in_bps=[^ ]*') $(result_line "${OUT}/bench-P${i}.log" | grep -o 'err_max_m=[^ ]*')"
    done
    stop_server >/dev/null
    check "bench: no script errors in the server log" no_script_errors "${SERVER_LOG}"
}

case "${MODE}" in
    all) scenario_main; scenario_agent; scenario_non_lan; scenario_bind ;;
    bind) scenario_bind ;;
    main) scenario_main ;;
    agent) scenario_agent ;;
    nonlan) scenario_non_lan ;;
    bench) shift; scenario_bench "$@" ;;
    *) echo "usage: $0 [all|main|agent|nonlan|bind|bench]"; exit 2 ;;
esac

echo "net_integration (${MODE}): ${PASSES} passed, ${FAILS} failed   logs: ${OUT}"
if [[ ${FAILS} -eq 0 && -z "${NET_TEST_KEEP:-}" && -z "${NET_TEST_DIR:-}" ]]; then rm -rf "${OUT}"; fi
[[ ${FAILS} -eq 0 ]]
