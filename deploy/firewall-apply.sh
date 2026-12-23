#!/usr/bin/env bash
# firewall-apply.sh — open the e-bike server's two UDP ports for THIS
# machine's LAN subnet on its LAN interface only, and close them everywhere
# else (Tailscale, docker bridges, any public interface, all of IPv6).
#
# Run ON THE SERVER:
#   sudo deploy/firewall-apply.sh                 # detect interface + subnet, nftables
#   sudo deploy/firewall-apply.sh --backend=ufw   # same with ufw
#   deploy/firewall-apply.sh --dry-run            # print the rules, change nothing (no root)
#
# Options:
#   --iface=IF --subnet=CIDR   override detection (deploy/lan-detect.sh), e.g. eth0 192.168.4.0/22
#   --backend=nft|ufw          default nft
#   --persist                  nft: also write /etc/nftables.d/ebike.nft and print how to
#                              load exactly that file at boot (ebike-firewall.service);
#                              ufw rules always persist
#   --print-unit               print that systemd unit and exit (no root needed)
#   --remove | --uninstall     delete table inet ebike (and the persisted file) again
#   --dry-run                  show what would be loaded
#
# The rules live in their OWN nftables table (`inet ebike`) with its own
# chains. Nothing else is flushed, replaced or reordered: docker's, tailscale's
# and pterodactyl's tables are not touched, and a drop here cannot be undone
# by an accept elsewhere (a packet must pass every base chain on the hook).
# Loading twice is harmless; --uninstall removes exactly this table.
set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
GAME_PORT=42421
DISCOVERY_PORT=42420
BACKEND="nft"; IFACE=""; SUBNET=""; DRY=0; PERSIST=0; REMOVE=0; PRINT_UNIT=0
PERSIST_FILE="/etc/nftables.d/ebike.nft"
UNIT_NAME="ebike-firewall.service"
for arg in "$@"; do
    case "${arg}" in
        --backend=*) BACKEND="${arg#*=}" ;;
        --iface=*) IFACE="${arg#*=}" ;;
        --subnet=*) SUBNET="${arg#*=}" ;;
        --persist) PERSIST=1 ;;
        --remove|--uninstall) REMOVE=1 ;;
        --dry-run) DRY=1 ;;
        --print-unit) PRINT_UNIT=1 ;;
        -h|--help) sed -n '2,24p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: ${arg}" >&2; exit 2 ;;
    esac
done
# The boot-time loader: a unit of its own that loads ONLY ${PERSIST_FILE}.
# (Never nftables.service: its /etc/nftables.conf usually begins with
# "flush ruleset" and would wipe docker's, tailscale's and the panel's tables.)
firewall_unit() {
    if [[ -f "${HERE}/${UNIT_NAME}" ]]; then
        sed "s|/usr/sbin/nft|${NFT_BIN}|g" "${HERE}/${UNIT_NAME}"
        return
    fi
    cat <<UNIT
[Unit]
Description=E-Bike LAN server firewall (nftables table inet ebike only)
ConditionPathExists=${PERSIST_FILE}
DefaultDependencies=no
Wants=network-pre.target
After=local-fs.target
Before=network-pre.target ebike-server.service shutdown.target
Conflicts=shutdown.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${NFT_BIN} -f ${PERSIST_FILE}
ExecReload=${NFT_BIN} -f ${PERSIST_FILE}
ExecStop=${NFT_BIN} delete table inet ebike

[Install]
WantedBy=sysinit.target
UNIT
}
persist_hint() {
    cat >&2 <<HINT
persisted in ${PERSIST_FILE}. It is loaded NOW; to load it at every boot use a
unit of its own that reads only this file:

    ${0} --print-unit | sudo tee /etc/systemd/system/${UNIT_NAME} >/dev/null
    sudo systemctl daemon-reload
    sudo systemctl enable --now ${UNIT_NAME}
    systemctl status ${UNIT_NAME}; sudo nft list table inet ebike

Do not enable nftables.service for this: it loads /etc/nftables.conf, which
normally starts with "flush ruleset" and removes every other table on the
host (docker, tailscale, panel) at boot and on each reload.
HINT
    if systemctl is-enabled --quiet "${UNIT_NAME}" 2>/dev/null; then
        echo "(${UNIT_NAME} is already enabled: nothing else to do.)" >&2
    fi
}
NFT_BIN="$(command -v nft 2>/dev/null || true)"; NFT_BIN="${NFT_BIN:-/usr/sbin/nft}"
if [[ ${PRINT_UNIT} -eq 1 ]]; then firewall_unit; exit 0; fi
case "${BACKEND}" in nft|ufw) ;; *) echo "--backend must be nft or ufw" >&2; exit 2 ;; esac
if [[ ${DRY} -eq 0 && ${EUID} -ne 0 ]]; then
    echo "Changing the firewall needs root: sudo $0 $*   (or --dry-run to preview)" >&2; exit 1
fi

if [[ ${REMOVE} -eq 0 && ( -z "${IFACE}" || -z "${SUBNET}" ) ]]; then
    det="$("${HERE}/lan-detect.sh")" || { echo "Pass --iface=IF --subnet=CIDR explicitly." >&2; exit 3; }
    read -r d_if d_net _ _ <<< "${det}"
    IFACE="${IFACE:-${d_if}}"; SUBNET="${SUBNET:-${d_net}}"
fi
if [[ ${REMOVE} -eq 0 ]]; then
    [[ "${SUBNET}" =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)[0-9.]+/[0-9]+$ ]] \
        || { echo "refusing: ${SUBNET} is not an RFC 1918 subnet (LAN-only rule)" >&2; exit 3; }
    [[ "${IFACE}" =~ ^[A-Za-z0-9_.:-]+$ ]] || { echo "bad interface name: ${IFACE}" >&2; exit 3; }
    case "${IFACE}" in lo|tailscale*|docker*|veth*|br-*|virbr*|pterodactyl*|wg*|tun*|zt*) echo "refusing: ${IFACE} is a VPN/container interface, not the LAN" >&2; exit 3 ;; esac
    echo "LAN interface: ${IFACE}   LAN subnet: ${SUBNET}   backend: ${BACKEND}" >&2
fi

nft_rules() {
    cat <<RULES
# Generated by deploy/firewall-apply.sh for ${IFACE} ${SUBNET}. Do not edit: re-run the script.
table inet ebike
delete table inet ebike

table inet ebike {
    chain input {
        type filter hook input priority -10; policy accept;

        # Loopback: local NPC agent client and tools.
        iif "lo" accept

        # Game + discovery: only from the LAN subnet AND only when the packet
        # really arrived on the LAN interface (a forged 192.168.x source
        # coming in over tailscale0 or a public NIC does not match).
        iifname "${IFACE}" ip saddr ${SUBNET} udp dport { ${DISCOVERY_PORT}, ${GAME_PORT} } \\
            meter ebike_flood { ip saddr limit rate over 400/second burst 200 packets } counter drop
        iifname "${IFACE}" ip saddr ${SUBNET} udp dport { ${DISCOVERY_PORT}, ${GAME_PORT} } counter accept

        # Every other interface and source (tailscale0, docker bridges, WAN,
        # IPv6): closed. "ct state new" keeps replies to this host's OWN
        # outgoing UDP flows working when one of them happens to use 42420 or
        # 42421 as its ephemeral source port (a busy host will, eventually).
        udp dport { ${DISCOVERY_PORT}, ${GAME_PORT} } ct state new counter drop
    }
    # No output chain on purpose: filtering "sport 42421" on output would hit
    # unrelated local services answering a client whose port is 42421.
}
RULES
}

if [[ "${BACKEND}" == "nft" ]]; then
    if [[ ${REMOVE} -eq 1 ]]; then
        if [[ ${DRY} -eq 1 ]]; then echo "[dry-run] nft delete table inet ebike; rm -f ${PERSIST_FILE}"; exit 0; fi
        nft delete table inet ebike 2>/dev/null || true
        rm -f "${PERSIST_FILE}"
        echo "removed." >&2
        if [[ -e "/etc/systemd/system/${UNIT_NAME}" ]]; then
            echo "The boot unit is still installed; remove it with:" >&2
            echo "    sudo systemctl disable ${UNIT_NAME}; sudo rm /etc/systemd/system/${UNIT_NAME}; sudo systemctl daemon-reload" >&2
        fi
        exit 0
    fi
    if [[ ${DRY} -eq 1 ]]; then
        nft_rules
        [[ ${PERSIST} -eq 1 ]] && echo "[dry-run] would write ${PERSIST_FILE}; boot loader: $0 --print-unit (${UNIT_NAME})" >&2
        exit 0
    fi
    nft_rules | nft -f -
    if [[ ${PERSIST} -eq 1 ]]; then
        install -d -m 0755 "$(dirname "${PERSIST_FILE}")"
        nft_rules > "${PERSIST_FILE}"
        chmod 0644 "${PERSIST_FILE}"
        persist_hint
    fi
    echo "loaded. Check with: nft list table inet ebike" >&2
else
    args=("--iface=${IFACE}")
    [[ ${DRY} -eq 1 ]] && args+=(--dry-run)
    if [[ ${REMOVE} -eq 1 ]]; then
        echo "ufw: remove needs the same interface/subnet the rules were created with" >&2
        [[ -n "${IFACE}" && -n "${SUBNET}" ]] || { det="$("${HERE}/lan-detect.sh")"; read -r IFACE SUBNET _ _ <<< "${det}"; args=("--iface=${IFACE}"); [[ ${DRY} -eq 1 ]] && args+=(--dry-run); }
        args+=(--remove)
    fi
    "${HERE}/ufw-ebike.sh" "${args[@]}" "${SUBNET}"
    [[ ${DRY} -eq 1 || ${REMOVE} -eq 1 ]] || echo "ufw keeps these rules across reboots by itself (ufw status: must be 'active'; 'sudo ufw enable' once if not)." >&2
fi
