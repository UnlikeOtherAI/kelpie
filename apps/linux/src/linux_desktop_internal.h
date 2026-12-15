#pragma once
#include "linux_app.h"
#include "device_info_linux.h"
#include "profile_session.h"
#include "account_service.h"
#include "connect_client.h"
#include "connect_executor.h"
#include "linux_inference.h"
#include "kelpie/desktop_app.h"
#include "kelpie/desktop_http_server.h"
#include "kelpie/desktop_router.h"
#include "kelpie/desktop_sync.h"
#include "kelpie/sync_cookie_store.h"
#include "avahi_sync_discovery.h"
#include <atomic>
#include <mutex>
#include <deque>
#include <future>

namespace kelpie::linuxapp {
struct LinuxApp::Impl final : DeviceInfoProvider {
  AppConfig config;
  int argc; char** argv;
  ProfileSession profile;
  DeviceInfoLinux device;
  mutable DesktopApp desktop;
  account::AccountService account;
  std::unique_ptr<LinuxInference> inference;
  struct OpeningTab {
    std::future<BrowserControlResult> result;
    std::function<void()> on_open;
  };
  std::deque<OpeningTab> opening;
  std::unique_ptr<connect::Client> connection;
  // Peer-to-peer cookie sync (linux_cookie_sync.cpp); destroyed service
  // first. The mutex covers the pointers for status reads from HTTP workers.
  mutable std::mutex cookie_sync_mutex;
  std::unique_ptr<AvahiSyncDiscovery> sync_discovery;
  std::unique_ptr<SyncCookieStore> sync_cookies;
  std::unique_ptr<DesktopCookieSync> cookie_sync;
  std::atomic<bool> running{true}, closing{false}, fullscreen{false}, desired_fullscreen{false};
  std::atomic<int> requested_width{0},requested_height{0};
  std::atomic<bool> started{false};
  bool isolate_new_tabs=false;
  std::atomic<int> view_width{1},view_height{1};
  mutable std::mutex state_mutex;
  std::string home,toast,last_session,last_bookmarks,last_history;
  std::chrono::steady_clock::time_point last_save{};
  Impl(AppConfig settings,int count,char** args);
  nlohmann::json GetDeviceInfo() const override;
  StringMap GetMdnsMetadata() const override { return {}; }
  void LoadSession(DesktopEngine::Config& engine);
  void Save();
  void StartCookieSync();
  void StopCookieSync();
  nlohmann::json CookieSyncStatus() const;
};
std::string ReadProfile(const std::filesystem::path& path);
}  // namespace kelpie::linuxapp
