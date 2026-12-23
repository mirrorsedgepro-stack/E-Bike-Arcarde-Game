#!/usr/bin/env bash
# fetch_export_templates.sh — download the official Godot export templates and
# install the Linux x86_64 ones where scripts/package.sh looks for them.
#
#   scripts/fetch_export_templates.sh              # → ~/.local/share/godot/export_templates/<ver>/
#   scripts/fetch_export_templates.sh --local      # → assets_cache/export_templates/<ver>/ (git-ignored)
#   scripts/fetch_export_templates.sh --dest=DIR   # → DIR/
#   scripts/fetch_export_templates.sh --dry-run
#
# The .tpz is one 1.3 GB archive for every platform; only linux_release.x86_64
# and linux_debug.x86_64 (about 150 MB together) plus version.txt are kept.
# The archive itself is deleted after extraction unless --keep-archive.
# No sudo: everything goes under your home or the project folder.
#
# Integrity: SHA-512 of the archive is compared with SHA512-SUMS.txt of the
# same GitHub release (as deploy/fetch-godot.sh does for the engine binary).
#
# Environment: GODOT_VERSION (default 4.8-stable), GODOT_RELEASE_URL (mirror base).
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${GODOT_VERSION:-4.8-stable}"
BASE="${GODOT_RELEASE_URL:-https://github.com/godotengine/godot/releases/download/${VERSION}}"
TEMPLATE_VER="${VERSION/-/.}"          # 4.8-stable -> 4.8.stable (Godot's folder name)
DEST="${XDG_DATA_HOME:-${HOME}/.local/share}/godot/export_templates/${TEMPLATE_VER}"
DRY=0
KEEP=0
for arg in "$@"; do
    case "${arg}" in
        --local) DEST="${ROOT}/assets_cache/export_templates/${TEMPLATE_VER}" ;;
        --dest=*) DEST="${arg#*=}" ;;
        --dry-run) DRY=1 ;;
        --keep-archive) KEEP=1 ;;
        -h|--help) sed -n '2,18p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown argument: ${arg}" >&2; exit 2 ;;
    esac
done

TPZ="Godot_v${VERSION}_export_templates.tpz"
WANT_FILES=(linux_release.x86_64 linux_debug.x86_64 version.txt)

if [[ -x "${DEST}/linux_release.x86_64" && -f "${DEST}/.sha512.ok" ]]; then
    echo "${DEST}"
    exit 0
fi
if [[ ${DRY} -eq 1 ]]; then
    echo "[dry-run] download ${BASE}/SHA512-SUMS.txt" >&2
    echo "[dry-run] download ${BASE}/${TPZ} (about 1.3 GB)" >&2
    echo "[dry-run] verify sha512, extract ${WANT_FILES[*]} to ${DEST}" >&2
    echo "${DEST}"
    exit 0
fi
for tool in curl sha512sum unzip; do
    command -v "${tool}" >/dev/null 2>&1 || { echo "missing tool: ${tool}" >&2; exit 3; }
done

mkdir -p "${DEST}"
tmp="$(mktemp -d "${DEST}/.fetch.XXXXXX")"
cleanup() { [[ ${KEEP} -eq 1 && -f "${tmp}/${TPZ}" ]] && mv -f "${tmp}/${TPZ}" "${DEST}/" || true; rm -rf "${tmp}"; }
trap cleanup EXIT
echo "==> ${BASE}/SHA512-SUMS.txt" >&2
curl -fsSL --retry 3 -o "${tmp}/SHA512-SUMS.txt" "${BASE}/SHA512-SUMS.txt"
want="$(awk -v f="${TPZ}" '$2 == f {print $1}' "${tmp}/SHA512-SUMS.txt")"
[[ ${#want} -eq 128 ]] || { echo "no SHA-512 for ${TPZ} in SHA512-SUMS.txt (wrong version?)" >&2; exit 4; }
echo "==> ${BASE}/${TPZ}" >&2
curl -fL --retry 3 -C - --progress-bar -o "${tmp}/${TPZ}" "${BASE}/${TPZ}"
got="$(sha512sum "${tmp}/${TPZ}" | awk '{print $1}')"
if [[ "${got}" != "${want}" ]]; then
    echo "CHECKSUM MISMATCH for ${TPZ}" >&2
    echo "  expected ${want}" >&2
    echo "  got      ${got}" >&2
    exit 5
fi
echo "==> sha512 ok" >&2
# The archive holds a single top-level folder "templates/".
mkdir -p "${tmp}/x"
for f in "${WANT_FILES[@]}"; do
    unzip -q -o -j "${tmp}/${TPZ}" "templates/${f}" -d "${tmp}/x"
done
install -m 0755 "${tmp}/x/linux_release.x86_64" "${DEST}/linux_release.x86_64"
install -m 0755 "${tmp}/x/linux_debug.x86_64" "${DEST}/linux_debug.x86_64"
install -m 0644 "${tmp}/x/version.txt" "${DEST}/version.txt"
echo "${want}  ${TPZ}" > "${DEST}/.sha512.ok"
echo "${DEST}"
