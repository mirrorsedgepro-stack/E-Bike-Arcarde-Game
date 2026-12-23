#!/usr/bin/env bash
# deploy.sh — push the dedicated server to a LAN host over SSH and (optionally)
# start it there without root.
#
#   deploy/deploy.sh --host ebike-server --dry-run          # show every step, change nothing
#   deploy/deploy.sh --host ebike-server --fetch-godot --allow-missing-extension --start=nohup
#   deploy/deploy.sh --host ebike-server --fetch-godot --build-on-host --start=nohup
#
# What it does
#   1. asks the host for `uname -m` (read-only) and maps it to a Godot
#      architecture (aarch64 → arm64, x86_64 → x86_64);
#   2. picks the matching ENGINE build and fails if there is none:
#        build/server/ebike-server.<arch>            exported server binary (needs export templates), or
#        build/godot/Godot_v<ver>_linux.<arch>       official binary — `--fetch-godot` downloads it
#                                                    here with SHA-512 verification (deploy/fetch-godot.sh)
#   3. picks the matching GDEXTENSION build game/bin/libebike.linux.template_release.<arch>.so and
#      fails if it is missing, unless
#        --build-on-host             compile it natively on the host (gcc + cmake there), or
#        --allow-missing-extension   ship without it (the network layer is pure GDScript;
#                                    Godot logs "GDExtension dynamic library not found" at boot)
#   4. builds the stripped server pack build/server/ebike-server.pck from a scratch copy of game/
#      with deploy/export_presets.server.cfg (no export templates needed; game/ is not modified).
#      `--project-dir` ships game/ itself instead;
#   5. rsyncs a staging tree to <host>:~/<remote-dir>/   (default ebike-server; state/ and
#      server.cfg on the host are never overwritten or deleted);
#   6. --start=nohup | user | none (default none): starts it through deploy/server-ctl.sh
#      (nohup + pid file, or a `systemctl --user` unit). No sudo is ever used by this script;
#   7. prints the two commands that DO need root, for you to run on the host:
#        sudo ~/<remote-dir>/deploy/firewall-apply.sh --persist        (LAN-only firewall)
#        sudo ~/<remote-dir>/sudo-install.sh                           (system service, optional)
#
# Remote commands always run through `bash -s`, never the login shell (fish etc.).
#
# Options
#   --host=ALIAS | --host ALIAS   SSH host or alias (required)
#   --dry-run                     print the plan; no rsync, no remote changes (the read-only
#                                 `uname -m` probe still runs unless --arch is given)
#   --arch=aarch64|x86_64         skip the probe
#   --remote-dir=NAME             directory under the remote home (default ebike-server)
#   --fetch-godot                 download the official engine binary if it is missing locally
#   --engine=PATH                 use this engine binary (must match the host architecture)
#   --build-on-host               build the GDExtension on the host (deploy/build-aarch64.sh --native)
#   --allow-missing-extension     deploy without the native library
#   --project-dir                 ship game/ instead of a pack
#   --start=nohup|user|none       how to start after copying (default none)
#   --name=TEXT                   server name passed on first start
set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "${HERE}/.." && pwd)"
GODOT_LOCAL="${GODOT:-godot}"
GODOT_VERSION="${GODOT_VERSION:-4.8-stable}"

HOST=""; DRY=0; ARCH_RAW=""; REMOTE_DIR="ebike-server"; FETCH=0; ENGINE=""; BUILD_ON_HOST=0
ALLOW_MISSING_EXT=0; PROJECT_DIR=0; START="none"; SERVER_NAME=""; TRANSPORT="ssh"; LOCAL_HOME=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --host) HOST="${2:-}"; shift ;;
        --host=*) HOST="${1#*=}" ;;
        --dry-run) DRY=1 ;;
        --arch=*) ARCH_RAW="${1#*=}" ;;
        --remote-dir=*) REMOTE_DIR="${1#*=}" ;;
        --fetch-godot) FETCH=1 ;;
        --engine=*) ENGINE="${1#*=}" ;;
        --build-on-host) BUILD_ON_HOST=1 ;;
        --allow-missing-extension) ALLOW_MISSING_EXT=1 ;;
        --project-dir) PROJECT_DIR=1 ;;
        --start=*) START="${1#*=}" ;;
        --name=*) SERVER_NAME="${1#*=}" ;;
        # Test hook: treat DIR as the remote home and run "remote" commands locally.
        --transport=local:*) TRANSPORT="local"; LOCAL_HOME="${1#--transport=local:}" ;;
        -h|--help) sed -n '2,47p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done
[[ -n "${HOST}" ]] || { echo "usage: $0 --host <ssh-alias> [--dry-run] ...   (see --help)" >&2; exit 2; }
case "${START}" in nohup|user|none) ;; *) echo "--start must be nohup, user or none" >&2; exit 2 ;; esac
[[ "${REMOTE_DIR}" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "--remote-dir must be a simple directory name" >&2; exit 2; }

say() { echo "==> $*"; }
fail() { echo "ERROR: $*" >&2; exit 1; }
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)

# Runs a bash script (stdin) on the host with positional arguments. The
# arguments are quoted into the script itself, so nothing but the literal
# words `bash -s` is ever parsed by the remote login shell (fish, zsh, ...).
remote_bash() {   # remote_bash [args...] < script
    local header="set --"
    local a
    for a in "$@"; do header+=" $(printf '%q' "${a}")"; done
    if [[ "${TRANSPORT}" == "local" ]]; then
        { echo "${header}"; cat; } | env HOME="${LOCAL_HOME}" bash -s
    else
        { echo "${header}"; cat; } | ssh "${SSH_OPTS[@]}" "${HOST}" bash -s
    fi
}
remote_target() {   # rsync destination for a path under the remote home
    if [[ "${TRANSPORT}" == "local" ]]; then echo "${LOCAL_HOME}/$1"; else echo "${HOST}:$1"; fi
}
do_rsync() {   # do_rsync <rsync args...>
    if [[ ${DRY} -eq 1 ]]; then printf '    [dry-run] rsync'; printf ' %q' "$@"; printf '\n'; else rsync "$@"; fi
}

# ------------------------------------------------------------ 1. probe ----
if [[ -z "${ARCH_RAW}" ]]; then
    say "probing ${HOST} (read-only: uname -m)"
    ARCH_RAW="$(remote_bash <<< 'uname -m' | tr -d '\r\n')" || fail "cannot reach ${HOST} over SSH (check the alias in ~/.ssh/config)"
fi
case "${ARCH_RAW}" in
    aarch64|arm64) ARCH="arm64" ;;
    x86_64|amd64) ARCH="x86_64" ;;
    *) fail "unsupported host architecture '${ARCH_RAW}' (supported: aarch64, x86_64)" ;;
esac
say "host ${HOST}: uname -m = ${ARCH_RAW} → Godot architecture ${ARCH}"

# ----------------------------------------------------------- 2. engine ----
EXPORTED="${ROOT}/build/server/ebike-server.${ARCH}"
OFFICIAL="${ROOT}/build/godot/Godot_v${GODOT_VERSION}_linux.${ARCH}"
if [[ -z "${ENGINE}" ]]; then
    if [[ -x "${EXPORTED}" ]]; then ENGINE="${EXPORTED}"
    elif [[ -x "${OFFICIAL}" && -f "${OFFICIAL}.sha512.ok" ]]; then ENGINE="${OFFICIAL}"
    elif [[ ${FETCH} -eq 1 ]]; then
        if [[ ${DRY} -eq 1 ]]; then
            "${HERE}/fetch-godot.sh" "${ARCH}" --dry-run >/dev/null; ENGINE="${OFFICIAL}"
        else
            ENGINE="$("${HERE}/fetch-godot.sh" "${ARCH}")"
        fi
    else
        fail "no ${ARCH} engine build for ${HOST} (${ARCH_RAW}). Looked for:
         ${EXPORTED}     (exported server binary)
         ${OFFICIAL}     (official Godot ${GODOT_VERSION} binary)
       Get the official one with checksum verification:
         deploy/fetch-godot.sh ${ARCH}        (or re-run with --fetch-godot)"
    fi
fi
if [[ ${DRY} -eq 0 || -e "${ENGINE}" ]]; then
    [[ -x "${ENGINE}" ]] || fail "engine binary not found or not executable: ${ENGINE}"
    want_elf="$([[ "${ARCH}" == "arm64" ]] && echo "aarch64" || echo "x86-64")"
    if command -v file >/dev/null 2>&1 && ! grep -qi "${want_elf}" <<< "$(file -L "${ENGINE}")"; then
        fail "${ENGINE} is not a ${want_elf} binary but the host is ${ARCH_RAW}"
    fi
fi
say "engine: ${ENGINE}"

# -------------------------------------------------------- 3. extension ----
EXT_REL="${ROOT}/game/bin/libebike.linux.template_release.${ARCH}.so"
EXT_DBG="${ROOT}/game/bin/libebike.linux.template_debug.${ARCH}.so"
EXT_MODE="ship"
if [[ ${BUILD_ON_HOST} -eq 1 ]]; then
    EXT_MODE="build-on-host"
elif [[ ! -f "${EXT_REL}" ]]; then
    if [[ ${ALLOW_MISSING_EXT} -eq 1 ]]; then
        EXT_MODE="none"
    else
        fail "no ${ARCH} build of the GDExtension: ${EXT_REL} is missing.
       Choose one:
         --build-on-host              compile it on ${HOST} (needs gcc, cmake, python3, git there)
         deploy/build-aarch64.sh      cross-compile here (needs aarch64-linux-gnu-gcc)   [arm64 only]
         --allow-missing-extension    deploy without it (network layer works; no native physics/AI on the server)"
    fi
fi
say "GDExtension: ${EXT_MODE}"

# ------------------------------------------------------------- 4. pack ----
STAGE="${ROOT}/build/server/stage"
PCK="${ROOT}/build/server/ebike-server.pck"
build_pack() {
    local src="${ROOT}/build/server/pack-src"
    say "building the server pack from a scratch copy of game/ (game/ itself is not modified)"
    if [[ ${DRY} -eq 1 ]]; then
        echo "    [dry-run] rsync game/ → ${src}/, add deploy/export_presets.server.cfg as export_presets.cfg"
        echo "    [dry-run] ${GODOT_LOCAL} --headless --path ${src} --export-pack \"Linux Server ${ARCH}\" ${PCK}"
        return
    fi
    command -v "${GODOT_LOCAL}" >/dev/null 2>&1 || fail "local '${GODOT_LOCAL}' not found: needed to build the pack (or use --project-dir)"
    mkdir -p "${src}"
    # Streamed map data never goes into the pack (1.5 GB behind symlinks; the
    # server-side subset travels separately: scripts/server-sync.sh). Leaving
    # it out of the scratch copy also keeps the import below short.
    rm -rf "${src}/assets/map_data"
    rsync -a --delete --exclude '.godot/' --exclude '/assets/map_data/' "${ROOT}/game/" "${src}/"
    cp "${HERE}/export_presets.server.cfg" "${src}/export_presets.cfg"
    # Client-only autoload: GameSettings (graphics / audio / HUD toggles) pulls
    # in RideControls and, through it, res://ui, which the server preset
    # removes - in the pack it could only fail to parse at every start. The
    # server never reads it (NetWorldView looks it up by node path, clients only).
    sed -i '/^GameSettings="\*res:\/\/settings\/game_settings.gd"$/d' "${src}/project.godot"
    "${GODOT_LOCAL}" --headless --path "${src}" --import > "${ROOT}/build/server/pack-import.log" 2>&1 || true
    rm -f "${PCK}"
    "${GODOT_LOCAL}" --headless --path "${src}" --export-pack "Linux Server ${ARCH}" "${PCK}" > "${ROOT}/build/server/pack-export.log" 2>&1 \
        || { tail -n 20 "${ROOT}/build/server/pack-export.log" >&2; fail "pack export failed (log: build/server/pack-export.log)"; }
    [[ -s "${PCK}" ]] || fail "pack export produced nothing (log: build/server/pack-export.log)"
    echo "    $(du -h "${PCK}" | cut -f1)  ${PCK}"
}

# ------------------------------------------------------------ 5. stage ----
say "staging in ${STAGE}"
if [[ ${DRY} -eq 0 ]]; then
    rm -rf "${STAGE}"; mkdir -p "${STAGE}/deploy" "${STAGE}/bin"
fi
[[ ${PROJECT_DIR} -eq 1 ]] || build_pack
if [[ ${DRY} -eq 0 ]]; then
    install -m 0755 "${ENGINE}" "${STAGE}/godot"
    for f in ebike-server-run.sh server-ctl.sh lan-detect.sh firewall-apply.sh ufw-ebike.sh install-server.sh; do
        install -m 0755 "${HERE}/${f}" "${STAGE}/deploy/${f}"
    done
    for f in ebike-server.service ebike-firewall.service server.cfg.example nftables-ebike.nft README.md; do
        install -m 0644 "${HERE}/${f}" "${STAGE}/deploy/${f}"
    done
    if [[ ${PROJECT_DIR} -eq 1 ]]; then
        rsync -a --delete --exclude '.godot/' --exclude 'tests/' --exclude 'demo/' --exclude 'testbed/' \
            --exclude '*.blend' --exclude '*.blend1' --exclude 'bin/*.so' "${ROOT}/game/" "${STAGE}/game/"
        mkdir -p "${STAGE}/game/bin"
        [[ "${EXT_MODE}" == "ship" ]] && cp -f "${EXT_REL}" "${STAGE}/game/bin/" && { [[ -f "${EXT_DBG}" ]] && cp -f "${EXT_DBG}" "${STAGE}/game/bin/" || true; }
    else
        install -m 0644 "${PCK}" "${STAGE}/ebike-server.pck"
        [[ "${EXT_MODE}" == "ship" ]] && cp -f "${EXT_REL}" "${STAGE}/bin/" && { [[ -f "${EXT_DBG}" ]] && cp -f "${EXT_DBG}" "${STAGE}/bin/" || true; }
    fi
    # The root steps, collected in one script for the person with sudo on the host.
    cat > "${STAGE}/sudo-install.sh" <<'SUDOEOF'
#!/usr/bin/env bash
# sudo-install.sh — the steps that need root, to be run ON THE SERVER by you:
#   sudo ~/ebike-server/sudo-install.sh              # LAN-only firewall + system service
#   sudo ~/ebike-server/sudo-install.sh --dry-run    # print exactly what would change
#   sudo ~/ebike-server/sudo-install.sh --firewall-only
#   sudo ~/ebike-server/sudo-install.sh --uninstall  # remove service + firewall table again
# Generated by deploy/deploy.sh. It changes: nftables table `inet ebike` (its own
# table; nothing else is flushed), /etc/nftables.d/ebike.nft, user `ebike`,
# /opt/ebike-server, /etc/ebike-server, /etc/systemd/system/ebike-server.service.
set -euo pipefail
DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DRY=(); FW_ONLY=0; UNINSTALL=0
for a in "$@"; do
    case "${a}" in
        --dry-run) DRY=(--dry-run) ;;
        --firewall-only) FW_ONLY=1 ;;
        --uninstall) UNINSTALL=1 ;;
        *) echo "usage: $0 [--dry-run] [--firewall-only] [--uninstall]" >&2; exit 2 ;;
    esac
done
if [[ ${UNINSTALL} -eq 1 ]]; then
    "${DIR}/deploy/firewall-apply.sh" --uninstall "${DRY[@]}"
    "${DIR}/deploy/install-server.sh" --uninstall "${DRY[@]}"
    exit 0
fi
echo "### 1/2 firewall: 42420-42421/udp only from the LAN subnet on the LAN interface"
"${DIR}/deploy/firewall-apply.sh" --persist "${DRY[@]}"
[[ ${FW_ONLY} -eq 1 ]] && exit 0
echo "### 2/2 system service (user ebike, /opt/ebike-server, /var/lib/ebike-server)"
# Stop the no-root instance first so the port is free.
if [[ ${#DRY[@]} -eq 0 && -n "${SUDO_USER:-}" ]]; then
    sudo -u "${SUDO_USER}" "${DIR}/deploy/server-ctl.sh" stop || true
fi
args=(--godot="${DIR}/godot")
[[ -f "${DIR}/ebike-server.pck" ]] && args+=(--pck="${DIR}/ebike-server.pck")
"${DIR}/deploy/install-server.sh" "${args[@]}" "${DRY[@]}"
SUDOEOF
    chmod 0755 "${STAGE}/sudo-install.sh"
fi

# ------------------------------------------------------------- 6. copy ----
say "copying to ${HOST}:~/${REMOTE_DIR}/  (state/ and server.cfg on the host are kept)"
if [[ ${DRY} -eq 0 ]]; then
    remote_bash "${REMOTE_DIR}" <<'REMOTE'
set -euo pipefail
mkdir -p "${HOME}/$1/state" "${HOME}/$1/src/native" "${HOME}/$1/src/deploy/aarch64"
command -v rsync >/dev/null 2>&1 || { echo "rsync is not installed on the host" >&2; exit 3; }
REMOTE
else
    echo "    [dry-run] remote: mkdir -p ~/${REMOTE_DIR}/state"
fi
do_rsync -az --delete --exclude '/state/' --exclude '/server.cfg' --exclude '/src/' --exclude '/pterodactyl/' --exclude '/SERVER_CLAUDE_PROMPT.md' --exclude '/MANIFEST.sha256' --exclude '/DEPLOYED' --exclude '/bin/*.so' --exclude '/game/bin/*.so' --exclude '/game/.godot/' \
    "${STAGE}/" "$(remote_target "${REMOTE_DIR}/")"
if [[ "${EXT_MODE}" == "ship" ]]; then
    if [[ ${PROJECT_DIR} -eq 1 ]]; then
        do_rsync -az "${STAGE}/game/bin/" "$(remote_target "${REMOTE_DIR}/game/bin/")"
    else
        do_rsync -az "${STAGE}/bin/" "$(remote_target "${REMOTE_DIR}/bin/")"
    fi
fi

# ---------------------------------------------------- 6b. build on host ----
if [[ "${EXT_MODE}" == "build-on-host" ]]; then
    say "building the GDExtension natively on ${HOST} (first run clones godot-cpp there: needs network, takes minutes)"
    do_rsync -az --delete --exclude 'build/' "${ROOT}/native/" "$(remote_target "${REMOTE_DIR}/src/native/")"
    do_rsync -az --delete "${HERE}/aarch64/" "$(remote_target "${REMOTE_DIR}/src/deploy/aarch64/")"
    do_rsync -az "${HERE}/build-aarch64.sh" "$(remote_target "${REMOTE_DIR}/src/deploy/build-aarch64.sh")"
    out_sub="$([[ ${PROJECT_DIR} -eq 1 ]] && echo "game/bin" || echo "bin")"
    if [[ ${DRY} -eq 1 ]]; then
        echo "    [dry-run] remote (bash -s): EBIKE_OUT_DIR=~/${REMOTE_DIR}/${out_sub} ~/${REMOTE_DIR}/src/deploy/build-aarch64.sh --native release"
    else
        remote_bash "${REMOTE_DIR}" "${out_sub}" "${ARCH}" <<'REMOTE'
set -euo pipefail
dir="${HOME}/$1"; out="${dir}/$2"; arch="$3"
mkdir -p "${out}" "${dir}/src/game/bin"
cd "${dir}/src"
if [[ "${arch}" == "arm64" ]]; then
    EBIKE_OUT_DIR="${out}" JOBS="${JOBS:-$(( $(nproc) > 8 ? 8 : $(nproc) ))}" bash deploy/build-aarch64.sh --native release
else
    echo "native build for ${arch}: use scripts/build.sh from a full checkout" >&2; exit 3
fi
ls -l "${out}"/libebike.linux.template_release.*.so
REMOTE
    fi
fi

# ------------------------------------------------------------ 7. start ----
start_args=()
[[ -n "${SERVER_NAME}" ]] && start_args+=("--name=${SERVER_NAME}")
case "${START}" in
    none) say "not starting (use --start=nohup for a no-root smoke test)" ;;
    nohup|user)
        say "starting on ${HOST} without root (${START})"
        if [[ ${DRY} -eq 1 ]]; then
            echo "    [dry-run] remote (bash -s): ~/${REMOTE_DIR}/deploy/server-ctl.sh restart/start $([[ "${START}" == "user" ]] && echo --user-unit) ${start_args[*]:-}"
        else
            remote_bash "${REMOTE_DIR}" "${START}" "${start_args[@]}" <<'REMOTE'
set -euo pipefail
dir="${HOME}/$1"; mode="$2"; shift 2
"${dir}/deploy/server-ctl.sh" stop >/dev/null 2>&1 || true
if [[ "${mode}" == "user" ]]; then
    "${dir}/deploy/server-ctl.sh" start --user-unit "$@"
else
    "${dir}/deploy/server-ctl.sh" start "$@"
fi
"${dir}/deploy/server-ctl.sh" info
REMOTE
        fi
        ;;
esac

cat <<NEXT

Done$([[ ${DRY} -eq 1 ]] && echo " (dry run: nothing was changed)").
On ${HOST}, without root:
    ~/${REMOTE_DIR}/deploy/server-ctl.sh status | logs | stop | start
    ~/${REMOTE_DIR}/deploy/firewall-apply.sh --dry-run        # preview the firewall rules
Needs root — run these yourself on ${HOST}:
    sudo ~/${REMOTE_DIR}/sudo-install.sh --dry-run            # print exactly what would change
    sudo ~/${REMOTE_DIR}/sudo-install.sh --firewall-only      # LAN-only firewall (recommended before real use)
    sudo ~/${REMOTE_DIR}/sudo-install.sh                      # firewall + hardened system service
Clients connect to the host's LAN address (192.168.x.x), never its Tailscale 100.x address.
NEXT
