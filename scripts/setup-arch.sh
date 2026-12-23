#!/usr/bin/env bash
# setup-arch.sh — prepare an Arch Linux / CachyOS machine to build and run the
# e-bike simulator (see docs/ARCHITECTURE.md §9).
#
# Idempotent: packages are installed with `pacman -S --needed`, the udev rule
# is only copied when it differs from the installed one. Nothing that needs
# root happens without it being printed first.
#
#   scripts/setup-arch.sh                 # core build + runtime dependencies
#   scripts/setup-arch.sh --importer      # + Phase 3 world-importer tools
#   scripts/setup-arch.sh --udev          # + install the DualSense hidraw rule
#   scripts/setup-arch.sh --dry-run ...   # print the plan, change nothing
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
UDEV_SRC_DIR="${ROOT_DIR}/native/feedback/udev"
UDEV_DST_DIR="/etc/udev/rules.d"

# Build toolchain, engine, input, audio and Vulkan stack (official repos only).
CORE_PKGS=(
    base-devel git cmake ninja python
    godot
    sdl3
    pipewire pipewire-pulse wireplumber
    mesa vulkan-radeon vulkan-icd-loader vulkan-tools
)
# Nice to have: measuring and linting. Installed with --extras.
EXTRA_PKGS=(mangohud perf shellcheck)
# Phase 3 offline world importer (OSM + DEM processing). Installed with --importer.
# osmium-tool is not in the official repos (AUR); python-osmium covers our needs.
IMPORTER_PKGS=(
    gdal python-gdal python-osmium
    python-numpy python-scipy python-shapely python-pyproj python-pillow
)

WITH_IMPORTER=0
WITH_EXTRAS=0
WITH_UDEV=0
DRY_RUN=0
NOCONFIRM=0

usage() {
    cat <<'EOF'
Usage: scripts/setup-arch.sh [options]

  --importer    also install the Phase 3 world-importer tools (GDAL, osmium, numpy ...)
  --extras      also install optional tools (mangohud, perf, shellcheck)
  --udev        install the DualSense hidraw udev rule(s) from native/feedback/udev/
                (without this flag the rule and the commands are only printed)
  --noconfirm   pass --noconfirm to pacman
  --dry-run     print everything that would be done, change nothing
  -h, --help    this text

Never run this script as root; it calls sudo itself for the steps that need it.
EOF
}

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# Print a command, and run it unless --dry-run was given.
run() {
    printf '    $'
    printf ' %q' "$@"
    printf '\n'
    if (( DRY_RUN == 0 )); then
        "$@"
    fi
}

while (( $# > 0 )); do
    case "$1" in
        --importer)  WITH_IMPORTER=1 ;;
        --extras)    WITH_EXTRAS=1 ;;
        --udev)      WITH_UDEV=1 ;;
        --noconfirm) NOCONFIRM=1 ;;
        --dry-run)   DRY_RUN=1 ;;
        -h|--help)   usage; exit 0 ;;
        *)           usage >&2; die "unknown option: $1" ;;
    esac
    shift
done

if (( EUID == 0 )); then
    die "do not run as root; the script uses sudo only where it is needed"
fi
command -v pacman >/dev/null 2>&1 || die "pacman not found: this script is for Arch Linux / CachyOS"

# ----------------------------------------------------------------- plan -----
PKGS=("${CORE_PKGS[@]}")
if (( WITH_EXTRAS == 1 ));   then PKGS+=("${EXTRA_PKGS[@]}"); fi
if (( WITH_IMPORTER == 1 )); then PKGS+=("${IMPORTER_PKGS[@]}"); fi

# base-devel may be a group or a meta package depending on the repo snapshot;
# `pacman -S --needed` handles both, so only plain packages are pre-checked.
MISSING=()
for pkg in "${PKGS[@]}"; do
    if ! pacman -Qq "$pkg" >/dev/null 2>&1; then
        MISSING+=("$pkg")
    fi
done

UDEV_RULES=()
if [[ -d "$UDEV_SRC_DIR" ]]; then
    while IFS= read -r -d '' rule; do
        UDEV_RULES+=("$rule")
    done < <(find "$UDEV_SRC_DIR" -maxdepth 1 -type f -name '*.rules' -print0 | sort -z)
fi

log "Plan"
info "project root : ${ROOT_DIR}"
info "package set  : core$( (( WITH_EXTRAS == 1 )) && printf ' + extras')$( (( WITH_IMPORTER == 1 )) && printf ' + importer')"
if (( ${#MISSING[@]} > 0 )); then
    info "to install   : ${MISSING[*]}"
else
    info "to install   : nothing (all ${#PKGS[@]} packages already present)"
fi
if (( ${#UDEV_RULES[@]} == 0 )); then
    info "udev rules   : none found in ${UDEV_SRC_DIR} (skipped)"
elif (( WITH_UDEV == 1 )); then
    info "udev rules   : install ${#UDEV_RULES[@]} file(s) into ${UDEV_DST_DIR}"
else
    info "udev rules   : ${#UDEV_RULES[@]} file(s) available, print only (use --udev to install)"
fi
if (( DRY_RUN == 1 )); then
    info "mode         : dry run, nothing will be changed"
fi

# ------------------------------------------------------------- packages -----
log "Packages"
if (( ${#MISSING[@]} > 0 )); then
    PACMAN_ARGS=(-S --needed)
    if (( NOCONFIRM == 1 )); then PACMAN_ARGS+=(--noconfirm); fi
    run sudo pacman "${PACMAN_ARGS[@]}" "${PKGS[@]}"
else
    info "up to date"
fi
if (( WITH_IMPORTER == 0 )); then
    info "importer tools not requested (add --importer for Phase 3 work)"
fi

# --------------------------------------------------------------- vulkan -----
log "Vulkan device"
if command -v vulkaninfo >/dev/null 2>&1; then
    if summary="$(vulkaninfo --summary 2>/dev/null)"; then
        devices="$(printf '%s\n' "$summary" | grep -E '^[[:space:]]*deviceName' || true)"
        if [[ -n "$devices" ]]; then
            while IFS= read -r line; do
                info "found:${line#*=}"
            done <<< "$devices"
            if ! printf '%s\n' "$devices" | grep -qiE 'radeon|amd|radv'; then
                warn "no AMD/RADV device listed; the performance budgets target the Radeon 680M"
            fi
            if printf '%s\n' "$devices" | grep -qi 'llvmpipe' \
               && [[ "$(printf '%s\n' "$devices" | wc -l)" -eq 1 ]]; then
                warn "only the llvmpipe software rasteriser is available; install vulkan-radeon"
            fi
        else
            warn "vulkaninfo ran but reported no physical device"
        fi
    else
        warn "vulkaninfo failed (no display or no ICD?). Check that vulkan-radeon is installed"
    fi
else
    warn "vulkaninfo not found yet (it is part of vulkan-tools); re-run after installing packages"
fi

# ---------------------------------------------------------------- audio -----
log "Audio server"
if command -v pactl >/dev/null 2>&1 && server="$(pactl info 2>/dev/null | grep -i '^Server Name' || true)" \
   && [[ -n "$server" ]]; then
    info "${server}"
    if [[ "$server" != *PipeWire* ]]; then
        warn "PulseAudio server is not PipeWire; enable it with: systemctl --user enable --now pipewire-pulse.socket wireplumber"
    fi
else
    info "could not query the audio server (pactl missing or no user session); expected: PulseAudio (on PipeWire)"
fi

# ----------------------------------------------------------------- udev -----
log "DualSense hidraw access (adaptive triggers)"
if (( ${#UDEV_RULES[@]} == 0 )); then
    info "no rule files in ${UDEV_SRC_DIR} yet; nothing to do"
    info "(many systems already grant access through steam-devices / game-devices-udev)"
else
    changed=0
    for rule in "${UDEV_RULES[@]}"; do
        dst="${UDEV_DST_DIR}/$(basename -- "$rule")"
        if [[ -f "$dst" ]] && cmp -s -- "$rule" "$dst"; then
            info "already installed: ${dst}"
            continue
        fi
        if (( WITH_UDEV == 1 )); then
            run sudo install -Dm644 -- "$rule" "$dst"
            changed=1
        else
            info "not installed: ${dst}"
            info "rule content (${rule#"${ROOT_DIR}/"}):"
            sed 's/^/        | /' -- "$rule"
            info "to install it, re-run with --udev, or run:"
            info "  sudo install -Dm644 '${rule}' '${dst}'"
            info "  sudo udevadm control --reload-rules && sudo udevadm trigger --subsystem-match=hidraw"
        fi
    done
    if (( changed == 1 )); then
        run sudo udevadm control --reload-rules
        run sudo udevadm trigger --subsystem-match=hidraw
        info "re-plug the controller (or reconnect Bluetooth) if access is still denied"
    fi
fi

# ----------------------------------------------------------------- done -----
log "Next steps"
if [[ -x "${ROOT_DIR}/scripts/build.sh" ]]; then
    info "scripts/build.sh            # build core, tests and the GDExtension"
else
    info "cmake -S native -B build/template_debug -G Ninja -DGODOTCPP_TARGET=template_debug"
    info "cmake --build build/template_debug && ctest --test-dir build/template_debug --output-on-failure"
fi
info "godot --path game           # run the testbed"
