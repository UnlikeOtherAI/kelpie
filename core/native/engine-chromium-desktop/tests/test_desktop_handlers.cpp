#include "kelpie/cef_renderer.h"

#include <cassert>
#include <cstdlib>
#undef assert
#define assert(expression) do { if (!(expression)) std::abort(); } while (false)

#include "kelpie/base64.h"
#include "kelpie/desktop_router.h"
#include "kelpie/handler_context.h"
#include "handlers/bookmark_handler.h"
#include "handlers/browser_mgmt_handler.h"
#include "handlers/cookie_handler.h"
#include "handlers/console_handler.h"
#include "handlers/device_handler.h"
#include "handlers/dialog_handler.h"
#include "handlers/navigation_handler.h"
#include "handlers/dom_handler.h"
#include "handlers/evaluate_handler.h"
#include "handlers/history_handler.h"
#include "handlers/inspection_handler.h"
#include "handlers/interaction_handler.h"
#include "handlers/network_handler.h"
#include "handlers/partition_handler.h"
#include "handlers/renderer_handler.h"
#include "handlers/screenshot_handler.h"
#include "handlers/shell_handler.h"
#include "handlers/viewport_handler.h"

namespace {
class StubDeviceInfoProvider final : public kelpie::DeviceInfoProvider {
 public:
  nlohmann::json GetDeviceInfo() const override { return {{"name", "Stub Desktop"}}; }
  kelpie::StringMap GetMdnsMetadata() const override { return {{"name", "Stub Desktop"}}; }
};

class MockControl final : public kelpie::DesktopBrowserControl {
 public:
  std::string last_script;
  Json last_input;
  bool reject_input = false;
  kelpie::TabLease last_lease; nlohmann::json last_cookie; std::string last_devtools_method; nlohmann::json last_devtools_params; bool stale = false; bool timeout_eval = false; std::uint64_t nav_requested = 1; std::uint64_t nav_completed = 1; std::string nav_error; int nav_polls = 0;
  bool owned_navigation = false; bool replace_owned_navigation = false; std::string owned_destination; std::string owned_source_version="source-doc"; std::string owned_new_version="owned-doc";
  kelpie::TabSnapshot first{"first", 3, "https://one.test", "One", true};
  kelpie::TabSnapshot second{"second", 9, "https://two.test", "Two", false};
  kelpie::TabSnapshot popup = [] {
    kelpie::TabSnapshot tab{"popup-1", 1, "https://auth.test/oauth", "Sign In", false};
    tab.is_popup = true;
    tab.opener_tab_id = "first";
    return tab;
  }();
  bool include_popup = false;
  kelpie::BrowserControlResult SetCompatibility(kelpie::TabLease lease,
                                                std::shared_ptr<const Json> capture, Timeout) override {
    auto& tab = lease.id == second.id ? second : first;
    if (tab.generation != lease.generation) return kelpie::BrowserControlResult::Failure("TAB_STALE", "changed");
    tab.compatibility = std::move(capture);
    return kelpie::BrowserControlResult::Success(tab);
  }
  std::string popup_screenshot_base64;
  const kelpie::TabSnapshot& TabFor(const std::string& id) const {
    if (id == "popup-1") return popup;
    if (id == "second") return second;
    return first;
  }
  kelpie::BrowserControlResult GetTabs(std::vector<kelpie::TabSnapshot>* tabs, Timeout) override {
    *tabs = include_popup ? std::vector<kelpie::TabSnapshot>{first, second, popup}
                          : std::vector<kelpie::TabSnapshot>{first, second};
    return kelpie::BrowserControlResult::Success();
  }
  kelpie::BrowserControlResult GetNavigationState(kelpie::TabLease lease, kelpie::BrowserNavigationState* state, Timeout) override {
    ++nav_polls;
    if (owned_navigation && !lease.document_version) {
      first.document_version = owned_new_version;
      first.url = owned_destination;
      const auto authority_end=first.url.find_first_of("/?#",first.url.find("://")+3);
      if(authority_end==std::string::npos)first.url.push_back('/');
      first.title = "Owned destination";
      if (replace_owned_navigation) { ++nav_requested; first.document_version="human-doc"; first.url="https://human.test"; }
    }
    if (nav_error.empty() && nav_completed == 0 && nav_polls >= 2) nav_completed = nav_requested;
    auto tab = TabFor(lease.id);
    if (owned_navigation && lease.document_version) { tab.document_version=owned_source_version; tab.url="https://one.test"; }
    *state = {tab, nav_requested, nav_completed, nav_error};
    return kelpie::BrowserControlResult::Success(state->tab);
  }
  kelpie::BrowserControlResult ResolveTab(const std::optional<std::string>& id, const std::optional<std::uint64_t>& gen, kelpie::TabLease* lease, Timeout) override {
    const auto& tab = id ? TabFor(*id) : first;
    if (stale || (gen && *gen != tab.generation)) return kelpie::BrowserControlResult::Failure("TAB_STALE", "tab lease is stale");
    *lease={tab.id,tab.generation}; last_lease=*lease; return kelpie::BrowserControlResult::Success(tab);
  }
  kelpie::NewTabRequest last_new_tab; std::string last_deleted_partition; bool partition_deleting=false; bool partitions_supported=true;
  kelpie::BrowserControlResult CreateTab(const kelpie::NewTabRequest& request, kelpie::TabSnapshot* tab, Timeout) override {
    last_new_tab=request;
    if (partition_deleting && request.partition) return kelpie::BrowserControlResult::Failure("PARTITION_DELETING", "partition is being deleted");
    kelpie::TabSnapshot created=second; created.name=request.name; created.partition=request.partition;
    if (request.partition) created.persistent=request.persistent;
    *tab=created; return kelpie::BrowserControlResult::Success(created);
  }
  kelpie::BrowserControlResult GetPartitions(std::vector<kelpie::PartitionInfo>* out, Timeout) override {
    if (!partitions_supported) return kelpie::DesktopBrowserControl::GetPartitions(out, Timeout::zero());
    *out={{"work",2,true},{"scratch",1,false}}; return kelpie::BrowserControlResult::Success();
  }
  kelpie::BrowserControlResult DeletePartition(const std::string& id, kelpie::PartitionDeletion* out, Timeout) override {
    last_deleted_partition=id;
    *out={id=="work", id=="work" ? std::size_t{2} : std::size_t{0}};
    return kelpie::BrowserControlResult::Success();
  }
  kelpie::BrowserControlResult ActivateTab(kelpie::TabLease lease, Timeout) override { last_lease=lease; return kelpie::BrowserControlResult::Success(lease.id == "popup-1" ? popup : second); }
  kelpie::BrowserControlResult CloseTab(kelpie::TabLease lease, Timeout) override { last_lease=lease; return kelpie::BrowserControlResult::Success(lease.id == "popup-1" ? first : second); }
  kelpie::BrowserControlResult Navigate(std::optional<kelpie::TabLease> lease, std::string url, kelpie::TabSnapshot* tab, Timeout) override { last_lease=*lease; if (owned_navigation) { owned_destination=url; nav_requested++; nav_completed=nav_requested; first.url=url; first.document_version=owned_new_version; first.title="Owned destination"; } const auto& target = lease && lease->id == "popup-1" ? popup : first; *tab=target; return kelpie::BrowserControlResult::Success(target); }
  kelpie::BrowserControlResult Back(kelpie::TabLease lease, kelpie::TabSnapshot* tab, Timeout) override { last_lease=lease; *tab=first; return kelpie::BrowserControlResult::Success(first); }
  kelpie::BrowserControlResult Forward(kelpie::TabLease lease, kelpie::TabSnapshot* tab, Timeout) override { last_lease=lease; *tab=first; return kelpie::BrowserControlResult::Success(first); }
  kelpie::BrowserControlResult Reload(kelpie::TabLease lease, kelpie::TabSnapshot* tab, Timeout) override { last_lease=lease; *tab=first; return kelpie::BrowserControlResult::Success(first); }
  kelpie::BrowserControlResult Evaluate(kelpie::TabLease lease, std::string script, Json* value, Timeout) override {
    last_lease = lease;
    last_script = script;
    if (timeout_eval) return kelpie::BrowserControlResult::Failure("TIMEOUT", "evaluation timed out");
    if (script.find("return {x, y, appliedX, appliedY}") != std::string::npos) {
      *value = {{"x", 12.5}, {"y", 23}, {"appliedX", 12.5}, {"appliedY", 23}};
    } else if (script.find("readyState") != std::string::npos) {
      *value = "complete";
    } else if (script.find("attached") != std::string::npos) {
      *value = {{"attached", true}, {"visible", true}, {"text", "matched"}};
    } else if (script.find("found") != std::string::npos) {
      *value = {{"found", true}, {"text", "matched"}};
    } else {
      *value = {{"elements", nlohmann::json::array()}, {"count", 0}};
    }
    return kelpie::BrowserControlResult::Success(TabFor(lease.id));
  }
  std::string last_screenshot_format; std::optional<int> last_screenshot_quality;
  kelpie::BrowserControlResult Screenshot(kelpie::TabLease lease, kelpie::BrowserScreenshot* image, Timeout) override {
    last_lease=lease; last_screenshot_format=image->format; last_screenshot_quality=image->quality;
    image->mime_type="image/"+image->format;
    image->base64_data=(lease.id == "popup-1" && !popup_screenshot_base64.empty()) ? popup_screenshot_base64 : "AA==";
    return kelpie::BrowserControlResult::Success(lease.id == "popup-1" ? popup : second);
  }
  kelpie::BrowserControlResult GetCookies(kelpie::TabLease lease, const Json&, Json* out, Timeout) override { last_lease=lease; *out=nlohmann::json::array({{{"name","a"},{"value","b"}}}); return kelpie::BrowserControlResult::Success(second); }
  kelpie::BrowserControlResult SetCookies(kelpie::TabLease lease, const Json& cookies, Json* out, Timeout) override { last_lease=lease; last_cookie=cookies; *out={{"set",true}}; return kelpie::BrowserControlResult::Success(second); }
  kelpie::BrowserControlResult DeleteCookies(kelpie::TabLease lease, const Json&, Json* out, Timeout) override { last_lease=lease; *out={{"deleted",1}}; return kelpie::BrowserControlResult::Success(second); }
  kelpie::BrowserControlResult DispatchTrustedInput(kelpie::TabLease lease, const Json& input, Json* out, Timeout) override {
    last_lease = lease;
    last_input = input;
    if (reject_input) return kelpie::BrowserControlResult::Failure("TAB_NOT_FOUND", "The tab is stale");
    *out = {{"trusted", true}};
    return kelpie::BrowserControlResult::Success(second);
  }
  kelpie::BrowserControlResult GetDialog(kelpie::TabLease lease, Json* out, Timeout) override { last_lease=lease; *out={{"showing",true},{"dialog",{{"type","alert"},{"message","hi"},{"defaultValue",nullptr}}}}; return kelpie::BrowserControlResult::Success(lease.id == "popup-1" ? popup : second); }
  kelpie::BrowserControlResult HandleDialog(kelpie::TabLease lease, const Json&, Json* out, Timeout) override { last_lease=lease; *out={{"action","accept"},{"dialogType","confirm"}}; return kelpie::BrowserControlResult::Success(lease.id == "popup-1" ? popup : second); }
  kelpie::BrowserControlResult DevTools(kelpie::TabLease lease, std::string method, const Json& params, Json* out, Timeout) override {
    last_lease=lease; last_devtools_method=std::move(method); last_devtools_params=params;
    *out={{"nodes", nlohmann::json::array({{{"nodeId","root"}, {"role", {{"value","button"}}}}})}};
    return kelpie::BrowserControlResult::Success(second);
  }
};
}  // namespace

static void TestCompatibility() {
  MockControl control;
  kelpie::DesktopHandlerRuntime runtime;
  runtime.browser_control = &control;
  int captures = 0;
  bool replace = false;
  runtime.capture_compatibility = [&](bool refresh) {
    if (replace) ++control.second.generation;
    if (refresh || !captures) ++captures;
    return nlohmann::json{{"success", true}, {"cached", !refresh}, {"profile", {{"capturedAt", captures}}},
                          {"overrides", {{"userAgent", "Example"}, {"acceptLanguage", "en"}}}};
  };
  kelpie::DesktopRouter router;
  kelpie::BrowserManagementHandler handler(runtime);
  handler.Register(router);
  const auto status = [&](const char* id) { return router.Dispatch("get-compatibility-mode", {{"tabId", id}}).body; };
  assert(!status("first").at("enabled") && captures == 0);
  assert(router.Dispatch("set-compatibility-mode", {{"enabled", true}}).status_code == 400);
  assert(router.Dispatch("refresh-compatibility-mode", {{"tabId", ""}}).body["error"]["code"] == "INVALID_PARAMS");
  assert(router.Dispatch("set-compatibility-mode", {{"tabId", "first"}, {"enabled", "no"}}).status_code == 400);
  assert(captures == 0);
  auto enabled = router.Dispatch("set-compatibility-mode", {{"tabId", "second"}, {"enabled", true}});
  assert(enabled.body.at("applied").size() == 2 && status("second").at("enabled"));
  assert(!status("first").at("enabled") && control.first.active && !control.second.active);
  assert(router.Dispatch("refresh-compatibility-mode", nlohmann::json::object()).body["profile"]["capturedAt"] == 2);
  assert(status("second")["profile"]["capturedAt"] == 1);
  assert(router.Dispatch("refresh-compatibility-mode", {{"tabId", "second"}}).body["enabled"]);
  assert(status("second")["profile"]["capturedAt"] == 3);
  assert(!router.Dispatch("set-compatibility-mode", {{"tabId", "second"}, {"enabled", false}}).body.at("enabled"));
  assert(!status("second").contains("profile") && captures == 3);
  replace = true;
  assert(router.Dispatch("refresh-compatibility-mode", {{"tabId", "second"}}).body["error"]["code"] == "TAB_STALE");
  assert(!control.first.compatibility && !control.second.compatibility);
}

int main() {
  TestCompatibility();
  kelpie::CefRenderer renderer; kelpie::HandlerContext context(&renderer); kelpie::BookmarkStore bookmarks; kelpie::HistoryStore history; kelpie::ConsoleStore console; kelpie::NetworkTrafficStore network; StubDeviceInfoProvider device_info; MockControl control;
  int width=1280,height=720;
  kelpie::DesktopHandlerRuntime runtime; runtime.handler_context=&context; runtime.browser_control=&control; runtime.bookmark_store=&bookmarks; runtime.history_store=&history; runtime.console_store=&console; runtime.network_store=&network; runtime.device_info_provider=&device_info;
  runtime.set_home=[](std::string){ return kelpie::BrowserControlResult::Success(); }; runtime.get_home=[](std::string* url){ *url="https://home.test"; return kelpie::BrowserControlResult::Success(); }; runtime.show_native_toast=[](std::string){ return kelpie::BrowserControlResult::Success(); }; runtime.set_native_fullscreen=[](bool){ return kelpie::BrowserControlResult::Success(); }; runtime.get_native_fullscreen=[](bool* enabled){ *enabled=true; return kelpie::BrowserControlResult::Success(); }; runtime.request_shutdown=[](){ return kelpie::BrowserControlResult::Success(); };
  runtime.renderer_supplier=[](){return kelpie::SuccessResponse({{"current","chromium"},{"available",{"chromium"}}});};
  runtime.viewport_supplier=[&](){return nlohmann::json{{"width",width},{"height",height},{"devicePixelRatio",1.0}};}; runtime.resize_viewport=[&](int w,int h){width=w;height=h;return true;}; runtime.reset_viewport=[&](){width=1280;height=720;return true;};
  kelpie::DesktopRouter router; kelpie::BookmarkHandler bookmark_handler(runtime); kelpie::HistoryHandler history_handler(runtime); kelpie::RendererHandler renderer_handler(runtime); kelpie::ViewportHandler viewport_handler(runtime); kelpie::DomHandler dom(runtime); kelpie::EvaluateHandler evaluate(runtime); kelpie::InteractionHandler interaction(runtime); kelpie::CookieHandler cookies(runtime); kelpie::DialogHandler dialogs(runtime); kelpie::InspectionHandler inspection(runtime); kelpie::ConsoleHandler console_handler(runtime); kelpie::NetworkHandler network_handler(runtime); kelpie::ShellHandler shell(runtime); kelpie::DeviceHandler device_handler(runtime); kelpie::BrowserManagementHandler browser_handler(runtime); kelpie::PartitionHandler partition_handler(runtime); kelpie::NavigationHandler navigation_handler(runtime);
  bookmark_handler.Register(router); history_handler.Register(router); renderer_handler.Register(router); viewport_handler.Register(router); dom.Register(router); evaluate.Register(router); interaction.Register(router); cookies.Register(router); dialogs.Register(router); inspection.Register(router); console_handler.Register(router); network_handler.Register(router); shell.Register(router); device_handler.Register(router); browser_handler.Register(router); partition_handler.Register(router); navigation_handler.Register(router);
  auto page = router.Dispatch("get-page-text", {{"tabId", "second"}, {"generation", 9}});
  assert(page.body["success"] == true && control.last_lease.id == "second");
  assert(control.last_script.find("accessibleLabels") != std::string::npos);
  assert(control.last_script.find("aria-labelledby") != std::string::npos);
  assert(control.last_script.find("querySelector('title')") != std::string::npos);
  control.timeout_eval = true;
  assert(router.Dispatch("get-page-text", {{"tabId", "second"}}).body["error"]["code"] == "TIMEOUT");
  control.timeout_eval = false;
  auto add=router.Dispatch("bookmarks-add",{{"url","https://example.com"},{"title","Example"}}); assert(add.status_code==200); assert(add.body["bookmarks"].size()==1);
  assert(router.Dispatch("get-bookmarks",nlohmann::json::object()).body["bookmarks"].size()==1); history.Record("https://example.com","Example"); assert(router.Dispatch("get-history",{{"limit",10}}).body["entries"].size()==1);
  assert(router.Dispatch("get-renderer",nlohmann::json::object()).body["current"]=="chromium"); assert(router.Dispatch("resize-viewport",{{"width",390},{"height",844}}).body["viewport"]["width"]==390); assert(router.Dispatch("reset-viewport",nlohmann::json::object()).body["viewport"]["width"]==1280);
  assert(router.Dispatch("resize-viewport",{{"width","390"},{"height",844}}).status_code==400); assert(router.Dispatch("resize-viewport",{{"width",0},{"height",844}}).status_code==400); assert(router.Dispatch("get-viewport",{{"tabId","second"}}).status_code==400);
  // A whole number past `int` was narrowed silently, so 4294967297 arrived as 1
  // and satisfied the bounds it should have failed.
  assert(router.Dispatch("resize-viewport",{{"width",4294967297LL},{"height",844}}).status_code==400);
  assert(router.Dispatch("resize-viewport",{{"width",390},{"height",-4294967295LL}}).status_code==400);
  assert(router.Dispatch("set-home", {{"url", "https://home.test"}}).status_code == 200); assert(router.Dispatch("get-home", nlohmann::json::object()).body["url"] == "https://home.test"); assert(router.Dispatch("toast", {{"message", "ready"}}).status_code == 200); assert(router.Dispatch("set-fullscreen", {{"enabled", true}}).status_code == 200); assert(router.Dispatch("get-fullscreen", nlohmann::json::object()).body["fullscreen"] == true); assert(router.Dispatch("close-browser", nlohmann::json::object()).body["accepted"] == true);
  const nlohmann::json second={{"tabId","second"},{"generation",9}};
  auto dom_result=router.Dispatch("query-selector",{{"tabId","second"},{"generation",9},{"selector","div"}}); assert(dom_result.status_code==200); assert(control.last_lease.id=="second" && control.last_lease.generation==9);
  auto cookie_result=router.Dispatch("get-cookies",second); assert(cookie_result.status_code==200 && control.last_lease.id=="second");
  assert(router.Dispatch("set-cookie",{{"tabId","second"},{"generation",9},{"name","empty"},{"value",""},{"sameSite","lax"}}).status_code==200);
  assert(control.last_cookie["sameSite"] == "Lax");
  assert(router.Dispatch("set-cookie",{{"tabId","second"},{"generation",9},{"name","bad"},{"value",""},{"sameSite","invalid"}}).status_code==400);
  assert(router.Dispatch("delete-cookies",{{"tabId","second"},{"generation",9},{"domain","example.test"}}).status_code==200);
  assert(router.Dispatch("set-storage",{{"tabId","second"},{"generation",9},{"key","empty"},{"value",""}}).status_code==200);
  assert(router.Dispatch("fill",{{"tabId","second"},{"generation",9},{"selector","#name"},{"value",""}}).status_code==200);
  control.second.document_version = "second-doc";
  const nlohmann::json tap = {{"x", 12.5}, {"y", 23}, {"tabId", "second"}, {"generation", 9}};
  auto tapped = router.Dispatch("tap", tap);
  assert(tapped.status_code == 200 && tapped.body["appliedX"] == 12.5 && tapped.body["input"]["trusted"] == true);
  assert(tapped.body["tab"]["id"] == "second" && control.last_lease.document_version == "second-doc");
  assert(control.last_input == nlohmann::json({{"type", "tap"}, {"x", 12.5}, {"y", 23}}));
  assert(control.last_script.find(R"("59,130,246","circle",550)") != std::string::npos);
  auto marked = tap;
  marked["marker"] = {{"style", "crosshair-coordinates"}, {"durationMs", 2147483647}};
  assert(router.Dispatch("tap", marked).status_code == 200);
  assert(control.last_script.find(R"("crosshair-coordinates",2147483647)") != std::string::npos);
  control.last_script.clear();
  for (const auto& invalid : {nlohmann::json(nullptr), nlohmann::json{{"style", "ring"}},
                              nlohmann::json{{"durationMs", true}}, nlohmann::json{{"durationMs", 1.5}},
                              nlohmann::json{{"durationMs", 2147483648LL}}, nlohmann::json{{"extra", 0}}}) {
    marked["marker"] = invalid;
    assert(router.Dispatch("tap", marked).status_code == 400);
  }
  auto window_tap = tap;
  window_tap["windowId"] = "other-window";
  assert(router.Dispatch("tap", window_tap).status_code == 400);
  {
    kelpie::ScopedBrowserControlLease owned({"first", 3, "first-doc"});
    assert(router.Dispatch("tap", tap).body["error"]["code"] == "TAB_STALE");
  }
  assert(control.last_script.empty());
  control.reject_input = true;
  assert(router.Dispatch("tap", tap).body["error"]["code"] == "TAB_NOT_FOUND");
  control.reject_input = false;
  auto dialog_result=router.Dispatch("handle-dialog",{{"tabId","second"},{"generation",9},{"action","accept"}}); assert(dialog_result.status_code==200 && control.last_lease.id=="second");
  assert(dialog_result.body["action"]=="accept" && dialog_result.body["dialogType"]=="confirm");
  auto shown=router.Dispatch("get-dialog",{{"tabId","second"},{"generation",9}}); assert(shown.body["showing"]==true && shown.body["dialog"]["type"]=="alert");
  console.Append({.level = kelpie::ConsoleLevel::kError, .text = "other tab", .tab_id = "first"});
  console.Append({.level = kelpie::ConsoleLevel::kError, .text = "this tab", .tab_id = "second"});
  const auto console_result = router.Dispatch("get-console-messages", second).body;
  assert(console_result["count"] == 1 && console_result["messages"][0]["text"] == "this tab");
  assert(console_result["hasMore"] == false);
  assert(router.Dispatch("get-js-errors", second).body["errors"][0]["text"] == "this tab");

  network.Append({.method = "GET", .url = "https://other.test", .status_code = 404, .tab_id = "first"});
  network.Append({.method = "POST", .url = "https://test.local/api", .status_code = 404,
                  .tab_id = "second", .resource_type = "Fetch", .status_text = "Not Found"});
  network.Append({.method = "GET", .url = "https://test.local/script", .status_code = 204,
                  .tab_id = "second", .resource_type = "Script"});
  network.Append({.method = "GET", .url = "https://test.local/aborted", .tab_id = "second",
                  .resource_type = "XHR", .failure = "net::ERR_FAILED"});
  const auto network_result = router.Dispatch("get-network-log", second).body;
  assert(network_result["count"] == 3 && network_result["summary"]["errors"] == 2);
  auto error_filter = second;
  error_filter["status"] = "error";
  const auto requests = router.Dispatch("get-network-log", error_filter).body;
  assert(requests["count"] == 2 && requests["summary"]["totalRequests"] == 3);
  assert(requests["entries"][0]["status"] == 404 && requests["entries"][0]["method"] == "POST");
  assert(requests["entries"][0]["type"] == "fetch" && requests["entries"][0]["statusText"] == "Not Found");
  assert(requests["entries"][1]["status"].is_null() && requests["entries"][1]["failure"] == "net::ERR_FAILED");
  assert(router.Dispatch("get-network-log", {{"generation", 9}}).status_code == 400);
  auto bad_generation=router.Dispatch("get-page-text",{{"generation","nine"}}); assert(bad_generation.status_code==400);
  auto bad_storage=router.Dispatch("get-storage",{{"type",7}}); assert(bad_storage.status_code==400);
  assert(router.Dispatch("resize-viewport", {{"width", 4294967297ULL}, {"height", 720}}).status_code == 400);
  assert(router.Dispatch("get-console-messages", {{"limit", "many"}}).status_code == 400);
  assert(router.Dispatch("wait-for-element", {{"selector", "#ready"}, {"state", "visible"}, {"tabId", "second"}, {"generation", 9}}).body["state"] == "visible");
  // Completion is an engine-tracked request, not an old document.readyState.
  assert(router.Dispatch("wait-for-navigation", second).status_code == 200);
  control.nav_polls = 0; control.nav_requested = 2; control.nav_completed = 0;
  assert(router.Dispatch("wait-for-navigation", second).status_code == 200);
  control.nav_error = "DNS failed"; control.nav_requested = 3; control.nav_completed = 0; control.nav_polls = 0;
  assert(router.Dispatch("wait-for-navigation", second).status_code == 502); control.nav_error.clear(); control.nav_completed = 3;
  // navigate answers only once its load has finished (docs/api/core.md).
  control.nav_polls = 0; control.nav_requested = 4; control.nav_completed = 0;
  auto loaded = router.Dispatch("navigate", {{"url", "https://two.test"}});
  assert(loaded.status_code == 200 && control.nav_completed == 4 && control.nav_polls >= 2 && loaded.body.contains("loadTime"));
  // Account navigation retains its source pin for dispatch, then transfers only
  // one observed document transition while preserving the job's active lease.
  control.owned_navigation=true; control.replace_owned_navigation=false; control.nav_requested=20; control.nav_completed=20;
  control.first.document_version=control.owned_source_version; control.first.url="https://one.test"; control.first.title="One";
  auto owned_cancel=std::make_shared<const std::atomic<bool>>(false);
  auto owned_deadline=std::chrono::steady_clock::now()+std::chrono::seconds(5);
  nlohmann::json owned_goto;
  { kelpie::ScopedBrowserControlLease job(kelpie::TabLease{"first",3,control.owned_source_version,owned_cancel,owned_deadline,true});
    owned_goto=router.Dispatch("navigate",{{"tabId","first"},{"generation",3},{"url","https://owned.test"}}).body; }
  assert(owned_goto["success"]==true && owned_goto["url"]=="https://owned.test/");
  assert(control.last_lease.cancelled==owned_cancel && control.last_lease.deadline==owned_deadline && control.last_lease.require_active);
  control.replace_owned_navigation=true; control.nav_requested=30; control.nav_completed=30;
  control.first.document_version=control.owned_source_version; control.first.url="https://one.test"; control.first.title="One";
  { kelpie::ScopedBrowserControlLease job(kelpie::TabLease{"first",3,control.owned_source_version,owned_cancel,owned_deadline,true});
    auto human_race=router.Dispatch("navigate",{{"tabId","first"},{"generation",3},{"url","https://owned.test"}});
    assert(human_race.body["success"]==false && human_race.body["error"]["code"]=="NAVIGATION_ERROR"); }
  control.owned_navigation=false; control.replace_owned_navigation=false;
  control.first.document_version="source-doc"; control.first.url="https://one.test";
  { kelpie::ScopedBrowserControlLease job(kelpie::TabLease{"first",3,std::string("source-doc"),owned_cancel,owned_deadline,true});
    auto current=router.Dispatch("get-current-url",{{"tabId","first"},{"generation",3}});
    assert(current.body["success"]==true && current.body["url"]=="https://one.test"); }
  control.nav_error = "DNS failed"; control.nav_requested = 5; control.nav_completed = 0; control.nav_polls = 0;
  assert(router.Dispatch("navigate", {{"url", "https://two.test"}}).status_code == 502); control.nav_error.clear(); control.nav_completed = 5;
  auto a11y=router.Dispatch("get-accessibility-tree", {{"tabId", "second"}, {"generation", 9}, {"interactableOnly", true}, {"maxDepth", 2}});
  assert(a11y.status_code == 200 && control.last_devtools_method == "Accessibility.getFullAXTree" && a11y.body["count"] == 1);
  assert(router.Dispatch("find-input", {{"tabId", "second"}, {"generation", 9}, {"placeholder", "Email"}}).status_code == 200);
  assert(router.Dispatch("find-input", {{"tabId", "second"}, {"generation", 9}}).status_code == 400);
  // get-device-info must answer 200: the router keys the HTTP status and the
  // MCP isError flag off `success`, so a bare provider payload became a 400.
  auto device=router.Dispatch("get-device-info", nlohmann::json::object());
  assert(device.status_code==200);
  assert(device.body["success"]==true);
  assert(device.body["name"]=="Stub Desktop");
  // --- Storage partitions ---------------------------------------------------
  // A plain new-tab stays in the default store and reports no partition fields.
  auto plain_tab=router.Dispatch("new-tab",{{"url","https://example.test"}});
  assert(plain_tab.status_code==200);
  assert(!plain_tab.body["tab"].contains("partition") && !plain_tab.body["tab"].contains("name"));
  assert(!plain_tab.body["tab"].contains("persistent"));
  assert(!control.last_new_tab.partition.has_value() && control.last_new_tab.persistent);
  auto new_tab_cancel=std::make_shared<const std::atomic<bool>>(false);
  const auto new_tab_deadline=std::chrono::steady_clock::now()+std::chrono::seconds(4);
  { kelpie::ScopedBrowserControlLease job(kelpie::TabLease{{},{},std::nullopt,new_tab_cancel,new_tab_deadline,false});
    assert(router.Dispatch("new-tab",{{"url","https://example.test"}}).status_code==200); }
  assert(control.last_new_tab.cancelled==new_tab_cancel && control.last_new_tab.deadline==new_tab_deadline);
  // name/partition/persistent travel through to the engine and back out again.
  auto isolated=router.Dispatch("new-tab",{{"url","https://example.test"},{"name","Sam"},{"partition","sam.eng-lead"},{"persistent",false}});
  assert(isolated.status_code==200);
  assert(isolated.body["tab"]["partition"]=="sam.eng-lead");
  assert(isolated.body["tab"]["name"]=="Sam");
  assert(isolated.body["tab"]["persistent"]==false);
  assert(control.last_new_tab.partition && *control.last_new_tab.partition=="sam.eng-lead");
  assert(!control.last_new_tab.persistent);
  // Every rejection the shared validator makes is a 400 INVALID_PARTITION, not
  // a generic INVALID_PARAMS, and the message names the offending string.
  for (const char* rejected : {"has space", "default", "ephemeral-1", "...", ""}) {
    auto invalid=router.Dispatch("new-tab",{{"partition",rejected}});
    assert(invalid.status_code==400);
    assert(invalid.body["error"]["code"]=="INVALID_PARTITION");
    assert(invalid.body["error"]["message"].get<std::string>().find(rejected)!=std::string::npos);
  }
  assert(router.Dispatch("new-tab",{{"partition",7}}).status_code==400);
  assert(router.Dispatch("new-tab",{{"name",std::string(201,'x')}}).status_code==400);
  assert(router.Dispatch("new-tab",{{"name",std::string(200,'x')}}).status_code==200);
  assert(router.Dispatch("new-tab",{{"persistent","yes"}}).status_code==400);
  // A partition mid-teardown refuses the tab rather than binding it to a store
  // that is about to disappear.
  control.partition_deleting=true;
  auto deleting=router.Dispatch("new-tab",{{"partition","sam.eng-lead"}});
  assert(deleting.status_code==409 && deleting.body["error"]["code"]=="PARTITION_DELETING");
  control.partition_deleting=false;
  auto listed=router.Dispatch("get-partitions",nlohmann::json::object());
  assert(listed.status_code==200 && listed.body["partitions"].size()==2);
  assert(listed.body["partitions"][0]["id"]=="work" && listed.body["partitions"][0]["tabCount"]==2);
  assert(listed.body["partitions"][0]["persistent"]==true);
  assert(listed.body["partitions"][1]["persistent"]==false);
  assert(!listed.body["partitions"][0].contains("sizeBytes"));
  assert(router.Dispatch("get-partitions",{{"tabId","second"}}).status_code==400);
  auto deleted=router.Dispatch("delete-partition",{{"id","work"}});
  assert(deleted.status_code==200 && deleted.body["deleted"]=="work");
  assert(deleted.body["tabsClosed"]==2 && deleted.body["existed"]==true);
  // Idempotent: a second delete is a success that admits the id was unknown.
  auto again=router.Dispatch("delete-partition",{{"id","gone-1"}});
  assert(again.status_code==200 && again.body["existed"]==false && again.body["tabsClosed"]==0);
  assert(router.Dispatch("delete-partition",nlohmann::json::object()).status_code==400);
  // An engine with no partition support says so, with a reason to act on.
  control.partitions_supported=false;
  auto unsupported=router.Dispatch("get-partitions",nlohmann::json::object());
  assert(unsupported.status_code==501 && unsupported.body["error"]["code"]=="PARTITION_UNSUPPORTED");
  assert(unsupported.body["error"]["reason"]=="platform-single-tab");
  control.partitions_supported=true;
  // get-tabs carries the same fields, and omits them for an unpartitioned tab.
  control.second.partition="sam.eng-lead"; control.second.name="Sam"; control.second.persistent=true;
  auto tabs_listed=router.Dispatch("get-tabs",nlohmann::json::object());
  assert(tabs_listed.status_code==200 && tabs_listed.body["tabs"].size()==2);
  assert(!tabs_listed.body["tabs"][0].contains("partition"));
  assert(tabs_listed.body["tabs"][1]["partition"]=="sam.eng-lead");
  assert(tabs_listed.body["tabs"][1]["name"]=="Sam");
  control.second.partition.reset(); control.second.name.reset(); control.second.persistent.reset();

  // The viewport route encodes PNG by default, or JPEG with an optional 1-100 quality.
  kelpie::ScreenshotHandler screenshot_handler(runtime); screenshot_handler.Register(router);
  auto png_shot=router.Dispatch("screenshot",second);
  assert(png_shot.status_code==200 && png_shot.body["format"]=="png" && control.last_screenshot_format=="png" && !control.last_screenshot_quality);
  auto jpeg_shot=router.Dispatch("screenshot",{{"tabId","second"},{"generation",9},{"format","jpeg"},{"quality",60}});
  assert(jpeg_shot.status_code==200 && jpeg_shot.body["format"]=="jpeg" && control.last_screenshot_format=="jpeg" && control.last_screenshot_quality==60);
  assert(router.Dispatch("screenshot",{{"quality",60}}).status_code==400);
  assert(router.Dispatch("screenshot",{{"format","jpeg"},{"quality",0}}).status_code==400);
  assert(router.Dispatch("screenshot",{{"format","jpeg"},{"quality",80.5}}).status_code==400);
  assert(router.Dispatch("screenshot",{{"format","webp"}}).status_code==400);
  control.stale=true; auto stale=router.Dispatch("get-dialog",second); assert(stale.body["error"]["code"]=="TAB_STALE"); control.stale=false;
  control.timeout_eval=true; auto timeout=router.Dispatch("get-page-text",second); assert(timeout.status_code==408 && timeout.body["error"]["code"]=="TIMEOUT");
  control.timeout_eval=false;

  // --- Pop-up windows -------------------------------------------------------
  control.include_popup = true;
  auto popup_tabs = router.Dispatch("get-tabs", nlohmann::json::object());
  assert(popup_tabs.status_code == 200 && popup_tabs.body["tabs"].size() == 3);
  assert(!popup_tabs.body["tabs"][0].contains("isPopup"));
  assert(!popup_tabs.body["tabs"][0].contains("openerTabId"));
  assert(!popup_tabs.body["tabs"][0].contains("windowId"));
  assert(popup_tabs.body["tabs"][2]["id"] == "popup-1");
  assert(popup_tabs.body["tabs"][2]["isPopup"] == true);
  assert(popup_tabs.body["tabs"][2]["openerTabId"] == "first");
  assert(popup_tabs.body["tabs"][2]["windowId"] == "popup-popup-1");
  const nlohmann::json popup_target = {{"tabId", "popup-1"}};
  auto popup_switch = router.Dispatch("switch-tab", popup_target);
  assert(popup_switch.status_code == 200 && control.last_lease.id == "popup-1");
  assert(popup_switch.body["tab"]["isPopup"] == true && popup_switch.body["tab"]["openerTabId"] == "first");
  auto popup_eval = router.Dispatch("evaluate", {{"tabId", "popup-1"}, {"expression", "document.title"}});
  assert(popup_eval.status_code == 200 && control.last_lease.id == "popup-1");
  auto popup_nav = router.Dispatch("navigate", {{"tabId", "popup-1"}, {"url", "https://auth.test/callback"}});
  assert(popup_nav.status_code == 200 && control.last_lease.id == "popup-1");
  auto popup_dlg = router.Dispatch("get-dialog", popup_target);
  assert(popup_dlg.status_code == 200 && control.last_lease.id == "popup-1" && popup_dlg.body["showing"] == true);
  auto popup_handle_dlg = router.Dispatch("handle-dialog", {{"tabId", "popup-1"}, {"action", "accept"}});
  assert(popup_handle_dlg.status_code == 200 && control.last_lease.id == "popup-1");
  // PNG IHDR header (480x520) should override the main window viewport size.
  const std::vector<std::uint8_t> png_header = {
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
      0x00, 0x00, 0x00, 0x0D, 'I', 'H', 'D', 'R',
      0x00, 0x00, 0x01, 0xE0, 0x00, 0x00, 0x02, 0x08,
  };
  control.popup_screenshot_base64 = kelpie::Base64Encode(png_header);
  auto popup_shot = router.Dispatch("screenshot", popup_target);
  assert(popup_shot.status_code == 200 && control.last_lease.id == "popup-1");
  assert(popup_shot.body["width"] == 480 && popup_shot.body["height"] == 520);
  assert(popup_shot.body["tab"]["isPopup"] == true && popup_shot.body["tab"]["windowId"] == "popup-popup-1");
  auto popup_close = router.Dispatch("close-tab", popup_target);
  assert(popup_close.status_code == 200 && control.last_lease.id == "popup-1" && popup_close.body["closedTabId"] == "popup-1");
  control.include_popup = false;
  return 0;
}
