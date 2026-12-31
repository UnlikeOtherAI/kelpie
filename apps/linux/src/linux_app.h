#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include <nlohmann/json.hpp>
#include "kelpie/desktop_engine.h"
#include "kelpie/peer_approval.h"
#include "account_state.h"

namespace kelpie::linuxapp {

struct AppConfig {
  std::vector<std::string> restart_arguments;
  bool headless = false;
  bool mcp_stdio = false;
  std::string readiness_path;
  int port = 8420;
  std::string profile_dir;
  std::string url;
  std::string desktop_uri;
  bool default_profile = true;
  int width = 1920;
  int height = 1080;
};

class LinuxInference;
class LinuxApp {
 public:
  using json = nlohmann::json;

  LinuxApp(AppConfig config, int argc, char* argv[]);
  ~LinuxApp();

  int Run();
  void RequestShutdown();
  bool IsRunning() const;
  void PumpBrowser();
  PeerApprovalQueue& ComputerApprovals();
  bool FinishShutdown();
  std::vector<TabSnapshot> Tabs() const;
  bool ChangeCompatibility(const TabLease& tab, bool enabled, bool refresh);
  DesktopEngine::Inspector3DState Active3DInspector() const;
  void Toggle3DInspector();
  void NewTab(bool isolated, std::string url = {}, std::function<void()> on_open = {});
  bool IsolateNewTabs() const;
  void SetIsolateNewTabs(bool enabled);
  std::string UserAgentOverride() const;
  static bool OpenSystemBrowser(const std::string& url);
  bool SaveUserAgentOverride(const std::string& value);
  void ActivateTab(const std::string& id);
  void CloseTab(const std::string& id);
  void CycleTab(int direction);
  OffscreenFrame ViewFrame() const;
  void InputModifiers(unsigned modifiers);
  bool Key(int key,int native_key,unsigned modifiers,bool released);
  bool CommitText(const std::string& text,bool composition=false);
  account::AccountState AccountState() const;
  void AccountSignIn();
  void AccountSignOut();
  std::string NessieStatus() const;
  bool NessiePaused() const;
  bool NessieEnabled() const;
  void NessiePause();
  void NessieEnable();
  void AccountRefresh();
  std::pair<int,int> TakeResizeRequest();
  bool AttachBrowserHost(std::uintptr_t parent_window, int width, int height);
  void SetMicrophonePrompt(DesktopEngine::MicrophonePrompt prompt) { microphone_prompt_ = std::move(prompt); }
  void SetExternalAppPrompt(DesktopEngine::ExternalAppPrompt prompt) { external_app_prompt_ = std::move(prompt); }
  void SetFileChooser(DesktopEngine::FileChooser chooser) { file_chooser_ = std::move(chooser); }
  void ResizeBrowserHost(int width, int height);
  bool HasNativeBrowser() const;
  bool FocusBrowser(bool focused);
  bool SendBrowserMouseMove(int x, int y, bool mouse_leave);
  bool SendBrowserMouseClick(int x, int y, int button, bool mouse_up, int click_count);
  bool SendBrowserMouseWheel(int x, int y, int delta_x, int delta_y);
  void SetFullscreen(bool fullscreen);
  bool IsFullscreen() const;
  bool WantsFullscreen() const;
  void ReportFullscreenState(bool fullscreen);

  const AppConfig& config() const;
  int port() const;
  bool GuiAvailable() const;
  bool MdnsActive() const;
  bool ScreenshotSupported() const;
  std::string MdnsStatusText() const;
  std::string RuntimeMode() const;

  bool Navigate(const std::string& url);
  bool GoBack();
  bool GoForward();
  bool Reload();
  bool StopLoading();
#if KELPIE_LINUX_HAS_CEF
  LinuxInference& Inference();
  DesktopEngine& Engine();
  void SetForeground(bool foreground);
#endif
  bool CanGoBack() const;
  bool CanGoForward() const;
  bool IsLoading() const;
  std::string CurrentUrl() const;
  std::string CurrentTitle() const;
  std::vector<std::uint8_t> SnapshotBytes() const;
  std::string HomeUrl() const;
  void SetHomeUrl(const std::string& url);

  void AddBookmark(const std::string& title, const std::string& url);
  void RemoveBookmark(const std::string& id);
  void ClearBookmarks();
  void ClearHistory();

  std::string BookmarksJson() const;
  DownloadHistory downloads;
  std::string HistoryJson() const;
  json ConsoleMessages(const std::optional<std::string>& level = std::nullopt) const;
  std::string NetworkLog() const;
  void ClearNetworkLog();
  json NetworkEntries(const std::optional<std::string>& method = std::nullopt,
                      const std::optional<std::string>& type = std::nullopt,
                      const std::optional<std::string>& source = std::nullopt) const;
  json DeviceInfo() const;
  json Capabilities() const;
  json ReportIssue(const json& params);
  json HandleApiRequest(std::string_view endpoint, const json& params, int* status_code);

  void ShowToast(const std::string& message);
  std::string ConsumeToast();

 private:
  json HandleBrowserGateway(const json& request, bool mcp);
  DesktopEngine::FileChooser file_chooser_;
  DesktopEngine::MicrophonePrompt microphone_prompt_;
  DesktopEngine::ExternalAppPrompt external_app_prompt_;
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}  // namespace kelpie::linuxapp
