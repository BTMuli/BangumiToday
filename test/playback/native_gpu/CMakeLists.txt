cmake_minimum_required(VERSION 3.24)
project(playback_gpu_regression LANGUAGES CXX)
if(NOT WIN32)
  message(FATAL_ERROR "These non-UI native checks require Windows")
endif()
get_filename_component(REPO_ROOT "../../.." ABSOLUTE)
add_executable(playback_gpu_regression
  gpu_regression.cc
  "${REPO_ROOT}/windows/playback/inference/frame_contract.cc"
  "${REPO_ROOT}/windows/playback/inference/frame_budget.cc")
target_compile_features(playback_gpu_regression PRIVATE cxx_std_17)
target_compile_definitions(playback_gpu_regression PRIVATE
  NOMINMAX WIN32_LEAN_AND_MEAN)
target_compile_options(playback_gpu_regression PRIVATE /W4 /WX /EHsc /utf-8)
target_include_directories(playback_gpu_regression PRIVATE
  "${REPO_ROOT}/windows/playback")
target_link_libraries(playback_gpu_regression PRIVATE d3d11 d3d12 dxgi)
enable_testing()
add_executable(video_export_regression video_export_regression.cc)
target_compile_features(video_export_regression PRIVATE cxx_std_17)
target_compile_definitions(video_export_regression PRIVATE
  NOMINMAX WIN32_LEAN_AND_MEAN)
target_compile_options(video_export_regression PRIVATE /W4 /WX /EHsc /utf-8)
target_include_directories(video_export_regression PRIVATE
  "${REPO_ROOT}/windows/playback")
add_test(NAME video_export_regression COMMAND video_export_regression)
set_tests_properties(video_export_regression PROPERTIES TIMEOUT 10)

add_executable(warm_cache_regression warm_cache_regression.cc)
target_compile_features(warm_cache_regression PRIVATE cxx_std_17)
target_compile_options(warm_cache_regression PRIVATE /W4 /WX /EHsc /utf-8)
target_include_directories(warm_cache_regression PRIVATE
  "${REPO_ROOT}/windows/playback")
add_test(NAME warm_cache_regression COMMAND warm_cache_regression)
set_tests_properties(warm_cache_regression PROPERTIES TIMEOUT 15)

add_executable(stats_writer_regression stats_writer_regression.cc)
target_compile_features(stats_writer_regression PRIVATE cxx_std_17)
target_compile_definitions(stats_writer_regression PRIVATE
  NOMINMAX WIN32_LEAN_AND_MEAN)
target_compile_options(stats_writer_regression PRIVATE /W4 /WX /EHsc /utf-8)
target_include_directories(stats_writer_regression PRIVATE
  "${REPO_ROOT}/windows/playback")
add_test(NAME stats_writer_regression COMMAND stats_writer_regression)
set_tests_properties(stats_writer_regression PROPERTIES TIMEOUT 15)

add_test(NAME playback_gpu_regression COMMAND playback_gpu_regression)
set_tests_properties(playback_gpu_regression PROPERTIES TIMEOUT 30)

add_executable(frame_scheduler_regression frame_scheduler_regression.cc)
target_compile_features(frame_scheduler_regression PRIVATE cxx_std_17)
target_compile_definitions(frame_scheduler_regression PRIVATE
  NOMINMAX WIN32_LEAN_AND_MEAN)
target_compile_options(frame_scheduler_regression PRIVATE /W4 /WX /EHsc /utf-8)
target_include_directories(frame_scheduler_regression PRIVATE
  "${REPO_ROOT}/windows/playback")
add_test(NAME frame_scheduler_regression COMMAND frame_scheduler_regression)
set_tests_properties(frame_scheduler_regression PROPERTIES TIMEOUT 10)

set(ANGLE_ROOT "${REPO_ROOT}/build/windows/x64/ANGLE" CACHE PATH "ANGLE SDK")
set(RENDERER_HEADERS "${REPO_ROOT}/build/windows/x64/bangumi_playback_renderer"
  CACHE PATH "Prepared renderer headers")
if(EXISTS "${ANGLE_ROOT}/lib/libEGL.dll.lib" AND
   EXISTS "${RENDERER_HEADERS}/utils.h")
  foreach(target angle_surface_regression angle_surface_legacy_regression)
    add_executable(${target} angle_surface_regression.cc
      "${REPO_ROOT}/windows/playback/angle_surface_manager.cc")
    target_compile_features(${target} PRIVATE cxx_std_17)
    target_compile_definitions(${target} PRIVATE
      NOMINMAX WIN32_LEAN_AND_MEAN)
    target_compile_options(${target} PRIVATE /W4 /WX /EHsc /utf-8
      "/FI${CMAKE_CURRENT_SOURCE_DIR}/angle_test_support.h")
    target_include_directories(${target} PRIVATE
      "${REPO_ROOT}/windows/playback" "${ANGLE_ROOT}/include" "${RENDERER_HEADERS}")
    target_link_libraries(${target} PRIVATE d3d11 d3d12 dxgi
      "${ANGLE_ROOT}/lib/libEGL.dll.lib" "${ANGLE_ROOT}/lib/libGLESv2.dll.lib")
    if(target STREQUAL "angle_surface_legacy_regression")
      target_compile_definitions(${target} PRIVATE ANGLE_TEST_DISABLE_DEVICE_CREATION)
    endif()
    add_test(NAME ${target} COMMAND ${target})
    set_tests_properties(${target} PROPERTIES
      WORKING_DIRECTORY "${ANGLE_ROOT}" TIMEOUT 45)
  endforeach()
endif()

# No UI or libmpv dependency: checks the new immutable direct-target contract.
add_executable(d3d11_surface_regression d3d11_surface_regression.cc)
target_compile_features(d3d11_surface_regression PRIVATE cxx_std_17)
target_compile_definitions(d3d11_surface_regression PRIVATE
  NOMINMAX WIN32_LEAN_AND_MEAN)
target_compile_options(d3d11_surface_regression PRIVATE /W4 /WX /EHsc /utf-8)
target_include_directories(d3d11_surface_regression PRIVATE
  "${REPO_ROOT}/windows/playback")
target_link_libraries(d3d11_surface_regression PRIVATE d3d11 dxgi)
add_test(NAME d3d11_surface_regression COMMAND d3d11_surface_regression)
set_tests_properties(d3d11_surface_regression PROPERTIES TIMEOUT 20)

# Opt-in non-UI feasibility check against the exact installed libmpv. It uses
# generated color frames, not playback UI, hardware decoding or AI inference.
set(MPV_HEADERS "${REPO_ROOT}/build/windows/x64/libmpv-ajan-20261111/include/mpv"
  CACHE PATH "Pinned libmpv headers")
if(EXISTS "${MPV_HEADERS}/render.h")
  add_executable(mpv_d3d11_regression EXCLUDE_FROM_ALL mpv_d3d11_regression.cc)
  target_compile_features(mpv_d3d11_regression PRIVATE cxx_std_17)
  target_compile_definitions(mpv_d3d11_regression PRIVATE
    NOMINMAX WIN32_LEAN_AND_MEAN)
  target_compile_options(mpv_d3d11_regression PRIVATE /W4 /WX /EHsc /utf-8
    /wd4191)
  target_include_directories(mpv_d3d11_regression PRIVATE
    "${REPO_ROOT}/windows/playback" "${MPV_HEADERS}")
  target_link_libraries(mpv_d3d11_regression PRIVATE d3d11 dxgi)
endif()
