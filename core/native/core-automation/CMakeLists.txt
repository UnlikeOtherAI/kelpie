add_library(kelpie_core_automation STATIC
  src/automation_c_api.cpp
  src/browser_compatibility.cpp
  src/compatibility_overrides.cpp
  src/compatibility_probe.cpp
  src/handler_context.cpp
  src/response_helpers.cpp
)

target_include_directories(kelpie_core_automation
  PUBLIC
    ${CMAKE_CURRENT_SOURCE_DIR}/include
)

target_link_libraries(kelpie_core_automation
  PUBLIC
    kelpie_core_protocol
    nlohmann_json::nlohmann_json
)

if(WIN32)
  target_link_libraries(kelpie_core_automation PRIVATE ws2_32)
endif()

if(BUILD_TESTING)
  add_subdirectory(tests)
endif()
