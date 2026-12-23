# Wrapper project used by deploy/build-aarch64.sh.
#
# native/CMakeLists.txt hard-codes the extension's file name
# (libebike.linux.<target>.x86_64.so) and its output directory (game/bin).
# Instead of patching that file, this wrapper adds native/ as a subdirectory
# and then overrides the two properties on the `ebike` target, so an ARM64
# build can never overwrite the x86_64 libraries. (If native/CMakeLists.txt
# gains an architecture variable later — see deploy/README.md §4.3 — this
# wrapper keeps working and simply sets the same values again.)
cmake_minimum_required(VERSION 3.22)
project(ebike_server_native LANGUAGES C CXX)

set(EBIKE_ARCH "arm64" CACHE STRING "Godot architecture suffix of the built library (arm64, x86_64, ...)")
set(EBIKE_OUT_DIR "${CMAKE_CURRENT_LIST_DIR}/../../game/bin" CACHE PATH "Where lib<name>.so is written")

# The server never plays audio or drives haptics: do not look for SDL3.
set(EBIKE_FEEDBACK_SDL3 OFF CACHE BOOL "" FORCE)
set(EBIKE_FEEDBACK_TOOLS OFF CACHE BOOL "" FORCE)

add_subdirectory("${CMAKE_CURRENT_LIST_DIR}/../../native" native)

if(NOT TARGET ebike)
    message(FATAL_ERROR "native/ did not define the `ebike` target (EBIKE_BUILD_GDEXTENSION=OFF?)")
endif()
set_target_properties(ebike PROPERTIES
    OUTPUT_NAME "ebike.linux.${GODOTCPP_TARGET}.${EBIKE_ARCH}"
    LIBRARY_OUTPUT_DIRECTORY "${EBIKE_OUT_DIR}"
    RUNTIME_OUTPUT_DIRECTORY "${EBIKE_OUT_DIR}")
message(STATUS "ebike extension -> ${EBIKE_OUT_DIR}/libebike.linux.${GODOTCPP_TARGET}.${EBIKE_ARCH}.so")
