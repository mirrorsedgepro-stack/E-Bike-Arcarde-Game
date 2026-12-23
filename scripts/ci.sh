#!/usr/bin/env bash
# ci.sh — the steps of .github/workflows/ci.yml, runnable on any machine.
#
#   scripts/ci.sh native       configure + build the native core/feedback libraries, run ctest
#   scripts/ci.sh godot        download the official Godot headless-capable binary (SHA-512 verified)
#   scripts/ci.sh extension    build the debug GDExtension (fetches godot-cpp) and import the project
#   scripts/ci.sh tests        scripts/test_all.sh --ci  (headless suites that need no assets / GPU)
#   scripts/ci.sh python       python unit tests
#   scripts/ci.sh lint         shellcheck, workflow YAML rules, docs/ATTRIBUTION.md up to date
#   scripts/ci.sh all          everything above, in that order
#   scripts/ci.sh local [DIR]  copy the work tree WITHOUT git-ignored files into DIR (default: a
#                              temp dir) and run `all` there — what a fresh clone on CI would see
#
# No secrets, no network access except the two public downloads (Godot from
# its GitHub release, godot-cpp by CMake FetchContent).
#
# Environment: JOBS (default nproc), GODOT (skip the download and use this
# binary), CI_GODOT_DIR (where `godot` puts the binary, default build/godot),
# CMAKE_ARGS (e.g. -DCMAKE_CXX_COMPILER_LAUNCHER=ccache).
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
JOBS="${JOBS:-$(nproc)}"
NATIVE_DIR="${ROOT}/build/ci-native"
GODOT_DIR="${CI_GODOT_DIR:-${ROOT}/build/godot}"

godot_bin() {
    if [[ -n "${GODOT:-}" ]]; then echo "${GODOT}"; return; fi
    "${ROOT}/deploy/fetch-godot.sh" x86_64 --dest="${GODOT_DIR}" | tail -n 1
}

step_native() {
    echo "::group::native core + ctest"
    # shellcheck disable=SC2086
    cmake -S "${ROOT}/native" -B "${NATIVE_DIR}" -G "Unix Makefiles" -DCMAKE_BUILD_TYPE=Release \
        -DEBIKE_BUILD_GDEXTENSION=OFF -DEBIKE_BUILD_TESTS=ON -DBUILD_TESTING=ON ${CMAKE_ARGS:-}
    cmake --build "${NATIVE_DIR}" -j"${JOBS}"
    ctest --test-dir "${NATIVE_DIR}" --output-on-failure -j"${JOBS}"
    echo "::endgroup::"
}

step_godot() {
    echo "::group::godot binary"
    local bin
    bin="$(godot_bin)"
    "${bin}" --version
    echo "godot: ${bin}"
    echo "::endgroup::"
}

step_extension() {
    echo "::group::gdextension (debug) + import"
    GODOT="$(godot_bin)" JOBS="${JOBS}" "${ROOT}/scripts/build.sh" debug
    echo "::endgroup::"
}

step_tests() {
    # ctest, the linters and the python unit tests have their own steps (and CI jobs; the python
    # job is the one with numpy / Pillow / shapely installed).
    GODOT="$(godot_bin)" "${ROOT}/scripts/test_all.sh" --ci --skip-tag=lint --skip-tag=native --skip-tag=python
}

step_python() {
    echo "::group::python unit tests"
    (cd "${ROOT}" && python3 -m unittest discover -s scripts/assets/tests)
    echo "::endgroup::"
}

step_lint() {
    echo "::group::lint"
    "${ROOT}/scripts/lint.sh"
    python3 "${ROOT}/scripts/check_workflows.py"
    python3 "${ROOT}/scripts/assets/gen_attribution.py" --check
    echo "::endgroup::"
}

step_local() {
    local dest="${1:-}"
    [[ -n "${dest}" ]] || dest="$(mktemp -d "${TMPDIR:-/tmp}/ebike-ci.XXXXXX")"
    mkdir -p "${dest}"
    [[ -z "$(ls -A "${dest}")" ]] || { echo "ci local: ${dest} is not empty" >&2; exit 2; }
    echo "==> clean copy (tracked + new files, nothing git-ignored) in ${dest}"
    (cd "${ROOT}" && git ls-files -z --cached --others --exclude-standard) \
        | (cd "${ROOT}" && while IFS= read -r -d '' f; do if [[ -e "${f}" ]]; then printf '%s\0' "${f}"; fi; done) \
        | (cd "${ROOT}" && tar --null -T - -cf -) | tar -xf - -C "${dest}"
    # Same guarantees a clone gives: no assets, no build products, no engine binary.
    for leak in "3d models" raw_data assets_cache build game/.godot game/addons tools/godot; do
        [[ ! -e "${dest}/${leak}" ]] || { echo "ci local: ${leak} leaked into the clean copy" >&2; exit 2; }
    done
    if compgen -G "${dest}/game/bin/*.so" >/dev/null; then echo "ci local: a built library leaked" >&2; exit 2; fi
    ( cd "${dest}" && env -u GODOT CI_GODOT_DIR="${CI_GODOT_DIR:-${dest}/build/godot}" scripts/ci.sh all )
    echo "==> ci local: OK (${dest})"
}

case "${1:-}" in
    native) step_native ;;
    godot) step_godot ;;
    extension) step_extension ;;
    tests) step_tests ;;
    python) step_python ;;
    lint) step_lint ;;
    all)
        # Like the separate CI jobs: one failing step does not hide the others.
        failed=()
        for step in lint python native godot extension tests; do
            # A separate process, so `set -e` stays in force inside the step.
            "${BASH_SOURCE[0]}" "${step}" || { failed+=("${step}"); echo "::endgroup::"; echo "ci: step ${step} FAILED" >&2; }
        done
        if [[ ${#failed[@]} -gt 0 ]]; then echo "ci: failed steps: ${failed[*]}" >&2; exit 1; fi
        echo "ci: all steps passed"
        ;;
    local) step_local "${2:-}" ;;
    -h|--help|"") sed -n '2,19p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; [[ -n "${1:-}" ]] || exit 2 ;;
    *) echo "unknown step: $1" >&2; exit 2 ;;
esac
