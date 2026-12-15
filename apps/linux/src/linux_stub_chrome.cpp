#include "linux_app_internal.h"
namespace kelpie::linuxapp {
DesktopEngine::Inspector3DState LinuxApp::Active3DInspector() const { return {}; }
void LinuxApp::Toggle3DInspector() {}
bool LinuxApp::FinishShutdown(){ return true; }
std::vector<TabSnapshot> LinuxApp::Tabs() const { return {}; }
void LinuxApp::NewTab(bool, std::string, std::function<void()>) {}
bool LinuxApp::StopLoading() { return false; }
bool LinuxApp::IsolateNewTabs() const { return false; }
void LinuxApp::SetIsolateNewTabs(bool) {}
std::string LinuxApp::UserAgentOverride() const { return {}; }
bool LinuxApp::SaveUserAgentOverride(const std::string&) { return false; }
void LinuxApp::ActivateTab(const std::string&) {}
void LinuxApp::CloseTab(const std::string&) {}
void LinuxApp::CycleTab(int) {}
OffscreenFrame LinuxApp::ViewFrame() const { return {}; }
void LinuxApp::InputModifiers(unsigned) {}
bool LinuxApp::Key(int,int,unsigned,bool) { return false; }
bool LinuxApp::CommitText(const std::string&,bool) { return false; }
account::AccountState LinuxApp::AccountState() const { return {}; }
void LinuxApp::AccountSignIn() { ShowToast("Accounts require the Chromium build"); }
void LinuxApp::AccountSignOut() {}
std::string LinuxApp::NessieStatus() const { return "Nessie requires the Chromium build"; }
bool LinuxApp::NessiePaused() const { return true; }
bool LinuxApp::NessieEnabled() const { return false; }
void LinuxApp::NessiePause() {}
void LinuxApp::NessieEnable() {}
void LinuxApp::AccountRefresh() {}
std::pair<int,int> LinuxApp::TakeResizeRequest() { return {}; }
}
