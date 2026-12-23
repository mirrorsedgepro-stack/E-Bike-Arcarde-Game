#!/usr/bin/env bash
# server_pack_test.sh - what the dedicated server is actually deployed with.
#
#   game/tests/server_pack_test.sh            # build, list, sync data locally, boot the pack, pick both maps
#   game/tests/server_pack_test.sh --no-build # reuse build/server/ebike-server.pck
#
# 1. Builds the server pack exactly as deploy/deploy.sh does (local transport:
#    no SSH, nothing leaves this machine) and lists its contents
#    (deploy/pack-list.py): the sim bundles, the bike roster, the stunt
#    catalog, net / server / sim code must be inside; streamed map data,
#    tests and client-only directories must not.
# 2. Runs `scripts/server-sync.sh push` against a local folder standing in for
#    the Pterodactyl volume: only the server-side map data subset arrives
#    (no GLB / EXR), the data manifest is written, `check` reports IN SYNC,
#    and a deleted, a damaged and a locally changed file are each detected.
# 3. Boots THE PACK (not the project) headless on loopback from that folder
#    with map_select=first_player and proves that tokyo and oran_park are both
#    offered and that a real client can select each (the map loads, rails and
#    line-of-sight data are read from map_data/ beside the pack).
#
# Only processes started here are stopped. Environment: GODOT (default godot).
set -u

GAME_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd -- "${GAME_DIR}/.." && pwd)"
GODOT="${GODOT:-godot}"
# Private saves and config; no rumble (scripts/lib/safe_env.sh).
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"
GODOT_ABS="$(command -v "${GODOT}" || true)"
[[ -n "${GODOT_ABS}" ]] || { echo "godot not found (set GODOT)"; exit 2; }
GODOT_ABS="$(readlink -f "${GODOT_ABS}")"
BUILD=1
[[ "${1:-}" == "--no-build" ]] && BUILD=0

OUT="${ROOT}/build/server_pack_test"
HOME_DIR="${OUT}/home"
SRV="${HOME_DIR}/ebike-server"          # stands in for the server's volume
rm -rf "${OUT}"; mkdir -p "${HOME_DIR}" "${OUT}/state"

PIDS=()
FAILS=0
PASSES=0
pass() { PASSES=$((PASSES + 1)); echo "PASS  $*"; }
fail() { FAILS=$((FAILS + 1)); echo "FAIL  $*"; }
check() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then pass "${what}"; else fail "${what}"; fi; }
cleanup() {
    local p
    for p in "${PIDS[@]:-}"; do [[ -n "${p}" ]] && kill -0 "${p}" 2>/dev/null && kill -TERM "${p}" 2>/dev/null; done
    sleep 0.3
    for p in "${PIDS[@]:-}"; do [[ -n "${p}" ]] && kill -0 "${p}" 2>/dev/null && kill -KILL "${p}" 2>/dev/null; done
}
trap 'cleanup; ebike_safe_cleanup' EXIT
trap 'echo "interrupted"; exit 130' INT TERM

if [[ ! -f "${GAME_DIR}/assets/sim/tokyo.simmap.json" || ! -f "${GAME_DIR}/assets/sim/oran_park.simmap.json" ]]; then
    echo "SKIP  sim bundles missing in game/assets/sim (export them first: docs/INTEGRATION.md)"
    exit 0
fi

# ------------------------------------------------------------- 1. the pack --
ARCH="$(uname -m)"; [[ "${ARCH}" == "aarch64" ]] && ARCH="arm64"
echo "== 1. server pack (deploy.sh, local transport, ${ARCH})   logs: ${OUT}"
if [[ ${BUILD} -eq 1 ]]; then
    ext_arg=()
    [[ -f "${GAME_DIR}/bin/libebike.linux.template_release.${ARCH}.so" ]] || ext_arg=(--allow-missing-extension)
    GODOT="${GODOT_ABS}" "${ROOT}/deploy/deploy.sh" --host local --arch="$(uname -m)" --engine="${GODOT_ABS}" \
        --transport="local:${HOME_DIR}" "${ext_arg[@]}" > "${OUT}/deploy.log" 2>&1
    check "deploy.sh built and staged the pack (local transport)" test $? -eq 0
else
    mkdir -p "${SRV}/bin"
    cp "${ROOT}/build/server/ebike-server.pck" "${SRV}/ebike-server.pck"
    cp "${GAME_DIR}"/bin/libebike.linux.template_release.*.so "${SRV}/bin/" 2>/dev/null || true
fi
PCK="${SRV}/ebike-server.pck"
[[ -s "${PCK}" ]] || { fail "no pack at ${PCK}"; tail -n 20 "${OUT}/deploy.log" 2>/dev/null; echo "server_pack_test: ${PASSES} passed, ${FAILS} failed"; exit 1; }

LIST="${OUT}/pack-contents.txt"
"${ROOT}/deploy/pack-list.py" "${PCK}" > "${LIST}"
"${ROOT}/deploy/pack-list.py" "${PCK}" --summary > "${OUT}/pack-summary.txt"
sed 's/^/      /' "${OUT}/pack-summary.txt" | head -12
echo "      ..."
tail -1 "${OUT}/pack-summary.txt" | sed 's/^/      /'
has() { grep -qE "  $1\$" "${LIST}"; }
for f in assets/sim/tokyo.simmap.json assets/sim/tokyo.rgc assets/sim/oran_park.simmap.json assets/sim/oran_park.rgc \
        server/venues.default.json server/server_main.gdc server/server_core.gdc server/player_progress.gdc \
        server/world_collision.gdc net/net_protocol.gdc net/lan_filter.gdc sim/world_sim.gdc data/bikes.gdc \
        stunts/combo_bank_validator.gdc stunts/stunt_catalog.gdc economy/rider_progression.gdc \
        maps/map_registry.gdc maps/oran_park/oran_park_sim_data.gdc grind/rail_catalog.gdc ai/road_graph.gdc; do
    check "pack contains ${f}" has "${f}"
done
check "pack contains the server scene" grep -qE "server_main\.(tscn\.remap|scn)" "${LIST}"
check "pack has NO streamed map data (assets/map_data)" bash -c "! grep -q 'assets/map_data/' '${LIST}'"
check "pack has NO exported map chunk scenes" bash -c "! grep -qE 'chunk_[0-9]+_[0-9]+' '${LIST}'"
check "pack has NO tests" bash -c "! grep -qE '  tests/' '${LIST}'"
check "pack has NO client UI / camera / VFX code" bash -c "! grep -qE '  (ui|camera|vfx|demo|testbed)/' '${LIST}'"
check "pack has NO road graph source (road_graph.bin / .json)" bash -c "! grep -qE 'road_graph\.(bin|json)' '${LIST}'"
size="$(stat -c %s "${PCK}")"
check "pack is under 40 MiB (is $((size / 1048576)) MiB)" test "${size}" -lt $((40 * 1048576))

# --------------------------------------------------------- 2. the map data --
echo "== 2. map data subset (server-sync.sh push to a local folder)"
sync() { EBIKE_SERVER_HOST="local:${SRV}" "${ROOT}/scripts/server-sync.sh" "$@"; }
sync push > "${OUT}/sync-push.log" 2>&1
check "server-sync.sh push (local target) succeeded" test $? -eq 0
sed 's/^/      /' "${OUT}/sync-push.log"
if [[ -d "${GAME_DIR}/assets/map_data/server/heightfields" ]]; then
    check "rail spot index arrived" test -s "${SRV}/map_data/chunks/rails/index.json"
    check "height fields arrived (.h16)" bash -c "ls '${SRV}/map_data/server/heightfields/'*.h16 | head -1 | grep -q h16"
    check "building footprints arrived" bash -c "ls '${SRV}/map_data/chunks/collision/'chunk_*_bld.json | head -1 | grep -q bld"
    check "no visuals were sent (GLB / EXR / PNG / road graph)" bash -c "! find '${SRV}/map_data' -type f | grep -qE '\.(glb|exr|png|bin|res|scn)\$|road_graph'"
    data_bytes="$(du -sb "${SRV}/map_data" | cut -f1)"
    check "map data on the server is under 30 MiB (is $((data_bytes / 1048576)) MiB)" test "${data_bytes}" -lt $((30 * 1048576))
    check "data manifest written" test -s "${SRV}/MANIFEST.data.sha256"
    check "manifest covers the sim bundles in the pack" grep -q "pack/assets/sim/oran_park.rgc" "${SRV}/MANIFEST.data.sha256"
    sync check > "${OUT}/sync-check.log" 2>&1
    check "check: DATA IN SYNC" bash -c "[[ $? -eq 0 ]] && grep -q 'DATA IN SYNC' '${OUT}/sync-check.log'"
    # drift 1: a file deleted on the server
    victim="$(ls "${SRV}/map_data/server/heightfields/"*.h16 | head -1)"
    cp "${victim}" "${OUT}/victim.bak"; rm -f "${victim}"
    sync check > "${OUT}/sync-drift1.log" 2>&1
    check "drift: a file deleted on the server is detected" bash -c "[[ $? -eq 1 ]] && grep -q 'missing or damaged' '${OUT}/sync-drift1.log'"
    # drift 2: a file damaged on the server
    cp "${OUT}/victim.bak" "${victim}"; printf 'x' >> "${victim}"
    sync check > "${OUT}/sync-drift2.log" 2>&1
    check "drift: a file damaged on the server is detected" bash -c "[[ $? -eq 1 ]] && grep -q 'missing or damaged' '${OUT}/sync-drift2.log'"
    # drift 3: the data changed here (a different sim bundle than the one pushed)
    sed -i 's|^\([0-9a-f]\{8\}\)\([0-9a-f]* *pack/assets/sim/oran_park.rgc\)|00000000\2|' "${SRV}/MANIFEST.data.sha256"
    sync check > "${OUT}/sync-drift3.log" 2>&1
    check "drift: a sim bundle that differs from the pushed one is detected" bash -c "[[ $? -eq 1 ]] && grep -q 'data changed' '${OUT}/sync-drift3.log'"
    # a stale file on the server goes away with the next push; everything is in sync again
    echo stale > "${SRV}/map_data/chunks/collision/chunk_99_99_bld.json"
    sync push > "${OUT}/sync-push2.log" 2>&1
    sync check > "${OUT}/sync-check2.log" 2>&1
    check "push repairs all three and removes a stale file" bash -c "[[ $? -eq 0 ]] && [[ ! -e '${SRV}/map_data/chunks/collision/chunk_99_99_bld.json' ]] && cmp -s '${victim}' '${OUT}/victim.bak'"
else
    echo "SKIP  no Oran Park map data on this machine (game/assets/map_data/server): data sync not exercised"
fi

# ------------------------------------------------------ 3. boot the pack ----
echo "== 3. boot the pack headless on loopback, map_select=first_player"
port_free() { ! ss -Hlnu 2>/dev/null | awk '{print $4}' | grep -q ":$1\$"; }
PORT=0
for i in $(seq 1 50); do
    p=$((43000 + (RANDOM % 5000) * 2))
    if port_free "${p}" && port_free "$((p + 1))"; then PORT=${p}; break; fi
done
[[ "${PORT}" == "0" ]] && { echo "no free port"; exit 2; }
SERVER_LOG="${OUT}/server.log"
# Exactly how deploy/ebike-server-run.sh starts it: from the folder that holds
# the pack, bin/ and map_data/. No rail_dir is given: it has to be found.
(cd "${SRV}" && exec "${GODOT_ABS}" --headless --display-driver headless --audio-driver Dummy \
    --main-pack "${PCK}" res://server/server_main.tscn -- --port="${PORT}" --discovery-port="$((PORT + 1))" \
    --beacon-targets=127.0.0.1 --state-dir="${OUT}/state" --stats-interval-s=1 --quit-after-s=150 --name=PackShed \
    --map-select=first_player --lobby-grace-s=1) > "${SERVER_LOG}" 2>&1 &
SERVER_PID=$!
PIDS+=("${SERVER_PID}")
for i in $(seq 1 150); do
    grep -q "evt=server_listening" "${SERVER_LOG}" 2>/dev/null && break
    kill -0 "${SERVER_PID}" 2>/dev/null || break
    sleep 0.1
done
check "the pack boots and listens" grep -q "evt=server_listening" "${SERVER_LOG}"
check "it runs from the pack (dedicated_server feature), not from the project" bash -c "! grep -q -- '--path' /proc/${SERVER_PID}/cmdline"
check "lobby offers tokyo" bash -c "grep 'evt=lobby_ready' '${SERVER_LOG}' | grep -qE 'maps=\"?[a-z_,]*tokyo'"
check "lobby offers oran_park" bash -c "grep 'evt=lobby_ready' '${SERVER_LOG}' | grep -qE 'maps=\"?[a-z_,]*oran_park'"
echo "      $(grep 'evt=lobby_ready' "${SERVER_LOG}" | head -1 | sed 's/^.*evt=lobby_ready //')"
if [[ -d "${SRV}/map_data" ]]; then
    check "map data found beside the pack without configuration" bash -c "grep 'evt=map_data' '${SERVER_LOG}' | grep -q 'source=beside_pack'"
    echo "      $(grep 'evt=map_data' "${SERVER_LOG}" | head -1 | sed 's/^.*evt=map_data //')"
fi
check "progression store opened in the state dir" grep -q "evt=progression_ready" "${SERVER_LOG}"

wait_pid() { local pid="$1" limit="$2" i; for i in $(seq 1 $((limit * 10))); do
        if ! kill -0 "${pid}" 2>/dev/null; then wait "${pid}" 2>/dev/null; return $?; fi; sleep 0.1; done
    kill -KILL "${pid}" 2>/dev/null; return 124; }
pick() { # pick <map> <x,z>: one real client (from the project tree) joins as the picker and selects <map>
    "${GODOT_ABS}" --headless --display-driver headless --audio-driver Dummy --path "${GAME_DIR}" \
        res://tests/oran_net_client.tscn -- --name="Pick_$1" --port="${PORT}" --map="$1" --at="$2" --run-s=10 --bench \
        > "${OUT}/client-$1.log" 2>&1 &
    local pid=$!
    PIDS+=("${pid}")
    wait_pid "${pid}" 60
}
pick oran_park 0,0
check "a client selected oran_park on the packed server" grep -q "evt=map_selected.*map=oran_park" "${SERVER_LOG}"
echo "      $(grep 'evt=map_selected' "${SERVER_LOG}" | tail -1 | sed 's/^.*evt=map_selected //')"
check "oran_park: living world came up (NPCs awake)" bash -c "grep 'evt=stats' '${SERVER_LOG}' | grep 'map=oran_park' | grep -qE 'npcs_awake=[1-9]'"
if [[ -d "${SRV}/map_data" ]]; then
    check "oran_park: rail spots read from map_data/ beside the pack" bash -c "grep 'evt=rails_loaded' '${SERVER_LOG}' | grep 'map=oran_park' | grep -qE 'spots=[1-9]'"
    check "oran_park: server collision (height fields, footprints) loaded" grep -q "evt=world_collision_ready" "${SERVER_LOG}"
fi
check "client on oran_park: RESULT ok" grep -q "evt=RESULT.* ok=true" "${OUT}/client-oran_park.log"
for i in $(seq 1 80); do grep -q "evt=map_unloaded" "${SERVER_LOG}" && break; sleep 0.1; done
check "empty server went back to the lobby" grep -q "evt=map_unloaded" "${SERVER_LOG}"
pick tokyo 0,0
check "a client selected tokyo on the same server" grep -q "evt=map_selected.*map=tokyo" "${SERVER_LOG}"
echo "      $(grep 'evt=map_selected' "${SERVER_LOG}" | tail -1 | sed 's/^.*evt=map_selected //')"
check "tokyo: living world came up (NPCs awake)" bash -c "grep 'evt=stats' '${SERVER_LOG}' | grep 'map=tokyo' | grep -qE 'npcs_awake=[1-9]'"
check "client on tokyo: RESULT ok" grep -q "evt=RESULT.* ok=true" "${OUT}/client-tokyo.log"

: > "${OUT}/state/shutdown.request"
wait_pid "${SERVER_PID}" 15
check "server exits 0 on shutdown.request" test $? -eq 0
check "no script errors in the packed server's log" bash -c "! grep -qE 'SCRIPT ERROR|Parse Error|ERROR:' '${SERVER_LOG}'"
check "ledger directory exists in the state dir" test -d "${OUT}/state/players"

echo "server_pack_test: ${PASSES} passed, ${FAILS} failed   logs: ${OUT}"
[[ ${FAILS} -eq 0 ]]
