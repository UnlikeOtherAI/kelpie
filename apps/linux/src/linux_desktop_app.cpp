#include "linux_desktop_internal.h"
#include "gui_shell.h"
#include "page_tools.h"
#include "headless_shell.h"
#include "kelpie/response_helpers.h"
#include "kelpie/browser_user_agent.h"
#include "kelpie/browser_compatibility.h"
#include "kelpie/desktop_mcp_server.h"
#include "kelpie/screenshot_fit.h"
#include "kelpie/account_login_window.h"
#include <cstdlib>
#include <fstream>
#if KELPIE_LINUX_HAS_GTK
#include <glib.h>
#endif
#include <iostream>
#include <thread>
#include <utility>

namespace kelpie::linuxapp {
std::string ReadProfile(const std::filesystem::path& path) {
  std::ifstream input(path); return {std::istreambuf_iterator<char>(input),{}};
}
LinuxApp::Impl::Impl(AppConfig settings,int count,char** args)
    :config(std::move(settings)),argc(count),argv(args),device(config.profile_dir),
     // Only the encrypted UOA refresh session is durable; identity stays in memory.
     account(desktop.bookmark_store(),{},account::MakeAccountSessionStore(config.profile_dir)) {
  profile.Open(config.profile_dir,config.readiness_path);
  const std::filesystem::path root(config.profile_dir);
  desktop.bookmark_store().LoadJson(ReadProfile(root/"bookmarks.json"));
  desktop.history_store().LoadJson(ReadProfile(root/"history.json"));
  home=ReadProfile(root/"home_url.txt");
  while(!home.empty() && (home.back()=='\n'||home.back()=='\r')) home.pop_back();
  if(home.empty()) home="kelpie://start";
  isolate_new_tabs=ReadProfile(root/"isolate_new_tabs.txt")=="true";
}
LinuxApp::LinuxApp(AppConfig config,int argc,char* argv[])
    :impl_(std::make_unique<Impl>(std::move(config),argc,argv)) {}
std::string LinuxApp::UserAgentOverride() const {
  const auto value = ReadProfile(std::filesystem::path(impl_->config.profile_dir) / "user_agent.txt");
  return IsValidUserAgent(value) ? value : std::string();
}

bool LinuxApp::SaveUserAgentOverride(const std::string& value) {
  if (!IsValidUserAgent(value)) return false;
  try {
    AtomicWrite(std::filesystem::path(impl_->config.profile_dir) / "user_agent.txt", value);
    return true;
  } catch (const std::exception&) {
    return false;
  }
}

LinuxApp::~LinuxApp() {
  RequestShutdown();
  while(!FinishShutdown()) { PumpBrowser(); std::this_thread::sleep_for(std::chrono::milliseconds(5)); }
}
int LinuxApp::Run() {
  if(impl_->config.headless) {
    if(!AttachBrowserHost(0,impl_->config.width,impl_->config.height)) return 1;
    return HeadlessShell(*this).Run();
  }
  if(!GuiAvailable()) { std::cerr<<"GTK support is unavailable\n"; return 1; }
  return GUIShell(*this).Run();
}
bool LinuxApp::AttachBrowserHost(std::uintptr_t,int width,int height) {
  if(impl_->started) { ResizeBrowserHost(width,height); return true; }
  DesktopApp::Config runtime;
  impl_->inference = std::make_unique<LinuxInference>(impl_->config.profile_dir);
  runtime.register_handlers = [this](DesktopRouter& router) {
    Inference().Register(router);
    RegisterPageTools(router);
  };
  runtime.platform=Platform::kLinux; runtime.app_name="kelpie"; runtime.app_version=KELPIE_LINUX_VERSION;
  runtime.port=impl_->config.port; runtime.bind_host="::";
  runtime.approval_available=!impl_->config.headless;
  runtime.control_token=impl_->profile.token(); runtime.device_id=impl_->device.Collect().id;
  runtime.start_stdio_mcp=impl_->config.mcp_stdio; runtime.device_info_provider=impl_.get();
  runtime.bookmark_action=[this](const std::string& action,const json& params) { return impl_->account.BookmarkAction(action,params); };
  runtime.bookmarks_supplier=[this] { return impl_->account.Bookmarks(); };
  runtime.cookie_sync_status=[this] { return impl_->CookieSyncStatus(); };
  runtime.capture_compatibility = [root = std::filesystem::path(impl_->config.profile_dir)](bool refresh) {
    return CaptureCompatibility(root / "compatibility.json", refresh, OpenSystemBrowser);
  };
  runtime.site_previews_path=std::filesystem::path(impl_->config.profile_dir)/"site-previews";
  runtime.tap_calibration_path=std::filesystem::path(impl_->config.profile_dir)/"tap-calibration.json";
  runtime.request_shutdown=[this] { RequestShutdown(); return BrowserControlResult::Success(); };
  runtime.set_home=[this](std::string url) { SetHomeUrl(url); return BrowserControlResult::Success(); };
  runtime.get_home=[this](std::string* url) { *url=HomeUrl(); return BrowserControlResult::Success(); };
  runtime.show_native_toast=[this](std::string message) { ShowToast(message); return BrowserControlResult::Success(); };
  runtime.set_native_fullscreen=[this](bool value) { SetFullscreen(value); return BrowserControlResult::Success(); };
  runtime.get_native_fullscreen=[this](bool* value) { *value=IsFullscreen(); return BrowserControlResult::Success(); };
  runtime.viewport_supplier=[this] { return json{{"width",impl_->view_width.load()},{"height",impl_->view_height.load()},{"devicePixelRatio",1.0},{"platform","linux"}}; };
  runtime.resize_viewport=[this](int w,int h) {
    if(impl_->config.headless) {
      if(!impl_->desktop.engine().ResizeViewport(w,h))return false;
      impl_->view_width=w; impl_->view_height=h; return true;
    }
    impl_->requested_width=w; impl_->requested_height=h;
    auto deadline=std::chrono::steady_clock::now()+std::chrono::seconds(2);
    while(!impl_->closing && std::chrono::steady_clock::now()<deadline) {
      if(impl_->view_width==w && impl_->view_height==h) return true;
      std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    return false;
  };
  runtime.reset_viewport=[resize=runtime.resize_viewport,width,height] { return resize(width,height); };
  auto& engine=runtime.engine;
  engine.native_popups=!impl_->config.headless;
  engine.downloads = &downloads;
#if KELPIE_LINUX_HAS_GTK
  if (auto* dir = g_get_user_special_dir(G_USER_DIRECTORY_DOWNLOAD)) engine.download_directory = dir;
#endif
  if (engine.download_directory.empty()) {
    if (auto* home = std::getenv("HOME")) engine.download_directory = std::filesystem::path(home) / "Downloads";
  }
  engine.file_chooser=file_chooser_;
  engine.microphone_prompt = microphone_prompt_;
  engine.external_app_prompt = external_app_prompt_;
  engine.mode=DesktopEngine::Mode::kOffscreen; engine.argc=impl_->argc; engine.argv=impl_->argv;
  engine.viewport={std::max(1,width),std::max(1,height)};
  impl_->view_width=engine.viewport.width; impl_->view_height=engine.viewport.height;
  engine.initial_url=impl_->config.url;
  engine.user_agent = UserAgentOverride();
  const auto executable=std::filesystem::read_symlink("/proc/self/exe");
  engine.browser_subprocess_path=executable.string(); engine.resources_dir_path=executable.parent_path().string();
  engine.locales_dir_path=(executable.parent_path()/"locales").string();
  engine.cache_path=impl_->config.profile_dir+"/cef-cache";
  engine.root_cache_path=engine.cache_path; engine.partitions_path=engine.cache_path;
  if (engine.initial_url.empty()) {
    try { impl_->LoadSession(engine); }
    catch (const std::exception& error) {
      std::cerr << "Could not restore session: " << error.what() << '\n';
      RequestShutdown();
      return false;
    }
  }
  if (!impl_->desktop.Start(runtime)) {
    std::cerr << "Could not start Chromium: " << impl_->desktop.last_error() << '\n';
    RequestShutdown();
    return false;
  }
  impl_->started=true;
  impl_->StartCookieSync();
  impl_->profile.Publish(runtime.device_id,impl_->desktop.http_server().bound_port(),runtime.start_stdio_mcp);
  impl_->account.RestoreSession();
  impl_->connection = std::make_unique<connect::Client>(impl_->account, impl_->config.profile_dir, "linux", runtime.device_id,
      [this](const json& command, Cancellation guard) {
        connect::Executor executor(Engine(), [this, guard](const json& body) {
          return Inference().Run("ai-infer", body, guard, true);
        }, [this](const std::string& method, const json& target) {
          return impl_->desktop.mcp_server().GuardDispatch(method, target);
        }, [this](const json& request, const TabLease& lease, const connect::Executor::Authorization& authorize) {
          DesktopMcpServer::Config config;
          config.platform = Platform::kLinux;
          config.engine = "chromium";
          config.screenshot_base64_limit = kAccountScreenshotBase64Limit;
          return impl_->desktop.mcp_server().HandleBrowserRequestAuthorized(request, config, authorize, lease);
        });
        return executor.Execute(command, guard);
      }, [this](const Cancellation& owner) { Inference().Cancel(owner); },
      [] { return connect::MakeTransport(); }, true);
  return true;
}
LinuxInference& LinuxApp::Inference() { return *impl_->inference; }
DesktopEngine& LinuxApp::Engine() { return impl_->desktop.engine(); }
void LinuxApp::SetForeground(bool foreground) {
  if (impl_->connection) impl_->connection->SetForeground(foreground);
}
void LinuxApp::RequestShutdown() {
  impl_->closing = true;
  if (impl_->inference) Inference().Cancel();
}
bool LinuxApp::FinishShutdown() {
  if(!impl_->closing || !impl_->opening.empty()) return false;
  impl_->StopCookieSync();
  if(impl_->connection) { impl_->connection->Shutdown(); if(!impl_->connection->Drain())return false; impl_->connection.reset(); }
  impl_->account.Shutdown(); impl_->desktop.BeginShutdown();
  if(!CloseAccountLoginWindow()) return false;
  if(!impl_->account.Drain() || !impl_->desktop.IsShutdownReady()) return false;
  if(impl_->started) impl_->Save();
  if(!impl_->desktop.Stop()) return false;
  impl_->profile.Clear(); impl_->started=false; impl_->running=false; return true;
}
bool LinuxApp::IsRunning() const { return impl_->running && !impl_->closing; }
DesktopEngine::Inspector3DState LinuxApp::Active3DInspector() const { return impl_->desktop.engine().Active3DInspector(); }
void LinuxApp::Toggle3DInspector() { impl_->desktop.engine().Toggle3DInspector(); }
PeerApprovalQueue& LinuxApp::ComputerApprovals() { return impl_->desktop.http_server().approvals(); }
void LinuxApp::PumpBrowser() {
  impl_->desktop.Tick(); impl_->account.Poll();
  while (!impl_->opening.empty()) {
    auto& pending = impl_->opening.front();
    if (pending.result.wait_for(std::chrono::milliseconds(0)) != std::future_status::ready) break;
    auto result = pending.result.get();
    auto complete = std::move(pending.on_open);
    impl_->opening.pop_front();
    if (impl_->closing) continue;
    if (!result.ok || !result.tab) { ShowToast(result.message); continue; }
    ActivateTab(result.tab->id);
    if (complete) complete();
  }
  if (impl_->connection) impl_->connection->Update(Inference().ready(), Inference().installed());
  if(impl_->cookie_sync && !impl_->closing) impl_->cookie_sync->Tick();
  if(!impl_->account.State().signing_in) CloseAccountLoginWindow();
  if(impl_->started && !impl_->closing && std::chrono::steady_clock::now()-impl_->last_save>std::chrono::seconds(1)) {
    impl_->Save(); impl_->last_save=std::chrono::steady_clock::now();
  }
}
void LinuxApp::Impl::LoadSession(DesktopEngine::Config& engine) {
  auto saved=json::parse(ReadProfile(std::filesystem::path(config.profile_dir)/"session.json"),nullptr,false);
  if(saved.is_object() && saved.contains("tabs") && saved["tabs"].is_array()) {
    if(saved.contains("nextTabId") && saved["nextTabId"].is_number_unsigned())
      engine.restored_next_tab_id=std::max(std::uint64_t{1},saved["nextTabId"].get<std::uint64_t>());
    for(const auto& tab:saved["tabs"]) {
      if(!tab.is_object() || !tab.contains("id") || !tab["id"].is_string() ||
         !tab.contains("url") || !tab["url"].is_string()) continue;
      DesktopEngine::RestoredTab value{tab["id"].get<std::string>(),tab["url"].get<std::string>(),
          tab.contains("active") && tab["active"].is_boolean() && tab["active"].get<bool>()};
      if (tab.contains("partition")) {
        if (!tab["partition"].is_string() || tab["partition"].get_ref<const std::string&>().empty())
          throw std::runtime_error("Invalid storage partition in saved session. No tabs were opened.");
        value.partition = tab["partition"].get<std::string>();
      }
      if(tab.contains("name")&&tab["name"].is_string()) value.name=tab["name"].get<std::string>();
      if(!value.id.empty()) engine.restored_tabs.push_back(std::move(value));
    }
  }
  if (engine.restored_tabs.empty()) {
    if (!saved.is_object()) engine.initial_url = ReadProfile(std::filesystem::path(config.profile_dir) / "session_url.txt");
    if (engine.initial_url.empty() && !config.desktop_uri.empty() && !isolate_new_tabs)
      engine.initial_url = std::exchange(config.desktop_uri, {});
    if (engine.initial_url.empty()) engine.initial_url = home;
  }
}
void LinuxApp::Impl::Save() {
  try {
  const std::filesystem::path root(config.profile_dir);
  auto write_changed=[&](const char* file,std::string data,std::string& previous) {
    if(data!=previous) { AtomicWrite(root/file,data); previous=std::move(data); }
  };
  write_changed("bookmarks.json",desktop.bookmark_store().ToJson(),last_bookmarks);
  write_changed("history.json",desktop.history_store().ToJson(),last_history);
  DesktopEngine::SessionState session;
  if(!desktop.engine().GetSessionState(&session,std::chrono::milliseconds(100)).ok) return;
  json data{{"nextTabId",session.next_tab_id},{"tabs",json::array()}};
  for(const auto& tab:session.tabs) {
    if(!tab.persistent) continue;
    json item{{"id",tab.id},{"url",tab.url},{"active",tab.active}};
    if(tab.name) item["name"]=*tab.name;
    if(tab.partition) item["partition"]=*tab.partition;
    data["tabs"].push_back(item);
  }
  write_changed("session.json",data.dump(),last_session);
  } catch (const std::exception& error) {
    // Keep unsaved snapshots dirty and retry without unwinding through GTK.
    std::lock_guard lock(state_mutex); toast="Could not save browser data: "+std::string(error.what());
  }
}
const AppConfig& LinuxApp::config() const { return impl_->config; }
int LinuxApp::port() const { return impl_->desktop.http_server().bound_port(); }
bool LinuxApp::GuiAvailable() const { return KELPIE_LINUX_HAS_GTK; }
bool LinuxApp::MdnsActive() const { return false; }
std::string LinuxApp::MdnsStatusText() const { return "Local agent control"; }
std::string LinuxApp::RuntimeMode() const { return impl_->config.headless?"headless":"gui"; }
bool LinuxApp::HasNativeBrowser() const { return impl_->started; }
bool LinuxApp::ScreenshotSupported() const { return impl_->started; }
void LinuxApp::ResizeBrowserHost(int w,int h) {
  impl_->view_width=std::max(1,w); impl_->view_height=std::max(1,h);
  if(impl_->started) impl_->desktop.engine().ResizeViewport(w,h);
}
bool LinuxApp::FocusBrowser(bool value) { return impl_->desktop.engine().SendFocusEvent(value); }
bool LinuxApp::SendBrowserMouseMove(int x,int y,bool leave) { return impl_->desktop.engine().SendMouseMoveEvent(x,y,leave); }
bool LinuxApp::SendBrowserMouseClick(int x,int y,int button,bool up,int count) { return impl_->desktop.engine().SendMouseClickEvent(x,y,button,up,count); }
bool LinuxApp::SendBrowserMouseWheel(int x,int y,int dx,int dy) { return impl_->desktop.engine().SendMouseWheelEvent(x,y,dx,dy); }
void LinuxApp::InputModifiers(unsigned value) { impl_->desktop.engine().SetInputModifiers(value); }
bool LinuxApp::Key(int key,int native,unsigned modifiers,bool up) { return impl_->desktop.engine().SendKeyEvent(key,native,modifiers,up); }
bool LinuxApp::CommitText(const std::string& text,bool composition) { return impl_->desktop.engine().CommitText(text,composition); }
OffscreenFrame LinuxApp::ViewFrame() const { return impl_->desktop.engine().ViewFrame(); }
std::vector<std::uint8_t> LinuxApp::SnapshotBytes() const { return ViewFrame().pixels; }
void LinuxApp::SetFullscreen(bool value) { impl_->desired_fullscreen=value; }
bool LinuxApp::IsFullscreen() const { return impl_->fullscreen; }
bool LinuxApp::WantsFullscreen() const { return impl_->desired_fullscreen; }
void LinuxApp::ReportFullscreenState(bool value) { impl_->fullscreen=value; impl_->desired_fullscreen=value; }
std::pair<int,int> LinuxApp::TakeResizeRequest() { return {impl_->requested_width.exchange(0),impl_->requested_height.exchange(0)}; }
}  // namespace kelpie::linuxapp
