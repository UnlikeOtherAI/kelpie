#include "desktop_engine_control_support.h"

namespace kelpie::engine_control {

BrowserControlResult DevToolsResult(const DesktopDevToolsSession::Result& result) {
  BrowserControlResult output = result.ok ? BrowserControlResult::Success()
                                         : BrowserControlResult::Failure(result.error_code, result.message);
  output.operation_may_have_completed = result.operation_may_have_completed;
  return output;
}

DesktopBrowserControl::Timeout RemainingTimeout(std::chrono::steady_clock::time_point started,
                                                DesktopBrowserControl::Timeout timeout) {
  const auto elapsed = std::chrono::duration_cast<DesktopBrowserControl::Timeout>(
      std::chrono::steady_clock::now() - started);
  return elapsed >= timeout ? DesktopBrowserControl::Timeout::zero() : timeout - elapsed;
}

BrowserControlResult RunDevTools(const std::shared_ptr<DesktopEngine::Impl>& impl, TabLease lease,
                                 std::string method, const nlohmann::json& params,
                                 nlohmann::json* output, DesktopBrowserControl::Timeout timeout,
                                 const std::function<bool()>& interrupted, bool fences_actions) {
  if (!output) return BrowserControlResult::Failure("INTERNAL", "result is required");
  const auto started_at = std::chrono::steady_clock::now();
  const auto materialized = impl->EnsureTabMaterialized(lease, false, timeout);
  if (!materialized.ok) return materialized;
  auto pending = std::make_shared<PendingDevTools>();
  const auto started = impl->RunOnUi([impl, lease, method = std::move(method), params, pending, fences_actions] {
    auto* tab = impl->FindTab(lease);
    if (!tab || !tab->browser || !tab->devtools) {
      return BrowserControlResult::Failure("TAB_NOT_FOUND", "The tab does not exist or is stale");
    }
    if (fences_actions) {
      impl->MarkAgentActivity(*tab);
    } else {
      tab->last_active_at = std::chrono::steady_clock::now();
      tab->memory_purged = false;
    }
    pending->session = tab->devtools;
    pending->operation = pending->session->Begin(tab->browser, method, params, fences_actions);
    return BrowserControlResult::Success(impl->Snapshot(*tab));
  }, RemainingTimeout(started_at, timeout));
  if (!started.ok) return started;
  const auto completed =
      pending->session->Wait(pending->operation, RemainingTimeout(started_at, timeout), interrupted);
  const auto result = DevToolsResult(completed);
  if (result.ok) *output = completed.value;
  return result;
}

BrowserControlResult DeadlineExceeded() {
  return BrowserControlResult::Failure("TIMEOUT", "Browser operation timed out before the next native operation");
}

BrowserControlResult PlannerError(const std::string& code, const std::string& message) {
  return BrowserControlResult::Failure(code.empty() ? "INVALID_PARAMS" : code, message);
}

}  // namespace kelpie::engine_control
