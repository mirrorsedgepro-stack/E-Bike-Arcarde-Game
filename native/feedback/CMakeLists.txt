# native/feedback — controller haptics + procedural audio (pure C++20, no Godot).
#
#   add_subdirectory(feedback)                      # from native/CMakeLists.txt
#   cmake -S native/feedback -B build/feedback      # standalone
#
# Target:  ebike_feedback (static, PIC)      alias ebike::feedback
# Options: EBIKE_FEEDBACK_SDL3   (OFF)  experimental SDL3 impulse-trigger backend
#          EBIKE_FEEDBACK_TESTS  (ON)   ebike_feedback_tests (+ CTest registration)
#          EBIKE_FEEDBACK_TOOLS  (ON)   ebike_audio_demo
cmake_minimum_required(VERSION 3.20)
project(ebike_feedback LANGUAGES CXX)

option(EBIKE_FEEDBACK_SDL3  "Build the experimental SDL3 trigger-rumble backend" OFF)
option(EBIKE_FEEDBACK_TESTS "Build ebike_feedback_tests" ON)
option(EBIKE_FEEDBACK_TOOLS "Build ebike_audio_demo" ON)

if(PROJECT_IS_TOP_LEVEL AND NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
  set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()

# api.hpp (header-only use: PODs + enums; we never link the core library)
set(EBIKE_CORE_INCLUDE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../core/include"
    CACHE PATH "Directory containing ebike/api.hpp")
if(NOT EXISTS "${EBIKE_CORE_INCLUDE_DIR}/ebike/api.hpp")
  message(FATAL_ERROR "ebike/api.hpp not found in ${EBIKE_CORE_INCLUDE_DIR}")
endif()

find_package(Threads REQUIRED)

add_library(ebike_feedback STATIC
  src/surface_feel.cpp
  src/haptics_mixer.cpp
  src/dualsense_report.cpp
  src/dualsense_device.cpp
  src/sdl3_trigger_rumble.cpp
  src/audio_synth.cpp
)
add_library(ebike::feedback ALIAS ebike_feedback)
target_compile_features(ebike_feedback PUBLIC cxx_std_20)
set_target_properties(ebike_feedback PROPERTIES
  POSITION_INDEPENDENT_CODE ON
  CXX_EXTENSIONS OFF
)
target_include_directories(ebike_feedback PUBLIC
  "${CMAKE_CURRENT_SOURCE_DIR}/include"
  "${EBIKE_CORE_INCLUDE_DIR}"
)
target_link_libraries(ebike_feedback PUBLIC Threads::Threads)
if(CMAKE_CXX_COMPILER_ID MATCHES "GNU|Clang")
  target_compile_options(ebike_feedback PRIVATE -Wall -Wextra -Wpedantic)
endif()

if(EBIKE_FEEDBACK_SDL3)
  find_package(SDL3 REQUIRED CONFIG)
  target_compile_definitions(ebike_feedback PRIVATE EBIKE_FEEDBACK_SDL3=1)
  target_link_libraries(ebike_feedback PRIVATE SDL3::SDL3)
endif()

if(EBIKE_FEEDBACK_TOOLS)
  add_executable(ebike_audio_demo tools/audio_demo.cpp)
  target_link_libraries(ebike_audio_demo PRIVATE ebike_feedback)
  target_compile_definitions(ebike_audio_demo PRIVATE
    EBIKE_DEMO_DEFAULT_WAV="${CMAKE_CURRENT_BINARY_DIR}/ebike_audio_demo.wav")
endif()

if(EBIKE_FEEDBACK_TESTS)
  if(PROJECT_IS_TOP_LEVEL)
    enable_testing()
  endif()
  add_executable(ebike_feedback_tests tests/feedback_tests.cpp)
  target_link_libraries(ebike_feedback_tests PRIVATE ebike_feedback)
  # asserts must stay active in Release
  target_compile_options(ebike_feedback_tests PRIVATE -UNDEBUG)
  add_test(NAME ebike_feedback_tests COMMAND ebike_feedback_tests)
endif()
