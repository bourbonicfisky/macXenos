add_library(xenia-apu-coreaudio STATIC)
xe_platform_sources(xenia-apu-coreaudio ${CMAKE_CURRENT_SOURCE_DIR})
# Explicit: filename ends with _test so xe_platform_sources skips it.
target_sources(xenia-apu-coreaudio PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}/coreaudio_speaker_test.h
  ${CMAKE_CURRENT_SOURCE_DIR}/coreaudio_speaker_test.cc
)
target_include_directories(xenia-apu-coreaudio PRIVATE
  ${PROJECT_SOURCE_DIR}/third_party/FFmpeg
  ${PROJECT_SOURCE_DIR}/third_party/ffmpeg-xenia
)
target_link_libraries(xenia-apu-coreaudio PUBLIC
  xenia-apu
  xenia-apu-nop
  xenia-apu-sdl
  xenia-base
  libavcodec
  libavutil
)
target_link_libraries(xenia-apu-coreaudio PRIVATE
  "-framework CoreAudio"
  "-framework AudioToolbox"
  "-framework CoreFoundation"
)
xe_target_defaults(xenia-apu-coreaudio)

if(XENIA_BUILD_TESTS)
  add_subdirectory(testing)
endif()
