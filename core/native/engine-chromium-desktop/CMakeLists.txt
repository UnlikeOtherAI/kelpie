include(FetchContent)
include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/EmbedResource.cmake")
find_package(Threads REQUIRED)

# The start page assets ship as editable .html/.css/.js/.png files and are turned
# into a byte array at configure time. Both build configurations embed them: the
# no-CEF stub cannot serve them, but its tests still assert the payload builder
# and the resource table.
set(KELPIE_START_PAGE_RESOURCES_CPP
  "${CMAKE_CURRENT_BINARY_DIR}/generated/start_page_resources.cpp")
set(KELPIE_START_PAGE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/resources/start_page")
file(MAKE_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/generated")
kelpie_embed_resources(
  OUTPUT "${KELPIE_START_PAGE_RESOURCES_CPP}"
  HEADER "kelpie/start_page.h"
  NAMESPACE "kelpie::start_page::resources"
  RESOURCES
    "kIndexHtml=${KELPIE_START_PAGE_DIR}/index.html"
    "kStartCss=${KELPIE_START_PAGE_DIR}/start.css"
    "kStartJs=${KELPIE_START_PAGE_DIR}/start.js"
    "kAppIconPng=${KELPIE_START_PAGE_DIR}/app-icon.png")

set(KELPIE_TAP_MARKER_CPP "${CMAKE_CURRENT_BINARY_DIR}/generated/tap_marker.cpp")
kelpie_embed_resources(
  OUTPUT "${KELPIE_TAP_MARKER_CPP}"
  HEADER "tap_marker_resource.h"
  NAMESPACE "kelpie"
  RESOURCES "kTapMarkerScript=${CMAKE_CURRENT_SOURCE_DIR}/../../../assets/tap-marker.js")

find_path(CPP_HTTPLIB_INCLUDE_DIR
  NAMES httplib.h
)

if(CPP_HTTPLIB_INCLUDE_DIR)
  add_library(httplib INTERFACE)
  target_include_directories(httplib INTERFACE "${CPP_HTTPLIB_INCLUDE_DIR}")
  add_library(httplib::httplib ALIAS httplib)
else()
  FetchContent_Declare(
    cpp_httplib
    URL https://github.com/yhirose/cpp-httplib/archive/refs/tags/v0.18.5.tar.gz
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE
  )
  FetchContent_MakeAvailable(cpp_httplib)
endif()

set(MOLOTOV_DESKTOP_ENGINE_SOURCES
  src/desktop_app.cpp
  src/desktop_bridge.cpp
  src/desktop_http_server.cpp
  src/desktop_mcp_server.cpp
  src/desktop_core_browser.cpp
  src/desktop_router.cpp
  src/cef_renderer.cpp
  src/handlers/navigation_handler.cpp
  src/handlers/navigation_wait.cpp
  src/handlers/interaction_handler.cpp
  src/handlers/interaction_tap.cpp
  "${KELPIE_TAP_MARKER_CPP}"
  src/handlers/dom_handler.cpp
  src/handlers/evaluate_handler.cpp
  src/handlers/screenshot_handler.cpp
  src/handlers/scroll_handler.cpp
  src/handlers/console_handler.cpp
  src/handlers/network_handler.cpp
  src/handlers/partition_handler.cpp
  src/handlers/device_handler.cpp
  src/handlers/bookmark_handler.cpp
  src/handlers/history_handler.cpp
  src/handlers/browser_mgmt_handler.cpp
  src/handlers/renderer_handler.cpp
  src/handlers/viewport_handler.cpp
  src/handlers/cookie_handler.cpp
  src/handlers/cookie_store_handler.cpp
  src/handlers/shell_handler.cpp
  src/handlers/dialog_handler.cpp
  src/handlers/certificate_handler.cpp
  src/handlers/inspection_handler.cpp
  src/certificate_warning.cpp
)

# The input and cookie planners are pure JSON-to-DevTools translation with no
# CEF dependency, so both configurations compile them and both run their tests.
list(APPEND MOLOTOV_DESKTOP_ENGINE_SOURCES
  src/desktop_input_planner.cpp
  src/desktop_cookie_planner.cpp
  src/desktop_cookie_store.cpp)

# The favicon registry, the start page payload builder and the site preview
# store, scaler and capture worker are pure data handling with no CEF
# dependency, so both configurations compile and test them.
list(APPEND MOLOTOV_DESKTOP_ENGINE_SOURCES
  src/favicon_registry.cpp
  src/start_page.cpp
  src/desktop_start_page.cpp
  src/site_preview_capture.cpp
  src/site_preview_image.cpp
  src/site_preview_store.cpp
  "${KELPIE_START_PAGE_RESOURCES_CPP}")

option(KELPIE_ENABLE_CHROMIUM_DESKTOP "Build the Chromium desktop engine with CEF" OFF)
set(CEF_ROOT "" CACHE PATH "Path to an extracted CEF SDK root")
set(KELPIE_CHROMIUM_DESKTOP_CEF_LIB "")
set(KELPIE_CHROMIUM_DESKTOP_CEF_WRAPPER "")
set(CEF_WRAPPER "" CACHE FILEPATH "Path to a built CEF libcef_dll_wrapper library")

if(KELPIE_ENABLE_CHROMIUM_DESKTOP)
  list(APPEND MOLOTOV_DESKTOP_ENGINE_SOURCES src/cef_app_factory.cpp)
  if(NOT CEF_ROOT)
    message(FATAL_ERROR "KELPIE_ENABLE_CHROMIUM_DESKTOP requires CEF_ROOT to point at a CEF SDK")
  endif()
  if(WIN32)
    if(CEF_WRAPPER AND EXISTS "${CEF_WRAPPER}")
      set(KELPIE_CHROMIUM_DESKTOP_CEF_WRAPPER "${CEF_WRAPPER}")
    endif()
    if(EXISTS "${CEF_ROOT}/Release/libcef.lib")
      set(KELPIE_CHROMIUM_DESKTOP_CEF_LIB "${CEF_ROOT}/Release/libcef.lib")
    endif()
  else()
    if(EXISTS "${CEF_ROOT}/build/libcef_dll_wrapper/libcef_dll_wrapper.a")
      set(KELPIE_CHROMIUM_DESKTOP_CEF_WRAPPER
          "${CEF_ROOT}/build/libcef_dll_wrapper/libcef_dll_wrapper.a")
    elseif(EXISTS "${CEF_ROOT}/build/libcef_dll_wrapper/Release/libcef_dll_wrapper.a")
      set(KELPIE_CHROMIUM_DESKTOP_CEF_WRAPPER
          "${CEF_ROOT}/build/libcef_dll_wrapper/Release/libcef_dll_wrapper.a")
    endif()
    if(EXISTS "${CEF_ROOT}/Release/libcef.so")
      set(KELPIE_CHROMIUM_DESKTOP_CEF_LIB "${CEF_ROOT}/Release/libcef.so")
    endif()
  endif()
  if(NOT KELPIE_CHROMIUM_DESKTOP_CEF_WRAPPER OR NOT KELPIE_CHROMIUM_DESKTOP_CEF_LIB)
    message(FATAL_ERROR "CEF desktop engine requires libcef and libcef_dll_wrapper")
  endif()
  set(inspector_dir "${CMAKE_CURRENT_SOURCE_DIR}/../../apple/shared/Resources/Snapshot3D")
  set(inspector_resources_cpp "${CMAKE_CURRENT_BINARY_DIR}/generated/desktop_inspector_resources.cpp")
  kelpie_embed_resources(
    OUTPUT "${inspector_resources_cpp}"
    HEADER "desktop_inspector_resources.h"
    NAMESPACE "kelpie::desktop_inspector"
    RESOURCES
      "kSetup=${inspector_dir}/enter-setup.js"
      "kCollect=${inspector_dir}/enter-collect.js"
      "kApply=${inspector_dir}/enter-apply.js"
      "kScene=${inspector_dir}/enter-scene.js"
      "kTree=${inspector_dir}/enter-tree.js"
      "kTools=${inspector_dir}/enter-tools.js"
      "kInput=${inspector_dir}/enter-input.js"
      "kExit=${inspector_dir}/exit.js")
  list(APPEND MOLOTOV_DESKTOP_ENGINE_SOURCES
    "${inspector_resources_cpp}"
    src/account_login_window.cpp
    src/desktop_engine.cpp
    src/desktop_engine_client.cpp
    src/desktop_engine_certificate.cpp
    src/desktop_engine_new_windows.cpp
    src/desktop_engine_downloads.cpp
    src/desktop_engine_cookie_store.cpp
    src/desktop_cookie_store_cef.cpp
    src/desktop_sync_cookie_store.cpp
    src/desktop_engine_events.cpp
    src/desktop_engine_control.cpp
    src/desktop_engine_control_support.cpp
    src/desktop_engine_lifecycle.cpp
    src/desktop_engine_input.cpp
    src/desktop_engine_inspector.cpp
    src/desktop_engine_page_control.cpp
    src/desktop_engine_partitions.cpp
    src/desktop_partition_registry.cpp
    src/desktop_devtools.cpp
    src/desktop_engine_favicon.cpp
    src/site_preview_codec_cef.cpp
    src/certificate_warning_scheme.cpp
    src/start_page_scheme.cpp)
else()
  list(APPEND MOLOTOV_DESKTOP_ENGINE_SOURCES src/desktop_engine_stub.cpp src/account_login_window_stub.cpp
    src/site_preview_codec_stub.cpp)
endif()

add_library(kelpie_engine_chromium_desktop STATIC
  ${MOLOTOV_DESKTOP_ENGINE_SOURCES}
)

# The cookie sync adapter implements desktop-sync's header-only SyncCookieStore
# interface; nothing from desktop-sync is linked here.
target_include_directories(kelpie_engine_chromium_desktop
  PUBLIC
    ${CMAKE_CURRENT_SOURCE_DIR}/include
    ${CMAKE_CURRENT_SOURCE_DIR}/../desktop-sync/include
  PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/src
)

target_compile_features(kelpie_engine_chromium_desktop PRIVATE cxx_std_20)

if(KELPIE_ENABLE_CHROMIUM_DESKTOP)
  target_compile_definitions(kelpie_engine_chromium_desktop PRIVATE NOMINMAX WIN32_LEAN_AND_MEAN)
  target_include_directories(kelpie_engine_chromium_desktop PRIVATE ${CEF_ROOT})
  if(KELPIE_CHROMIUM_DESKTOP_CEF_WRAPPER)
    target_link_libraries(kelpie_engine_chromium_desktop
      PUBLIC
        "${KELPIE_CHROMIUM_DESKTOP_CEF_WRAPPER}"
    )
  endif()
  if(KELPIE_CHROMIUM_DESKTOP_CEF_LIB)
    target_link_libraries(kelpie_engine_chromium_desktop
      PUBLIC
        "${KELPIE_CHROMIUM_DESKTOP_CEF_LIB}"
    )
  endif()
  if(NOT WIN32)
    target_link_libraries(kelpie_engine_chromium_desktop PUBLIC ${CMAKE_DL_LIBS})
  endif()
endif()

target_link_libraries(kelpie_engine_chromium_desktop
  PUBLIC
    kelpie_core_protocol
    kelpie_core_state
    kelpie_core_automation
    kelpie_core_mcp
    nlohmann_json::nlohmann_json
    httplib::httplib
    Threads::Threads
)

if(BUILD_TESTING)
  add_subdirectory(tests)
endif()
