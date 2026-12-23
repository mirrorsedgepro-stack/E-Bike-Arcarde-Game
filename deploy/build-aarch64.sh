#!/usr/bin/env bash
# build-aarch64.sh — cross-compile the C++ GDExtension (physics core + Godot
# binding) for Linux ARM64 from an x86_64 Linux dev machine.
#
#   deploy/build-aarch64.sh                 # template_release + template_debug
#   deploy/build-aarch64.sh release|debug   # one variant
#   deploy/build-aarch64.sh --check         # only report whether the toolchain is usable
#   deploy/build-aarch64.sh --native        # run ON the ARM64 machine: its own gcc + cmake,
#                                           # no cross toolchain (deploy.sh --build-on-host)
#   deploy/build-aarch64.sh --host-test     # same build plumbing with the HOST compiler,
#                                           # output to build/aarch64-hosttest (no cross
#                                           # toolchain needed; proves the wrapper works)
#
# Output: game/bin/libebike.linux.template_{release,debug}.arm64.so
# (the x86_64 libraries next to them are not touched), then add to
# game/ebike.gdextension under [libraries]:
#     linux.debug.arm64   = "res://bin/libebike.linux.template_debug.arm64.so"
#     linux.release.arm64 = "res://bin/libebike.linux.template_release.arm64.so"
#
# Toolchain:
#     Arch / CachyOS:  sudo pacman -S aarch64-linux-gnu-gcc
#     Debian / Ubuntu: sudo apt install g++-aarch64-linux-gnu
#
# Environment:
#   JOBS                 parallel jobs (default: nproc)
#   EBIKE_CROSS_PREFIX   default aarch64-linux-gnu-
#   EBIKE_SYSROOT        optional target sysroot
#   EBIKE_ARM_CPU        optional -mcpu (cortex-a76 for Pi 5); default generic armv8-a
#   GODOT_CPP_SRC        existing godot-cpp checkout to reuse (default: the one
#                        scripts/build.sh already fetched under build/, if any;
#                        otherwise CMake clones it — needs network once)
#   CMAKE_ARGS           extra configure arguments
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
JOBS="${JOBS:-$(nproc)}"
PREFIX="${EBIKE_CROSS_PREFIX:-aarch64-linux-gnu-}"
TOOLCHAIN="${ROOT}/native/cmake/toolchain-aarch64-linux-gnu.cmake"
MODE="all"
HOST_TEST=0
NATIVE=0
CHECK_ONLY=0

for arg in "$@"; do
    case "${arg}" in
        release|debug|all) MODE="${arg}" ;;
        --host-test) HOST_TEST=1 ;;
        --native) NATIVE=1 ;;
        --check) CHECK_ONLY=1 ;;
        -h|--help) sed -n '2,34p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown argument: ${arg}" >&2; exit 2 ;;
    esac
done

check_toolchain() {
    local ok=0 tool
    for tool in gcc g++ ar; do
        if ! command -v "${PREFIX}${tool}" >/dev/null 2>&1; then
            echo "missing: ${PREFIX}${tool}" >&2
            ok=1
        fi
    done
    if [[ ${ok} -ne 0 ]]; then
        cat >&2 <<MSG

The aarch64 cross toolchain is not installed. Install it with
    Arch / CachyOS:  sudo pacman -S aarch64-linux-gnu-gcc
    Debian / Ubuntu: sudo apt install g++-aarch64-linux-gnu
or build natively on the ARM64 machine instead: scripts/build.sh works there
unchanged once native/CMakeLists.txt names the library by architecture
(deploy/README.md §4.3), or use deploy/build-aarch64.sh --host-test on it.
MSG
        return 1
    fi
    echo "toolchain: $("${PREFIX}g++" --version | head -1)"
    command -v qemu-aarch64 >/dev/null 2>&1 && echo "qemu-aarch64 found: cross-built tests can run under emulation"
    return 0
}

if [[ ${CHECK_ONLY} -eq 1 ]]; then
    check_toolchain; exit $?
fi
if [[ ${NATIVE} -eq 1 ]]; then
    # Building ON the ARM64 machine with its own gcc/cmake: no cross toolchain.
    case "$(uname -m)" in
        aarch64|arm64) ;;
        *) echo "--native is for running on the ARM64 machine itself; this is $(uname -m)" >&2; exit 3 ;;
    esac
    for tool in cmake g++ make python3 git; do
        command -v "${tool}" >/dev/null 2>&1 || { echo "missing on this machine: ${tool}" >&2; exit 3; }
    done
    echo "native build: $(g++ --version | head -1)"
elif [[ ${HOST_TEST} -eq 0 ]]; then
    check_toolchain || exit 3
fi

# Reuse a godot-cpp checkout if one exists (saves a ~100 MB clone).
if [[ -z "${GODOT_CPP_SRC:-}" ]]; then
    for cand in "${ROOT}/build/template_release/_deps/godot-cpp-src" "${ROOT}/build/template_debug/_deps/godot-cpp-src"; do
        if [[ -f "${cand}/CMakeLists.txt" ]]; then GODOT_CPP_SRC="${cand}"; break; fi
    done
fi

build_variant() {   # $1 = template_release | template_debug
    local variant="$1" dir arch out
    local -a cfg
    if [[ ${HOST_TEST} -eq 1 ]]; then
        dir="${ROOT}/build/aarch64-hosttest/${variant}"
        arch="hosttest"
        out="${ROOT}/build/aarch64-hosttest/bin"
        cfg=()
    elif [[ ${NATIVE} -eq 1 ]]; then
        dir="${ROOT}/build/aarch64-native/${variant}"
        arch="arm64"
        out="${EBIKE_OUT_DIR:-${ROOT}/game/bin}"
        cfg=()
        [[ -n "${EBIKE_ARM_CPU:-}" ]] && cfg+=(-DCMAKE_CXX_FLAGS="-mcpu=${EBIKE_ARM_CPU} -ffp-contract=off" -DCMAKE_C_FLAGS="-mcpu=${EBIKE_ARM_CPU} -ffp-contract=off")
        [[ -z "${EBIKE_ARM_CPU:-}" ]] && cfg+=(-DCMAKE_CXX_FLAGS="-ffp-contract=off" -DCMAKE_C_FLAGS="-ffp-contract=off")
    else
        dir="${ROOT}/build/aarch64/${variant}"
        arch="arm64"
        out="${EBIKE_OUT_DIR:-${ROOT}/game/bin}"
        cfg=(-DCMAKE_TOOLCHAIN_FILE="${TOOLCHAIN}")
    fi
    if [[ -n "${GODOT_CPP_SRC:-}" ]]; then
        cfg+=(-DFETCHCONTENT_SOURCE_DIR_GODOT-CPP="${GODOT_CPP_SRC}")
    fi
    echo "==> configure ${variant} (${arch})"
    # shellcheck disable=SC2086
    cmake -S "${ROOT}/deploy/aarch64" -B "${dir}" -G "Unix Makefiles" \
        -DCMAKE_BUILD_TYPE=Release \
        -DGODOTCPP_TARGET="${variant}" \
        -DEBIKE_ARCH="${arch}" -DEBIKE_OUT_DIR="${out}" \
        -DEBIKE_BUILD_TESTS=OFF -DBUILD_TESTING=OFF \
        "${cfg[@]}" ${CMAKE_ARGS:-}
    echo "==> build ${variant} (-j${JOBS})"
    cmake --build "${dir}" --target ebike -j"${JOBS}"
    local lib="${out}/libebike.linux.${variant}.${arch}.so"
    [[ -f "${lib}" ]] || { echo "expected output missing: ${lib}" >&2; exit 4; }
    echo "==> built ${lib}"
    file "${lib}" 2>/dev/null || true
    if [[ ${HOST_TEST} -eq 0 && ${NATIVE} -eq 0 ]]; then
        # Must be an AArch64 ELF and must not need anything beyond libc/libm.
        if command -v "${PREFIX}readelf" >/dev/null 2>&1; then
            grep -q "AArch64" <<< "$("${PREFIX}readelf" -h "${lib}")" || { echo "not an AArch64 binary: ${lib}" >&2; exit 5; }
            echo "    NEEDED: $("${PREFIX}readelf" -d "${lib}" | awk '/NEEDED/ {printf "%s ", $NF}')"
        fi
    fi
}

case "${MODE}" in
    release) build_variant template_release ;;
    debug)   build_variant template_debug ;;
    all)     build_variant template_release; build_variant template_debug ;;
esac
echo "done."
