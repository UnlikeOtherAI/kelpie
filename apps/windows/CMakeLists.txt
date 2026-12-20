cmake_minimum_required(VERSION 3.16)
project(kelpie_windows VERSION 0.2.22 LANGUAGES CXX RC)
include(CTest)

set(KELPIE_WINDOWS_VERSION "${PROJECT_VERSION}")
set(KELPIE_RC "${CMAKE_CURRENT_BINARY_DIR}/kelpie.rc")
configure_file(resources/kelpie.rc.in "${KELPIE_RC}" @ONLY)

add_subdirectory(../../core/windows kelpie-browser)

if(HAS_CEF OR CEF_ROOT)
  add_library(kelpie SHARED src/main.cpp src/standalone_entry.cpp src/release_updates.cpp "${KELPIE_RC}")
else()
  add_executable(kelpie WIN32 src/main.cpp src/standalone_entry.cpp src/release_updates.cpp "${KELPIE_RC}")
  if(MSVC)
    target_link_options(kelpie PRIVATE "/MANIFEST:NO")
  endif()
endif()

target_link_libraries(kelpie PRIVATE Kelpie::Browser)
target_link_libraries(kelpie PRIVATE winhttp comctl32)
if(MSVC AND (HAS_CEF OR CEF_ROOT))
  # CEF subprocesses (renderer, GPU, network, storage) load kelpie.dll and exit
  # inside CefExecuteProcess without touching Win32 UI/network/crypto DLLs.
  # Delay-loading these DLLs keeps them out of every subprocess working set.
  target_link_libraries(kelpie PRIVATE delayimp)
  target_link_options(kelpie PRIVATE
    "/DELAYLOAD:gdiplus.dll"
    "/DELAYLOAD:winhttp.dll"
    "/DELAYLOAD:comctl32.dll"
    "/DELAYLOAD:dwmapi.dll"
    "/DELAYLOAD:uxtheme.dll"
    "/DELAYLOAD:msimg32.dll"
    "/DELAYLOAD:shell32.dll"
    "/DELAYLOAD:ole32.dll"
    "/DELAYLOAD:iphlpapi.dll"
    "/DELAYLOAD:dnsapi.dll"
    "/DELAYLOAD:crypt32.dll"
  )
endif()
target_compile_definitions(kelpie PRIVATE KELPIE_APP_VERSION="${PROJECT_VERSION}")

configure_file("../updates/install-windows.ps1" "${CMAKE_BINARY_DIR}/install-update.ps1" COPYONLY)
target_compile_features(kelpie PRIVATE cxx_std_20)
target_include_directories(kelpie PRIVATE ../../core/windows/resources)
set_target_properties(kelpie PROPERTIES
  OUTPUT_NAME "kelpie"
  PREFIX ""
  RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}"
  LIBRARY_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}"
  MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>"
)

if(HAS_CEF OR CEF_ROOT)
  kelpie_stage_browser_runtime(kelpie)
endif()

# Opt-in native embedding fixture; it is excluded from standalone releases.
option(KELPIE_BUILD_EMBEDDING_HOST "Build the native parent-window SDK fixture" OFF)
if(KELPIE_BUILD_EMBEDDING_HOST AND CEF_ROOT)
  add_library(kelpie_embed_host SHARED test/embedding_host.cpp "${KELPIE_RC}")
  target_link_libraries(kelpie_embed_host PRIVATE Kelpie::Browser)
  if(MSVC)
    target_link_libraries(kelpie_embed_host PRIVATE delayimp)
    target_link_options(kelpie_embed_host PRIVATE
      "/DELAYLOAD:gdiplus.dll"
      "/DELAYLOAD:winhttp.dll"
      "/DELAYLOAD:comctl32.dll"
      "/DELAYLOAD:dwmapi.dll"
      "/DELAYLOAD:uxtheme.dll"
      "/DELAYLOAD:msimg32.dll"
      "/DELAYLOAD:shell32.dll"
      "/DELAYLOAD:ole32.dll"
      "/DELAYLOAD:iphlpapi.dll"
      "/DELAYLOAD:dnsapi.dll"
      "/DELAYLOAD:crypt32.dll"
    )
  endif()
  target_compile_features(kelpie_embed_host PRIVATE cxx_std_20)
  target_include_directories(kelpie_embed_host PRIVATE ../../core/windows/resources)
  set_target_properties(kelpie_embed_host PROPERTIES
    PREFIX ""
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}"
    LIBRARY_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}"
    MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>"
  )
  kelpie_stage_browser_runtime(kelpie_embed_host)
endif()

# Keep multi-config generators beside the shared runtime staging directory,
# matching the single-config release build and package manifest.
foreach(host IN ITEMS kelpie kelpie_embed_host)
  if(TARGET ${host})
    foreach(configuration IN ITEMS DEBUG RELEASE RELWITHDEBINFO MINSIZEREL)
      set_property(TARGET ${host} PROPERTY RUNTIME_OUTPUT_DIRECTORY_${configuration} "${CMAKE_BINARY_DIR}")
    endforeach()
  endif()
endforeach()
