#pragma once

#include <atomic>
#include <chrono>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <vector>

#include "include/cef_app.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "kelpie/desktop_engine.h"
#include "kelpie/favicon_registry.h"
#include "certificate_warning.h"
#include "desktop_devtools.h"
#include "desktop_partition_registry.h"
#include "document_version.h"

namespace kelpie {

// Internal sentinel, never seen by a caller: CreateTabOnUi reports a partition
// whose store is still loading, and DesktopEngine::CreateTab either retries
// past it or rewrites it into a real error.
inline constexpr const char* kPartitionNotReady = "PARTITION_NOT_READY";
inline constexpr const char* kTabDiscarding = "TAB_DISCARDING";

class DesktopCefClient;

class DesktopEngine::Impl : public std::enable_shared_from_this<DesktopEngine::Impl> {
 public:
  explicit Impl(CefRenderer* renderer);

  bool Initialize(const DesktopEngine::Config& next_config);
  bool Shutdown();
  void DoMessageLoopWork();
  std::string EvaluateJs(const std::string& script);

  DesktopEngine::ViewportState viewport;
  DesktopEngine::Config config;
  CefRenderer* renderer = nullptr;
  CefRefPtr<CefApp> app;
  struct Tab {
    std::string id;
    std::uint64_t generation = 1;
    std::string document_version=NextDocumentVersion();
    CefRefPtr<CefBrowser> browser;
    CefRefPtr<DesktopDevToolsSession> devtools;
    std::shared_ptr<const nlohmann::json> compatibility;
    struct Inspector {
      bool active = false;
      bool capturing = false;
      std::shared_ptr<DesktopDevToolsSession::Operation> pending;
    } inspector;
    DesktopDialogAdapter dialogs;
    std::string url = "about:blank";
    std::string pending_navigation_url;
    std::string last_committed_url;
    std::string title;
    std::optional<CertificateWarning> certificate_warning;
    // Caller-supplied label and storage binding. Both absent for an ordinary
    // tab in the default shared store.
    std::optional<std::string> name;
    std::optional<std::string> partition;
    bool persistent = true;
    bool loading = false;
    double load_progress = 0;
    bool can_go_back = false;
    bool can_go_forward = false;
    std::uint64_t navigation_requested = 0;
    std::uint64_t navigation_completed = 0;
    std::string navigation_error;
    // The icon URL currently being downloaded, so a repeated
    // OnFaviconURLChange for the same page does not re-request it.
    std::string favicon_url;
    // Immutable once set; replaced wholesale when a new icon arrives, so
    // TabSnapshot can share it without copying.
    std::shared_ptr<const std::string> favicon_png_base64;
    // The site `favicon_png_base64` belongs to. Compared on commit rather
    // than `url`, which Navigate sets before the new document commits.
    std::string favicon_host;
    // CEF retains the browser until OnBeforeClose. A close request must not
    // erase this owner early, otherwise cancellation and shutdown can leave a
    // live callback pointing at destroyed state.
    bool closing = false;
    bool is_popup = false;
    int opener_browser_id = 0;
    std::optional<std::string> opener_tab_id;
    // True while CloseBrowser(true) is hibernating this tab back to dormant
    // state rather than closing it permanently.
    bool discarding = false;
    bool media_access_active = false;
    bool media_probe_in_flight = false;
    bool restoring_from_dormancy = false;
    std::chrono::steady_clock::time_point last_active_at = std::chrono::steady_clock::now();
    std::optional<std::chrono::steady_clock::time_point> last_agent_activity_at;
    bool memory_purged = false;
    std::shared_ptr<TabChatSession> chat_session = std::make_shared<TabChatSession>();
  };

  CefRefPtr<CefClient> client;
  CefRefPtr<CefBrowser> browser;
  std::vector<Tab> tabs;
  std::uint64_t next_tab_id = 1;
  DesktopPartitionRegistry partitions;

  // Host-keyed favicons for every site visited this session. Outlives any one
  // tab, which is what the start page's Favourites and Recent lists need.
  FaviconRegistry favicons;
  CertificateTrustStore certificate_trust;
  std::map<std::string, CertificateWarning> certificate_warning_pages;

  DesktopEngine::JsonEventSink console_sink;
  DesktopEngine::JsonEventSink network_sink;
  DesktopEngine::NavigationSink navigation_sink;
  // Set from any thread, run on the UI thread (desktop_engine_cookie_store.cpp).
  std::mutex default_store_sink_mutex;
  std::function<void()> default_store_sink;
  void NotifyDefaultStoreLoad();

  bool initialized = false;
  std::atomic<bool> shutting_down = false;
  std::shared_ptr<std::atomic<std::size_t>> unknown_operations = std::make_shared<std::atomic<std::size_t>>(0);
  std::string last_error;
  bool loading = false;
  bool can_go_back = false;
  bool can_go_forward = false;
  std::string current_url = "about:blank";
  std::string current_title;
  OffscreenFrame frame;
  OffscreenFrame popup;
  CefRect popup_rect;
  unsigned input_modifiers = 0;
  bool page_focused = false;
  bool window_hidden = false;
  bool startup_memory_trimmed = false;
  std::chrono::steady_clock::time_point last_memory_maintenance = std::chrono::steady_clock::now();
  std::mutex mutex;

  Tab* FindTab(const TabLease& lease);
  Tab* FindTab(CefRefPtr<CefBrowser> browser);
  bool IsTabActive(const Tab& tab) const;
  bool HasActiveAgentLease(const Tab& tab, std::chrono::steady_clock::time_point now) const;
  void MarkAgentActivity(Tab& tab);
  void SetTabVisible(CefRefPtr<CefBrowser> target, bool visible);
  BrowserControlResult MaterializeTabOnUi(Tab& tab, bool visible, bool restore_url = true);
  BrowserControlResult EnsureTabMaterialized(TabLease lease, bool visible, Timeout timeout,
                                             bool wait_for_restore = true, bool restore_url = true);
  bool CanDiscardTab(const Tab& tab) const;
  void RunTabMemoryMaintenanceOnUi();
  // A tab's DevTools session, attached so its Network events reach network_sink.
  CefRefPtr<DesktopDevToolsSession> NewDevToolsSession(CefRefPtr<CefBrowser> browser, std::string tab_id);
  Tab* ActiveTab();
  void Update3DInspectors();
  void Exit3DInspector(Tab& tab);
  // Records a downloaded favicon against `page_host` in the registry, and on
  // the tab when it is still showing that site.
  void StoreFavicon(CefRefPtr<CefBrowser> browser, const std::string& page_host, std::string png_base64);
  TabSnapshot Snapshot(const Tab& tab) const;
  BrowserControlResult RunOnUi(std::function<BrowserControlResult()> operation, Timeout timeout);
  BrowserControlResult CreateTabOnUi(const NewTabRequest& request, TabSnapshot* snapshot,
                                     std::optional<std::string> restored_id = std::nullopt);
  // An empty `url` opens `kelpie://start`.
  BrowserControlResult CreateTabOnUi(const std::string& url, TabSnapshot* snapshot,
                                     std::optional<std::string> restored_id = std::nullopt) {
    NewTabRequest request;
    request.url = url;
    return CreateTabOnUi(request, snapshot, std::move(restored_id));
  }
  // Pumps the CEF loop until a partition's store has loaded. Only callable
  // from the UI thread outside a CEF callback -- startup, in practice.
  bool WaitForPartition(DesktopPartitionRegistry::Entry* entry);
  // Rebuilds every partition's tab count from the live tab list and drops
  // entries no tab is bound to any more. Counts are never carried forward
  // from a previous read, so a crashed or force-closed tab cannot inflate one.
  void RecountPartitions();
  void UpdateActiveState();
  void SetTabCertificateWarning(Tab& tab, CertificateWarning warning);
  void ClearTabCertificateWarning(Tab& tab);
  BrowserControlResult ApplyCertificateWarningAction(Tab& tab, const std::string& action,
                                                     nlohmann::json* output);
  std::string RenderCertificateWarningPage(const std::string& tab_id, const std::string& nonce);
};

}  // namespace kelpie
