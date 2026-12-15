#include <cstdlib>
#include <filesystem>
#if KELPIE_LINUX_HAS_GTK
#include <gio/gio.h>
#endif
#include <iostream>
#include <string>

#include "linux_app.h"
#include "standalone_instance.h"
#include "launch_arguments.h"

#if KELPIE_LINUX_HAS_CEF
#include "kelpie/cef_app_factory.h"
#include "include/base/cef_compiler_specific.h"
#include "include/cef_app.h"
#endif

namespace {

std::string DefaultProfileDir() {
  const char* home = std::getenv("HOME");
  return std::string(home == nullptr ? "" : home) + "/.config/kelpie";
}

bool ParseInt(const char* value, int* output) {
  if (value == nullptr || output == nullptr) {
    return false;
  }
  char* end = nullptr;
  const long parsed = std::strtol(value, &end, 10);
  if (end == value || *end != '\0') {
    return false;
  }
  *output = static_cast<int>(parsed);
  return true;
}

void PrintHelp() {
  std::cout
      << "kelpie-linux [options] [URI]\n"
      << "  --headless\n"
      << "  --port PORT\n"
      << "  --profile-dir DIR\n"
      << "  --url URL\n"
      << "  --width WIDTH\n"
      << "  --height HEIGHT\n";
}

}  // namespace

#if KELPIE_LINUX_HAS_CEF
// CEF changes the stack guard in forked children. Every frame enclosing
// CefExecuteProcess must allow that change, including the application's main.
NO_STACK_PROTECTOR
#endif
int main(int argc, char* argv[]) {
  kelpie::linuxapp::AppConfig config;
  config.restart_arguments = kelpie::linuxapp::CaptureLaunchArguments(argc, argv);
#if KELPIE_LINUX_HAS_CEF
  CefMainArgs main_args(argc, argv);
  CefRefPtr<CefApp> cef_app = kelpie::CreateDesktopCefApp();
  const int subprocess_code = CefExecuteProcess(main_args, cef_app, nullptr);
  if (subprocess_code >= 0) {
    return subprocess_code;
  }
#endif

  config.port = 8420;
  config.profile_dir = DefaultProfileDir();
  config.width = 1920;
  config.height = 1080;

  for (int index = 1; index < argc; ++index) {
    const std::string arg = argv[index];
    if (arg == "--headless") {
      config.headless = true;
    } else if (arg == "--mcp-stdio") {
      config.mcp_stdio = true;
    } else if (arg == "--readiness-file" && index + 1 < argc) {
      config.readiness_path = argv[++index];
    } else if (arg == "--port" && index + 1 < argc) {
      if (!ParseInt(argv[++index], &config.port)) {
        std::cerr << "Invalid --port value\n";
        return 1;
      }
    } else if (arg == "--profile-dir" && index + 1 < argc) {
      config.profile_dir = argv[++index];
      config.default_profile = false;
    } else if (arg == "--url" && index + 1 < argc) {
      config.url = argv[++index];
    } else if (arg == "--width" && index + 1 < argc) {
      if (!ParseInt(argv[++index], &config.width)) {
        std::cerr << "Invalid --width value\n";
        return 1;
      }
    } else if (arg == "--height" && index + 1 < argc) {
      if (!ParseInt(argv[++index], &config.height)) {
        std::cerr << "Invalid --height value\n";
        return 1;
      }
    } else if (config.desktop_uri.empty() && kelpie::linuxapp::DesktopUri(arg)) {
      config.desktop_uri = arg;
    } else if (arg == "--help") {
      PrintHelp();
      return 0;
    } else {
      std::cerr << "Unknown argument: " << arg << '\n';
      PrintHelp();
      return 1;
    }
  }

  try {
    config.profile_dir = std::filesystem::absolute(config.profile_dir).lexically_normal().string();
    kelpie::linuxapp::StandaloneInstance instance;
    if (instance.error() != 0) {
#if KELPIE_LINUX_HAS_GTK
      // Only a normal desktop launch may target the session's default window.
      // Explicit profiles, ports and automation launches retain the ownership error.
      if (instance.error() == EADDRINUSE && (argc == 1 || (argc == 2 && !config.desktop_uri.empty()))) {
        auto* peer = g_application_new("com.unlikeotherai.kelpie", G_APPLICATION_HANDLES_OPEN);
        if (g_application_register(peer, nullptr, nullptr) && g_application_get_is_remote(peer)) {
          if (config.desktop_uri.empty()) g_application_activate(peer);
          else {
            auto* file = g_file_new_for_uri(config.desktop_uri.c_str());
            g_application_open(peer, &file, 1, "");
            g_object_unref(file);
          }
          g_dbus_connection_flush_sync(g_application_get_dbus_connection(peer), nullptr, nullptr);
          g_object_unref(peer);
          return 0;
        }
        g_object_unref(peer);
      }
#endif
      std::cerr << (instance.error() == EADDRINUSE ? "Kelpie is already running on this computer"
                                                : "Cannot acquire Kelpie application ownership") << '\n';
      return instance.error() == EADDRINUSE ? 183 : 1;
    }
    kelpie::linuxapp::LinuxApp app(config, argc, argv);
    return app.Run();
  } catch (const std::exception& error) {
    std::cerr << error.what() << '\n'; return 1;
  }
}
