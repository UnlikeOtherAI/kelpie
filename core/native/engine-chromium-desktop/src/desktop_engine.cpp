#include "kelpie/desktop_engine.h"

#include <algorithm>
#include <chrono>
#include <mutex>
#include <thread>
#include <utility>
#include <vector>

#if defined(_WIN32)
#include <windows.h>
#endif

#include "include/cef_app.h"
#include "include/cef_version.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_render_handler.h"
#include "include/cef_jsdialog_handler.h"
#include "include/cef_task.h"
#include "kelpie/cef_app_factory.h"
#include "kelpie/desktop_bridge.h"
#include "kelpie/internal_scheme.h"
#include "kelpie/partition.h"
#include "desktop_cef_client.h"
#include "desktop_engine_impl.h"
#include "certificate_warning_scheme.h"
#include "start_page_scheme.h"

namespace kelpie {

namespace {

#if defined(_WIN32)
// A tab browser window is a child of the single application shell window, so
// CEF's default close notification -- PostMessage(WM_CLOSE) to
// GetAncestor(tab_window, GA_ROOT) -- would land on the application window and
// read as a request to close the whole application. Closing a tab must destroy
// only that tab's own host window.
class DestroyTabHostWindowTask final : public CefTask {
 public:
  explicit DestroyTabHostWindowTask(HWND window) : window_(window) {}

  void Execute() override {
    if (window_ != nullptr && ::IsWindow(window_)) ::DestroyWindow(window_);
  }

 private:
  HWND window_ = nullptr;
  IMPLEMENT_REFCOUNTING(DestroyTabHostWindowTask);
};
#endif

}  // namespace


DesktopEngine::Impl::Impl(CefRenderer* next_renderer) : renderer(next_renderer) {}

bool DesktopEngine::Impl::WaitForPartition(DesktopPartitionRegistry::Entry* entry) {
  if (entry == nullptr) return false;
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(10);
  while (!entry->ready() && std::chrono::steady_clock::now() < deadline) {
    CefDoMessageLoopWork();
    std::this_thread::sleep_for(std::chrono::milliseconds(5));
  }
  return entry->ready();
}

bool DesktopEngine::Impl::Initialize(const DesktopEngine::Config& next_config) {
  if (initialized) {
    return true;
  }

  config = next_config;
  last_error.clear();
  shutting_down = false;
  partitions.SetRoot(config.partitions_path);
  // A previous run may have failed to unlink a partition directory and parked
  // it in .trash instead. Nothing holds those files now, so clear them before
  // Chromium opens anything under the same root.
  DesktopPartitionRegistry::PurgeTrash(config.partitions_path);
  viewport.width = std::max(1, config.viewport.width);
  viewport.height = std::max(1, config.viewport.height);
  viewport.offscreen = config.mode == DesktopEngine::Mode::kOffscreen;

  app = CreateDesktopCefApp();
  client = new DesktopCefClient(this);

#if defined(_WIN32)
  CefMainArgs main_args(static_cast<HINSTANCE>(config.process_instance));
#else
  CefMainArgs main_args(config.argc, config.argv);
#endif
  CefSettings settings;
#if defined(_WIN32)
  if (config.sandbox_info == nullptr) {
    last_error = "The sandbox bootstrap is unavailable";
    return false;
  }
  settings.no_sandbox = false;
#else
  // Linux's pinned CEF120 packaging does not ship the sandbox helper. Keep its
  // existing configuration explicit until that artifact is upgraded.
  settings.no_sandbox = true;
#endif
  settings.windowless_rendering_enabled = config.mode == DesktopEngine::Mode::kOffscreen ? 1 : 0;
  settings.external_message_pump = config.external_message_pump ? 1 : 0;
  if (!config.root_cache_path.empty()) {
    CefString(&settings.root_cache_path) = config.root_cache_path;
  }
  if (!config.cache_path.empty()) {
    CefString(&settings.cache_path) = config.cache_path;
  }
  if (!config.user_agent.empty()) {
    CefString(&settings.user_agent) = config.user_agent;
  }
  if (!config.browser_subprocess_path.empty()) {
    CefString(&settings.browser_subprocess_path) = config.browser_subprocess_path;
  }
  if (!config.resources_dir_path.empty()) {
    CefString(&settings.resources_dir_path) = config.resources_dir_path;
  }
  if (!config.locales_dir_path.empty()) {
    CefString(&settings.locales_dir_path) = config.locales_dir_path;
  }

  initialized = CefInitialize(main_args, settings, app.get(), config.sandbox_info);
  if (!initialized) {
    last_error = "Chromium framework initialization failed";
    return false;
  }

  // `kelpie://start` is first-party content served by this process, not a script
  // injected into a page. The supplier reads the application's own stores.
  if (!RegisterStartPageSchemeHandler(config.start_page_data_supplier,
                                      config.start_page_preview_supplier)) {
    last_error = "Chromium rejected the kelpie:// scheme handler";
    CefShutdown();
    initialized = false;
    return false;
  }
  const auto weak_self = weak_from_this();
  SetCertificateWarningPageSupplier([weak_self](const std::string& tab_id, const std::string& nonce) {
    const auto engine = weak_self.lock();
    return engine ? engine->RenderCertificateWarningPage(tab_id, nonce)
                  : RenderCertificateWarningUnavailableHtml();
  });
  if (!RegisterCertificateWarningSchemeHandler(nullptr)) {
    last_error = "Chromium rejected the kelpie://certificate-warning scheme handler";
    SetCertificateWarningPageSupplier(nullptr);
    CefShutdown();
    initialized = false;
    return false;
  }

  // Validate every restored partition identity before creating any page. Only
  // the active restored tab is materialized eagerly; inactive tabs stay dormant
  // until selected or targeted by automation, cutting multi-tab launch RAM by
  // ~70-85% without losing session state or partition isolation.
  std::size_t active_index = 0;
  for (std::size_t i = 0; i < config.restored_tabs.size(); ++i) {
    const auto& restored = config.restored_tabs[i];
    if (restored.active) active_index = i;
    if (!restored.partition) continue;
    const auto validation = ValidatePartition(*restored.partition);
    if (!validation.ok) {
      last_error = "Chromium could not restore storage partition: " + *restored.partition;
      partitions.Clear();
      app = nullptr;
      client = nullptr;
      CefShutdown();
      initialized = false;
      return false;
    }
    // Register dormant partition metadata immediately so GetPartitions() and
    // DeletePartition() see inactive restored partitions before materialization.
    partitions.RegisterDormant(*restored.partition, restored.persistent);
  }
  if (!config.restored_tabs.empty() && config.restored_tabs[active_index].partition) {
    const auto& active_restored = config.restored_tabs[active_index];
    if (!WaitForPartition(partitions.Acquire(*active_restored.partition, active_restored.persistent))) {
      last_error = "Chromium could not restore storage partition: " + *active_restored.partition;
      partitions.Clear();
      app = nullptr;
      client = nullptr;
      CefShutdown();
      initialized = false;
      return false;
    }
  }

  CefWindowInfo window_info;
  if (config.mode == DesktopEngine::Mode::kOffscreen) {
    window_info.SetAsWindowless(0);
  } else if (config.configure_window_info) {
    config.configure_window_info(static_cast<void*>(&window_info));
  } else {
    last_error = "No native browser host is configured";
    app = nullptr;
    client = nullptr;
    CefShutdown();
    initialized = false;
    return false;
  }

  CefBrowserSettings browser_settings;
  // With nothing to restore and no configured home page, the first tab is the
  // start page rather than a blank document, matching macOS and the `+` button.
  const std::string active_url = config.restored_tabs.empty() ?
      (config.initial_url.empty() ? std::string(kStartPageUrl) : config.initial_url)
      : config.restored_tabs[active_index].url;
  CefRefPtr<CefRequestContext> active_context;
  std::optional<std::string> active_partition;
  std::optional<std::string> active_name;
  bool active_persistent = true;
  if (!config.restored_tabs.empty()) {
    const DesktopEngine::RestoredTab& active_restored = config.restored_tabs[active_index];
    active_name = active_restored.name;
    active_persistent = active_restored.persistent;
    if (active_restored.partition) {
      auto* entry = partitions.Find(*active_restored.partition);
      active_context = entry->context;
      active_partition = entry->id;
    }
  }
  browser = CefBrowserHost::CreateBrowserSync(
      window_info,
      client.get(),
      active_url,
      browser_settings,
      nullptr,
      active_context);
  if (browser) {
    if (config.restored_tabs.empty()) {
      Tab initial;
      initial.id = "tab-1";
      initial.browser = browser;
      initial.devtools = NewDevToolsSession(browser, initial.id);
      initial.url = active_url;
      initial.pending_navigation_url = active_url;
      tabs.push_back(std::move(initial));
      next_tab_id = 2;
    } else {
      next_tab_id = std::max<std::uint64_t>(config.restored_next_tab_id, 2);
      for (std::size_t i = 0; i < config.restored_tabs.size(); ++i) {
        const DesktopEngine::RestoredTab& restored = config.restored_tabs[i];
        Tab tab;
        tab.id = restored.id;
        tab.url = restored.url;
        tab.name = restored.name;
        tab.partition = restored.partition;
        tab.persistent = restored.persistent;
        if (restored.partition) {
          if (const auto* entry = partitions.Find(*restored.partition)) {
            tab.persistent = entry->persistent;
          }
        }
        if (i == active_index) {
          tab.browser = browser;
          tab.devtools = NewDevToolsSession(browser, tab.id);
          tab.pending_navigation_url = active_url;
          tab.partition = active_partition;
          tab.persistent = active_persistent;
          tab.name = active_name;
        }
        tabs.push_back(std::move(tab));
      }
    }
    RecountPartitions();
    UpdateActiveState();
  } else {
    last_error = "Chromium did not create the initial browser";
    app = nullptr;
    client = nullptr;
    CefShutdown();
    initialized = false;
    return false;
  }

  renderer->SetCallbacks({
      [this](const std::string& script) { return EvaluateJs(script); },
      [this]() { std::lock_guard<std::mutex> lock(mutex); return frame.pixels; },
      [this](const std::string& url) {
        if (browser && browser->GetMainFrame()) {
          browser->GetMainFrame()->LoadURL(url);
          current_url = url;
        }
      },
      [this]() { return current_url; },
      [this]() { return current_title; },
      [this]() { return loading; },
      [this]() { return can_go_back; },
      [this]() { return can_go_forward; },
      [this]() {
        if (browser) {
          browser->GoBack();
        }
      },
      [this]() {
        if (browser) {
          browser->GoForward();
        }
      },
      [this]() {
        if (browser) {
          browser->Reload();
        }
      },
  });

  return browser != nullptr;
}

bool DesktopEngine::Impl::Shutdown() {
  if (!initialized) {
    return true;
  }
  shutting_down = true;
  struct ClosingTab {
    CefRefPtr<CefBrowser> browser;
    CefRefPtr<DesktopDevToolsSession> devtools;
    std::shared_ptr<TabChatSession> chat_session;
  };
  for (auto& tab : tabs) {
    tab.discarding = false;
    tab.closing = true;
    tab.chat_session->Close();
  }
  // Dormant tabs have no CEF browser to close; remove them immediately so the
  // drain loop waits only for materialized CEF browsers.
  tabs.erase(std::remove_if(tabs.begin(), tabs.end(),
                            [](const Tab& tab) { return tab.browser == nullptr; }),
             tabs.end());
  std::vector<ClosingTab> closing;
  for (const auto& tab : tabs) closing.push_back({tab.browser, tab.devtools, tab.chat_session});
  // CloseBrowser may synchronously run OnBeforeClose and erase/move tabs.
  // No reference or iterator into that mutable owner list can survive it.
  for (const auto& tab : closing) {
    if (tab.browser && tab.browser->GetHost()) tab.browser->GetHost()->CloseBrowser(true);
  }
  closing.clear(); // Release CEF references before pumping close callbacks and CefShutdown.
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
  while ((!tabs.empty() || !popups.empty()) && std::chrono::steady_clock::now() < deadline) {
    CefDoMessageLoopWork();
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
  }
  if (!tabs.empty() || !popups.empty()) {
    // CEF requires every browser close callback before CefShutdown. Keep the
    // runtime alive rather than invalidating outstanding CEF references.
    last_error = "Chromium browser shutdown did not complete";
    return false;
  }
  browser = nullptr;
  client = nullptr;
  app = nullptr;
  // Every CEF reference has to be gone before CefShutdown. A request context
  // still held here is never asked to flush, and a persistent partition loses
  // everything written to it during the session.
  partitions.Clear();
  SetCertificateWarningPageSupplier(nullptr);
  certificate_trust.Clear();
  CefShutdown();
  initialized = false;
  return true;
}

void DesktopEngine::Impl::DoMessageLoopWork() {
  if (initialized && config.external_message_pump) {
    CefDoMessageLoopWork();
  }
}

std::string DesktopEngine::Impl::EvaluateJs(const std::string& script) {
  if (!browser || !browser->GetMainFrame()) {
    return std::string();
  }
  CefRefPtr<CefFrame> frame = browser->GetMainFrame();
  frame->ExecuteJavaScript(script, frame->GetURL(), 0);
  return std::string();
}

DesktopEngine::DesktopEngine()
    : renderer_(std::make_unique<CefRenderer>()),
      impl_(std::make_shared<Impl>(renderer_.get())) {}

DesktopEngine::~DesktopEngine() = default;

bool DesktopEngine::Initialize(const Config& config) {
  return impl_->Initialize(config);
}

bool DesktopEngine::HasPendingBrowserControl() const { return impl_->unknown_operations->load() != 0; }

bool DesktopEngine::Shutdown() {
  return impl_->Shutdown();
}

void DesktopEngine::DoMessageLoopWork() {
  impl_->DoMessageLoopWork();
  impl_->Update3DInspectors();
  impl_->RunTabMemoryMaintenanceOnUi();
}

const std::string& DesktopEngine::last_error() const {
  return impl_->last_error;
}

bool DesktopEngine::is_initialized() const {
  return impl_->initialized;
}

bool DesktopEngine::is_offscreen() const {
  return impl_->viewport.offscreen;
}

DesktopEngine::ViewportState DesktopEngine::viewport() const {
  return impl_->viewport;
}

bool DesktopEngine::ResizeViewport(int width, int height) {
  const auto impl = impl_;
  return impl->RunOnUi([impl, width, height] {
    { std::lock_guard<std::mutex> lock(impl->mutex); impl->frame = {}; }
    impl->viewport.width = std::max(1, width);
    impl->viewport.height = std::max(1, height);
    if (impl->browser && impl->browser->GetHost()) impl->browser->GetHost()->WasResized();
    return BrowserControlResult::Success();
  }, std::chrono::seconds(2)).ok;
}

bool DesktopEngine::SendFocusEvent(bool focused) {
  impl_->page_focused = focused;
  if (!impl_->browser || !impl_->browser->GetHost()) {
    return false;
  }
  impl_->browser->GetHost()->SetFocus(focused);
  return true;
}

bool DesktopEngine::SendMouseMoveEvent(int x, int y, bool mouse_leave) {
  if (!impl_->browser || !impl_->browser->GetHost()) {
    return false;
  }
  CefMouseEvent event;
  event.x = x;
  event.y = y;
  event.modifiers = impl_->input_modifiers;
  impl_->browser->GetHost()->SendMouseMoveEvent(event, mouse_leave);
  return true;
}


}  // namespace kelpie
