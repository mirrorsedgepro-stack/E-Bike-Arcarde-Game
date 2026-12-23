#!/usr/bin/env bash
# ufw-ebike.sh — ufw rules for the e-bike server (Ubuntu / Debian with ufw).
# Allows the game (42421/udp) and discovery (42420/udp) ports from the LAN
# subnet on the LAN interface only and denies them from everywhere else
# (tailscale0, docker bridges, public interfaces).
#
# Normally called through deploy/firewall-apply.sh --backend=ufw, which
# detects the interface and subnet. Direct use:
#   sudo deploy/ufw-ebike.sh --iface=eth0 192.168.4.0/22
#   sudo deploy/ufw-ebike.sh --iface=eth0 192.168.4.0/22 --remove
#   deploy/ufw-ebike.sh --dry-run             # detect and print the commands
set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
GAME_PORT=42421
DISCOVERY_PORT=42420
DRY=0
REMOVE=0
IFACE=""
SUBNETS=()
for arg in "$@"; do
    case "${arg}" in
        --dry-run) DRY=1 ;;
        --remove) REMOVE=1 ;;
        --iface=*) IFACE="${arg#*=}" ;;
        */*) SUBNETS+=("${arg}") ;;
        *) echo "usage: $0 [--dry-run] [--remove] [--iface=IF] [subnet/len ...]" >&2; exit 2 ;;
    esac
done
if [[ -z "${IFACE}" || ${#SUBNETS[@]} -eq 0 ]]; then
    det="$("${HERE}/lan-detect.sh")" || { echo "pass --iface=IF SUBNET explicitly" >&2; exit 3; }
    read -r d_if d_net _ _ <<< "${det}"
    IFACE="${IFACE:-${d_if}}"
    [[ ${#SUBNETS[@]} -eq 0 ]] && SUBNETS=("${d_net}")
fi
for net in "${SUBNETS[@]}"; do
    [[ "${net}" =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.) ]] || { echo "refusing: ${net} is not an RFC 1918 subnet" >&2; exit 3; }
done

run() {
    if [[ ${DRY} -eq 1 ]]; then echo "ufw $*"; else ufw "$@"; fi
}
del=()
[[ ${REMOVE} -eq 1 ]] && del=(delete)

for net in "${SUBNETS[@]}"; do
    run "${del[@]}" allow in on "${IFACE}" proto udp from "${net}" to any port "${GAME_PORT}" comment "ebike game (LAN)"
    run "${del[@]}" allow in on "${IFACE}" proto udp from "${net}" to any port "${DISCOVERY_PORT}" comment "ebike discovery (LAN)"
done
# Explicit denies after the allows (ufw evaluates in order): the ports stay
# closed on every other interface and for every other source, even if the
# default incoming policy is allow or another rule opens tailscale0 wholesale.
run "${del[@]}" deny proto udp from any to any port "${GAME_PORT}" comment "ebike game (not LAN)"
run "${del[@]}" deny proto udp from any to any port "${DISCOVERY_PORT}" comment "ebike discovery (not LAN)"
[[ ${DRY} -eq 1 ]] || ufw status numbered | grep -E "4242[01]" || true
