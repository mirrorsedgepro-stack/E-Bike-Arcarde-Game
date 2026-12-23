# Top-level native build: physics core (+ its tests), optional feedback lib,
# and the Godot 4.8 GDExtension `ebike` that binds them.
#
#   cmake -S native -B build/template_release -DCMAKE_BUILD_TYPE=Release
#   cmake --build build/template_release -j
#
# Prefer scripts/build.sh, which drives this for both library variants.
cmake_minimum_required(VERSION 3.22)
project(ebike_native LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)   # static libs end up inside libebike.so
if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()

option(EBIKE_BUILD_GDEXTENSION "Build the Godot GDExtension (fetches godot-cpp)" ON)
option(EBIKE_BUILD_TESTS "Build native/tests (headless core verification)" ON)
set(EBIKE_GODOTCPP_REF "10.0.1-stable" CACHE STRING
    "godot-cpp git ref. godot-cpp >= 10 is versioned independently of Godot; the Godot API level is chosen with GODOTCPP_API_VERSION.")
set(EBIKE_GODOT_API_VERSION "4.8" CACHE STRING "Godot API version the extension targets")

include(CTest)   # defines BUILD_TESTING and calls enable_testing()

# ---------------------------------------------------------------- core ------
# EBIKE_CORE_DIR exists so the binding can be built against a stand-in core
# (same api.hpp) while developing; leave it alone for real builds.
set(EBIKE_CORE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/core" CACHE PATH "Directory providing the ebike_core target")
add_subdirectory("${EBIKE_CORE_DIR}" core)
if(NOT TARGET ebike_core)
    message(FATAL_ERROR "native/core did not define the `ebike_core` target")
endif()

# ------------------------------------------------------------ feedback ------
# Pure C++ haptics/audio DSP, owned by another module. Optional.
if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/feedback/CMakeLists.txt")
    if(NOT TARGET ebike_feedback)
        add_subdirectory(feedback)
    endif()
endif()

# --------------------------------------------------------------- tests ------
# native/tests may already have been pulled in by core/ or feedback/.
if(EBIKE_BUILD_TESTS AND BUILD_TESTING
   AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/tests/CMakeLists.txt")
    get_property(_core_subdirs DIRECTORY "${EBIKE_CORE_DIR}" PROPERTY SUBDIRECTORIES)
    list(FIND _core_subdirs "${CMAKE_CURRENT_SOURCE_DIR}/tests" _tests_in_core)
    if(_tests_in_core EQUAL -1)
        add_subdirectory(tests)
    endif()
endif()

# --------------------------------------------------------- gdextension ------
if(EBIKE_BUILD_GDEXTENSION)
    include(FetchContent)

    # template_release: no DEBUG_ENABLED checks, used by exported games.
    # template_debug  : what the editor and `godot --path game` load.
    set(GODOTCPP_TARGET "template_release" CACHE STRING "template_debug|template_release|editor")
    set(GODOTCPP_API_VERSION "${EBIKE_GODOT_API_VERSION}" CACHE STRING "" FORCE)
    set(GODOTCPP_SYSTEM_HEADERS ON CACHE BOOL "" FORCE)   # keep our warnings readable
    set(GODOTCPP_ENABLE_TESTING OFF CACHE BOOL "" FORCE)

    FetchContent_Declare(godot-cpp
        GIT_REPOSITORY https://github.com/godotengine/godot-cpp.git
        GIT_TAG        ${EBIKE_GODOTCPP_REF}
        GIT_SHALLOW    TRUE
        EXCLUDE_FROM_ALL)
    FetchContent_MakeAvailable(godot-cpp)

    # CONFIGURE_DEPENDS: sources added later by other modules are picked up
    # on the next build without re-running cmake by hand.
    file(GLOB_RECURSE EBIKE_GDEXT_SOURCES CONFIGURE_DEPENDS
        "${CMAKE_CURRENT_SOURCE_DIR}/gdextension/*.cpp")
    file(GLOB_RECURSE EBIKE_GDEXT_HEADERS CONFIGURE_DEPENDS
        "${CMAKE_CURRENT_SOURCE_DIR}/gdextension/*.h"
        "${CMAKE_CURRENT_SOURCE_DIR}/gdextension/*.hpp")

    add_library(ebike SHARED ${EBIKE_GDEXT_SOURCES} ${EBIKE_GDEXT_HEADERS})
    target_include_directories(ebike PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/gdextension")
    target_link_libraries(ebike PRIVATE ebike_core godot::cpp)
    if(TARGET ebike_feedback)
        target_link_libraries(ebike PRIVATE ebike_feedback)
        target_compile_definitions(ebike PRIVATE EBIKE_HAS_FEEDBACK=1)
    endif()
    target_compile_options(ebike PRIVATE -Wall -Wextra -Wno-unused-parameter)
    target_link_options(ebike PRIVATE -Wl,--no-undefined)

    # game/bin/libebike.linux.<template_release|template_debug>.x86_64.so
    set(EBIKE_BIN_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../game/bin")
    set_target_properties(ebike PROPERTIES
        CXX_VISIBILITY_PRESET hidden
        VISIBILITY_INLINES_HIDDEN ON
        PREFIX "lib"
        OUTPUT_NAME "ebike.linux.${GODOTCPP_TARGET}.x86_64"
        LIBRARY_OUTPUT_DIRECTORY "${EBIKE_BIN_DIR}"
        RUNTIME_OUTPUT_DIRECTORY "${EBIKE_BIN_DIR}")
endif()
