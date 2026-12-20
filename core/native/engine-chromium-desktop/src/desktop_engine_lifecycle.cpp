// Tab visibility occlusion, on-demand materialization of dormant/hibernated
// tabs, idle V8/Blink memory purging, and MRU background tab hibernation.
#include "desktop_engine_control_support.h"

#include <algorithm>
#include <chrono>
#include <thread>
#include <vector>

#if defined(_WIN32)
#include <malloc.h>
#include <windows.h>
#endif

#include "include/cef_browser.h"
#include "kelpie/partition.h"

namespace kelpie {
namespace {

constexpr auto kMaintenanceInterval = std::chrono::seconds(2);
constexpr auto kBackgroundPurgeIdleDelay = std::chrono::seconds(4);
constexpr auto kExcessBackgroundDiscardDelay = std::chrono::seconds(12);
constexpr auto kDeepIdleDiscardDelay = std::chrono::seconds(25);
// Keep the active tab plus 2 MRU background tabs hot for instant switching,
// tightening to active + 1 MRU after deep idle or when minimized.
constexpr std::size_t kWarmBackgroundTabLimit = 2;
constexpr std::size_t kDeepIdleWarmTabLimit = 1;

void TrimBrowserProcessMemory() {
#if defined(_WIN32)
  _heapmin();
  HeapCompact(GetProcessHeap(), 0);
  SetProcessWorkingSetSizeEx(GetCurrentProcess(), static_cast<SIZE_T>(-1),
                             static_cast<SIZE_T>(-1), 0);
#endif
}

}  // namespace

bool DesktopEngine::Impl::IsTabActive(const Tab& tab) const {
  return browser && tab.browser && browser->IsSame(tab.browser);
}

void DesktopEngine::Impl::SetTabVisible(CefRefPtr<CefBrowser> target, bool visible) {
  if (!target) return;
  CefRefPtr<CefBrowserHost> host = target->GetHost();
  if (!host) return;
  const bool effective_hidden = !visible || window_hidden;
#if defined(_WIN32)
  const HWND hwnd = host->GetWindowHandle();
  if (visible) {
    if (hwnd != nullptr && ::IsWindow(hwnd)) {
      if (const HWND parent = ::GetParent(hwnd)) {
        RECT rc{};
        if (::GetClientRect(parent, &rc) && rc.right > rc.left && rc.bottom > rc.top) {
          ::SetWindowPos(hwnd, nullptr, 0, 0, rc.right - rc.left, rc.bottom - rc.top,
                         SWP_NOZORDER | SWP_NOACTIVATE);
        }
      }
      ::ShowWindow(hwnd, SW_SHOW);
    }
    host->WasHidden(effective_hidden);
  } else {
    host->WasHidden(true);
    if (hwnd != nullptr && ::IsWindow(hwnd)) {
      ::ShowWindow(hwnd, SW_HIDE);
    }
  }
#else
  host->WasHidden(effective_hidden);
#endif
}

BrowserControlResult DesktopEngine::Impl::MaterializeTabOnUi(Tab& tab, bool visible) {
  if (tab.closing) {
    return BrowserControlResult::Failure("TAB_NOT_FOUND", "The tab is closing");
  }
  if (tab.discarding) {
    return BrowserControlResult::Failure(kTabDiscarding, "The tab is finishing hibernation");
  }
  if (tab.browser) {
    return BrowserControlResult::Success(Snapshot(tab));
  }

  CefRefPtr<CefRequestContext> request_context;
  if (tab.partition) {
    const PartitionValidation validation = ValidatePartition(*tab.partition);
    if (!validation.ok) {
      return BrowserControlResult::Failure(
          "INVALID_PARTITION",
          "Invalid partition \"" + *tab.partition + "\": " + PartitionErrorMessage(validation.reason));
    }
    auto* existing = partitions.Find(*tab.partition);
    if (existing != nullptr && existing->deleting) {
      return BrowserControlResult::Failure(
          "PARTITION_DELETING", "Partition \"" + *tab.partition + "\" is being deleted.");
    }
    auto* entry = partitions.Acquire(*tab.partition, tab.persistent);
    if (entry == nullptr) {
      return BrowserControlResult::Failure("WEBVIEW_ERROR",
                                           "Chromium could not open the tab's storage partition");
    }
    if (!entry->ready()) {
      return BrowserControlResult::Failure(kPartitionNotReady, "The storage partition is still loading");
    }
    request_context = entry->context;
  }

  CefWindowInfo window_info;
  if (config.mode == DesktopEngine::Mode::kOffscreen) {
    window_info.SetAsWindowless(0);
  } else if (config.configure_tab_window_info) {
    config.configure_tab_window_info(static_cast<void*>(&window_info), tab.id);
  } else if (config.configure_window_info) {
    config.configure_window_info(static_cast<void*>(&window_info));
  } else {
    return BrowserControlResult::Failure("INTERNAL", "No native browser window factory is configured");
  }

  CefBrowserSettings settings;
  CefRefPtr<CefBrowser> created =
      CefBrowserHost::CreateBrowserSync(window_info, client, tab.url, settings, nullptr, request_context);
  if (!created) {
    return BrowserControlResult::Failure("INTERNAL", "CEF did not create the tab");
  }

  tab.browser = created;
  tab.devtools = NewDevToolsSession(created, tab.id);
  tab.pending_navigation_url = tab.url;
  tab.loading = true;
  tab.load_progress = 0;
  tab.memory_purged = false;
  tab.last_active_at = std::chrono::steady_clock::now();
  SetTabVisible(created, visible);
  RecountPartitions();
  return BrowserControlResult::Success(Snapshot(tab));
}

BrowserControlResult DesktopEngine::Impl::EnsureTabMaterialized(TabLease lease, bool visible,
                                                                Timeout timeout) {
  if (CefCurrentlyOn(TID_UI)) {
    auto* tab = FindTab(lease);
    if (!tab) return BrowserControlResult::Failure("TAB_NOT_FOUND", "The tab does not exist or is stale");
    return MaterializeTabOnUi(*tab, visible);
  }

  const auto started = std::chrono::steady_clock::now();
  while (true) {
    const auto remaining = engine_control::RemainingTimeout(started, timeout);
    if (remaining <= Timeout::zero()) break;
    const auto result = RunOnUi([this, lease, visible] {
      auto* tab = FindTab(lease);
      if (!tab) return BrowserControlResult::Failure("TAB_NOT_FOUND", "The tab does not exist or is stale");
      return MaterializeTabOnUi(*tab, visible);
    }, remaining);
    if (result.ok || (result.error_code != kPartitionNotReady && result.error_code != kTabDiscarding)) {
      return result;
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
  }
  return BrowserControlResult::Failure("TIMEOUT", "Tab materialization timed out");
}

bool DesktopEngine::Impl::CanDiscardTab(const Tab& tab) const {
  if (!tab.browser || tab.closing || tab.discarding || IsTabActive(tab)) return false;
  if (tab.loading || tab.inspector.active || tab.certificate_warning.has_value()) return false;
  if (tab.dialogs.Current(tab.browser).value("showing", false)) return false;
  const int browser_id = tab.browser->GetIdentifier();
  for (const auto& popup : popups) {
    if (popup.opener == browser_id) return false;
  }
  return true;
}

void DesktopEngine::Impl::RunTabMemoryMaintenanceOnUi() {
  if (!initialized || shutting_down.load() || unknown_operations->load() != 0) return;
  const auto now = std::chrono::steady_clock::now();
  if (now - last_memory_maintenance < kMaintenanceInterval) return;
  last_memory_maintenance = now;

  if (!startup_memory_trimmed) {
    if (auto* active = ActiveTab(); active && !active->loading &&
        now - active->last_active_at >= kBackgroundPurgeIdleDelay) {
      startup_memory_trimmed = true;
      TrimBrowserProcessMemory();
    }
  }

  std::vector<Tab*> background;
  background.reserve(tabs.size());
  for (auto& tab : tabs) {
    if (!tab.browser || tab.closing || tab.discarding || IsTabActive(tab)) continue;
    background.push_back(&tab);
  }
  if (background.empty()) return;

  std::sort(background.begin(), background.end(), [](const Tab* a, const Tab* b) {
    return a->last_active_at > b->last_active_at;
  });

  bool reclaimed = false;
  for (std::size_t i = 0; i < background.size(); ++i) {
    Tab* tab = background[i];
    const auto idle = now - tab->last_active_at;
    const bool over_warm_budget = i >= kWarmBackgroundTabLimit && idle >= kExcessBackgroundDiscardDelay;
    const bool deep_idle_excess =
        i >= kDeepIdleWarmTabLimit && (window_hidden || idle >= kDeepIdleDiscardDelay);
    if ((over_warm_budget || deep_idle_excess) && CanDiscardTab(*tab)) {
      tab->discarding = true;
      tab->memory_purged = false;
      if (tab->devtools) tab->devtools->CancelAll();
      if (CefRefPtr<CefBrowserHost> host = tab->browser->GetHost()) {
        host->CloseBrowser(true);
      }
      reclaimed = true;
      continue;
    }
    if (!tab->memory_purged && idle >= kBackgroundPurgeIdleDelay && !tab->loading &&
        !tab->inspector.active && !tab->certificate_warning) {
      if (CefRefPtr<CefBrowserHost> host = tab->browser->GetHost()) {
        host->ExecuteDevToolsMethod(0, "Memory.forciblyPurgeJavaScriptMemory", nullptr);
      }
      tab->memory_purged = true;
      reclaimed = true;
    }
  }
  if (reclaimed) {
    TrimBrowserProcessMemory();
  }
}

void DesktopEngine::SetWindowHidden(bool hidden) {
  const auto impl = impl_;
  if (!impl || !impl->initialized || impl->shutting_down.load()) return;
  impl->RunOnUi([impl, hidden] {
    if (impl->window_hidden == hidden) return BrowserControlResult::Success();
    impl->window_hidden = hidden;
    if (impl->browser && impl->browser->GetHost()) {
      impl->browser->GetHost()->WasHidden(hidden);
    }
    if (hidden && impl->unknown_operations->load() == 0) {
      for (auto& tab : impl->tabs) {
        if (!tab.browser || tab.closing || tab.discarding || tab.loading ||
            tab.inspector.active || tab.certificate_warning) {
          continue;
        }
        if (CefRefPtr<CefBrowserHost> host = tab.browser->GetHost()) {
          host->ExecuteDevToolsMethod(0, "Memory.forciblyPurgeJavaScriptMemory", nullptr);
        }
        tab.memory_purged = true;
      }
      impl->last_memory_maintenance = std::chrono::steady_clock::time_point::min();
      impl->RunTabMemoryMaintenanceOnUi();
      TrimBrowserProcessMemory();
    }
    return BrowserControlResult::Success();
  }, std::chrono::milliseconds(500));
}

BrowserControlResult DesktopEngine::ActivateTab(TabLease lease, Timeout timeout) {
  const auto impl = impl_;
  const auto started = std::chrono::steady_clock::now();
  const auto materialized = impl->EnsureTabMaterialized(lease, true, timeout);
  if (!materialized.ok) return materialized;
  return impl->RunOnUi([impl, lease] {
    auto* tab = impl->FindTab(lease);
    if (!tab || !tab->browser) {
      return BrowserControlResult::Failure("TAB_NOT_FOUND", "The tab does not exist or is stale");
    }
    const auto now = std::chrono::steady_clock::now();
    if (impl->browser && !impl->browser->IsSame(tab->browser)) {
      if (auto* previous = impl->FindTab(impl->browser)) {
        previous->last_active_at = now;
        previous->memory_purged = false;
      }
      impl->SetTabVisible(impl->browser, false);
      if (impl->viewport.offscreen && impl->browser->GetHost()) {
        impl->browser->GetHost()->SetFocus(false);
      }
    }
    tab->last_active_at = now;
    tab->memory_purged = false;
    impl->browser = tab->browser;
    impl->SetTabVisible(tab->browser, true);
    impl->UpdateActiveState();
    return BrowserControlResult::Success(impl->Snapshot(*tab));
  }, engine_control::RemainingTimeout(started, timeout));
}

BrowserControlResult DesktopEngine::CloseTab(TabLease lease, Timeout timeout) {
  const auto impl = impl_;
  const auto started = std::chrono::steady_clock::now();
  auto next_dormant = std::make_shared<std::optional<TabLease>>();
  const auto first = impl->RunOnUi([impl, lease, next_dormant] {
    auto* tab = impl->FindTab(lease);
    if (!tab) return BrowserControlResult::Failure("TAB_NOT_FOUND", "The tab does not exist or is stale");
    const auto closing_index = static_cast<std::size_t>(tab - impl->tabs.data());
    CefRefPtr<CefBrowser> closing = tab->browser;
    const bool was_active = impl->IsTabActive(*tab);
    std::size_t live_tabs = 0;
    for (const auto& candidate : impl->tabs) if (!candidate.closing) ++live_tabs;
    if (live_tabs == 1) {
      TabSnapshot replacement;
      const auto created = impl->CreateTabOnUi(std::string(), &replacement);
      if (!created.ok) return created;
      impl->browser = impl->tabs.back().browser;
    } else if (was_active) {
      CefRefPtr<CefBrowser> replacement_browser;
      for (const auto& candidate : impl->tabs) {
        if (!candidate.closing && candidate.browser && (!closing || !candidate.browser->IsSame(closing))) {
          replacement_browser = candidate.browser;
          break;
        }
      }
      if (replacement_browser) {
        impl->browser = replacement_browser;
      } else {
        for (auto& candidate : impl->tabs) {
          if (!candidate.closing && candidate.id != lease.id) {
            const auto mat = impl->MaterializeTabOnUi(candidate, true);
            if (mat.ok) {
              impl->browser = candidate.browser;
            } else if (mat.error_code == kPartitionNotReady || mat.error_code == kTabDiscarding) {
              *next_dormant = TabLease{candidate.id, candidate.generation};
              impl->browser = nullptr;
            }
            break;
          }
        }
      }
    }
    if (was_active && impl->browser) {
      impl->SetTabVisible(impl->browser, true);
    }
    impl->tabs[closing_index].closing = true;
    impl->tabs[closing_index].discarding = false;
    impl->tabs[closing_index].chat_session->Close();
    if (closing) {
      closing->GetHost()->CloseBrowser(true);
    } else {
      impl->tabs.erase(impl->tabs.begin() + static_cast<std::ptrdiff_t>(closing_index));
    }
    impl->RecountPartitions();
    impl->UpdateActiveState();
    return BrowserControlResult::Success(impl->ActiveTab() ? std::optional(impl->Snapshot(*impl->ActiveTab())) : std::nullopt);
  }, timeout);
  if (!first.ok || !*next_dormant) return first;
  return ActivateTab(**next_dormant, engine_control::RemainingTimeout(started, timeout));
}

}  // namespace kelpie
