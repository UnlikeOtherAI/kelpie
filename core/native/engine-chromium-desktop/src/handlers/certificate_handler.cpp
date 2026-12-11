#include "certificate_handler.h"

#include <chrono>

#include "navigation_wait.h"

namespace kelpie {

void CertificateHandler::Register(DesktopRouter& router) const {
  router.Register("get-certificate-warning", [this](const nlohmann::json& p) { return Get(p); });
  router.Register("handle-certificate-warning", [this](const nlohmann::json& p) { return Handle(p); });
}

nlohmann::json CertificateHandler::Get(const nlohmann::json& params) const {
  try {
    TabLease lease;
    auto result = ResolveTabForRequest(RequireBrowserControl(runtime_), params, &lease, ControlTimeout(params));
    if (!result.ok) return ControlError(result);
    nlohmann::json warning;
    result = RequireBrowserControl(runtime_).GetCertificateWarning(lease, &warning, ControlTimeout(params));
    if (!result.ok) return ControlError(result);
    nlohmann::json body = warning;
    if (result.tab) body["tab"] = TabJson(*result.tab);
    return SuccessResponse(body);
  } catch (const std::invalid_argument& e) {
    return InvalidParams(e.what());
  }
}

nlohmann::json CertificateHandler::Handle(const nlohmann::json& params) const {
  try {
    std::string action = RequireString(params, "action");
    if (action == "accept") action = "proceed";
    else if (action == "dismiss") action = "cancel";
    if (action != "proceed" && action != "cancel") {
      return InvalidParams("action must be proceed or cancel");
    }

    TabLease lease;
    auto result = ResolveTabForRequest(RequireBrowserControl(runtime_), params, &lease, ControlTimeout(params));
    if (!result.ok) return ControlError(result);

    const auto started = std::chrono::steady_clock::now();
    const auto timeout = ControlTimeout(params);
    const auto deadline = started + timeout;

    nlohmann::json normalized = params;
    normalized["action"] = action;
    nlohmann::json output;
    result = RequireBrowserControl(runtime_).HandleCertificateWarning(lease, normalized, &output, timeout);
    if (!result.ok) return ControlError(result);

    if (action == "proceed" && output.contains("navigationRequested") && output["navigationRequested"].is_number_unsigned()) {
      const auto request = output["navigationRequested"].get<std::uint64_t>();
      TabLease wait_lease = lease;
      wait_lease.document_version.reset();
      const NavigationWaitResult waited = AwaitNavigation(runtime_, wait_lease, request, deadline);
      if (!waited.ok) return waited.error;
      if (runtime_.history_store != nullptr) runtime_.history_store->Record(waited.tab.url, waited.tab.title);
      const auto load_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
          std::chrono::steady_clock::now() - started);
      nlohmann::json body = {
          {"action", "proceed"},
          {"url", waited.tab.url},
          {"title", waited.tab.title},
          {"loadTime", load_ms.count()},
          {"trustedForSession", true},
          {"tab", TabJson(waited.tab)},
      };
      if (output.contains("host")) body["host"] = output["host"];
      if (output.contains("port")) body["port"] = output["port"];
      if (output.contains("fingerprint")) body["fingerprint"] = output["fingerprint"];
      return SuccessResponse(body);
    }

    nlohmann::json body = output;
    if (result.tab) body["tab"] = TabJson(*result.tab);
    return SuccessResponse(body);
  } catch (const std::invalid_argument& e) {
    return InvalidParams(e.what());
  }
}

}  // namespace kelpie
