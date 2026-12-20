#include "desktop_cef_client.h"

#include "certificate_warning.h"
#include "include/cef_task.h"
#include "kelpie/internal_scheme.h"
#include "new_window_policy.h"

#if defined(_WIN32)
#include <windows.h>
#endif

#include <functional>
#include <utility>

namespace kelpie {
namespace {

class PromptTask final : public CefTask {
 public:
  explicit PromptTask(std::function<void()> body) : body_(std::move(body)) {}
  void Execute() override { body_(); }

 private:
  std::function<void()> body_;
  IMPLEMENT_REFCOUNTING(PromptTask);
};

}  // namespace

bool DesktopCefClient::OnBeforeBrowse(CefRefPtr<CefBrowser> browser,
                                      CefRefPtr<CefFrame> frame,
                                      CefRefPtr<CefRequest> request,
                                      bool user_gesture,
                                      bool) {
  const std::string url = request->GetURL().ToString();
  if (const auto action = ParseCertificateWarningActionUrl(url)) {
    auto* tab = owner_->FindTab(browser);
    if (tab && tab->certificate_warning && tab->id == action->tab_id &&
        tab->certificate_warning->nonce == action->nonce) {
      const auto owner = owner_->weak_from_this();
      const TabLease lease{tab->id, tab->generation};
      const std::string decision = action->action;
      CefPostTask(TID_UI, new PromptTask([owner, lease, decision] {
        const auto engine = owner.lock();
        if (!engine || engine->shutting_down) return;
        if (auto* target = engine->FindTab(lease)) {
          engine->ApplyCertificateWarningAction(*target, decision, nullptr);
        }
      }));
    }
    return true;
  }
  if (frame && frame->IsMain() && !IsCertificateWarningUrl(url)) {
    if (auto* tab = owner_->FindTab(browser)) {
      tab->pending_navigation_url = url;
    }
  }
  if (!IsAppLink(url)) return false;
  // Chromium never loads an app link itself. Only the page (its main frame or
  // a frame of the same origin) may ask; with a gesture it may always ask,
  // otherwise once per document.
  const std::string requester = OriginOf(frame->GetURL().ToString());
  bool from_page = frame->IsMain();
  if (!from_page && !requester.empty()) {
    const auto main = browser->GetMainFrame();
    from_page = main && OriginOf(main->GetURL().ToString()) == requester;
  }
  if (!from_page || IsDeniedAppLink(url) || !owner_->config.external_app_prompt) return true;
  const int id = browser->GetIdentifier();
  if (!user_gesture && !app_link_asked_.insert(id).second) return true;
  const auto* tab = owner_->FindTab(browser);
  if (!tab || tab->closing) return true;
  if (!tab->is_popup && (!owner_->browser || !owner_->browser->IsSame(browser))) return true;
  // A native dialog must not run inside Chromium's navigation callback.
  CefPostTask(TID_UI, new PromptTask([prompt = owner_->config.external_app_prompt, requester, url] {
    prompt(requester, url);
  }));
  return true;
}

void DesktopCefClient::ReplayPopupAsTab(CefRefPtr<CefBrowser> opener, const std::string& url) {
  if (url.empty()) return;
  // Pop-ups are tracked tabs that inherit their opener's partition. A missing
  // or closing source opens nothing rather than falling back to the default store.
  const DesktopEngine::Impl::Tab* source = owner_->FindTab(opener);
  if (source == nullptr || source->closing) return;
  const auto partition = source->partition;
  const DesktopEngine::Impl::Tab* root = source;
  std::size_t depth = 0;
  while (root != nullptr && root->is_popup && root->opener_browser_id != 0 &&
         depth < owner_->tabs.size()) {
    const int parent_id = root->opener_browser_id;
    const DesktopEngine::Impl::Tab* parent = nullptr;
    for (const auto& candidate : owner_->tabs) {
      if (!candidate.closing && candidate.browser && candidate.browser->GetIdentifier() == parent_id) {
        parent = &candidate;
        break;
      }
    }
    root = parent;
    ++depth;
  }
  const CefRefPtr<CefBrowser> root_browser = root ? root->browser : nullptr;
  NewTabRequest request;
  request.url = url;
  request.partition = partition;
  if (partition) {
    const auto* entry = owner_->partitions.Find(*partition);
    if (entry == nullptr || entry->deleting) return;
    request.persistent = entry->persistent;
  }
  TabSnapshot created;
  if (!owner_->CreateTabOnUi(request, &created).ok) return;
  if (!root_browser || !owner_->browser || !owner_->browser->IsSame(root_browser)) return;
  auto* tab = owner_->FindTab(TabLease{created.id, created.generation});
  if (tab == nullptr) return;
#if defined(_WIN32)
  if (owner_->browser && owner_->browser->GetHost()) ShowWindow(owner_->browser->GetHost()->GetWindowHandle(), SW_HIDE);
  if (tab->browser && tab->browser->GetHost()) ShowWindow(tab->browser->GetHost()->GetWindowHandle(), SW_SHOW);
#endif
  owner_->browser = tab->browser;
  owner_->UpdateActiveState();
}

}  // namespace kelpie
