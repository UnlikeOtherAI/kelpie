#include "linux_desktop_internal.h"
#include "account_protocol.h"
#include "kelpie/response_helpers.h"
#include "kelpie/address_input.h"
#include "kelpie/network_traffic_store.h"
#include "account_login_surface.h"
#include "kelpie/account_login_window.h"
#include <algorithm>
#include <utility>
#if KELPIE_LINUX_HAS_GTK
#include <gio/gio.h>
#endif

namespace kelpie::linuxapp {
namespace {
std::optional<TabLease> Active(LinuxApp& app) {
  for(const auto& tab:app.Tabs()) if(tab.active) return TabLease{tab.id,tab.generation};
  return std::nullopt;
}
}
bool LinuxApp::OpenSystemBrowser(const std::string& url) {
#if KELPIE_LINUX_HAS_GTK
  auto* handler=g_app_info_get_default_for_uri_scheme(url.starts_with("http://") ? "http" : "https");
  if (!handler) return false;
  const char* id=g_app_info_get_id(handler);
  const char* executable=g_app_info_get_executable(handler);
  const auto name=executable?std::filesystem::path(executable).filename().string():std::string();
  const bool self=(id && std::string(id)=="kelpie.desktop") || name=="kelpie-linux" || name=="kelpie";
  GList uri{}; uri.data=const_cast<char*>(url.c_str());
  GError* error=nullptr;
  const bool launched=!self && g_app_info_launch_uris(handler,&uri,nullptr,&error);
  if (error) g_error_free(error);
  g_object_unref(handler);
  return launched;
#else
  return false;
#endif
}
std::vector<TabSnapshot> LinuxApp::Tabs() const {
  std::vector<TabSnapshot> tabs;
  if(impl_->started) impl_->desktop.engine().GetTabs(&tabs,std::chrono::milliseconds(50));
  std::erase_if(tabs, [](const TabSnapshot& tab) { return tab.is_popup; });
  return tabs;
}
bool LinuxApp::ChangeCompatibility(const TabLease& tab, bool enabled, bool refresh) {
  return impl_->started && impl_->desktop.ChangeCompatibility(tab, enabled, refresh);
}
void LinuxApp::NewTab(bool isolated, std::string url, std::function<void()> on_open) {
  if (impl_->connection) impl_->connection->UserTabChanged();
  NewTabRequest request;
  request.url = std::move(url);
  if (isolated || impl_->isolate_new_tabs) request.partition = "isolated-" + account::RandomAccountValue();
  // CEF initialises a new request context on GTK's owner thread. CreateTab
  // waits for this callback, so it must never wait on the same thread.
  if (request.partition) {
    if (impl_->opening.size() >= 8) { ShowToast("Wait for open tabs to finish loading."); return; }
    impl_->opening.push_back({std::async(std::launch::async, [this, request] {
      return Engine().CreateTab(request, nullptr, std::chrono::seconds(8));
    }), std::move(on_open)});
    return;
  }
  TabSnapshot tab;
  auto result = Engine().CreateTab(request, &tab, std::chrono::seconds(3));
  if (!result.ok) { ShowToast(result.message); return; }
  ActivateTab(tab.id);
  if (on_open) on_open();
}
bool LinuxApp::IsolateNewTabs() const { return impl_->isolate_new_tabs; }
void LinuxApp::SetIsolateNewTabs(bool enabled) {
  try {
    AtomicWrite(std::filesystem::path(impl_->config.profile_dir)/"isolate_new_tabs.txt",enabled?"true":"false");
    impl_->isolate_new_tabs=enabled;
  } catch(const std::exception& error) { ShowToast(error.what()); }
}
void LinuxApp::ActivateTab(const std::string& id) {
  if(impl_->connection)impl_->connection->UserTabChanged();
  for(const auto& tab:Tabs()) if(tab.id==id) {
    impl_->desktop.engine().ActivateTab({tab.id,tab.generation},std::chrono::seconds(1)); return;
  }
}
void LinuxApp::CloseTab(const std::string& id) {
  if(impl_->connection)impl_->connection->UserTabChanged();
  for(const auto& tab:Tabs()) if(tab.id==id) {
    impl_->desktop.engine().CloseTab({tab.id,tab.generation},std::chrono::seconds(1)); return;
  }
}
void LinuxApp::CycleTab(int direction) {
  auto tabs=Tabs(); if(tabs.empty()) return;
  for(std::size_t i=0;i<tabs.size();++i) if(tabs[i].active) {
    ActivateTab(tabs[(i+tabs.size()+direction)%tabs.size()].id); return;
  }
}
bool LinuxApp::Navigate(const std::string& url) {
  const auto resolved=kelpie::ResolveAddressInput(url);
  if(resolved.empty()) return false;
  auto result=impl_->desktop.engine().Navigate(Active(*this),resolved,nullptr,std::chrono::seconds(3));
  if(!result.ok) ShowToast(result.message); return result.ok;
}
bool LinuxApp::GoBack() { auto tab=Active(*this); return tab && impl_->desktop.engine().Back(*tab,nullptr,std::chrono::seconds(1)).ok; }
bool LinuxApp::GoForward() { auto tab=Active(*this); return tab && impl_->desktop.engine().Forward(*tab,nullptr,std::chrono::seconds(1)).ok; }
bool LinuxApp::Reload() { auto tab=Active(*this); return tab && impl_->desktop.engine().Reload(*tab,nullptr,std::chrono::seconds(1)).ok; }
bool LinuxApp::StopLoading() {
  auto tab = Active(*this);
  return tab && impl_->desktop.engine().StopLoading(*tab, nullptr, std::chrono::seconds(1)).ok;
}
bool LinuxApp::CanGoBack() const { for(auto& t:Tabs()) if(t.active) return t.can_go_back; return false; }
bool LinuxApp::CanGoForward() const { for(auto& t:Tabs()) if(t.active) return t.can_go_forward; return false; }
bool LinuxApp::IsLoading() const { for(auto& t:Tabs()) if(t.active) return t.is_loading; return false; }
std::string LinuxApp::CurrentUrl() const { for(auto& t:Tabs()) if(t.active) return t.url; return {}; }
std::string LinuxApp::CurrentTitle() const { for(auto& t:Tabs()) if(t.active) return t.title; return {}; }
std::string LinuxApp::HomeUrl() const { std::lock_guard lock(impl_->state_mutex); return impl_->home; }
void LinuxApp::SetHomeUrl(const std::string& url) {
  std::lock_guard lock(impl_->state_mutex);
  const auto next = url.empty() ? "kelpie://start" : url;
  AtomicWrite(std::filesystem::path(impl_->config.profile_dir)/"home_url.txt",next);
  impl_->home = next;
}
void LinuxApp::AddBookmark(const std::string& title,const std::string& url) {
  if(url.starts_with("kelpie:")||url=="about:blank") return;
  if(!impl_->account.StartBookmarkAction("add",{{"url",url},{"title",title}})) ShowToast("Favorites are syncing; try again shortly");
}
void LinuxApp::RemoveBookmark(const std::string& id) {
  if (!impl_->account.StartBookmarkAction("remove", {{"id",id}})) ShowToast("Favorites are syncing. Try again shortly.");
}
void LinuxApp::ClearBookmarks() { impl_->account.StartBookmarkAction("clear"); }
void LinuxApp::ClearHistory() { impl_->desktop.history_store().Clear(); impl_->Save(); }
std::string LinuxApp::BookmarksJson() const { return impl_->account.Bookmarks(); }
std::string LinuxApp::HistoryJson() const { return impl_->desktop.history_store().ToJson(); }
account::AccountState LinuxApp::AccountState() const { return impl_->account.State(); }
void LinuxApp::AccountSignIn() {
  if (!impl_->account.StartSignIn(impl_->config.profile_dir,[this](const std::string& url) {
    // Headless runs have no desktop to host the shared-profile login window.
    const auto window=[this](const std::string& login) {
      return OpenAccountLoginWindow(login,[this] { AccountSignOut(); });
    };
    return account::OpenLoginSurface(url,!impl_->config.headless,window,OpenSystemBrowser)!=account::LoginSurface::kNone;
  })) ShowToast("Please wait for the current account request.");
}
void LinuxApp::AccountSignOut() { if(impl_->connection)impl_->connection->SignOut(); impl_->account.SignOut(); }
std::string LinuxApp::NessieStatus() const { return impl_->connection?impl_->connection->Status():"Nessie unavailable"; }
bool LinuxApp::NessiePaused() const { return impl_->connection && impl_->connection->paused(); }
bool LinuxApp::NessieEnabled() const { return impl_->connection && impl_->connection->enabled(); }
void LinuxApp::NessiePause() { if(impl_->connection)impl_->connection->Pause(!impl_->connection->paused()); }
void LinuxApp::NessieEnable() { if(impl_->connection)impl_->connection->Enable(!impl_->connection->enabled()); }
void LinuxApp::AccountRefresh() { impl_->account.StartBookmarkAction("refresh"); }
void LinuxApp::ShowToast(const std::string& message) { std::lock_guard lock(impl_->state_mutex); impl_->toast=message; }
std::string LinuxApp::ConsumeToast() { std::lock_guard lock(impl_->state_mutex); return std::exchange(impl_->toast,{}); }
LinuxApp::json LinuxApp::Impl::GetDeviceInfo() const {
  auto snapshot=device.Collect(); snapshot.ip="127.0.0.1";
  auto data=device.ToJson(snapshot,desktop.http_server().bound_port(),view_width,view_height,false,started,"",KELPIE_LINUX_VERSION,0);
  data["controlMode"]="computer"; data["success"]=true; return data;
}
LinuxApp::json LinuxApp::DeviceInfo() const { return impl_->GetDeviceInfo(); }
LinuxApp::json LinuxApp::Capabilities() const { return impl_->desktop.router().Dispatch("get-capabilities",{}).body; }
LinuxApp::json LinuxApp::ReportIssue(const json& params) { int status; return HandleApiRequest("report-issue",params,&status); }
LinuxApp::json LinuxApp::HandleApiRequest(std::string_view endpoint,const json& params,int* status) {
  auto response=impl_->desktop.router().Dispatch(endpoint,params); if(status)*status=response.status_code; return response.body;
}
LinuxApp::json LinuxApp::ConsoleMessages(const std::optional<std::string>& level) const {
  json params=json::object(); if(level) params["level"]=*level;
  return impl_->desktop.router().Dispatch("get-console-messages",params).body;
}
std::string LinuxApp::NetworkLog() const { return impl_->desktop.network_store().ToJson(); }
void LinuxApp::ClearNetworkLog() { impl_->desktop.network_store().Clear(); }
LinuxApp::json LinuxApp::NetworkEntries(const std::optional<std::string>& method,const std::optional<std::string>& type,const std::optional<std::string>& source) const {
  json params=json::object(); if(method)params["method"]=*method; if(type)params["type"]=*type; if(source)params["source"]=*source;
  return impl_->desktop.router().Dispatch("get-network-log",params).body;
}
}  // namespace kelpie::linuxapp
