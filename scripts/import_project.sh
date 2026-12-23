#!/usr/bin/env bash
# import_project.sh — one-time (and re-runnable) headless import of game/.
#
# Creates game/.godot (git-ignored): script class cache, imported resources and
# the list of GDExtensions to load. Needed after a fresh clone or after
# deleting game/.godot, before `godot --path game` can run the testbed.
#
# Godot 4.8 quirk handled here: when the editor *discovers* a new .gdextension
# during its first scan it loads the library late and then crashes on exit
# (reproduced with an empty Node subclass, so it is not our code). Listing the
# extension in .godot/extension_list.cfg up front makes Godot load it at
# startup like on every later run, and the import exits cleanly.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
GODOT="${GODOT:-}"
if [[ -z "${GODOT}" ]]; then
    if [[ -x "${ROOT}/tools/godot" ]]; then GODOT="${ROOT}/tools/godot"
    elif command -v godot >/dev/null 2>&1; then GODOT="$(command -v godot)"
    else
        echo "import_project: no Godot binary (tools/godot, PATH or \$GODOT)" >&2
        exit 127
    fi
fi

if [[ ! -f "${ROOT}/game/.godot/extension_list.cfg" ]]; then
    mkdir -p "${ROOT}/game/.godot"
    echo "res://ebike.gdextension" > "${ROOT}/game/.godot/extension_list.cfg"
fi

# The import needs nothing from the player's folders and must not leave engine
# logs in the game's user:// folder.
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"
echo "==> import game/ with ${GODOT}"
timeout 300 "${GODOT}" --headless --path "${ROOT}/game" --import >/dev/null
