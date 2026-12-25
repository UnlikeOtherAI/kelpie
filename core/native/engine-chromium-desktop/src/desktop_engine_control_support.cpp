#include "desktop_engine_control_support.h"

#include <atomic>
#include <condition_variable>
#include <mutex>
#include <utility>

#include "include/base/cef_bind.h"
#include "include/base/cef_callback.h"
#include "include/cef_task.h"
#include "include/wrapper/cef_closure_task.h"

#if defined(_WIN32)
#include <windows.h>
#else
#include <dlfcn.h>
#endif

namespace kelpie {
namespace {

BrowserControlResult TimeoutResult() {
  BrowserControlResult result = BrowserControlResult::Failure("TIMEOUT", "Browser operation timed out");
  result.operation_may_have_completed = true;
  return result;
}

struct UiOperation {
  enum class State { kPending, kRunning, kCompleted, kAbandoned };
  std::mutex mutex;
  std::condition_variable ready;
  std::atomic<State> state = State::kPending;
  std::function<BrowserControlResult()> call;
  BrowserControlResult result;
};

void RunUiOperation(std::shared_ptr<UiOperation> operation) {
  UiOperation::State expected = UiOperation::State::kPending;
  if (!operation->state.compare_exchange_strong(expected, UiOperation::State::kRunning)) return;
  BrowserControlResult result = operation->call();
  {
    std::lock_guard<std::mutex> lock(operation->mutex);
    expected = UiOperation::State::kRunning;
    if (!operation->state.compare_exchange_strong(expected, UiOperation::State::kCompleted)) return;
    operation->result = std::move(result);
  }
  operation->ready.notify_all();
}

}  // namespace

BrowserControlResult DesktopEngine::Impl::RunOnUi(std::function<BrowserControlResult()> operation,
                                                  Timeout timeout) {
  if (!initialized || shutting_down) return BrowserControlResult::Failure("INTERNAL", "Browser runtime is not running");
  if (CefCurrentlyOn(TID_UI)) return operation();
  auto pending = std::make_shared<UiOperation>();
  pending->call = [this, operation = std::move(operation)]() mutable {
    // A task admitted before Shutdown must not touch CEF after shutdown starts.
    // Recheck on the UI thread immediately before invoking the browser operation.
    if (!initialized || shutting_down.load()) {
      return BrowserControlResult::Failure("INTERNAL", "Browser runtime is shutting down");
    }
    return operation();
  };
  if (!CefPostTask(TID_UI, CefCreateClosureTask(base::BindOnce(&RunUiOperation, pending)))) {
    return BrowserControlResult::Failure("INTERNAL", "Unable to schedule browser operation");
  }
  std::unique_lock<std::mutex> lock(pending->mutex);
  if (pending->ready.wait_for(lock, timeout, [&] {
        return pending->state.load() == UiOperation::State::kCompleted;
      })) return pending->result;
  UiOperation::State state = pending->state.load();
  if (state == UiOperation::State::kCompleted) return pending->result;
  if (state == UiOperation::State::kPending) {
    UiOperation::State expected = UiOperation::State::kPending;
    pending->state.compare_exchange_strong(expected, UiOperation::State::kAbandoned);
  } else if (state == UiOperation::State::kRunning) {
    pending->state.store(UiOperation::State::kAbandoned);
  }
  return TimeoutResult();
}

namespace engine_control {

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

void ActivatePopupWindow(CefRefPtr<CefBrowser> browser) {
  if (!browser || !browser->GetHost()) return;
#if defined(_WIN32)
  const HWND handle = browser->GetHost()->GetWindowHandle();
  const HWND root = handle ? GetAncestor(handle, GA_ROOT) : nullptr;
  if (root) {
    if (IsIconic(root)) ShowWindow(root, SW_RESTORE);
    else ShowWindow(root, SW_SHOW);
    BringWindowToTop(root);
    SetForegroundWindow(root);
  }
  browser->GetHost()->SetFocus(true);
#else
  browser->GetHost()->SetFocus(true);
  const auto handle = browser->GetHost()->GetWindowHandle();
  if (!handle) return;
  using CefGetXDisplayFn = void* (*)();
  using XRaiseWindowFn = int (*)(void*, unsigned long);
  using XFlushFn = int (*)(void*);
  struct X11RaiseApi {
    CefGetXDisplayFn get_xdisplay = nullptr;
    XRaiseWindowFn raise_window = nullptr;
    XFlushFn flush = nullptr;
  };
  static const X11RaiseApi api = [] {
    X11RaiseApi loaded;
    if (void* self = dlopen(nullptr, RTLD_LAZY)) {
      loaded.get_xdisplay = reinterpret_cast<CefGetXDisplayFn>(dlsym(self, "cef_get_xdisplay"));
    }
    if (void* x11 = dlopen("libX11.so.6", RTLD_LAZY | RTLD_LOCAL)) {
      loaded.raise_window = reinterpret_cast<XRaiseWindowFn>(dlsym(x11, "XRaiseWindow"));
      loaded.flush = reinterpret_cast<XFlushFn>(dlsym(x11, "XFlush"));
    }
    return loaded;
  }();
  if (!api.get_xdisplay || !api.raise_window) return;
  void* display = api.get_xdisplay();
  if (!display) return;
  api.raise_window(display, static_cast<unsigned long>(handle));
  if (api.flush) api.flush(display);
#endif
}

void PreparePopupForCapture(CefRefPtr<CefBrowser> browser) {
  if (!browser || !browser->GetHost()) return;
#if defined(_WIN32)
  const HWND handle = browser->GetHost()->GetWindowHandle();
  const HWND root = handle ? GetAncestor(handle, GA_ROOT) : nullptr;
  if (root && (IsIconic(root) || !IsWindowVisible(root))) {
    ShowWindow(root, SW_SHOWNOACTIVATE);
  }
#endif
  browser->GetHost()->WasHidden(false);
  browser->GetHost()->Invalidate(PET_VIEW);
}

}  // namespace engine_control
}  // namespace kelpie
