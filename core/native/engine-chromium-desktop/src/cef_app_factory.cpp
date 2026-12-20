#include "kelpie/cef_app_factory.h"

#include "include/cef_browser_process_handler.h"
#include "include/cef_command_line.h"

#include <mutex>

#include "start_page_scheme.h"

namespace kelpie {

namespace {

std::mutex scheduler_mutex;
std::function<void(std::int64_t)> message_pump_scheduler;

class DesktopCefApp final : public CefApp, public CefBrowserProcessHandler {
 public:
  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }

  // Runs on the main thread of every process. The renderer must agree with the
  // browser about `kelpie://` or the start page loses its origin and cannot
  // fetch its own payload.
  void OnRegisterCustomSchemes(CefRawPtr<CefSchemeRegistrar> registrar) override {
    RegisterKelpieCustomSchemes(registrar);
  }

  void OnBeforeCommandLineProcessing(const CefString& process_type,
                                     CefRefPtr<CefCommandLine> command_line) override {
    command_line->AppendSwitch("use-mock-keychain");
    command_line->AppendSwitch("disable-gpu");
    command_line->AppendSwitch("disable-gpu-compositing");
    if (process_type.empty()) {
      // A provider may request its window after an asynchronous iframe handoff.
      command_line->AppendSwitch("disable-popup-blocking");
      // Trim Chromium's multi-process and cache footprint without sacrificing responsiveness.
      const std::string existing = command_line->GetSwitchValue("disable-features").ToString();
      const std::string memory_features =
          "BackForwardCache,SpareRendererForSitePerProcess,Translate,"
          "OptimizationHints,MediaRouter,DialMediaRouteProvider,InterestFeedContentSuggestions,"
          "AutofillServerCommunication,SafeBrowsingEnhancedProtection,ClientSideDetection,"
          "OptimizationTargetPrediction,PreloadMediaEngagementData,NetworkPrediction,"
          "PaintHolding,Prerender2,HeavyAdMitigation";
      command_line->AppendSwitchWithValue(
          "disable-features",
          existing.empty() ? memory_features : existing + "," + memory_features);
      command_line->AppendSwitchWithValue("renderer-process-limit", "4");
      command_line->AppendSwitchWithValue("num-raster-threads", "1");
      command_line->AppendSwitchWithValue("disk-cache-size", "33554432");
      command_line->AppendSwitchWithValue("media-cache-size", "16777216");
      command_line->AppendSwitchWithValue("js-flags", "--optimize-for-size");
      command_line->AppendSwitch("enable-low-end-device-mode");
      command_line->AppendSwitch("disable-component-extensions-with-background-pages");
      command_line->AppendSwitch("disable-background-networking");
      command_line->AppendSwitch("disable-component-update");
      command_line->AppendSwitch("disable-domain-reliability");
      command_line->AppendSwitch("disable-default-apps");
      command_line->AppendSwitch("disable-extensions");
      command_line->AppendSwitch("disable-spell-checking");
      command_line->AppendSwitch("disable-client-side-phishing-detection");
      command_line->AppendSwitch("disable-hang-monitor");
      command_line->AppendSwitch("no-first-run");
      command_line->AppendSwitch("disable-sync");
      command_line->AppendSwitch("disable-breakpad");
      command_line->AppendSwitch("disable-speech-api");
      command_line->AppendSwitch("disable-print-preview");
    }
  }

  void OnScheduleMessagePumpWork(int64_t delay_ms) override {
    std::lock_guard<std::mutex> lock(scheduler_mutex);
    if (message_pump_scheduler) message_pump_scheduler(delay_ms);
  }

 private:
  IMPLEMENT_REFCOUNTING(DesktopCefApp);
};

}  // namespace

CefRefPtr<CefApp> CreateDesktopCefApp() {
  static CefRefPtr<CefApp> app = new DesktopCefApp();
  return app;
}

void SetDesktopCefMessagePumpScheduler(std::function<void(std::int64_t)> scheduler) {
  std::lock_guard<std::mutex> lock(scheduler_mutex);
  message_pump_scheduler = std::move(scheduler);
}

}  // namespace kelpie
