#!/usr/bin/env bash
# test_headless.sh — the quick Godot-side integration check, without a display.
#
#   scripts/test_headless.sh            # the "core" suites, one after another, logs printed
#   scripts/test_headless.sh --ci       # same; nothing in the core set needs git-ignored assets or a GPU
#   scripts/test_headless.sh --jobs=4   # in parallel
#
# Core suites (scripts/tests.manifest, tag `core`): the headless ride (loads
# the testbed with bike, HUD, camera and VFX director, rides ~20 simulated
# seconds on scripted inputs and checks the binding), VFX logic, stunt
# scoring / logic / rides, progression, rider logic / ride, the three garage
# tests and the demo reel check.
#
# Fails on a failed assertion, a non-zero exit, a missing pass marker OR any
# ERROR / SCRIPT ERROR line printed by the engine.
# Needs the debug extension: scripts/build.sh (or scripts/build.sh debug).
#
# Everything else (world, traffic, pedestrians, police, net, python, ctest):
# scripts/test_all.sh.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
ARGS=(--tag=core --jobs=1 --verbose)
for arg in "$@"; do
    case "${arg}" in
        --jobs=*) ARGS=(--tag=core "${arg}" --verbose) ;;
        --ci) ARGS+=(--ci) ;;
        -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown argument: ${arg}" >&2; exit 2 ;;
    esac
done
exec "${ROOT}/scripts/test_all.sh" "${ARGS[@]}"
