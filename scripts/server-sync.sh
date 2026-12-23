#!/usr/bin/env bash
# shellcheck disable=SC2087  # here-documents are expanded on this side on purpose
# Code checker between this machine and the dedicated server.
#
#   scripts/server-sync.sh check          # compare; exit 1 if the server's code OR data differs
#   scripts/server-sync.sh push           # build + deploy the server pack and the map data, then check
#   scripts/server-sync.sh data           # list the data the server needs, with sizes (no SSH)
#   scripts/server-sync.sh install-hook   # warn after every git commit if the server is behind
#
# Code: compares a SHA-256 of every file in the Godot project (minus imported
# caches, native binaries and art assets) with the manifest of the code the
# server's pack was built from.
#
# Data (git-ignored, so the code manifest cannot see it): a second manifest,
# MANIFEST.data.sha256, covers
#   pack/assets/sim/*            sim bundles (<map>.simmap.json + .rgc); they
#                                ride inside the pack, the hash is of the
#                                files the pack was built from
#   map_data/...                 the server-side subset of the streamed map
#                                (Oran Park): server/heightfields/**,
#                                chunks/collision/*_bld.json,
#                                chunks/rails/index.json - about 19 MiB.
#                                `push` rsyncs exactly these files to
#                                <server dir>/map_data/ (and deletes others
#                                there). The 1.5 GB of visuals (GLB chunks,
#                                EXR heightmaps, road graph) are never sent.
#
# Environment:
#   EBIKE_MAP_DATA     map data source (default: game/assets/map_data)
#   EBIKE_SERVER_HOST=local:<dir>   treat <dir> as the server folder: data and
#                      manifests only, no SSH, no pack build (used by
#                      game/tests/server_pack_test.sh)
#
#   EBIKE_SERVER_HOST  SSH alias                (default: ebike-server)
#   EBIKE_SERVER_DIR   live server folder (default: the Pterodactyl server's volume)
#   EBIKE_STAGE_DIR    staging folder in the remote home (default: ebike-server)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOST="${EBIKE_SERVER_HOST:-ebike-server}"
# Staging install in the remote home (deploy.sh target, native library build).
STAGE_DIR="${EBIKE_STAGE_DIR:-ebike-server}"
# Live server files: the Pterodactyl server's volume (mounted as /home/container).
RDIR="${EBIKE_SERVER_DIR:-/var/lib/pterodactyl/volumes/d7d5dc6a-010d-447e-8d59-a2bede471c9e}"
EXCLUDES=(.godot bin assets addons)
MAP_DATA="${EBIKE_MAP_DATA:-${ROOT}/game/assets/map_data}"
SIM_DIR="${ROOT}/game/assets/sim"
LOCAL_TARGET=""
if [[ "${HOST}" == local:* ]]; then LOCAL_TARGET="${HOST#local:}"; RDIR="${LOCAL_TARGET}"; fi

# Runs a bash script (stdin) on the server, or here for a local: target.
on_server() {
    if [[ -n "${LOCAL_TARGET}" ]]; then bash -s; else ssh -o BatchMode=yes -o ConnectTimeout="${EBIKE_SSH_TIMEOUT:-8}" "$HOST" bash -s; fi
}

# Paths (relative to the map data directory) of every file the SERVER reads.
# Anything not listed here is client-side and is never transferred.
map_data_files() {
    [[ -d "${MAP_DATA}" ]] || return 0
    (cd "${MAP_DATA}" && {
        if [[ -d server ]]; then find -L server -type f \( -name '*.json' -o -name '*.h16' -o -name '*.s8' \) -print; fi
        if [[ -d chunks/collision ]]; then find -L chunks/collision -maxdepth 1 -type f -name 'chunk_*_bld.json' -print; fi
        if [[ -f chunks/rails/index.json ]]; then echo chunks/rails/index.json; fi
    } | LC_ALL=C sort)
}

# "<sha256>  <path>" for the sim bundles in the pack and the map data subset.
data_manifest() {
    if [[ -d "${SIM_DIR}" ]]; then
        (cd "${SIM_DIR}" && find . -maxdepth 1 -type f \( -name '*.simmap.json' -o -name '*.rgc' \) -print0 \
            | LC_ALL=C sort -z | xargs -0 -r sha256sum | sed 's|  \./|  pack/assets/sim/|')
    fi
    local list; list="$(map_data_files)"
    if [[ -n "${list}" ]]; then
        (cd "${MAP_DATA}" && printf '%s\n' "${list}" | tr '\n' '\0' | xargs -0 -r sha256sum | sed 's|  |  map_data/|')
    fi
}

sum_bytes() { # stdin: paths relative to MAP_DATA
    (cd "${MAP_DATA}" && tr '\n' '\0' | xargs -0 -r stat -L -c %s | awk '{t+=$1} END {print t+0}')
}

# Size report of what the server needs (and, for scale, what it does not).
data_report() {
    local list n bytes part
    echo "sim bundles (inside the pack), ${SIM_DIR#"${ROOT}/"}:"
    if compgen -G "${SIM_DIR}/*.simmap.json" >/dev/null; then
        (cd "${SIM_DIR}" && find . -maxdepth 1 -type f \( -name '*.simmap.json' -o -name '*.rgc' \) -printf '%s %f\n' | LC_ALL=C sort -k2 \
            | awk '{printf "    %-28s %10.1f KiB\n", $2, $1/1024; t+=$1} END {printf "    %-28s %10.1f MiB\n", "total", t/1048576}')
    else
        echo "    none (the server will offer only the built-in grid city)"
    fi
    list="$(map_data_files)"
    echo "map data for the server (rsync to <server dir>/map_data/), from ${MAP_DATA#"${ROOT}/"}:"
    if [[ -z "${list}" ]]; then
        echo "    none found: Oran Park runs without rail records and without police line of sight"
        return 0
    fi
    for part in server/heightfields chunks/collision chunks/rails; do
        n="$(printf '%s\n' "${list}" | grep -c "^${part}/" || true)"
        bytes="$(printf '%s\n' "${list}" | grep "^${part}/" | sum_bytes)"
        awk -v p="${part}" -v n="${n}" -v b="${bytes}" 'BEGIN {printf "    %-28s %5d files %8.1f MiB\n", p, n, b/1048576}'
    done
    n="$(printf '%s\n' "${list}" | wc -l)"
    bytes="$(printf '%s\n' "${list}" | sum_bytes)"
    awk -v n="${n}" -v b="${bytes}" 'BEGIN {printf "    %-28s %5d files %8.1f MiB\n", "total sent", n, b/1048576}'
    bytes="$(du -sLb "${MAP_DATA}" 2>/dev/null | cut -f1)"
    awk -v b="${bytes:-0}" 'BEGIN {printf "    %-28s             %8.1f MiB  (never sent)\n", "whole map data directory", b/1048576}'
}

# Copies the map data subset to <server dir>/map_data/ and writes the data
# manifest. Only listed files are sent; files no longer listed are deleted
# from map_data/ (nothing outside that folder is touched).
push_data() {
    local list tmp dest want
    list="$(map_data_files)"
    tmp="$(mktemp)"; data_manifest > "$tmp"
    data_report
    if [[ -n "${LOCAL_TARGET}" ]]; then
        mkdir -p "${LOCAL_TARGET}/map_data"; dest="${LOCAL_TARGET}/map_data/"
    else
        dest="${HOST}:${RDIR}/map_data/"
        on_server <<REMOTE
set -e
test -d "${RDIR}" || { echo "live server folder not found: ${RDIR}" >&2; exit 1; }
mkdir -p "${RDIR}/map_data"
REMOTE
    fi
    if [[ -n "${list}" ]]; then
        # -L: the source is a tree of symlinks into assets_cache. Wings owns the
        # volume (group-writable): do not carry over owner, group or modes.
        # shellcheck disable=SC2086
        printf '%s\n' "${list}" | rsync -rLt --omit-dir-times --no-perms --no-owner --no-group --chmod=D2775,F664 \
            --files-from=- ${EBIKE_RSYNC_ARGS:-} "${MAP_DATA}/" "${dest}"
    fi
    # Drop files that are no longer part of the subset (inside map_data/ only).
    want="$(printf '%s\n' "${list}" | base64 -w0)"
    on_server <<REMOTE
cd "${RDIR}/map_data" 2>/dev/null || exit 0
comm -23 <(find . -type f | sed 's|^\./||' | LC_ALL=C sort) <(echo "${want}" | base64 -d | LC_ALL=C sort) \
    | while IFS= read -r f; do [ -n "\$f" ] && rm -f -- "\$f"; done
find . -mindepth 1 -type d -empty -delete 2>/dev/null || true
REMOTE
    if [[ -n "${LOCAL_TARGET}" ]]; then cat "$tmp" > "${LOCAL_TARGET}/MANIFEST.data.sha256"
    else ssh -o BatchMode=yes "$HOST" bash -c "'cat > \"${RDIR}/MANIFEST.data.sha256\"'" < "$tmp"; fi
    rm -f "$tmp"
    echo "map data: $(printf '%s\n' "${list}" | grep -c . || true) files in ${HOST}:${RDIR}/map_data/"
}

# Data drift: the local data manifest against the server's, plus (so a file
# deleted or damaged ON the server is noticed too) a re-hash of map_data/ there.
check_data() {
    local tmp l r v changed missing extra broken
    tmp="$(mktemp -d)"; l="${tmp}/local"; r="${tmp}/remote"; v="${tmp}/verify"
    data_manifest > "$l"
    if ! on_server > "$r" <<REMOTE
cat "${RDIR}/MANIFEST.data.sha256" 2>/dev/null || true
REMOTE
    then rm -rf "$tmp"; return 2; fi
    on_server > "$v" <<REMOTE || true
cd "${RDIR}" 2>/dev/null || exit 0
[ -d map_data ] && find map_data -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
REMOTE
    changed="$(join -j 2 <(sort -k2 "$l") <(sort -k2 "$r") | awk '$2 != $3 {print $1}')"
    missing="$(comm -23 <(awk '{print $2}' "$l" | sort) <(awk '{print $2}' "$r" | sort))"
    extra="$(comm -13 <(awk '{print $2}' "$l" | sort) <(awk '{print $2}' "$r" | sort))"
    # what is really on the server's disk against the server's own manifest
    broken="$(comm -23 <(grep '  map_data/' "$r" | LC_ALL=C sort) <(LC_ALL=C sort "$v") | awk '{print $2}')"
    echo "data  : $(wc -l < "$l") files here (sim bundles + map data subset), $(wc -l < "$r") in the server's data manifest"
    rm -rf "$tmp"
    if [[ -z "$changed$missing$extra$broken" ]]; then
        echo "DATA IN SYNC"
        return 0
    fi
    dcount() { if [[ -z "$1" ]]; then echo 0; else printf '%s\n' "$1" | wc -l; fi; }
    dshow()  { [[ -z "$2" ]] || { echo "$1 ($(dcount "$2")):"; printf '%s\n' "$2" | head -"${EBIKE_SYNC_SHOW:-15}" | sed 's/^/    /'; }; }
    echo "DATA OUT OF SYNC"
    dshow "data changed" "$changed"
    dshow "data missing on server" "$missing"
    dshow "data only on server" "$extra"
    dshow "in the server's manifest but missing or damaged on its disk" "$broken"
    echo "run: scripts/server-sync.sh push"
    return 1
}

# Printed on both sides, so the two listings are produced identically.
manifest_cmd() {
    local prune="" e
    for e in "${EXCLUDES[@]}"; do prune+=" -path ./${e} -prune -o"; done
    printf 'find .%s -type f ! -name "*.import" -print0 | LC_ALL=C sort -z | xargs -0 sha256sum' "$prune"
}

local_manifest()  { (cd "${ROOT}/game" && eval "$(manifest_cmd)"); }
remote_manifest() {
    # The server runs an exported pack, so it keeps the manifest of the code
    # that pack was built from. The remote login shell may not be bash.
    ssh -o BatchMode=yes -o ConnectTimeout="${EBIKE_SSH_TIMEOUT:-8}" "$HOST" bash -s <<EOF
cat "${RDIR}/MANIFEST.sha256" 2>/dev/null || true
EOF
}

# Is the running container older than the pack on disk? (Pterodactyl names
# the container after the server UUID, which is the volume folder's name.)
running_state() {
    ssh -o BatchMode=yes -o ConnectTimeout=8 "$HOST" bash -s <<EOF 2>/dev/null || true
c="\$(basename "${RDIR}")"
started="\$(docker inspect -f '{{.State.StartedAt}}' "\$c" 2>/dev/null)" || { echo "server process: not running"; exit 0; }
[ "\$(docker inspect -f '{{.State.Running}}' "\$c")" = true ] || { echo "server process: stopped"; exit 0; }
if [ "\$(date -d "\$started" +%s)" -lt "\$(stat -c %Y "${RDIR}/ebike-server.pck")" ]; then
    echo "server process: RUNNING OLD CODE (started before the last push) - restart it in the panel"
else
    echo "server process: running the pushed code"
fi
EOF
}

do_check() {
    local tmp l r
    tmp="$(mktemp -d)"; l="${tmp}/local"; r="${tmp}/remote"
    local_manifest > "$l"
    if ! remote_manifest > "$r"; then
        echo "server-sync: cannot reach ${HOST}" >&2; rm -rf "$tmp"; return 2
    fi
    local changed missing extra
    # join on path (field 2); sha256sum output is "<hash>  <path>"
    changed="$(join -j 2 <(sort -k2 "$l") <(sort -k2 "$r") | awk '$2 != $3 {print $1}')"
    missing="$(comm -23 <(awk '{print $2}' "$l" | sort) <(awk '{print $2}' "$r" | sort))"
    extra="$(comm -13 <(awk '{print $2}' "$l" | sort) <(awk '{print $2}' "$r" | sort))"
    local deployed
    deployed="$(ssh -o BatchMode=yes -o ConnectTimeout=8 "$HOST" bash -s <<EOF 2>/dev/null || true
cat "${RDIR}/DEPLOYED" 2>/dev/null
EOF
)"
    echo "local : $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo '?')$(git -C "$ROOT" diff --quiet HEAD -- game 2>/dev/null || echo ' +uncommitted changes') ($(wc -l < "$l") files)"
    echo "server: ${deployed:-never pushed with this tool} ($(wc -l < "$r") files) at ${HOST}:${RDIR}"
    rm -rf "$tmp"
    local data_rc=0
    check_data || data_rc=$?
    if [[ -z "$changed$missing$extra" ]]; then
        echo "IN SYNC"
        running_state
        return "${data_rc}"
    fi
    count() { if [[ -z "$1" ]]; then echo 0; else printf '%s\n' "$1" | wc -l; fi; }
    show()  { [[ -z "$2" ]] || { echo "$1 ($(count "$2")):"; printf '%s\n' "$2" | head -"${EBIKE_SYNC_SHOW:-15}" | sed 's/^/    /'; }; }
    echo "OUT OF SYNC"
    show "changed" "$changed"
    show "missing on server" "$missing"
    show "only on server" "$extra"
    echo "run: scripts/server-sync.sh push"
    return 1
}

do_push() {
    # 1. Build the pack and stage it in the remote home (never uses sudo, never starts anything).
    # shellcheck disable=SC2086
    "${ROOT}/deploy/deploy.sh" --host "$HOST" ${EBIKE_DEPLOY_ARGS:---build-on-host} | grep -E "^==>|ERROR|pck" || true
    # 2. Copy pack + native library into the live volume. Wings owns the files
    #    (group-writable), so copy contents only and keep its owner and modes.
    local tmp stamp
    tmp="$(mktemp)"; local_manifest > "$tmp"
    stamp="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo '?')$(git -C "$ROOT" diff --quiet HEAD -- game 2>/dev/null || echo ' +uncommitted changes'), pushed $(date -u +%Y-%m-%dT%H:%MZ)"
    ssh -o BatchMode=yes "$HOST" bash -s <<EOF
set -e
test -d "${RDIR}" || { echo "live server folder not found: ${RDIR}" >&2; exit 1; }
mkdir -p "${RDIR}/bin"
cat "\$HOME/${STAGE_DIR}/ebike-server.pck" > "${RDIR}/ebike-server.pck.new"
mv -f "${RDIR}/ebike-server.pck.new" "${RDIR}/ebike-server.pck"
for f in "\$HOME/${STAGE_DIR}"/bin/*.so; do
    [ -e "\$f" ] || continue
    cat "\$f" > "${RDIR}/bin/\$(basename "\$f").new"
    mv -f "${RDIR}/bin/\$(basename "\$f").new" "${RDIR}/bin/\$(basename "\$f")"
done
printf '%s\\n' "${stamp}" > "${RDIR}/DEPLOYED"
EOF
    ssh -o BatchMode=yes "$HOST" bash -c "'cat > \"${RDIR}/MANIFEST.sha256\"'" < "$tmp"; rm -f "$tmp"
    echo "pushed to ${HOST}:${RDIR}"
    # 3. Map data the pack does not carry, and the data manifest.
    push_data
    echo "RESTART the server in the Pterodactyl panel to load the new code."
    do_check
}

do_install_hook() {
    local hook="${ROOT}/.git/hooks/post-commit"
    if [[ -e "$hook" ]] && ! grep -q "server-sync.sh" "$hook"; then
        echo "a different post-commit hook already exists: $hook" >&2; return 1
    fi
    cat > "$hook" <<'EOF'
#!/usr/bin/env bash
# Warn (never block) when the dedicated server's code differs from this commit.
root="$(git rev-parse --show-toplevel)"
out="$(EBIKE_SSH_TIMEOUT=4 EBIKE_SYNC_SHOW=5 "$root/scripts/server-sync.sh" check 2>&1)" && exit 0
printf '\n[server-sync] %s\n' "$out" | sed 's/^/  /'
exit 0
EOF
    chmod +x "$hook"
    echo "installed $hook"
}

case "${1:-check}" in
    check)        if [[ -n "${LOCAL_TARGET}" ]]; then check_data; else do_check; fi ;;
    push)         if [[ -n "${LOCAL_TARGET}" ]]; then push_data; else do_push; fi ;;
    data)         data_report ;;
    data-manifest) data_manifest ;;
    install-hook) do_install_hook ;;
    *) sed -n '3,38p' "$0"; exit 2 ;;
esac
