#!/usr/bin/env bash
# build.sh — configure + build the native code and the Godot extension.
#
#   scripts/build.sh              # release + debug extension, core tests, ctest
#   scripts/build.sh release      # only libebike.linux.template_release.x86_64.so
#   scripts/build.sh debug        # only libebike.linux.template_debug.x86_64.so
#   scripts/build.sh clean        # remove build/ and the built libraries
#
# Why two libraries: the Godot editor and `godot --path game` are debug
# builds of the engine and load the template_debug library; exported games
# load template_release. Both are compiled with -O3 (CMAKE_BUILD_TYPE=Release);
# the debug variant only keeps godot-cpp's argument/error checks.
#
# Environment: JOBS (default nproc), GODOT (engine binary, default tools/godot
# then `godot` from PATH), CMAKE_ARGS (extra configure arguments).
# Re-runnable: build trees live in build/<variant> and are reused.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
JOBS="${JOBS:-$(nproc)}"
MODE="${1:-all}"

build_variant() {   # $1 = template_release | template_debug, $2 = ON|OFF tests
    local variant="$1" tests="$2" dir="${ROOT}/build/$1"
    echo "==> configure ${variant}"
    # shellcheck disable=SC2086
    cmake -S "${ROOT}/native" -B "${dir}" -G "Unix Makefiles" \
        -DCMAKE_BUILD_TYPE=Release \
        -DGODOTCPP_TARGET="${variant}" \
        -DEBIKE_CORE_DIR="${ROOT}/native/core" \
        -DEBIKE_BUILD_TESTS="${tests}" -DBUILD_TESTING="${tests}" \
        ${CMAKE_ARGS:-}
    echo "==> build ${variant} (-j${JOBS})"
    cmake --build "${dir}" -j"${JOBS}"
}

# Tests run last so a failing test never leaves the extension unbuilt.
run_tests() {
    echo "==> ctest"
    ctest --test-dir "${ROOT}/build/template_release" --output-on-failure -j"${JOBS}"
}

import_project() {
    # Registers the extension and script classes in game/.godot (git-ignored).
    "${ROOT}/scripts/import_project.sh" || {
        rc=$?
        if [[ ${rc} -eq 127 ]]; then
            echo "==> godot not found; run scripts/import_project.sh once before the first launch"
        else
            echo "==> project import failed (exit ${rc})" >&2
            return "${rc}"
        fi
    }
}

TEST_STATUS=0
case "${MODE}" in
    all)
        build_variant template_release ON
        build_variant template_debug OFF
        import_project
        run_tests || TEST_STATUS=$?
        ;;
    release)
        build_variant template_release ON
        run_tests || TEST_STATUS=$?
        ;;
    debug)
        build_variant template_debug OFF
        import_project
        ;;
    clean)
        rm -rf "${ROOT}/build"
        rm -f "${ROOT}"/game/bin/libebike.linux.*.so
        echo "cleaned"
        exit 0
        ;;
    *) echo "usage: $0 [all|release|debug|clean]" >&2; exit 2 ;;
esac

ls -l "${ROOT}"/game/bin/libebike.linux.*.so
if [[ ${TEST_STATUS} -ne 0 ]]; then
    echo "==> built, but native tests FAILED (ctest exit ${TEST_STATUS})" >&2
    exit "${TEST_STATUS}"
fi
echo "==> done"
