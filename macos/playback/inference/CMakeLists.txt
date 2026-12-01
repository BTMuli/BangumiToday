cmake_minimum_required(VERSION 3.25)

if(NOT APPLE)
  message(FATAL_ERROR "The AnimeJaNai macOS bridge requires Apple frameworks")
endif()

set(CMAKE_OSX_DEPLOYMENT_TARGET "15.0" CACHE STRING "Bridge deployment target")
if(CMAKE_OSX_DEPLOYMENT_TARGET VERSION_LESS "15.0")
  message(FATAL_ERROR "BangumiToday requires macOS 15.0 or later")
endif()
project(bt_animejanai LANGUAGES CXX OBJCXX)

add_library(bt_animejanai SHARED aji_macos.mm)
target_compile_features(bt_animejanai PRIVATE cxx_std_17)
target_compile_options(bt_animejanai PRIVATE
  -fobjc-arc -fobjc-arc-exceptions -Wall -Wextra -Werror
  -Werror=unguarded-availability)
target_include_directories(bt_animejanai PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}")
target_link_libraries(bt_animejanai PRIVATE
  "-framework Foundation" "-framework CoreML" "-framework CoreVideo"
  "-framework Metal" "-framework IOSurface")
set_target_properties(bt_animejanai PROPERTIES
  CXX_VISIBILITY_PRESET hidden
  OBJCXX_VISIBILITY_PRESET hidden
  VISIBILITY_INLINES_HIDDEN YES
  OSX_ARCHITECTURES arm64
  INSTALL_NAME_DIR "@rpath"
  MACOSX_RPATH YES)

install(TARGETS bt_animejanai LIBRARY DESTINATION lib)
install(FILES aji_macos.h DESTINATION include)
