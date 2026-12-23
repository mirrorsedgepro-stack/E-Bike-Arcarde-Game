#!/usr/bin/env bash
# setup-arch.sh — check an Arch Linux / CachyOS machine for building and
# running the e-bike simulator (see docs/ARCHITECTURE.md §9) and print, or
# with --install run, the one root step.
#
# Packages are NOT listed here. The single root installer is
# scripts/install-deps-sudo.sh (official repos only, `pacman -S --needed`);
# this script calls it and then verifies the result as the normal user:
# Vulkan device, audio server, DualSense udev rule, Python modules for the
# asset pipeline, and the optional project venv.
#
#   scripts/setup-arch.sh                 # check only; print what to run
#   scripts/setup-arch.sh --install       # run `sudo scripts/install-deps-sudo.sh --no-art`
#   scripts/setup-arch.sh --install --assets   # ... including blender, krita, gimp, qgis
#   scripts/setup-arch.sh --assets        # check the Phase 0 asset-pipeline tools too
#   scripts/setup-arch.sh --venv          # create .venv/ with the pip fallbacks (no root)
#   scripts/setup-arch.sh --udev          # install the DualSense hidraw rule only
#   scripts/setup-arch.sh --dry-run ...   # print the plan, change nothing
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
INSTALLER="${SCRIPT_DIR}/install-deps-sudo.sh"
UDEV_SRC_DIR="${ROOT_DIR}/native/feedback/udev"
UDEV_DST_DIR="/etc/udev/rules.d"

# Commands this script expects after the installer ran (checked, not installed here).
CORE_CMDS=(git cmake ninja python3 godot vulkaninfo)
ASSET_CMDS=(gdalinfo blender krita gimp qgis curl unzip)
# Python modules of the asset pipeline: "import name:pacman package:pip name".
ASSET_PY_MODULES=(
    "PIL:python-pillow:Pillow"
    "numpy:python-numpy:numpy"
    "pyproj:python-pyproj:pyproj"
    "shapely:python-shapely:shapely"
    "osgeo.gdal:python-gdal:rasterio"
    "osmium:python-osmium:osmium"
)
# No official package (checked with `pacman -Si` on 2026-12-23): osmium-tool,
# python-rasterio, material-maker. The pipeline needs none of them: GDAL's
# Python binding replaces rasterio and pyosmium replaces the osmium CLI.
VENV_PIP_PKGS=(numpy pyproj shapely Pillow rasterio osmium)

WITH_INSTALL=0
WITH_ASSETS=0
WITH_VENV=0
WITH_UDEV=0
DRY_RUN=0

usage() {
    cat <<'EOF'
Usage: scripts/setup-arch.sh [options]

  --install     run the root installer: sudo scripts/install-deps-sudo.sh --no-art
                (add --assets to include blender, krita, gimp and qgis, about 2 GB)
  --assets      also check the Phase 0 asset-pipeline tools and Python modules
  --venv        create .venv/ and pip-install the asset-pipeline modules there
                (fallback for machines without root; rasterio stands in for python-gdal)
  --udev        install the DualSense hidraw udev rule(s) from native/feedback/udev/
                (without this flag the rule and the commands are only printed)
  --upgrade     pass --upgrade to the installer (pacman -Syu first)
  --dry-run     print everything that would be done, change nothing
  -h, --help    this text

Never run this script as root; it calls sudo itself for the steps that need it.
Package lists live in scripts/install-deps-sudo.sh only.
EOF
}

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# Print a command and run it even in a dry run (for read-only commands).
run_always() {
    printf '    $'
    printf ' %q' "$@"
    printf '\n'
    "$@"
}

# Print a command, and run it unless --dry-run was given.
run() {
    printf '    $'
    printf ' %q' "$@"
    printf '\n'
    if (( DRY_RUN == 0 )); then
        "$@"
    fi
}

WITH_UPGRADE=0
while (( $# > 0 )); do
    case "$1" in
        --install)   WITH_INSTALL=1 ;;
        --assets|--importer) WITH_ASSETS=1 ;;   # --importer: old name, kept working
        --venv)      WITH_VENV=1 ;;
        --udev)      WITH_UDEV=1 ;;
        --upgrade)   WITH_UPGRADE=1 ;;
        --extras|--noconfirm) warn "$1 is obsolete: install-deps-sudo.sh installs the dev tools as well" ;;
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
UDEV_RULES=()
if [[ -d "$UDEV_SRC_DIR" ]]; then
    while IFS= read -r -d '' rule; do
        UDEV_RULES+=("$rule")
    done < <(find "$UDEV_SRC_DIR" -maxdepth 1 -type f -name '*.rules' -print0 | sort -z)
fi

INSTALLER_ARGS=()
if (( WITH_ASSETS == 0 )); then INSTALLER_ARGS+=(--no-art); fi
if (( WITH_UPGRADE == 1 )); then INSTALLER_ARGS+=(--upgrade); fi

log "Plan"
info "project root : ${ROOT_DIR}"
info "checks       : core$( (( WITH_ASSETS == 1 )) && printf ' + asset pipeline')"
if (( WITH_INSTALL == 1 )); then
    info "root step    : sudo scripts/install-deps-sudo.sh ${INSTALLER_ARGS[*]}"
else
    info "root step    : none (check only; --install runs scripts/install-deps-sudo.sh)"
fi
if (( WITH_VENV == 1 )); then
    info "venv         : ${ROOT_DIR}/.venv with ${VENV_PIP_PKGS[*]}"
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
log "Packages (scripts/install-deps-sudo.sh)"
[[ -f "$INSTALLER" ]] || die "missing ${INSTALLER}"
if (( WITH_INSTALL == 1 )); then
    if (( DRY_RUN == 1 )); then
        # The installer's own dry run needs no root and lists the exact packages.
        run_always bash "$INSTALLER" --dry-run "${INSTALLER_ARGS[@]}"
    else
        run sudo bash "$INSTALLER" "${INSTALLER_ARGS[@]}"
    fi
else
    info "not run. To install or update everything in one step:"
    info "  sudo scripts/install-deps-sudo.sh            # all groups, including the art tools"
    info "  sudo scripts/install-deps-sudo.sh --no-art   # skip blender / krita / gimp / qgis (~2 GB)"
    info "  sudo scripts/install-deps-sudo.sh --dry-run  # show the package list only"
fi

MISSING_CMDS=()
CHECK_CMDS=("${CORE_CMDS[@]}")
if (( WITH_ASSETS == 1 )); then CHECK_CMDS+=("${ASSET_CMDS[@]}"); fi
for cmd in "${CHECK_CMDS[@]}"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        # A pinned engine binary in tools/ is as good as the packaged one.
        if [[ "$cmd" == godot && -x "${ROOT_DIR}/tools/godot" ]]; then continue; fi
        MISSING_CMDS+=("$cmd")
    fi
done
if (( ${#MISSING_CMDS[@]} > 0 )); then
    warn "not found on PATH: ${MISSING_CMDS[*]}  (run: sudo scripts/install-deps-sudo.sh)"
else
    info "all ${#CHECK_CMDS[@]} expected commands are present"
fi

# -------------------------------------------------- asset pipeline (Phase 0) -----
if (( WITH_ASSETS == 1 || WITH_VENV == 1 )); then
    log "Asset pipeline (Phase 0, docs/ASSETS.md)"
    VENV_PY="${ROOT_DIR}/.venv/bin/python"
    if (( WITH_VENV == 1 )); then
        if [[ ! -x "$VENV_PY" ]]; then
            run python3 -m venv "${ROOT_DIR}/.venv"
        fi
        run "${ROOT_DIR}/.venv/bin/pip" install --quiet --only-binary=:all: "${VENV_PIP_PKGS[@]}"
    fi
    missing_mods=()
    for entry in "${ASSET_PY_MODULES[@]}"; do
        IFS=: read -r mod pkg pipname <<< "$entry"
        if python3 -c "import ${mod}" >/dev/null 2>&1; then
            info "python3: ${mod}  (system, ${pkg})"
        elif [[ -x "$VENV_PY" ]] && "$VENV_PY" -c "import ${mod}" >/dev/null 2>&1; then
            info "python3: ${mod}  (.venv)"
        elif [[ "$mod" == "osgeo.gdal" && -x "$VENV_PY" ]] && "$VENV_PY" -c "import rasterio" >/dev/null 2>&1; then
            info "python3: ${mod} missing, rasterio in .venv stands in"
        else
            missing_mods+=("${mod} (pacman: ${pkg}; pip: ${pipname})")
        fi
    done
    if (( ${#missing_mods[@]} > 0 )); then
        warn "missing Python modules: ${missing_mods[*]}"
        info "fix: sudo scripts/install-deps-sudo.sh   or, without root: scripts/setup-arch.sh --venv"
    fi
    info "no official package: osmium-tool, python-rasterio, material-maker (none is required)"
    info "then: scripts/assets/fetch_all.sh --dry-run"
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
            if grep -qiE 'intel' <<< "$devices"; then
                info "Intel iGPU: supported target (ANV); see docs/ARCHITECTURE.md §1.2 for the Intel notes"
            elif ! grep -qiE 'radeon|amd|radv' <<< "$devices"; then
                warn "no AMD (RADV) or Intel (ANV) device listed; the budgets target Radeon 680M / 780M and Arc / Iris Xe iGPUs"
            fi
            if grep -qi 'llvmpipe' <<< "$devices" \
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
info "scripts/assets/fetch_all.sh # Phase 0: fetch textures, HDRIs, VFX sprites, Sydney map data"
