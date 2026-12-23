#!/usr/bin/env bash
# fetch-godot.sh — download the official Godot engine binary for a server
# architecture from the GitHub release and verify its SHA-512.
#
#   deploy/fetch-godot.sh arm64            # → build/godot/Godot_v4.8-stable_linux.arm64
#   deploy/fetch-godot.sh x86_64
#   deploy/fetch-godot.sh aarch64 --dest=/some/dir --dry-run
#
# The binary is the standard (editor) build: it runs projects and packs
# headless (`--headless`), which is all the dedicated server needs; no export
# templates are involved. ~70 MB download. Re-running is a no-op when the
# verified binary is already there.
#
# Integrity: the zip's SHA-512 is compared with SHA512-SUMS.txt of the same
# release, fetched over HTTPS from github.com. That detects corruption and a
# swapped asset; it is not an independent signature.
#
# Environment: GODOT_VERSION (default 4.8-stable), GODOT_RELEASE_URL (mirror base).
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${GODOT_VERSION:-4.8-stable}"
BASE="${GODOT_RELEASE_URL:-https://github.com/godotengine/godot/releases/download/${VERSION}}"
DEST="${ROOT}/build/godot"
ARCH=""
DRY=0
for arg in "$@"; do
    case "${arg}" in
        arm64|aarch64) ARCH="arm64" ;;
        x86_64|amd64) ARCH="x86_64" ;;
        --dest=*) DEST="${arg#*=}" ;;
        --dry-run) DRY=1 ;;
        -h|--help) sed -n '2,19p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown argument: ${arg}" >&2; exit 2 ;;
    esac
done
[[ -n "${ARCH}" ]] || { echo "usage: $0 arm64|x86_64 [--dest=DIR] [--dry-run]" >&2; exit 2; }

NAME="Godot_v${VERSION}_linux.${ARCH}"
ZIP="${NAME}.zip"
BIN="${DEST}/${NAME}"

if [[ -x "${BIN}" && -f "${BIN}.sha512.ok" ]]; then
    echo "${BIN}"
    exit 0
fi
if [[ ${DRY} -eq 1 ]]; then
    echo "[dry-run] download ${BASE}/SHA512-SUMS.txt" >&2
    echo "[dry-run] download ${BASE}/${ZIP}  →  ${DEST}/${ZIP}" >&2
    echo "[dry-run] verify sha512, unzip to ${BIN}" >&2
    echo "${BIN}"
    exit 0
fi
for tool in curl sha512sum unzip; do
    command -v "${tool}" >/dev/null 2>&1 || { echo "missing tool: ${tool}" >&2; exit 3; }
done

mkdir -p "${DEST}"
tmp="$(mktemp -d "${DEST}/.fetch.XXXXXX")"
trap 'rm -rf "${tmp}"' EXIT
echo "==> ${BASE}/SHA512-SUMS.txt" >&2
curl -fsSL --retry 3 -o "${tmp}/SHA512-SUMS.txt" "${BASE}/SHA512-SUMS.txt"
want="$(awk -v f="${ZIP}" '$2 == f {print $1}' "${tmp}/SHA512-SUMS.txt")"
[[ ${#want} -eq 128 ]] || { echo "no SHA-512 for ${ZIP} in SHA512-SUMS.txt (wrong version/arch?)" >&2; exit 4; }
echo "==> ${BASE}/${ZIP}" >&2
curl -fL --retry 3 --progress-bar -o "${tmp}/${ZIP}" "${BASE}/${ZIP}"
got="$(sha512sum "${tmp}/${ZIP}" | awk '{print $1}')"
if [[ "${got}" != "${want}" ]]; then
    echo "CHECKSUM MISMATCH for ${ZIP}" >&2
    echo "  expected ${want}" >&2
    echo "  got      ${got}" >&2
    exit 5
fi
echo "==> sha512 ok" >&2
unzip -q -o "${tmp}/${ZIP}" "${NAME}" -d "${tmp}/x"
install -m 0755 "${tmp}/x/${NAME}" "${BIN}"
echo "${want}  ${ZIP}" > "${BIN}.sha512.ok"
echo "${BIN}"
