# ebike_core — engine-independent two-wheel physics core (static lib).
#
# Standalone:  cmake -S native/core -B build/core -DCMAKE_BUILD_TYPE=Release
#              cmake --build build/core -j && ctest --test-dir build/core --output-on-failure
# Embedded:    add_subdirectory(core) from native/CMakeLists.txt
cmake_minimum_required(VERSION 3.22)
project(ebike_core LANGUAGES CXX)

if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
    set(EBIKE_CORE_TOPLEVEL ON)
    if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
        set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
    endif()
else()
    set(EBIKE_CORE_TOPLEVEL OFF)
endif()
option(EBIKE_CORE_TESTS "Build the headless ebike_core_tests executable" ${EBIKE_CORE_TOPLEVEL})

add_library(ebike_core STATIC
    src/bike_sim.cpp
    src/powertrain.cpp
    src/presets.cpp
    src/surfaces.cpp)
target_include_directories(ebike_core PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include")
target_compile_features(ebike_core PUBLIC cxx_std_20)
set_target_properties(ebike_core PROPERTIES
    CXX_EXTENSIONS OFF
    POSITION_INDEPENDENT_CODE ON)
# Determinism: -O2, strict IEEE (no -ffast-math), no FP contraction so results
# do not depend on whether the compiler fuses multiply-adds.
target_compile_options(ebike_core PRIVATE -O2 -fPIC -fno-fast-math -ffp-contract=off -Wall -Wextra)

if(EBIKE_CORE_TESTS)
    include(CTest)
    if(NOT TARGET ebike_core_tests)
        add_subdirectory("${CMAKE_CURRENT_SOURCE_DIR}/../tests" "${CMAKE_CURRENT_BINARY_DIR}/tests")
    endif()
endif()
