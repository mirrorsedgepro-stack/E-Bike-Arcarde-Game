#!/usr/bin/env bash
# make_scratch_project.sh <dir> — copy of the Godot project (scripts + built
# extension, no assets, no import cache) for verifying model imports without
# touching game/. Re-run to refresh the scripts; assets/ and .godot/ are kept.
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
DEST="$(realpath -m "${1:?usage: make_scratch_project.sh <dir>}")"
mkdir -p "$DEST/assets/models"
rsync -a --delete --exclude '/.godot/' --exclude '/assets/' --exclude '*.import' "$ROOT/game/" "$DEST/"
echo "scratch project: $DEST"
