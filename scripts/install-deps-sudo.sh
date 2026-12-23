#!/usr/bin/env bash
# One-shot installer for everything this project needs that requires root.
#
#   sudo scripts/install-deps-sudo.sh            # everything
#   sudo scripts/install-deps-sudo.sh --dry-run  # show what would happen
#   sudo scripts/install-deps-sudo.sh --no-art   # skip blender/krita/gimp/qgis (~2 GB)
#   sudo scripts/install-deps-sudo.sh --upgrade  # refresh the package database and
#                                                # upgrade the system first (fixes 404s
#                                                # caused by a stale database)
#
# Only official Arch/CachyOS repo packages are installed (no AUR), with
# --needed so already-installed packages are left alone. It does not start a
# full system upgrade unless --upgrade is given.
set -euo pipefail

DRY=0
ART=1
UPGRADE=0
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY=1 ;;
        --no-art)  ART=0 ;;
        --upgrade) UPGRADE=1 ;;
        -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
        *) echo "unknown option: $arg" >&2; exit 2 ;;
    esac
done

if [[ $DRY -eq 0 && $EUID -ne 0 ]]; then
    echo "Run with sudo: sudo $0 $*" >&2
    exit 1
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Engine + native build (Phase 1/2)
BUILD=(godot cmake ninja base-devel git python clang)
# Runtime: controller, audio, Vulkan (most are already present on this machine)
RUNTIME=(sdl3 pipewire pipewire-pulse wireplumber vulkan-radeon vulkan-intel vulkan-tools mesa steam-devices)
# Map/asset pipeline (Phase 0 / Phase 3 importer)
PIPELINE=(gdal python-gdal python-osmium python-shapely python-pyproj python-numpy
          python-pillow python-requests python-pip unzip curl openexr)
# Dev tooling: GitHub CLI, lint, profiling, frame-time overlay
TOOLS=(github-cli shellcheck perf mangohud)
# Art tools: LOD/decimation, texture authoring, GIS inspection
ARTPKGS=(blender krita gimp qgis)
# ARM64 dedicated-server cross-build (LAN multiplayer module)
CROSS=(aarch64-linux-gnu-gcc)

PKGS=("${BUILD[@]}" "${RUNTIME[@]}" "${PIPELINE[@]}" "${TOOLS[@]}" "${CROSS[@]}")
[[ $ART -eq 1 ]] && PKGS+=("${ARTPKGS[@]}")

# Drop anything this repo set does not carry instead of failing the whole run.
AVAILABLE=()
MISSING=()
for p in "${PKGS[@]}"; do
    if pacman -Si "$p" >/dev/null 2>&1 || pacman -Sg "$p" >/dev/null 2>&1; then
        AVAILABLE+=("$p")
    else
        MISSING+=("$p")
    fi
done

SYNC="-S"
[[ $UPGRADE -eq 1 ]] && SYNC="-Syu"

echo "==> packages to install (already-installed ones are skipped):"
printf '    %s\n' "${AVAILABLE[*]}"
if [[ ${#MISSING[@]} -gt 0 ]]; then
    echo "==> not in the configured repos, skipped: ${MISSING[*]}"
fi

if [[ $DRY -eq 1 ]]; then
    echo "==> dry run: pacman ${SYNC} --needed ${AVAILABLE[*]}"
else
    pacman "${SYNC}" --needed "${AVAILABLE[@]}"
fi

# DualSense hidraw access for adaptive triggers. steam-devices already ships
# equivalent rules; ours is installed as well so the game works without it.
RULE_SRC="${ROOT}/native/feedback/udev/70-ebike-dualsense.rules"
RULE_DST="/etc/udev/rules.d/70-ebike-dualsense.rules"
if [[ -f "$RULE_SRC" ]]; then
    echo "==> udev rule: $RULE_DST"
    if [[ $DRY -eq 0 ]]; then
        install -m 0644 "$RULE_SRC" "$RULE_DST"
        udevadm control --reload-rules
        udevadm trigger --subsystem-match=hidraw || true
    fi
fi

echo "==> done. Not covered here (no official package):"
echo "    osmium-tool, python-rasterio, Material Maker - the asset scripts use a"
echo "    project-local Python venv for these; see docs/ASSETS.md."
