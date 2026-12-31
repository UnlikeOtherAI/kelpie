#include "browser_mgmt_handler.h"

namespace kelpie {
namespace {
using Json = nlohmann::json;

Json CompatibilityStatus(const std::string& id, const std::shared_ptr<const Json>& capture) {
  Json fields = Json::array();
  if (capture) {
    for (const auto& field : capture->at("overrides").items()) fields.push_back(field.key());
  }
  auto result = SuccessResponse({{"tabId", id}, {"enabled", capture != nullptr}, {"applied", fields}});
  if (capture) result["profile"] = capture->at("profile");
  return result;
}
}  // namespace

BrowserManagementHandler::BrowserManagementHandler(DesktopHandlerRuntime runtime) : runtime_(std::move(runtime)) {}

void BrowserManagementHandler::Register(DesktopRouter& router) const {
  router.Register("get-tabs", [this](const nlohmann::json& params) { return GetTabs(params); });
  router.Register("new-tab", [this](const nlohmann::json& params) { return NewTab(params); });
  router.Register("switch-tab", [this](const nlohmann::json& params) { return SwitchTab(params); });
  router.Register("close-tab", [this](const nlohmann::json& params) { return CloseTab(params); });
  if (runtime_.capture_compatibility) {
    for (const auto* method : {"get-compatibility-mode", "set-compatibility-mode", "refresh-compatibility-mode"}) {
      router.Register(method, [this, method](const Json& params) { return Compatibility(params, method); });
    }
  }
}

Json BrowserManagementHandler::Compatibility(const Json& params, std::string_view method) const {
  const bool refresh = method == "refresh-compatibility-mode";
  const bool status = method == "get-compatibility-mode";
  const auto id = OptionalTabId(params);
  if (!id && (!refresh || params.contains("generation"))) return InvalidParams("tabId is required");
  if (!refresh && !status && (!params.contains("enabled") || !params.at("enabled").is_boolean())) {
    return InvalidParams("enabled must be a boolean");
  }
  std::unique_lock<std::mutex> guard(changing_compatibility_, std::defer_lock);
  if (!status && !guard.try_lock()) return ErrorResponse("BUSY", "A compatibility change is in progress");

  auto& control = RequireBrowserControl(runtime_);
  const auto timeout = ControlTimeout(params);
  TabLease lease;
  if (id) {
    const auto target = ResolveTabForRequest(control, params, &lease, timeout);
    if (!target.ok) return ControlError(target);
    if (!target.tab) return ErrorResponse("TAB_NOT_FOUND", "Missing compatibility tab");
    if (status) return CompatibilityStatus(*id, target.tab->compatibility);
    if (!refresh && !params.at("enabled").get<bool>() && !target.tab->compatibility) {
      return CompatibilityStatus(*id, nullptr);
    }
  }

  std::shared_ptr<const Json> capture;
  if (refresh || params.at("enabled").get<bool>()) {
    auto result = runtime_.capture_compatibility(refresh);
    if (!result.value("success", false)) return result;
    if (!id) return SuccessResponse({{"profile", result.at("profile")}, {"cached", false}});
    capture = std::make_shared<const Json>(std::move(result));
  }
  const auto changed = control.SetCompatibility(lease, capture, timeout);
  if (!changed.ok) return ControlError(changed);
  auto response = CompatibilityStatus(*id, capture);
  if (capture) response["cached"] = capture->at("cached");
  return response;
}

nlohmann::json BrowserManagementHandler::GetTabs(const nlohmann::json& params) const {
  std::vector<TabSnapshot> tabs;
  const auto result = RequireBrowserControl(runtime_).GetTabs(&tabs, ControlTimeout(params));
  if (!result.ok) return ControlError(result);
  nlohmann::json response = nlohmann::json::array();
  for (const TabSnapshot& tab : tabs) response.push_back(TabJson(tab));
  return SuccessResponse({{"tabs", response}, {"count", response.size()}});
}

nlohmann::json BrowserManagementHandler::NewTab(const nlohmann::json& params) const {
  try {
    const auto engine = params.find("engine");
    if (engine != params.end() && !engine->is_null()) {
      if (!engine->is_string()) return InvalidParams("engine must be webkit or chromium");
      const std::string value = engine->get<std::string>();
      if (value != "webkit" && value != "chromium") return InvalidParams("engine must be webkit or chromium");
      if (value != "chromium") return ErrorResponse("ENGINE_UNAVAILABLE", "This platform only supports the chromium engine");
    }
    const auto url = params.find("url");
    if (url != params.end() && (!url->is_string() || url->get<std::string>().empty())) return InvalidParams("url must be a non-empty string");
    NewTabRequest request;
    request.url = url == params.end() ? std::string() : url->get<std::string>();
    if (const auto& job = ScopedBrowserControlLease::Current()) {
      request.cancelled = job->cancelled;
      request.deadline = job->deadline;
    }
    if (const auto invalid = ReadPartitionFields(params, &request)) return *invalid;
    TabSnapshot tab;
    const auto result = RequireBrowserControl(runtime_).CreateTab(request, &tab, ControlTimeout(params));
    if (!result.ok) return ControlError(result);
    return SuccessResponse({{"tab", TabJson(tab)}, {"tabId", tab.id}});
  } catch (const std::invalid_argument& exception) { return InvalidParams(exception.what()); }
}

nlohmann::json BrowserManagementHandler::SwitchTab(const nlohmann::json& params) const {
  try {
    TabLease lease;
    const auto resolved = ResolveTabForRequest(RequireBrowserControl(runtime_), params, &lease, ControlTimeout(params));
    if (!resolved.ok) return ControlError(resolved);
    const auto result = RequireBrowserControl(runtime_).ActivateTab(lease, ControlTimeout(params));
    if (!result.ok) return ControlError(result);
    return SuccessResponse({{"tab", result.tab ? TabJson(*result.tab) : nlohmann::json::object()}});
  } catch (const std::invalid_argument& exception) { return InvalidParams(exception.what()); }
}

nlohmann::json BrowserManagementHandler::CloseTab(const nlohmann::json& params) const {
  try {
    TabLease lease;
    const auto resolved = ResolveTabForRequest(RequireBrowserControl(runtime_), params, &lease, ControlTimeout(params));
    if (!resolved.ok) return ControlError(resolved);
    const auto result = RequireBrowserControl(runtime_).CloseTab(lease, ControlTimeout(params));
    if (!result.ok) return ControlError(result);
    return SuccessResponse({{"tab", result.tab ? TabJson(*result.tab) : nlohmann::json::object()}, {"closedTabId", lease.id}});
  } catch (const std::invalid_argument& exception) { return InvalidParams(exception.what()); }
}

}  // namespace kelpie
