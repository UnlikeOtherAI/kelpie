#include "kelpie/desktop_engine.h"
#include "kelpie/desktop_sync_cookie_store.h"

namespace kelpie {

class DesktopEngine::Impl {
 public:
  explicit Impl(CefRenderer* renderer) : renderer_(renderer) {}

  bool Initialize(const Config& next_config) {
    config = next_config;
    viewport.width = config.viewport.width;
    viewport.height = config.viewport.height;
    viewport.offscreen = config.mode == Mode::kOffscreen;
    renderer_->SetCallbacks({});
    initialized = false;
    return false;
  }

  Config config;
  ViewportState viewport;
  CefRenderer* renderer_ = nullptr;
  bool initialized = false;
  // Never populated without Chromium, but present so `favicons()` has the same
  // shape in both configurations.
  FaviconRegistry favicons;
};

DesktopEngine::DesktopEngine()
    : impl_(nullptr),
      renderer_(std::make_unique<CefRenderer>()) {
  impl_ = std::make_unique<Impl>(renderer_.get());
}

DesktopEngine::~DesktopEngine() = default;

bool DesktopEngine::Initialize(const Config& config) {
  return impl_->Initialize(config);
}

bool DesktopEngine::HasPendingBrowserControl() const { return false; }

bool DesktopEngine::Shutdown() { return true; }

FaviconRegistry& DesktopEngine::favicons() { return impl_->favicons; }

void DesktopEngine::DoMessageLoopWork() {}

DesktopEngine::Inspector3DState DesktopEngine::Active3DInspector() const { return {}; }

void DesktopEngine::Toggle3DInspector() {}

const std::string& DesktopEngine::last_error() const {
  static const std::string error = "Chromium support is unavailable in this build";
  return error;
}

bool DesktopEngine::IsActiveNativeBrowserAttached(void*, Timeout) { return false; }

bool DesktopEngine::is_initialized() const {
  return false;
}

bool DesktopEngine::is_offscreen() const {
  return impl_->viewport.offscreen;
}

DesktopEngine::ViewportState DesktopEngine::viewport() const {
  return impl_->viewport;
}

bool DesktopEngine::ResizeViewport(int width, int height) {
  impl_->viewport.width = width;
  impl_->viewport.height = height;
  return true;
}

void DesktopEngine::SetWindowHidden(bool hidden) {
  (void)hidden;
}

bool DesktopEngine::SendFocusEvent(bool focused) {
  (void)focused;
  return false;
}

bool DesktopEngine::SendMouseMoveEvent(int x, int y, bool mouse_leave) {
  (void)x;
  (void)y;
  (void)mouse_leave;
  return false;
}

bool DesktopEngine::SendMouseClickEvent(int x, int y, int button, bool mouse_up, int click_count) {
  (void)x;
  (void)y;
  (void)button;
  (void)mouse_up;
  (void)click_count;
  return false;
}

bool DesktopEngine::SendMouseWheelEvent(int x, int y, int delta_x, int delta_y) {
  (void)x;
  (void)y;
  (void)delta_x;
  (void)delta_y;
  return false;
}

void DesktopEngine::SetConsoleSink(JsonEventSink) {}
OffscreenFrame DesktopEngine::ViewFrame() const { return {}; }
void DesktopEngine::SetInputModifiers(unsigned) {}
bool DesktopEngine::SendKeyEvent(int, int, unsigned, bool) { return false; }
bool DesktopEngine::CommitText(const std::string&, bool) { return false; }

void DesktopEngine::SetNetworkSink(JsonEventSink) {}

void DesktopEngine::SetNavigationSink(NavigationSink) {}

void DesktopEngine::SetDefaultStoreLoadSink(std::function<void()>) {}

// Cookie sync needs the Chromium engine's cookie manager.
std::unique_ptr<SyncCookieStore> CreateSyncCookieStore(DesktopEngine&) { return nullptr; }

CefRenderer& DesktopEngine::renderer() {
  return *renderer_;
}

const CefRenderer& DesktopEngine::renderer() const {
  return *renderer_;
}

namespace {

BrowserControlResult UnsupportedControl() {
  return BrowserControlResult::Failure("UNSUPPORTED", "Chromium desktop runtime is unavailable");
}

}  // namespace

BrowserControlResult DesktopEngine::GetTabs(std::vector<TabSnapshot>*, Timeout) { return UnsupportedControl(); }
BrowserControlResult DesktopEngine::SetCompatibility(TabLease, std::shared_ptr<const Json>, Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::GetNavigationState(TabLease, NavigationState*, Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::ResolveTab(const std::optional<std::string>&,
                                               const std::optional<std::uint64_t>&,
                                               TabLease*,
                                               Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::CreateTab(const NewTabRequest&, TabSnapshot*, Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::GetPartitions(std::vector<PartitionInfo>*, Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::DeletePartition(const std::string&, PartitionDeletion*,
                                                    Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::ActivateTab(TabLease, Timeout) { return UnsupportedControl(); }

BrowserControlResult DesktopEngine::GetChatSession(std::optional<TabLease>, std::shared_ptr<TabChatSession>*, Timeout) { return UnsupportedControl(); }

BrowserControlResult DesktopEngine::CloseTab(TabLease, Timeout) { return UnsupportedControl(); }

BrowserControlResult DesktopEngine::Navigate(std::optional<TabLease>, std::string, TabSnapshot*, Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::Back(TabLease, TabSnapshot*, Timeout) { return UnsupportedControl(); }

BrowserControlResult DesktopEngine::Forward(TabLease, TabSnapshot*, Timeout) { return UnsupportedControl(); }

BrowserControlResult DesktopEngine::Reload(TabLease, TabSnapshot*, Timeout) { return UnsupportedControl(); }

BrowserControlResult DesktopEngine::StopLoading(TabLease, TabSnapshot*, Timeout) { return UnsupportedControl(); }

BrowserControlResult DesktopEngine::Evaluate(TabLease, std::string, Json*, Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::EvaluateBrowserControl(TabLease, std::string, Json*, Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::Screenshot(TabLease, BrowserScreenshot*, Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::GetCookies(TabLease, const Json&, Json*, Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::SetCookies(TabLease, const Json&, Json*, Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::DeleteCookies(TabLease, const Json&, Json*, Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::ReadCookieStore(const CookieStoreTarget&, Json*, Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::WriteCookieStore(const CookieStoreTarget&, const Json&, Json*, Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::CopyCookieStore(const CookieStoreTarget&, const CookieStoreTarget&,
                                                    const std::optional<std::string>&, Json*, Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::DispatchTrustedInput(TabLease, const Json&, Json*, Timeout) {
  return UnsupportedControl();
}

// Session persistence is a browser-wide query, so the no-CEF configuration
// reports it unsupported rather than writing an empty snapshot over a real one.
BrowserControlResult DesktopEngine::GetSessionState(SessionState*, Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::GetDialog(TabLease, Json*, Timeout) { return UnsupportedControl(); }

BrowserControlResult DesktopEngine::HandleDialog(TabLease, const Json&, Json*, Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::GetCertificateWarning(TabLease, Json*, Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::HandleCertificateWarning(TabLease, const Json&, Json*, Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::DevTools(TabLease,
                                             std::string,
                                             const Json&,
                                             Json*,
                                             Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::ReadAppearance(TabLease, Json*, Timeout) {
  return UnsupportedControl();
}

BrowserControlResult DesktopEngine::CaptureSitePreview(TabLease, Json*, Timeout) {
  return UnsupportedControl();
}

}  // namespace kelpie
