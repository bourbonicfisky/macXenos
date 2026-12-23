xe_test_suite(xenia-app-tests ${CMAKE_CURRENT_SOURCE_DIR}
  LINKS fmt xenia-base xenia-ui xenia-vfs
)
target_sources(xenia-app-tests PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}/../achievement_view.cc
  ${CMAKE_CURRENT_SOURCE_DIR}/../game_art.cc
  ${CMAKE_CURRENT_SOURCE_DIR}/../game_library.cc
  ${CMAKE_CURRENT_SOURCE_DIR}/../theme_cache.cc
  ${CMAKE_CURRENT_SOURCE_DIR}/../installed_content.cc
  ${CMAKE_CURRENT_SOURCE_DIR}/../storage_migration_mac.cc
  ${CMAKE_CURRENT_SOURCE_DIR}/../host_cache_version.cc
  ${CMAKE_CURRENT_SOURCE_DIR}/../dashboard_sounds_mac.mm
  ${CMAKE_CURRENT_SOURCE_DIR}/dashboard_sounds_test.mm
)
