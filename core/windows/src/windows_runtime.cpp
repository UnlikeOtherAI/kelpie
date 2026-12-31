#include "windows_app.h"

#include <shlobj.h>

#include "cef_pump_schedule.h"
#include "kelpie/desktop_http_server.h"
#include "kelpie/browser_compatibility.h"
#include "kelpie/desktop_mcp_server.h"
#include "kelpie/screenshot_fit.h"
#include "windows_utf.h"
#include "external_app_prompt.h"
#include "kelpie/account_login_window.h"

#include <algorithm>
#include <memory>
#include <optional>

#if defined(HAS_CEF)
#include "include/cef_app.h"
// cef_app_factory.h includes the CEF SDK headers, so it only exists in the
// Chromium desktop configuration.
#include "kelpie/cef_app_factory.h"
#endif

namespace kelpie::windows {
namespace {

constexpr UINT_PTR kCefPumpTimerId = 0x4B50;
constexpr UINT_PTR kMemoryMaintenanceTimerId = 0x4B52;
// WM_APP spans 0x8000-0xBFFF. Both pump messages have to stay inside that
// range; past 0xBFFF they collide with the RegisterWindowMessage space.
constexpr UINT kScheduleCefPumpMessage = WM_APP + 0x4B;
constexpr UINT kRunCefPumpMessage = WM_APP + 0x4C;
HWND g_cef_pump_window = nullptr;
CefPumpScheduler g_cef_pump;

void ApplyPumpDecision(HWND hwnd, CefPumpScheduler::Decision decision);

void RunCefPumpWork(HWND hwnd) {
#if defined(HAS_CEF)
  // CEF forbids re-entering CefDoMessageLoopWork(); the scheduler records the
  // request instead and EndWork() queues it behind the running pump.
  if (!g_cef_pump.BeginWork()) return;
  CefDoMessageLoopWork();
  ApplyPumpDecision(hwnd, g_cef_pump.EndWork());
#else
  (void)hwnd;
#endif
}

void ApplyPumpDecision(HWND hwnd, CefPumpScheduler::Decision decision) {
  switch (decision.action) {
    case CefPumpScheduler::Action::kNone:
      break;
    case CefPumpScheduler::Action::kRunWork:
      KillTimer(hwnd, kCefPumpTimerId);
      RunCefPumpWork(hwnd);
      break;
    case CefPumpScheduler::Action::kPostWork:
      PostMessageW(hwnd, kRunCefPumpMessage, 0, 0);
      break;
    case CefPumpScheduler::Action::kArmTimer:
      SetTimer(hwnd, kCefPumpTimerId, static_cast<UINT>(decision.delay_ms), nullptr);
      break;
  }
}

LRESULT CALLBACK CefPumpWindowProc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
  if (message == kScheduleCefPumpMessage) {
    ApplyPumpDecision(hwnd, g_cef_pump.OnScheduleWork(static_cast<std::int64_t>(wparam)));
    return 0;
  }
  if (message == kRunCefPumpMessage) {
    RunCefPumpWork(hwnd);
    return 0;
  }
  if (message == WM_TIMER && wparam == kCefPumpTimerId) {
    KillTimer(hwnd, kCefPumpTimerId);
    ApplyPumpDecision(hwnd, g_cef_pump.OnTimerElapsed());
    return 0;
  }
  return DefWindowProcW(hwnd, message, wparam, lparam);
}

bool CreateCefPumpWindow(HINSTANCE instance) {
  if (g_cef_pump_window != nullptr) return true;
  WNDCLASSW window_class{};
  window_class.lpfnWndProc = CefPumpWindowProc;
  window_class.hInstance = instance;
  window_class.lpszClassName = L"KelpieCefPumpWindow";
  RegisterClassW(&window_class);
  g_cef_pump_window = CreateWindowExW(0, window_class.lpszClassName, L"", 0, 0, 0, 0, 0,
                                      HWND_MESSAGE, nullptr, instance, nullptr);
  return g_cef_pump_window != nullptr;
}

bool HasAttachedActiveTab(DesktopApp* app, const Win32BrowserView* browser_view) {
  return app != nullptr && browser_view != nullptr &&
      app->engine().IsActiveNativeBrowserAttached(browser_view->hwnd(), std::chrono::seconds(2));
}

#if defined(HAS_CEF)
void ConfigureAlloyChildWindow(CefWindowInfo* info, HWND parent) {
  if (info == nullptr || parent == nullptr || !IsWindow(parent)) return;
  RECT bounds{};
  if (!GetClientRect(parent, &bounds)) return;
  info->SetAsChild(parent, CefRect(0, 0, std::max(1L, bounds.right - bounds.left),
                                   std::max(1L, bounds.bottom - bounds.top)));
  // CEF152's SetAsChild retains the Chrome default. Kelpie owns all browser
  // chrome, so every child tab must use renderer-only Alloy.
  info->runtime_style = CEF_RUNTIME_STYLE_ALLOY;
}
#endif

}  // namespace

bool WindowsApp::InitializeDesktopRuntime() {
  startup_diagnostics_.Enter(StartupStage::kNativeHost);
  if (!native_control_.Create(instance_, browser_view_->hwnd(), config_.width, config_.height)) {
    startup_diagnostics_.Fail(StartupStage::kNativeHost, "Native browser host could not be created");
    return false;
  }
  if (!CreateCefPumpWindow(instance_)) {
    startup_diagnostics_.Fail(StartupStage::kNativeHost, "Chromium message pump could not be created");
    if (shell_ && shell_->hwnd() != nullptr) {
    KillTimer(shell_->hwnd(), kMemoryMaintenanceTimerId);
  }
  native_control_.Shutdown();
    return false;
  }
#if defined(HAS_CEF)
  // cef_app_factory.cpp only compiles with the Chromium desktop engine, so
  // the no-CEF configuration has no symbol to call here.
  // CEF calls this from any thread, so the only safe handoff to the UI thread
  // is a posted message.
  SetDesktopCefMessagePumpScheduler([](std::int64_t delay_ms) {
    HWND window = g_cef_pump_window;
    if (window == nullptr) return;
    PostMessageW(window, kScheduleCefPumpMessage,
                 static_cast<WPARAM>(std::max<std::int64_t>(0, delay_ms)), 0);
  });
#endif

  desktop_app_ = std::make_unique<DesktopApp>();
  // Navigation callbacks may persist history immediately, so restore stores
  // before Chromium begins loading any page.
  LoadStores();
  // Only the encrypted UOA refresh session is durable; identity stays in memory.
  account_ = std::make_unique<account::AccountService>(desktop_app_->bookmark_store(), account::AccountRequest{},
                                                       config_.uoa_session ? std::make_shared<account::MemoryAccountSessionStore>() : account::MakeAccountSessionStore(config_.profile_dir));

  DesktopApp::Config runtime;
  runtime.platform = Platform::kWindows;
  inference_ = std::make_unique<InferenceService>(config_.profile_dir);
  runtime.register_handlers = [this](DesktopRouter& router) { inference_->Register(router); };
  runtime.engine_name = "chromium";
  runtime.port = config_.port;
  runtime.app_name = "kelpie";
  runtime.app_version = KELPIE_WINDOWS_VERSION;
  runtime.bookmark_action = [this](const std::string& action, const json& params) { return account_->BookmarkAction(action, params); };
  runtime.bookmarks_supplier = [this] { return account_->Bookmarks(); };
  runtime.cookie_sync_status = [this] { return CookieSyncStatus(); };
  runtime.capture_compatibility = [root = config_.profile_dir](bool refresh) {
    return CaptureCompatibility(root / "compatibility.json", refresh, OpenSystemBrowser);
  };
  runtime.site_previews_path = config_.profile_dir / "site-previews";
  runtime.start_stdio_mcp = config_.mcp_stdio;
  runtime.bind_host = "::";
  runtime.approval_available = IsWindowVisible(shell_->hwnd());
  runtime.control_token = profile_session_.token();
  device_info_provider_.Configure(config_.port, config_.width, config_.height, runtime.app_version);
  runtime.device_info_provider = &device_info_provider_;
  runtime.device_id = device_info_provider_
                          .Collect(config_.port, config_.width, config_.height, runtime.app_version)
                          .id;
  {
    std::lock_guard<std::mutex> lock(shell_state_mutex_);
    home_url_ = config_.initial_url;
  }
  runtime.set_home = [this](std::string url) {
    std::lock_guard<std::mutex> lock(shell_state_mutex_);
    home_url_ = std::move(url);
    config_.initial_url = home_url_;
    SaveSettings();
    return BrowserControlResult::Success();
  };
  runtime.get_home = [this](std::string* url) {
    if (url == nullptr) return BrowserControlResult::Failure("INTERNAL", "home URL is required");
    std::lock_guard<std::mutex> lock(shell_state_mutex_);
    *url = home_url_;
    return BrowserControlResult::Success();
  };
  runtime.show_native_toast = [this](std::string message) {
    const bool shown = native_control_.Invoke(
        [this, message = std::move(message)] {
          shell_->ShowToast(utf::Utf8ToWideDisplay(message));
          return true;
        },
        std::chrono::seconds(2));
    return shown ? BrowserControlResult::Success()
                 : BrowserControlResult::Failure("WEBVIEW_ERROR", "Native control did not show the toast");
  };
  runtime.set_native_fullscreen = [this](bool enabled) {
    const bool complete = native_control_.Invoke(
        [this, enabled] { return native_control_.SetFullscreen(enabled); }, std::chrono::seconds(2));
    return complete ? BrowserControlResult::Success()
                    : BrowserControlResult::Failure("WEBVIEW_ERROR", "Native fullscreen operation failed");
  };
  runtime.get_native_fullscreen = [this](bool* enabled) {
    if (enabled == nullptr) return BrowserControlResult::Failure("INTERNAL", "fullscreen result is required");
    auto result = std::make_shared<bool>(false);
    const bool complete = native_control_.Invoke(
        [this, result] {
          *result = native_control_.fullscreen();
          return true;
        },
        std::chrono::seconds(2));
    if (!complete) return BrowserControlResult::Failure("WEBVIEW_ERROR", "Native fullscreen query failed");
    *enabled = *result;
    return BrowserControlResult::Success();
  };
  runtime.viewport_supplier = [this]() {
    auto result = std::make_shared<std::optional<RECT>>();
    if (!native_control_.Invoke(
            [this, result] {
              *result = native_control_.viewport();
              return result->has_value();
            },
            std::chrono::seconds(2)) ||
        !*result) {
      return nlohmann::json();
    }
    return nlohmann::json{{"width", (*result)->right - (*result)->left},
                          {"height", (*result)->bottom - (*result)->top},
                          {"devicePixelRatio", 1.0}, {"platform", "windows"}};
  };
  runtime.resize_viewport = [this](int width, int height) {
    return native_control_.Invoke(
        [this, width, height] { return native_control_.Resize(width, height); }, std::chrono::seconds(2));
  };
  runtime.reset_viewport = [this]() {
    return native_control_.Invoke([this] { return native_control_.ResetViewport(); },
                                  std::chrono::seconds(2));
  };
  runtime.request_shutdown = [this]() {
    if (shell_ == nullptr || shell_->hwnd() == nullptr) {
      return BrowserControlResult::Failure("INTERNAL", "Native window is unavailable");
    }
    if (!PostMessageW(shell_->hwnd(), WM_CLOSE, 0, 0)) {
      return BrowserControlResult::Failure("INTERNAL", "Unable to request native window close");
    }
    return BrowserControlResult::Success();
  };
  runtime.engine.microphone_prompt = [this](std::string origin, DesktopEngine::MicrophoneDecision decide) {
    const HWND window = shell_->hwnd();
    if (!IsWindowVisible(window) || close_lifecycle_.requested()) {
      decide(false);
      return;
    }
    const auto message = utf::Utf8ToWideDisplay(origin) + L" wants to use your microphone.";
    // The external CEF pump already guards against nested CefDoMessageLoopWork.
    const int answer = MessageBoxW(window, message.c_str(), L"Allow microphone access?",
                                   MB_YESNO | MB_DEFBUTTON2 | MB_ICONQUESTION);
    decide(answer == IDYES && !close_lifecycle_.requested());
  };
  runtime.engine.external_app_prompt = [this](std::string requester, std::string url) {
    if (shell_ == nullptr || close_lifecycle_.requested()) return;
    windows::PromptToOpenExternalApp(shell_->hwnd(), requester, url);
  };
  runtime.engine.mode = DesktopEngine::Mode::kWindowed;
  runtime.engine.downloads = &downloads;
  PWSTR downloads_path = nullptr;
  if (SUCCEEDED(SHGetKnownFolderPath(FOLDERID_Downloads, KF_FLAG_DEFAULT, nullptr, &downloads_path))) {
    runtime.engine.download_directory = downloads_path;
    CoTaskMemFree(downloads_path);
  }
  runtime.engine.process_instance = config_.cef_process_instance;
  runtime.engine.sandbox_info = config_.sandbox_info;
  runtime.engine.initial_url = config_.initial_url;
  runtime.engine.user_agent = config_.user_agent_override;
  if (!config_.url_overridden && !session_snapshot_.tabs.empty()) {
    runtime.engine.restored_next_tab_id = session_snapshot_.next_tab_id;
    for (const auto& tab : session_snapshot_.tabs) {
      DesktopEngine::RestoredTab restored{tab.id, tab.url, tab.active};
      // Rebinding the partition is what makes an isolated identity survive a
      // restart rather than quietly rejoining the shared store.
      restored.name = tab.name;
      restored.partition = tab.partition;
      restored.persistent = tab.persistent;
      runtime.engine.restored_tabs.push_back(std::move(restored));
    }
  }
  runtime.engine.cache_path = utf::WideToUtf8((config_.profile_dir / "cache").wstring()).value_or(std::string());
  // Partition stores live inside the Chromium cache root, not beside it. CEF
  // ignores a request-context cache_path that does not sit directly under
  // root_cache_path, and pointing root_cache_path at the profile directory
  // instead would move the existing default store out from under every
  // profile that already exists.
  runtime.engine.root_cache_path = runtime.engine.cache_path;
  runtime.engine.partitions_path = runtime.engine.cache_path;
  runtime.engine.configure_window_info = [this](void* raw_info) {
#if defined(HAS_CEF)
    ConfigureAlloyChildWindow(static_cast<CefWindowInfo*>(raw_info), browser_view_->hwnd());
#else
    (void)raw_info;
#endif
  };
  runtime.engine.configure_tab_window_info = [this](void* raw_info, const std::string&) {
#if defined(HAS_CEF)
    ConfigureAlloyChildWindow(static_cast<CefWindowInfo*>(raw_info), browser_view_->hwnd());
#else
    (void)raw_info;
#endif
  };
  startup_diagnostics_.Enter(StartupStage::kCefBrowser);
  if (!desktop_app_->Start(runtime)) {
    startup_diagnostics_.Fail(StartupStage::kCefBrowser, desktop_app_->last_error());
    if (!desktop_app_->is_running()) {
      account_.reset();
      desktop_app_.reset();
    } else {
      ShutdownDesktopRuntime();
    }
    return false;
  }
  startup_diagnostics_.Enter(StartupStage::kAttachedBrowser);
  if (!HasAttachedActiveTab(desktop_app_.get(), browser_view_.get())) {
    startup_diagnostics_.Fail(StartupStage::kAttachedBrowser, "Chromium did not attach a usable browser child");
    ShutdownDesktopRuntime();
    return false;
  }
  startup_diagnostics_.Enter(StartupStage::kHttpListener);
  const int bound_port = desktop_app_->http_server().bound_port();
  if (bound_port <= 0) {
    startup_diagnostics_.Fail(StartupStage::kHttpListener, "The loopback listener did not bind");
    ShutdownDesktopRuntime();
    return false;
  }
  // Public discovery must report the socket that actually bound, never only
  // the requested configuration value.
  connection_installation_id_ = runtime.device_id;
  device_info_provider_.Configure(bound_port, config_.width, config_.height, runtime.app_version);
  StartCookieSync(device_info_provider_.Collect(bound_port, config_.width, config_.height, runtime.app_version).name);
  startup_diagnostics_.Enter(StartupStage::kReadinessPublication);
  std::string readiness_error;
  if (!profile_session_.PublishReadiness(runtime.device_id, bound_port,
                                         runtime.start_stdio_mcp, &readiness_error)) {
    startup_diagnostics_.Fail(StartupStage::kReadinessPublication, readiness_error);
    ShutdownDesktopRuntime();
    return false;
  }
  browser_view_->ShowFallback(false);
  // Drive periodic idle background tab memory maintenance without hammering the UI loop.
  SetTimer(shell_->hwnd(), kMemoryMaintenanceTimerId, 2000, nullptr);
  if (config_.uoa_session) account_->UseHostSession(config_.uoa_session);
  account_->RestoreSession();
  connection_=std::make_unique<connect::Client>(*account_,config_.profile_dir,"windows",runtime.device_id,
      [this](const json& command,std::shared_ptr<const std::atomic<bool>> guard) {
        connect::Executor executor(desktop_app_->engine(),[this,guard](const json& body) {
          return inference_->ExecuteOwned("ai-infer",body,guard,/*native_only=*/true);
        },[this](const std::string& method,const json& target) {
          return desktop_app_->mcp_server().GuardDispatch(method,target);
        },[this](const json& request,const TabLease& job_lease,const connect::Executor::Authorization& authorize) {
          DesktopMcpServer::Config config; config.platform=Platform::kWindows; config.engine="chromium";
          config.screenshot_base64_limit=kAccountScreenshotBase64Limit;
          return desktop_app_->mcp_server().HandleBrowserRequestAuthorized(request,config,authorize,job_lease);
        });
        return executor.Execute(command,guard);
      },[this](const auto& guard) { if(inference_)inference_->CancelOwned(guard); },
      [] { return connect::MakeTransport(); },true);
  startup_diagnostics_.Ready();
  return true;
}

bool WindowsApp::ShutdownDesktopRuntime() {
  // CEF must deliver every OnBeforeClose before CefShutdown. Keep the owner
  // and message pump alive if shutdown is still draining browser callbacks.
  if (desktop_app_) {
    StopCookieSync();
    if(connection_) { connection_->Shutdown(); if(!connection_->Drain())return false; connection_.reset(); }
    if (account_) { account_->Shutdown(); if (!account_->Drain()) return false; }
    if (!CloseAccountLoginWindow()) return false;
    if (!page_color_sampler_.Drain()) return false;
    if (!desktop_app_->Stop()) return false;
    account_.reset();
    desktop_app_.reset();
  }
  if (shell_ && shell_->hwnd() != nullptr) {
    KillTimer(shell_->hwnd(), kMemoryMaintenanceTimerId);
  }
  native_control_.Shutdown();
#if defined(HAS_CEF)
  SetDesktopCefMessagePumpScheduler({});
#endif
  if (g_cef_pump_window != nullptr) {
    KillTimer(g_cef_pump_window, kCefPumpTimerId);
    DestroyWindow(g_cef_pump_window);
    g_cef_pump_window = nullptr;
  }
  g_cef_pump.Reset();
  profile_session_.ClearReadiness();
  return true;
}

void WindowsApp::UpdateBrowserStateFromRuntime() {
  if (!desktop_app_) return;
  const std::uint64_t now = GetTickCount64();
  const std::uint64_t interval_ms = window_minimized_ ? 1000 : 120;
  if (!force_state_refresh_ && last_runtime_poll_ms_ != 0 && now - last_runtime_poll_ms_ < interval_ms) {
    return;
  }
  force_state_refresh_ = false;
  last_runtime_poll_ms_ = now;
  const auto inspector = desktop_app_->engine().Active3DInspector();
  shell_->Set3DInspectorState(inspector.enabled, inspector.active);
  if (account_ && !close_lifecycle_.requested()) {
    account_->Poll();
    TickCookieSync();
    if (connection_) {
      if (last_ai_status_poll_ms_ == 0 || now - last_ai_status_poll_ms_ >= 2000) {
        last_ai_status_poll_ms_ = now;
        const auto model = inference_->Execute("ai-status");
        if (model.value("success", false)) {
          connect_model_ready_ = model.value("loaded", false) && model.value("backend", "") == "native";
          connect_model_installed_ = model.value("modelInstalled", false);
        }
      }
      connection_->Update(connect_model_ready_, connect_model_installed_);
    }
    const auto state = account_->State();
    if (!state.signing_in) CloseAccountLoginWindow();
    shell_->UpdateAccount(state.avatar, utf::Utf8ToWideDisplay(account::AccountLabel(state)), !state.error.empty(), state.busy);
  }
  std::vector<TabSnapshot> tabs;
  if (!desktop_app_->engine().GetTabs(&tabs, std::chrono::milliseconds(20)).ok) return;
  for (const auto& tab : tabs) {
    if (tab.is_popup) continue;
    if (tab.active) {
      if (!close_lifecycle_.requested() && !window_minimized_) {
        const auto color = page_color_sampler_.Poll(desktop_app_->engine(), tab, now);
        if (color) shell_->SetPageColor(*color);
      }
      OnBrowserStateChanged({tab.url, tab.title, tab.is_loading, tab.can_go_back, tab.can_go_forward,
                             tab.load_progress, tab.id});
      SaveSession();
      return;
    }
  }
}

}  // namespace kelpie::windows
