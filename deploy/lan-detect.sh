#!/usr/bin/env bash
# lan-detect.sh — find this machine's real LAN interface and subnet.
#
#   deploy/lan-detect.sh            ->  "wlan0 192.168.4.0/22 192.168.4.37 192.168.7.255"
#   deploy/lan-detect.sh --all      ->  one such line per LAN network
#   eval "$(deploy/lan-detect.sh --shell)"   ->  LAN_IFACE=… LAN_SUBNET=… LAN_ADDR=… LAN_BROADCAST=…
#
# "LAN" = an on-link IPv4 network with an RFC 1918 prefix on a real interface.
# Skipped: loopback, docker0 / veth* / br-* / virbr* (container bridges: RFC
# 1918 but not the LAN), pterodactyl0, tailscale0 / wg* / tun* / zt* (VPN), anything in
# 100.64.0.0/10, host routes. If several qualify, the one carrying the default
# route wins. Exit 1 if none is found. Read-only; needs iproute2.
set -euo pipefail

MODE="first"
case "${1:-}" in
    --all) MODE="all" ;;
    --shell) MODE="shell" ;;
    "" ) ;;
    *) echo "usage: $0 [--all|--shell]" >&2; exit 2 ;;
esac

default_dev="$(ip -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')"

found=()
while read -r net _ dev rest; do
    [[ "${net}" == */* ]] || continue
    case "${dev}" in lo|docker*|veth*|br-*|virbr*|tailscale*|wg*|tun*|tap*|zt*|pterodactyl*|cni*|flannel*|podman*|lxc*|lxd*|vnet*|cali*|kube*) continue ;; esac
    case "${net}" in
        10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) ;;
        *) continue ;;
    esac
    [[ "${net##*/}" -ge 31 ]] && continue
    src="$(awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}' <<< "${rest}")"
    brd="$(ip -4 -o addr show dev "${dev}" 2>/dev/null | awk -v a="${src}" '{split($4, p, "/"); if (p[1] == a) for (i = 1; i < NF; i++) if ($i == "brd") {print $(i + 1); exit}}')"
    line="${dev} ${net} ${src:-?} ${brd:-?}"
    if [[ "${dev}" == "${default_dev}" ]]; then found=("${line}" "${found[@]:+${found[@]}}"); else found+=("${line}"); fi
done < <(ip -4 route show scope link 2>/dev/null)

if [[ ${#found[@]} -eq 0 ]]; then
    echo "no LAN interface found (no on-link RFC 1918 network on a physical interface)" >&2
    exit 1
fi
case "${MODE}" in
    all) printf '%s\n' "${found[@]}" ;;
    first) echo "${found[0]}" ;;
    shell)
        read -r i s a b <<< "${found[0]}"
        printf 'LAN_IFACE=%q LAN_SUBNET=%q LAN_ADDR=%q LAN_BROADCAST=%q\n' "${i}" "${s}" "${a}" "${b}"
        ;;
esac
