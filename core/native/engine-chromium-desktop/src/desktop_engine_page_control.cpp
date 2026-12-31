// DesktopEngine page operations that go through the tab's DevTools session:
// JavaScript evaluation, screenshots, cookies and the raw passthrough.
#include "desktop_engine_control_support.h"

#include <chrono>
#include <memory>
#include <utility>

#include "desktop_cookie_planner.h"

namespace kelpie {

using namespace engine_control;

BrowserControlResult DesktopEngine::SetCompatibility(TabLease lease, std::shared_ptr<const Json> capture,
                                                      Timeout timeout) {
  const auto impl = impl_;
  const auto start = std::chrono::steady_clock::now();
  const auto ready = impl->EnsureTabMaterialized(lease, false, timeout);
  if (!ready.ok) return ready;
  auto pending = std::make_shared<PendingDevTools>();
  const auto started = impl->RunOnUi([impl, lease, capture, pending] {
    auto* tab = impl->FindTab(lease);
    if (!tab || !tab->browser || !tab->devtools) {
      return BrowserControlResult::Failure("TAB_NOT_FOUND", "The compatibility tab closed or changed");
    }
    impl->MarkAgentActivity(*tab);
    pending->session = tab->devtools;
    const Json params = capture ? capture->at("overrides") : Json{{"userAgent", ""}, {"acceptLanguage", ""}};
    // Update status on the renderer reply, even if the HTTP caller has timed out.
    std::weak_ptr<Impl> owner(impl);
    pending->operation = pending->session->Begin(
        tab->browser, "Emulation.setUserAgentOverride", params, true,
        [owner, lease, capture](const DesktopDevToolsSession::Result& result) {
          auto engine = owner.lock();
          if (!result.ok || !engine || !CefCurrentlyOn(TID_UI)) return;
          if (auto* target = engine->FindTab(lease)) target->compatibility = capture;
        });
    return BrowserControlResult::Success(impl->Snapshot(*tab));
  }, RemainingTimeout(start, timeout));
  if (!started.ok) return started;
  return DevToolsResult(pending->session->Wait(pending->operation, RemainingTimeout(start, timeout)));
}

BrowserControlResult DesktopEngine::GetChatSession(std::optional<TabLease> lease,
    std::shared_ptr<TabChatSession>* session, Timeout timeout) {
  if (!session) return BrowserControlResult::Failure("INTERNAL", "session is required");
  const auto impl = impl_;
  auto captured = std::make_shared<std::shared_ptr<TabChatSession>>();
  const auto result = impl->RunOnUi([impl, lease, captured] {
    auto* tab = lease ? impl->FindTab(*lease) : impl->ActiveTab();
    if (!tab) return BrowserControlResult::Failure("TAB_NOT_FOUND", "No live tab is selected");
    *captured = tab->chat_session;
    return BrowserControlResult::Success(impl->Snapshot(*tab));
  }, timeout);
  if (result.ok) *session = *captured;
  return result;
}

BrowserControlResult DesktopEngine::Evaluate(TabLease lease, std::string script, Json* value, Timeout timeout) {
  const auto impl = impl_;
  if (value == nullptr) return BrowserControlResult::Failure("INTERNAL", "result is required");
  const auto started_at = std::chrono::steady_clock::now();
  const auto materialized = impl->EnsureTabMaterialized(lease, false, timeout);
  if (!materialized.ok) return materialized;
  auto pending = std::make_shared<PendingDevTools>();
  const auto started = impl->RunOnUi([impl, lease, script = std::move(script), pending] {
    auto* tab = impl->FindTab(lease);
    if (!tab || !tab->browser || !tab->devtools) {
      return BrowserControlResult::Failure("TAB_NOT_FOUND", "The tab does not exist or is stale");
    }
    impl->MarkAgentActivity(*tab);
    pending->session = tab->devtools;
    pending->operation = pending->session->Begin(tab->browser, "Runtime.evaluate",
                                                  DesktopDevToolsSession::EvaluateParams(script));
    return BrowserControlResult::Success(impl->Snapshot(*tab));
  }, RemainingTimeout(started_at, timeout));
  if (!started.ok) return started;
  const auto parsed = DesktopDevToolsSession::ParseEvaluateResult(
      pending->session->Wait(pending->operation, RemainingTimeout(started_at, timeout)));
  const auto result = DevToolsResult(parsed);
  if (result.ok) *value = parsed.value;
  return result;
}

BrowserControlResult DesktopEngine::EvaluateBrowserControl(TabLease lease, std::string script, Json* value, Timeout timeout) {
  if (!value) return BrowserControlResult::Failure("INTERNAL", "Result is required");
  const auto started_at = std::chrono::steady_clock::now();
  Json frames;
  auto result = DevTools(lease, "Page.getFrameTree", Json::object(), &frames, timeout);
  if (!result.ok) return result;
  try {
    const std::string frame = frames.at("frameTree").at("frame").at("id");
    Json world;
    result = DevTools(lease, "Page.createIsolatedWorld", {{"frameId", frame}, {"worldName", "kelpie.browser-control"}},
                      &world, RemainingTimeout(started_at, timeout));
    if (!result.ok) return result;
    Json evaluated;
    auto params = DesktopDevToolsSession::EvaluateParams(script);
    params["contextId"] = world.at("executionContextId");
    result = DevTools(lease, "Runtime.evaluate", params, &evaluated, RemainingTimeout(started_at, timeout));
    if (!result.ok) return result;
    if (evaluated.contains("exceptionDetails") || !evaluated.at("result").contains("value"))
      return BrowserControlResult::Failure("COMMAND_FAILED", "Private browser reader failed");
    // EvaluateParams returns the standard runtime envelope; unwrap it exactly
    // as ordinary Evaluate does rather than handing the envelope to the gateway.
    const auto parsed = DesktopDevToolsSession::ParseEvaluateResult({true, {}, {}, evaluated, false});
    if (!parsed.ok) return DevToolsResult(parsed);
    *value = parsed.value;
    return result;
  } catch (...) { return BrowserControlResult::Failure("COMMAND_FAILED", "Private browser reader failed"); }
}

BrowserControlResult DesktopEngine::Screenshot(TabLease lease, BrowserScreenshot* image, Timeout timeout) {
  const auto impl = impl_;
  if (image == nullptr) return BrowserControlResult::Failure("INTERNAL", "image is required");
  Json options = {{"format", image->format}};
  if (image->quality) options["quality"] = *image->quality;
  const auto screenshot_params = DesktopDevToolsSession::ScreenshotParams(options);
  if (!screenshot_params) return BrowserControlResult::Failure("INVALID_PARAMS", "Screenshot format or quality is invalid");
  const auto started_at = std::chrono::steady_clock::now();
  const auto materialized = impl->EnsureTabMaterialized(lease, false, timeout);
  if (!materialized.ok) return materialized;
  auto pending = std::make_shared<PendingDevTools>();
  const auto started = impl->RunOnUi([impl, lease, pending, screenshot_params] {
    auto* tab = impl->FindTab(lease);
    if (!tab || !tab->browser || !tab->devtools) {
      return BrowserControlResult::Failure("TAB_NOT_FOUND", "The tab does not exist or is stale");
    }
    impl->MarkAgentActivity(*tab);
    if (tab->is_popup && tab->browser->GetHost()) {
      PreparePopupForCapture(tab->browser);
    }
    pending->session = tab->devtools;
    pending->operation = pending->session->Begin(tab->browser, "Page.captureScreenshot",
                                                  *screenshot_params);
    return BrowserControlResult::Success(impl->Snapshot(*tab));
  }, RemainingTimeout(started_at, timeout));
  if (!started.ok) return started;
  const auto parsed = DesktopDevToolsSession::ParseScreenshotResult(
      pending->session->Wait(pending->operation, RemainingTimeout(started_at, timeout)),
      screenshot_params->at("format").get<std::string>());
  auto result = DevToolsResult(parsed);
  if (result.ok) {
    result.tab = started.tab;
    image->mime_type = parsed.value.value("mimeType", "image/png");
    image->base64_data = parsed.value.value("data", "");
  }
  return result;
}
BrowserControlResult DesktopEngine::GetCookies(TabLease lease, const Json& query, Json* cookies, Timeout timeout) {
  if (!cookies) return BrowserControlResult::Failure("INTERNAL", "cookies is required");
  const auto planned = desktop_cookie::PlanGetCookies(query);
  if (!planned.ok) return PlannerError("INVALID_PARAMS", planned.error);
  Json response;
  const std::string method = query.contains("url") ? "Network.getCookies" : "Network.getAllCookies";
  const auto result = DevTools(lease, method, planned.params, &response, timeout);
  if (!result.ok) return result;
  const auto listed = response.find("cookies");
  if (listed == response.end() || !listed->is_array()) {
    return BrowserControlResult::Failure("CDP_MALFORMED_RESULT", method + " did not return cookies");
  }
  Json filtered = Json::array();
  for (const auto& cookie : *listed) if (desktop_cookie::MatchesFilter(cookie, query)) filtered.push_back(cookie);
  *cookies = std::move(filtered);
  return result;
}

BrowserControlResult DesktopEngine::SetCookies(TabLease lease, const Json& cookies, Json* output, Timeout timeout) {
  const Json values = cookies.is_array() ? cookies : Json::array({cookies});
  if (values.empty()) return BrowserControlResult::Failure("INVALID_PARAMS", "At least one cookie is required");
  const auto started_at = std::chrono::steady_clock::now();
  std::size_t set = 0;
  for (const auto& value : values) {
    const auto planned = desktop_cookie::PlanSetCookie(value);
    if (!planned.ok) return PlannerError("INVALID_PARAMS", planned.error);
    const auto remaining = RemainingTimeout(started_at, timeout);
    if (remaining <= Timeout::zero()) return DeadlineExceeded();
    Json response;
    const auto result = DevTools(lease, "Network.setCookie", planned.params, &response, remaining);
    if (!result.ok) return result;
    const auto success = response.find("success");
    if (success == response.end() || !success->is_boolean() || !success->get<bool>()) {
      return BrowserControlResult::Failure("DEVTOOLS_ERROR", "Chromium rejected the cookie");
    }
    ++set;
  }
  if (output) *output = {{"set", set}};
  return BrowserControlResult::Success();
}

BrowserControlResult DesktopEngine::DeleteCookies(TabLease lease, const Json& query, Json* output, Timeout timeout) {
  const auto planned = desktop_cookie::PlanDeleteCookies(query);
  if (!planned.ok) return PlannerError("INVALID_PARAMS", planned.error);
  const auto started_at = std::chrono::steady_clock::now();
  const auto remaining = RemainingTimeout(started_at, timeout);
  if (remaining <= Timeout::zero()) return DeadlineExceeded();
  Json response;
  const std::string method = planned.action == desktop_cookie::DeletePlan::Action::kClearAll
      ? "Network.clearBrowserCookies" : "Network.deleteCookies";
  const auto result = DevTools(lease, method, planned.params, &response, remaining);
  if (result.ok && output) *output = std::move(response);
  return result;
}

BrowserControlResult DesktopEngine::DevTools(TabLease lease, std::string method, const Json& params,
                                             Json* output, Timeout timeout) {
  return RunDevTools(impl_, lease, std::move(method), params, output, timeout);
}

namespace {

// Captures the visible viewport once, fenced on both sides by the frame tree
// and layout viewport so a navigation or scroll during the capture is reported
// instead of returning a picture of the wrong document. Purpose-specific
// internal reads alone opt out of the action fence; public DevTools, Evaluate
// and the canonical fixed reader always retain it.
BrowserControlResult CaptureStableViewport(const std::shared_ptr<DesktopEngine::Impl>& impl,
                                           TabLease lease, nlohmann::json capture_params,
                                           nlohmann::json* output,
                                           DesktopBrowserControl::Timeout timeout,
                                           const char* unavailable) {
  using Json = nlohmann::json;
  if (!output) return BrowserControlResult::Failure("INTERNAL", "Result is required");
  const auto started = std::chrono::steady_clock::now();
  const auto read = [&](const std::string& method, const Json& params, Json* value) {
    const auto remaining = RemainingTimeout(started, timeout);
    if (remaining <= DesktopBrowserControl::Timeout::zero()) return DeadlineExceeded();
    return RunDevTools(impl, lease, method, params, value, remaining, {}, false);
  };
  Json before, viewport, captured, after, after_viewport;
  auto result = read("Page.getFrameTree", Json::object(), &before);
  if (!result.ok) return result;
  result = read("Page.getLayoutMetrics", Json::object(), &viewport);
  if (!result.ok) return result;
  try {
    const auto& layout = viewport.at("layoutViewport");
    const double width = layout.at("clientWidth"), height = layout.at("clientHeight");
    if (width <= 0 || width > 32768 || height <= 0)
      return BrowserControlResult::Failure("COMMAND_FAILED", unavailable);
    // A clip can resize Alloy's live view: capture without clipping/emulation.
    capture_params["fromSurface"] = true;
    capture_params["captureBeyondViewport"] = false;
    result = read("Page.captureScreenshot", capture_params, &captured);
    if (!result.ok) return result;
    result = read("Page.getFrameTree", Json::object(), &after);
    if (!result.ok) return result;
    result = read("Page.getLayoutMetrics", Json::object(), &after_viewport);
    if (!result.ok) return result;
    const auto& frame = before.at("frameTree").at("frame");
    const auto& current = after.at("frameTree").at("frame");
    if (frame.at("id") != current.at("id") || frame.at("loaderId") != current.at("loaderId") ||
        frame.at("url") != current.at("url") || layout != after_viewport.at("layoutViewport"))
      return BrowserControlResult::Failure("COMMAND_FAILED", "The document changed during capture");
    *output = {{"url", frame.at("url")}, {"data", captured.at("data").get<std::string>()}};
    return BrowserControlResult::Success();
  } catch (...) {
    return BrowserControlResult::Failure("COMMAND_FAILED", unavailable);
  }
}

}  // namespace

BrowserControlResult DesktopEngine::ReadAppearance(TabLease lease, Json* output, Timeout timeout) {
  // Appearance sampling only averages the top chrome edge; low-quality JPEG keeps
  // the IPC payload and decode buffer ~10x smaller than lossless PNG.
  return CaptureStableViewport(impl_, lease, {{"format", "jpeg"}, {"quality", 40}}, output, timeout,
                               "Appearance observation is unavailable");
}

BrowserControlResult DesktopEngine::CaptureSitePreview(TabLease lease, Json* output, Timeout timeout) {
  // JPEG keeps the round trip small; the preview is re-encoded after scaling.
  return CaptureStableViewport(impl_, lease, {{"format", "jpeg"}, {"quality", 90}}, output, timeout,
                               "Site preview capture is unavailable");
}

}  // namespace kelpie
