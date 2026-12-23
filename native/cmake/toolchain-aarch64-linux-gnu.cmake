# CMake toolchain file: cross-compile for 64-bit ARM Linux (aarch64) from an
# x86_64 Linux host with the GNU cross toolchain.
#
#   Arch / CachyOS:   sudo pacman -S aarch64-linux-gnu-gcc      (pulls binutils + glibc)
#   Debian / Ubuntu:  sudo apt install g++-aarch64-linux-gnu
#
#   cmake -S native -B build/aarch64 \
#         -DCMAKE_TOOLCHAIN_FILE=native/cmake/toolchain-aarch64-linux-gnu.cmake ...
#   (deploy/build-aarch64.sh does this, see there.)
#
# Variables (cache or environment):
#   EBIKE_CROSS_PREFIX   tool prefix, default "aarch64-linux-gnu-"
#   EBIKE_SYSROOT        optional sysroot (e.g. a copy of the target's / with
#                        /usr/include and /usr/lib). Not needed for the
#                        extension itself: it only depends on libc/libstdc++/
#                        libm/pthread, which the cross toolchain ships.
#   EBIKE_ARM_CPU        optional -mcpu value: cortex-a76 (Pi 5 / RK3588 big
#                        cores), cortex-a72 (Pi 4), ... Default: generic
#                        armv8-a so one binary runs on every ARM64 SBC.
#   EBIKE_STATIC_CXX_RUNTIME  ON (default): link libstdc++/libgcc statically so the
#                        library does not depend on the target's libstdc++
#                        being as new as the cross compiler's.

set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR aarch64)

# Toolchain files are re-read by try_compile() projects, where cache variables
# of the main project are not visible: pass ours through.
list(APPEND CMAKE_TRY_COMPILE_PLATFORM_VARIABLES
     EBIKE_CROSS_PREFIX EBIKE_SYSROOT EBIKE_ARM_CPU EBIKE_STATIC_CXX_RUNTIME)

if(NOT DEFINED EBIKE_CROSS_PREFIX)
    if(DEFINED ENV{EBIKE_CROSS_PREFIX})
        set(EBIKE_CROSS_PREFIX "$ENV{EBIKE_CROSS_PREFIX}")
    else()
        set(EBIKE_CROSS_PREFIX "aarch64-linux-gnu-")
    endif()
endif()
if(NOT DEFINED EBIKE_SYSROOT AND DEFINED ENV{EBIKE_SYSROOT})
    set(EBIKE_SYSROOT "$ENV{EBIKE_SYSROOT}")
endif()
if(NOT DEFINED EBIKE_ARM_CPU AND DEFINED ENV{EBIKE_ARM_CPU})
    set(EBIKE_ARM_CPU "$ENV{EBIKE_ARM_CPU}")
endif()
if(NOT DEFINED EBIKE_STATIC_CXX_RUNTIME)
    set(EBIKE_STATIC_CXX_RUNTIME ON)
endif()

set(CMAKE_C_COMPILER   "${EBIKE_CROSS_PREFIX}gcc")
set(CMAKE_CXX_COMPILER "${EBIKE_CROSS_PREFIX}g++")
set(CMAKE_AR           "${EBIKE_CROSS_PREFIX}ar"      CACHE FILEPATH "")
set(CMAKE_RANLIB       "${EBIKE_CROSS_PREFIX}ranlib"  CACHE FILEPATH "")
set(CMAKE_STRIP        "${EBIKE_CROSS_PREFIX}strip"   CACHE FILEPATH "")

if(EBIKE_SYSROOT)
    set(CMAKE_SYSROOT "${EBIKE_SYSROOT}")
    set(CMAKE_FIND_ROOT_PATH "${EBIKE_SYSROOT}")
endif()

# Host programs (python for godot-cpp's binding generator, git) come from the
# build machine; headers, libraries and packages only from the target side.
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)

if(EBIKE_ARM_CPU)
    set(_ebike_arch_flags "-mcpu=${EBIKE_ARM_CPU}")
else()
    set(_ebike_arch_flags "-march=armv8-a")
endif()
# The physics core relies on IEEE semantics and determinism between the x86_64
# clients and the ARM64 server: no -ffast-math, and no FMA contraction that
# x86-64 baseline builds would not perform either.
set(CMAKE_C_FLAGS_INIT   "${_ebike_arch_flags} -ffp-contract=off")
set(CMAKE_CXX_FLAGS_INIT "${_ebike_arch_flags} -ffp-contract=off")
if(EBIKE_STATIC_CXX_RUNTIME)
    set(CMAKE_SHARED_LINKER_FLAGS_INIT "-static-libstdc++ -static-libgcc")
    set(CMAKE_EXE_LINKER_FLAGS_INIT    "-static-libstdc++ -static-libgcc")
endif()

# Run cross-built tests through qemu-user when it is installed
# (pacman -S qemu-user / apt install qemu-user): ctest then works on the host.
find_program(EBIKE_QEMU_AARCH64 NAMES qemu-aarch64 qemu-aarch64-static)
if(EBIKE_QEMU_AARCH64)
    if(EBIKE_SYSROOT)
        set(CMAKE_CROSSCOMPILING_EMULATOR "${EBIKE_QEMU_AARCH64};-L;${EBIKE_SYSROOT}")
    else()
        set(CMAKE_CROSSCOMPILING_EMULATOR "${EBIKE_QEMU_AARCH64};-L;/usr/aarch64-linux-gnu")
    endif()
endif()
