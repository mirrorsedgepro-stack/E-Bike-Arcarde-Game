#!/usr/bin/env bash
# safe_env.sh — the one place that keeps automated runs away from the player's
# desktop, saves and controller. Every test, screenshot, recording and tool
# script that starts the game or a `kwin_wayland --virtual` compositor sources
# this file before it does so (scripts/lint.sh fails when one does not):
#
#   source "${ROOT}/scripts/lib/safe_env.sh"
#
# Sourcing it
#   * exports EBIKE_NO_HAPTICS=1, so a connected controller never rumbles
#     (game/feedback/haptics_gate.gd);
#   * points XDG_DATA_HOME, XDG_CONFIG_HOME and XDG_CACHE_HOME at an absolute
#     private folder (EBIKE_SAFE_HOME), so user:// is never
#     ~/.local/share/godot/app_userdata/E-Bike Sim/ and nothing reads or
#     rewrites ~/.config (KWin rewrites kwinoutputconfig.json when it starts
#     with the real one);
#   * installs an EXIT trap that stops the compositor and removes the private
#     folder. A script with its own EXIT trap (set before or after) calls
#     `ebike_safe_cleanup` in it; scripts/lint.sh checks that.
#
# A script started by another one that already sourced this file (or by
# scripts/test_all.sh, which gives every suite its own folder) reuses the
# caller's EBIKE_SAFE_HOME and leaves the clean-up to it.
#
# Functions:
#   ebike_abs <path>                  print <path> as an absolute path (need not exist)
#   ebike_use_home <dir>              use <dir> (made absolute, created) as the private home from here on
#   ebike_run_in_home <dir> <cmd...>  run one command with its own private home (one per LAN client, say)
#   ebike_start_kwin <tag> <WxH> [log file]
#                                     start a private virtual compositor and point WAYLAND_DISPLAY at it;
#                                     with EBIKE_USE_SESSION=1 it starts nothing and the running session is
#                                     used. Returns 2 (with a message) when it cannot start.
#   ebike_stop_kwin                   stop that compositor
#   ebike_safe_cleanup                both of the above clean-ups; safe to call more than once
#
# Variables: EBIKE_SAFE_HOME (the folder), EBIKE_KWIN_PID, EBIKE_KWIN_SOCKET
# (empty when no compositor was started). EBIKE_KEEP_HOME=1 keeps the folder
# after the run (it holds the engine's own logs under data/godot/app_userdata).
# EBIKE_PRIVATE_HOME_BASE moves the default location (build/private_home).
#
# Not for the player-facing launchers (play.sh, the packaged ebike-sim.sh):
# those must use the real folders.

if [[ -z "${BASH_VERSION:-}" ]]; then echo "safe_env.sh needs bash" >&2; return 2 2>/dev/null || exit 2; fi

export EBIKE_NO_HAPTICS=1

_EBIKE_SAFE_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
EBIKE_KWIN_PID=""
EBIKE_KWIN_SOCKET=""
_EBIKE_HOME_OWNED=""
_EBIKE_HOME_PID=""

ebike_abs() {
    realpath -m -- "$1"
}

_ebike_export_home() {     # $1 = absolute folder
    export EBIKE_SAFE_HOME="$1"
    export XDG_DATA_HOME="$1/data" XDG_CONFIG_HOME="$1/config" XDG_CACHE_HOME="$1/cache"
    mkdir -p -- "${XDG_DATA_HOME}" "${XDG_CONFIG_HOME}" "${XDG_CACHE_HOME}"
}

ebike_use_home() {
    local dir
    [[ -n "${1:-}" ]] || { echo "ebike_use_home: no folder given" >&2; return 2; }
    dir="$(ebike_abs "$1")" || return 2
    _ebike_export_home "${dir}"
}

ebike_run_in_home() {
    local dir
    [[ $# -ge 2 ]] || { echo "ebike_run_in_home: usage: ebike_run_in_home <dir> <command...>" >&2; return 2; }
    dir="$(ebike_abs "$1")" || return 2
    shift
    mkdir -p -- "${dir}/data" "${dir}/config" "${dir}/cache"
    EBIKE_SAFE_HOME="${dir}" XDG_DATA_HOME="${dir}/data" XDG_CONFIG_HOME="${dir}/config" \
        XDG_CACHE_HOME="${dir}/cache" "$@"
}

ebike_start_kwin() {
    local tag="${1:?ebike_start_kwin: tag}" res="${2:?ebike_start_kwin: WxH}" log="${3:-/dev/null}"
    local cfg socket
    if [[ "${EBIKE_USE_SESSION:-0}" == "1" ]]; then
        EBIKE_KWIN_SOCKET="${WAYLAND_DISPLAY:-}"
        return 0
    fi
    command -v kwin_wayland >/dev/null 2>&1 \
        || { echo "kwin_wayland is required (or set EBIKE_USE_SESSION=1 to use the running session)" >&2; return 2; }
    [[ "${res}" =~ ^[0-9]+x[0-9]+$ ]] || { echo "ebike_start_kwin: bad size '${res}' (want WxH)" >&2; return 2; }
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    # KWin gets a config folder of its own, never the player's: it saves the
    # output setup of the virtual screen into kwinoutputconfig.json.
    cfg="${EBIKE_SAFE_HOME}/kwin"
    mkdir -p -- "${cfg}/config" "${cfg}/data" "${cfg}/cache"
    socket="ebike-${tag}-$$"
    XDG_CONFIG_HOME="${cfg}/config" XDG_DATA_HOME="${cfg}/data" XDG_CACHE_HOME="${cfg}/cache" \
        kwin_wayland --virtual --no-lockscreen --socket "${socket}" \
        --width "${res%x*}" --height "${res#*x}" >"${log}" 2>&1 &
    EBIKE_KWIN_PID=$!
    for _ in $(seq 50); do [[ -S "${XDG_RUNTIME_DIR}/${socket}" ]] && break; sleep 0.1; done
    if [[ ! -S "${XDG_RUNTIME_DIR}/${socket}" ]]; then
        echo "the virtual compositor did not start:" >&2
        [[ -f "${log}" ]] && cat "${log}" >&2
        ebike_stop_kwin
        return 2
    fi
    # shellcheck disable=SC2034   # for the scripts that source this file
    EBIKE_KWIN_SOCKET="${socket}"
    export WAYLAND_DISPLAY="${socket}"
    unset DISPLAY
    return 0
}

ebike_stop_kwin() {
    if [[ -n "${EBIKE_KWIN_PID}" ]]; then
        kill "${EBIKE_KWIN_PID}" 2>/dev/null || true
        # It writes its config while it shuts down: let it finish (2 s at most)
        # before the caller removes the folder.
        for _ in $(seq 40); do
            kill -0 "${EBIKE_KWIN_PID}" 2>/dev/null || break
            sleep 0.05
        done
        kill -KILL "${EBIKE_KWIN_PID}" 2>/dev/null || true
        wait "${EBIKE_KWIN_PID}" 2>/dev/null || true
    fi
    EBIKE_KWIN_PID=""
    return 0
}

ebike_safe_cleanup() {
    ebike_stop_kwin
    if [[ -n "${_EBIKE_HOME_OWNED}" && "${EBIKE_KEEP_HOME:-0}" != "1" && "${BASHPID}" == "${_EBIKE_HOME_PID}" ]]; then
        rm -rf -- "${_EBIKE_HOME_OWNED}"
    fi
    return 0
}

_ebike_safe_init() {
    local base name dir pid
    if [[ "${EBIKE_SAFE_HOME:-}" == /* && -d "${EBIKE_SAFE_HOME}" ]]; then
        _ebike_export_home "${EBIKE_SAFE_HOME}"      # the caller's folder; the caller removes it
        return 0
    fi
    base="$(ebike_abs "${EBIKE_PRIVATE_HOME_BASE:-${_EBIKE_SAFE_ROOT}/build/private_home}")"
    mkdir -p -- "${base}"
    # Folders left by runs that were killed before their EXIT trap.
    for dir in "${base}"/*.[0-9]*; do
        [[ -d "${dir}" ]] || continue
        pid="${dir##*.}"
        [[ "${pid}" =~ ^[0-9]+$ ]] || continue
        kill -0 "${pid}" 2>/dev/null || rm -rf -- "${dir}"
    done
    name="$(basename -- "${BASH_SOURCE[2]:-${0}}" .sh)"
    dir="${base}/${name//[^A-Za-z0-9_-]/_}.$$"
    rm -rf -- "${dir}"
    _ebike_export_home "${dir}"
    _EBIKE_HOME_OWNED="${dir}"
    _EBIKE_HOME_PID="${BASHPID}"
    # Never replace a trap the script has already set; it calls ebike_safe_cleanup itself.
    [[ -n "$(trap -p EXIT)" ]] || trap ebike_safe_cleanup EXIT
}
_ebike_safe_init
