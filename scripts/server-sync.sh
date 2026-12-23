#!/usr/bin/env bash
# shellcheck disable=SC2087  # here-documents are expanded on this side on purpose
# Code checker between this machine and the dedicated server.
#
#   scripts/server-sync.sh check          # compare; exit 1 if the server's code differs
#   scripts/server-sync.sh push           # build + deploy the server pack, then check
#   scripts/server-sync.sh install-hook   # warn after every git commit if the server is behind
#
# Compares a SHA-256 of every file in the Godot project (minus imported caches,
# native binaries and art assets) with the manifest of the code the server's
# pack was built from.
#
# Environment:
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
    if [[ -z "$changed$missing$extra" ]]; then
        echo "IN SYNC"
        running_state
        return 0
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
    check)        do_check ;;
    push)         do_push ;;
    install-hook) do_install_hook ;;
    *) sed -n '2,14p' "$0"; exit 2 ;;
esac
