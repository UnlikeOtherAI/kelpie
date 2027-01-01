#pragma once

#include <chrono>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include <nlohmann/json.hpp>

namespace kelpie {

struct TabLease {
  std::string id;
  std::uint64_t generation = 0;
  std::optional<std::string> document_version;
  std::shared_ptr<const std::atomic<bool>> cancelled;
  std::optional<std::chrono::steady_clock::time_point> deadline;
  bool require_active = false;
};

// A canonical account-control dispatch carries one immutable job-owned lease
// through the synchronous native router call. Handlers copy this lease before
// submitting renderer work, so timeout/cancellation cannot clear the guard a
// late native callback relies on.
class ScopedBrowserControlLease {
 public:
  explicit ScopedBrowserControlLease(TabLease lease)
      : previous_(current_) { current_ = std::move(lease); }
  ~ScopedBrowserControlLease() { current_ = std::move(previous_); }
  ScopedBrowserControlLease(const ScopedBrowserControlLease&) = delete;
  ScopedBrowserControlLease& operator=(const ScopedBrowserControlLease&) = delete;

  static const std::optional<TabLease>& Current() { return current_; }

 private:
  std::optional<TabLease> previous_;
  inline static thread_local std::optional<TabLease> current_;
};

struct TabSnapshot {
  std::string id;
  std::uint64_t generation = 0;
  std::string url;
  std::string title;
  bool active = false;
  bool is_loading = false;
  bool can_go_back = false;
  bool can_go_forward = false;
  // Kelpie's own start page (`kelpie://start`). The macOS tab pill shows a star
  // instead of a favicon or letter avatar for it; the Windows tab strip mirrors
  // that. Mirrors `Tab.isStartPage` in the macOS app.
  bool is_start_page = false;
  // The page's favicon as a base64-encoded PNG, or null when none has been
  // downloaded yet.
  //
  // Base64 rather than raw bytes because every consumer — the `data:` URIs the
  // start page renders, and any future JSON transport — needs the encoded form,
  // so encoding once at the CEF boundary avoids repeating it per read.
  //
  // `shared_ptr<const std::string>` rather than `std::string` keeps TabSnapshot
  // cheap to copy: snapshots are taken on the browser owner thread for every
  // command result and every `get-tabs` entry, and a favicon is a few kilobytes.
  // The payload is immutable once captured, so sharing it is safe; a new favicon
  // replaces the pointer rather than mutating the string.
  std::shared_ptr<const std::string> favicon_png_base64;
  // Free-form caller label, shown in place of the page title in the tab strip.
  std::optional<std::string> name;
  // Storage container the tab is bound to. Absent means the default shared
  // store, which is what an ordinary Chrome tab uses.
  std::optional<std::string> partition;
  // Reported alongside `partition` so a caller learns what it actually got:
  // the first tab to resolve a partition fixes its persistence for the rest.
  std::optional<bool> persistent;
  std::string document_version;
  double load_progress = 0;
  bool is_popup = false;
  std::optional<std::string> opener_tab_id;
  // Immutable snapshot of the per-tab override, never part of session restore.
  std::shared_ptr<const nlohmann::json> compatibility;
};

// Everything `new-tab` can ask for. `persistent` only means anything with a
// `partition`; the first tab to resolve a partition fixes it for the rest.
struct NewTabRequest {
  std::string url;
  std::optional<std::string> name;
  std::optional<std::string> partition;
  bool persistent = true;
  std::shared_ptr<const std::atomic<bool>> cancelled;
  std::optional<std::chrono::steady_clock::time_point> deadline;
};

struct PartitionInfo {
  std::string id;
  // Rebuilt from the live tab list on every read, never trusted from state.
  std::size_t tab_count = 0;
  bool persistent = true;
};

struct PartitionDeletion {
  bool existed = false;
  std::size_t tabs_closed = 0;
};

struct BrowserControlResult {
  bool ok = false;
  std::string error_code;
  std::string message;
  std::optional<TabSnapshot> tab;
  // A timed-out browser command may already have caused a page side effect.
  bool operation_may_have_completed = false;
  // Extra machine-actionable fields merged into the HTTP error body, such as
  // the `reason` discriminator PARTITION_UNSUPPORTED carries.
  nlohmann::json details = nlohmann::json::object();

  static BrowserControlResult Success(std::optional<TabSnapshot> snapshot = std::nullopt) {
    return {true, {}, {}, std::move(snapshot), false, nlohmann::json::object()};
  }

  static BrowserControlResult Failure(std::string code, std::string detail) {
    return {false, std::move(code), std::move(detail), std::nullopt, false,
            nlohmann::json::object()};
  }

  static BrowserControlResult Failure(std::string code, std::string detail,
                                      nlohmann::json extra) {
    return {false, std::move(code), std::move(detail), std::nullopt, false, std::move(extra)};
  }
};

// A whole cookie store: a tab's store, a named partition's store, or the
// default (unpartitioned) store when neither is set.
struct CookieStoreTarget {
  std::optional<std::string> tab_id;
  std::optional<std::uint64_t> generation;
  std::optional<std::string> partition;
};

struct BrowserScreenshot {
  // Requested viewport encoding: "png", or "jpeg" with an optional 1-100 quality.
  std::string format = "png";
  std::optional<int> quality;
  // Captured image.
  std::string mime_type = "image/png";
  std::string base64_data;
};

struct BrowserNavigationState {
  TabSnapshot tab;
  std::uint64_t requested = 0;
  std::uint64_t completed = 0;
  std::string error;
  std::optional<nlohmann::json> certificate_warning;
  std::string certificate_warning_message;
};

// The shared router uses this interface instead of accessing a CEF renderer
// directly. Implementations serialize operations on the browser owner thread
// and validate the lease for the full operation.
class DesktopBrowserControl {
 public:
  using Json = nlohmann::json;
  using Timeout = std::chrono::milliseconds;

  virtual ~DesktopBrowserControl() = default;

  virtual BrowserControlResult GetTabs(std::vector<TabSnapshot>* tabs, Timeout timeout) = 0;
  virtual BrowserControlResult SetCompatibility(TabLease, std::shared_ptr<const Json>, Timeout) {
    return BrowserControlResult::Failure("PLATFORM_NOT_SUPPORTED", "Browser compatibility is unavailable");
  }
  virtual BrowserControlResult GetNavigationState(TabLease,
                                                  BrowserNavigationState*,
                                                  Timeout) {
    return BrowserControlResult::Failure("UNSUPPORTED", "Navigation state is unavailable");
  }
  virtual BrowserControlResult ResolveTab(const std::optional<std::string>& tab_id,
                                          const std::optional<std::uint64_t>& generation,
                                          TabLease* lease,
                                          Timeout timeout) = 0;
  virtual BrowserControlResult CreateTab(const NewTabRequest& request,
                                        TabSnapshot* tab,
                                        Timeout timeout) = 0;
  // Convenience for the many call sites that only want a URL in the default
  // shared store. Deliberately non-virtual so there is one implementation.
  BrowserControlResult CreateTab(std::string url, TabSnapshot* tab, Timeout timeout) {
    NewTabRequest request;
    request.url = std::move(url);
    return CreateTab(request, tab, timeout);
  }
  // Partition support is engine-specific. An engine that cannot isolate
  // storage says so here rather than letting a caller believe it did.
  virtual BrowserControlResult GetPartitions(std::vector<PartitionInfo>*, Timeout) {
    return PartitionsUnsupported();
  }
  virtual BrowserControlResult DeletePartition(const std::string&, PartitionDeletion*, Timeout) {
    return PartitionsUnsupported();
  }
  virtual BrowserControlResult ActivateTab(TabLease lease, Timeout timeout) = 0;
  virtual BrowserControlResult CloseTab(TabLease lease, Timeout timeout) = 0;
  virtual BrowserControlResult Navigate(std::optional<TabLease> lease,
                                        std::string url,
                                        TabSnapshot* tab,
                                        Timeout timeout) = 0;
  virtual BrowserControlResult Back(TabLease lease, TabSnapshot* tab, Timeout timeout) = 0;
  virtual BrowserControlResult Forward(TabLease lease, TabSnapshot* tab, Timeout timeout) = 0;
  virtual BrowserControlResult Reload(TabLease lease, TabSnapshot* tab, Timeout timeout) = 0;
  virtual BrowserControlResult Evaluate(TabLease lease,
                                        std::string script,
                                        Json* value,
                                        Timeout timeout) = 0;
  // Internal generated browser-control scripts execute in a private renderer world.
  virtual BrowserControlResult EvaluateBrowserControl(TabLease, std::string, Json*, Timeout) {
    return BrowserControlResult::Failure("PLATFORM_NOT_SUPPORTED", "Private browser reader is unavailable");
  }
  virtual BrowserControlResult Screenshot(TabLease lease,
                                          BrowserScreenshot* image,
                                          Timeout timeout) = 0;
  virtual BrowserControlResult GetCookies(TabLease lease,
                                          const Json& query,
                                          Json* cookies,
                                          Timeout timeout) = 0;
  virtual BrowserControlResult SetCookies(TabLease lease,
                                          const Json& cookies,
                                          Json* result,
                                          Timeout timeout) = 0;
  virtual BrowserControlResult DeleteCookies(TabLease lease,
                                             const Json& query,
                                             Json* result,
                                             Timeout timeout) = 0;
  // Store-level cookies, independent of any page. Every cookie in the target
  // store in the automation shape {name, value, domain, path, expires
  // (ISO-8601 or null), httpOnly, secure, sameSite}; never partial.
  virtual BrowserControlResult ReadCookieStore(const CookieStoreTarget&, Json*, Timeout) {
    return CookieStoresUnsupported();
  }
  // Writes already-validated cookies in the core-sync wire shape; `result` is
  // {set, failed: [{index, name, domain, error}]} for the ones the engine refused.
  virtual BrowserControlResult WriteCookieStore(const CookieStoreTarget&, const Json&, Json*, Timeout) {
    return CookieStoresUnsupported();
  }
  // Copies from one store into another without the values leaving the
  // browser; `result` is {copied, failed}. The same store twice is INVALID_PARAMS.
  virtual BrowserControlResult CopyCookieStore(const CookieStoreTarget&, const CookieStoreTarget&,
                                               const std::optional<std::string>&, Json*, Timeout) {
    return CookieStoresUnsupported();
  }
  virtual BrowserControlResult DispatchTrustedInput(TabLease lease,
                                                    const Json& input,
                                                    Json* result,
                                                    Timeout timeout) = 0;
  virtual BrowserControlResult GetDialog(TabLease lease, Json* dialog, Timeout timeout) = 0;
  virtual BrowserControlResult HandleDialog(TabLease lease,
                                            const Json& action,
                                            Json* result,
                                            Timeout timeout) = 0;
  virtual BrowserControlResult GetCertificateWarning(TabLease, Json*, Timeout) {
    return BrowserControlResult::Failure("PLATFORM_NOT_SUPPORTED",
                                         "Certificate warning handling is unavailable");
  }
  virtual BrowserControlResult HandleCertificateWarning(TabLease, const Json&, Json*, Timeout) {
    return BrowserControlResult::Failure("PLATFORM_NOT_SUPPORTED",
                                         "Certificate warning handling is unavailable");
  }
  // Provides trusted CEF DevTools methods such as Input.dispatchKeyEvent,
  // Input.dispatchMouseEvent, Page.handleJavaScriptDialog, and DOM queries.
  virtual BrowserControlResult DevTools(TabLease lease,
                                        std::string method,
                                        const Json& params,
                                        Json* result,
                                        Timeout timeout) = 0;

  // Internal chrome sampling only. The fixed CDP observation does not execute
  // page JavaScript or update browser-control refs; callers cannot supply code.
  virtual BrowserControlResult ReadAppearance(TabLease, Json*, Timeout) {
    return BrowserControlResult::Failure("UNSUPPORTED", "Appearance sampling requires Chromium");
  }

  // Internal start page previews only. Captures the visible viewport as a
  // base64 JPEG under the same fixed, fenced CDP observation as ReadAppearance;
  // `result` receives {url, data}.
  virtual BrowserControlResult CaptureSitePreview(TabLease, Json*, Timeout) {
    return BrowserControlResult::Failure("UNSUPPORTED", "Site previews require Chromium");
  }

 protected:
  static BrowserControlResult CookieStoresUnsupported() {
    return BrowserControlResult::Failure("PLATFORM_NOT_SUPPORTED",
                                         "This build has no browser engine with store-level cookie access");
  }
  static BrowserControlResult PartitionsUnsupported() {
    // `activeEngine` is omitted rather than nulled when there is no engine to
    // name, matching the macOS envelope.
    return BrowserControlResult::Failure(
        "PARTITION_UNSUPPORTED", "This build has no browser engine that can isolate storage",
        {{"reason", "platform-single-tab"},
         {"hint", "use a Kelpie build with the Chromium desktop engine"}});
  }
};

}  // namespace kelpie
