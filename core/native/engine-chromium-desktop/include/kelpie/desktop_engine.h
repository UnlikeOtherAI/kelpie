#pragma once

#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <vector>

#include <nlohmann/json.hpp>

#include "kelpie/desktop_browser_control.h"
#include "kelpie/download_history.h"
#include "kelpie/cef_renderer.h"
#include "kelpie/favicon_registry.h"
#include "kelpie/offscreen_frame.h"
#include "kelpie/tab_chat_session.h"

namespace kelpie {

class DesktopEngine final : public DesktopBrowserControl {
 public:
  enum class Mode {
    kWindowed = 0,
    kOffscreen,
  };

  struct Size {
    int width = 1280;
    int height = 720;
  };

  struct RestoredTab {
    std::string id;
    std::string url;
    bool active = false;
    std::optional<std::string> name;
    std::optional<std::string> partition;
    bool persistent = true;
  };

  struct FileChooserRequest {
    std::string title;
    std::vector<std::string> accept_types;
    bool multiple = false;
    bool directory = false;
  };

  using FileChooserCompletion = std::function<void(std::vector<std::string>)>;
  using FileChooser = std::function<void(FileChooserRequest, FileChooserCompletion)>;

  // Present a native site permission prompt on the CEF UI thread. Complete
  // once, on the same thread, with the person's decision.
  using MicrophoneDecision = std::function<void(bool)>;
  using MicrophonePrompt = std::function<void(std::string origin, MicrophoneDecision)>;

  // Ask whether to open an app link (`slack:`, `mailto:`) on the CEF UI
  // thread. The engine has already checked that the page may ask; `requester`
  // is its http(s) origin or empty. The shell opens the link on consent.
  using ExternalAppPrompt = std::function<void(std::string requester, std::string url)>;

  struct Config {
    Mode mode = Mode::kOffscreen;
    Size viewport;
    // On Windows CEF receives the application HINSTANCE. Other platforms use
    // argc/argv. Keeping both avoids platform-specific runtime entry points.
    void* process_instance = nullptr;
    // Supplied by CEF bootstrap.exe on Windows. It must be passed unchanged
    // to CefInitialize so Chromium subprocesses remain sandboxed.
    void* sandbox_info = nullptr;
    int argc = 0;
    char** argv = nullptr;
    DownloadHistory* downloads = nullptr;
    std::filesystem::path download_directory;
    std::string initial_url;
    std::vector<RestoredTab> restored_tabs;
    std::uint64_t restored_next_tab_id = 1;
    std::string cache_path;
    // The parent directory CEF requires every cache path to share: CefSettings
    // and every CefRequestContextSettings cache_path must sit under it. When
    // it is empty CEF defaults it to cache_path, and any partition store
    // outside that tree is silently ignored and falls back to memory.
    std::string root_cache_path;
    // Parent directory for the per-partition stores; each persistent partition
    // gets a subdirectory named after its id. It must live under
    // root_cache_path. Empty forces every partition in-memory, which is what a
    // profile-less test shell wants.
    std::string partitions_path;
    std::string user_agent;
    std::string browser_subprocess_path;
    std::string resources_dir_path;
    std::string locales_dir_path;
    bool external_message_pump = true;
    bool native_popups = true;
    std::function<void(void*)> configure_window_info;
    std::function<void(void*, const std::string&)> configure_tab_window_info;
    // Optional native upload picker for shells with no CEF-owned window.
    FileChooser file_chooser;
    MicrophonePrompt microphone_prompt;
    ExternalAppPrompt external_app_prompt;
    // Supplies the `kelpie://start` data payload. The engine owns no stores, so
    // the application wires this to its BookmarkStore and HistoryStore. Called
    // on the CEF IO thread; the implementation must be thread-safe.
    std::function<std::string()> start_page_data_supplier;
    // Supplies a host's stored screenshot (raw JPEG) for
    // `kelpie://start/preview/<key>.jpg`. Same thread rules as above.
    std::function<std::optional<std::string>(const std::string& host)> start_page_preview_supplier;
  };

  struct SessionState {
    std::uint64_t next_tab_id = 1;
    std::vector<RestoredTab> tabs;
  };

  using NavigationState = BrowserNavigationState;

  struct ViewportState {
    int width = 1280;
    int height = 720;
    double device_pixel_ratio = 1.0;
    bool offscreen = true;
  };

  using JsonEventSink = std::function<void(const nlohmann::json&)>;
  using NavigationSink = std::function<void(const std::string&, const std::string&, bool)>;

  DesktopEngine();
  ~DesktopEngine();

  bool Initialize(const Config& config);
  bool Shutdown();
  bool HasPendingBrowserControl() const;
  void DoMessageLoopWork();
  // Local chrome on the CEF UI thread. The inspector belongs to the active page.
  struct Inspector3DState {
    bool enabled = false;
    bool active = false;
  };
  Inspector3DState Active3DInspector() const;
  void Toggle3DInspector();
  const std::string& last_error() const;
  bool IsActiveNativeBrowserAttached(void* parent_window, Timeout timeout);

  bool is_initialized() const;
  bool is_offscreen() const;

  // Favicons downloaded this session, keyed by host. Survives tab close, which
  // is what the start page's Favourites and Recent lists need. The stub
  // configuration keeps an always-empty registry so callers need no #if.
  FaviconRegistry& favicons();

  ViewportState viewport() const;
  bool ResizeViewport(int width, int height);
  void SetWindowHidden(bool hidden);
  bool SendFocusEvent(bool focused);
  bool SendMouseMoveEvent(int x, int y, bool mouse_leave);
  bool SendMouseClickEvent(int x, int y, int button, bool mouse_up, int click_count);
  bool SendMouseWheelEvent(int x, int y, int delta_x, int delta_y);
  OffscreenFrame ViewFrame() const;
  // Native offscreen input, called only by the shell's CEF owner thread.
  void SetInputModifiers(unsigned modifiers);
  bool SendKeyEvent(int key, int native_key, unsigned modifiers, bool released);
  bool CommitText(const std::string& text, bool composition = false);

  void SetConsoleSink(JsonEventSink sink);
  void SetNetworkSink(JsonEventSink sink);
  void SetNavigationSink(NavigationSink sink);
  // Runs on the CEF UI thread when a main-frame load finishes in a tab that
  // uses the default store; cookie sync scans after it. nullptr removes it.
  void SetDefaultStoreLoadSink(std::function<void()> sink);

  CefRenderer& renderer();
  const CefRenderer& renderer() const;

  // Select the active tab when no lease is supplied. The returned state belongs
  // to that tab until it closes, independently of navigation and panel lifetime.
  BrowserControlResult GetChatSession(std::optional<TabLease> lease,
                                      std::shared_ptr<TabChatSession>* session, Timeout timeout);

  BrowserControlResult GetTabs(std::vector<TabSnapshot>* tabs, Timeout timeout) override;
  BrowserControlResult SetCompatibility(TabLease lease, std::shared_ptr<const Json> capture, Timeout timeout) override;
  BrowserControlResult GetSessionState(SessionState* state, Timeout timeout);
  BrowserControlResult GetNavigationState(TabLease lease, NavigationState* state, Timeout timeout) override;
  BrowserControlResult ResolveTab(const std::optional<std::string>& tab_id,
                                  const std::optional<std::uint64_t>& generation,
                                  TabLease* lease,
                                  Timeout timeout) override;
  BrowserControlResult CreateTab(const NewTabRequest& request, TabSnapshot* tab,
                                 Timeout timeout) override;
  using DesktopBrowserControl::CreateTab;
  BrowserControlResult GetPartitions(std::vector<PartitionInfo>* partitions,
                                     Timeout timeout) override;
  BrowserControlResult DeletePartition(const std::string& id, PartitionDeletion* deletion,
                                       Timeout timeout) override;
  BrowserControlResult ActivateTab(TabLease lease, Timeout timeout) override;
  BrowserControlResult CloseTab(TabLease lease, Timeout timeout) override;
  BrowserControlResult Navigate(std::optional<TabLease> lease,
                                std::string url,
                                TabSnapshot* tab,
                                Timeout timeout) override;
  BrowserControlResult Back(TabLease lease, TabSnapshot* tab, Timeout timeout) override;
  BrowserControlResult Forward(TabLease lease, TabSnapshot* tab, Timeout timeout) override;
  BrowserControlResult Reload(TabLease lease, TabSnapshot* tab, Timeout timeout) override;
  BrowserControlResult StopLoading(TabLease lease, TabSnapshot* tab, Timeout timeout);
  BrowserControlResult Evaluate(TabLease lease,
                                std::string script,
                                Json* value,
                                Timeout timeout) override;
  BrowserControlResult EvaluateBrowserControl(TabLease lease, std::string script,
                                              Json* value, Timeout timeout) override;
  BrowserControlResult Screenshot(TabLease lease,
                                  BrowserScreenshot* image,
                                  Timeout timeout) override;
  BrowserControlResult GetCookies(TabLease lease,
                                  const Json& query,
                                  Json* cookies,
                                  Timeout timeout) override;
  BrowserControlResult SetCookies(TabLease lease,
                                  const Json& cookies,
                                  Json* result,
                                  Timeout timeout) override;
  BrowserControlResult DeleteCookies(TabLease lease,
                                     const Json& query,
                                     Json* result,
                                     Timeout timeout) override;
  BrowserControlResult ReadCookieStore(const CookieStoreTarget& target, Json* cookies, Timeout timeout) override;
  BrowserControlResult WriteCookieStore(const CookieStoreTarget& target, const Json& cookies, Json* result,
                                        Timeout timeout) override;
  BrowserControlResult CopyCookieStore(const CookieStoreTarget& from, const CookieStoreTarget& to,
                                       const std::optional<std::string>& domain, Json* result,
                                       Timeout timeout) override;
  BrowserControlResult DispatchTrustedInput(TabLease lease,
                                            const Json& input,
                                            Json* result,
                                            Timeout timeout) override;
  BrowserControlResult GetDialog(TabLease lease, Json* dialog, Timeout timeout) override;
  BrowserControlResult HandleDialog(TabLease lease,
                                    const Json& action,
                                    Json* result,
                                    Timeout timeout) override;
  BrowserControlResult GetCertificateWarning(TabLease lease,
                                             Json* warning,
                                             Timeout timeout) override;
  BrowserControlResult HandleCertificateWarning(TabLease lease,
                                                const Json& action,
                                                Json* result,
                                                Timeout timeout) override;
  BrowserControlResult DevTools(TabLease lease,
                                std::string method,
                                const Json& params,
                                Json* result,
                                Timeout timeout) override;

  BrowserControlResult ReadAppearance(TabLease lease, Json* result, Timeout timeout) override;
  BrowserControlResult CaptureSitePreview(TabLease lease, Json* result, Timeout timeout) override;

  class Impl;

 private:
  std::unique_ptr<CefRenderer> renderer_;
  std::shared_ptr<Impl> impl_;
};

}  // namespace kelpie
