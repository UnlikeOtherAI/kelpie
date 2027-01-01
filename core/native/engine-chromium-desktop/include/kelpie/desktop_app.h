#pragma once

#include <filesystem>
#include <functional>
#include <memory>
#include <string>

#include <nlohmann/json.hpp>

#include "kelpie/constants.h"
#include "kelpie/bookmark_store.h"
#include "kelpie/history_store.h"
#include "kelpie/network_traffic_store.h"
#include "kelpie/desktop_engine.h"
#include "kelpie/platform.h"

namespace kelpie {

class DesktopHttpServer;
class DesktopMdns;
class DesktopMcpServer;
class DesktopRouter;
class McpRegistry;

class DeviceInfoProvider {
 public:
  virtual ~DeviceInfoProvider() = default;

  virtual nlohmann::json GetDeviceInfo() const = 0;
  virtual StringMap GetMdnsMetadata() const = 0;
};

class DesktopApp {
 public:
  struct Config {
    Platform platform = Platform::kLinux;
    std::string engine_name = "chromium";
    int port = kDefaultPort;
    std::string app_name = "kelpie-desktop";
    std::string app_version = "0.0.1";
    bool start_stdio_mcp = false;
    std::string bind_host = "::";
    bool approval_available = false;
    std::string control_token;
    std::string device_id;
    std::function<BrowserControlResult(bool enabled)> set_native_fullscreen;
    std::function<BrowserControlResult(bool* enabled)> get_native_fullscreen;
    std::function<BrowserControlResult()> request_shutdown;
    std::function<BrowserControlResult(std::string url)> set_home;
    std::function<BrowserControlResult(std::string* url)> get_home;
    std::function<BrowserControlResult(std::string message)> show_native_toast;
    // Browser-wide viewport operations. Windows supplies these callbacks from
    // its owner thread; the shared fallback is for non-Windows test shells.
    std::function<nlohmann::json()> viewport_supplier;
    std::function<bool(int width, int height)> resize_viewport;
    std::function<bool()> reset_viewport;
    // Optional account-aware favorites; callbacks must be thread-safe.
    std::function<nlohmann::json(const std::string&, const nlohmann::json&)> bookmark_action;
    std::function<std::string()> bookmarks_supplier;
    // get-cookie-sync-status: the shell's DesktopCookieSync::Status. Without
    // it the method reports {supported:false, reason:"unavailable"}.
    std::function<nlohmann::json()> cookie_sync_status;
    std::function<nlohmann::json(bool refresh)> capture_compatibility;
    // Directory for the start page's site screenshots and favicons, normally
    // inside the profile. Empty keeps them in memory for this session only.
    std::filesystem::path site_previews_path;
    // Optional existing profile file with additive CSS-pixel tap offsets.
    std::filesystem::path tap_calibration_path;
    DesktopEngine::Config engine;
    DesktopMdns* mdns = nullptr;
    DeviceInfoProvider* device_info_provider = nullptr;
    // Shell-specific services register before HTTP/MCP can dispatch requests.
    std::function<void(DesktopRouter&)> register_handlers;
  };

  DesktopApp();
  ~DesktopApp();

  bool Start(const Config& config);
  // Nonblocking shutdown admission gate. Call IsShutdownReady from the native
  // owner loop before Stop so CEF work and admitted HTTP requests can drain.
  void BeginShutdown();
  bool IsShutdownReady() const;
  bool Stop();
  void Tick();
  // Native settings use the same lease and command path as HTTP. The caller
  // keeps pumping CEF until IsShutdownReady, including while the browser opens.
  bool ChangeCompatibility(const TabLease& tab, bool enabled, bool refresh);

  bool is_running() const;
  const std::string& last_error() const;

  DesktopEngine& engine();
  DesktopRouter& router();
  DesktopHttpServer& http_server();
  DesktopMcpServer& mcp_server();
  McpRegistry& mcp_registry();
  // Native shells share these instances with HTTP/MCP handlers.
  BookmarkStore& bookmark_store();
  HistoryStore& history_store();
  NetworkTrafficStore& network_store();

 private:
  class Impl;
  std::unique_ptr<Impl> impl_;
};

}  // namespace kelpie
