#include "windows_app.h"
#include "windows_utf.h"
#include "../resources/resource.h"
#include "account_login_surface.h"
#include "kelpie/account_login_window.h"
#include <shellapi.h>
#include <shlwapi.h>

namespace kelpie::windows {
bool WindowsApp::OpenSystemBrowser(const std::string& url) {
  wchar_t executable[32768]{}; DWORD length=32768;
  const auto wide=utf::Utf8ToWideDisplay(url);
  const auto scheme = url.starts_with("http://") ? L"http" : L"https";
  if (FAILED(AssocQueryStringW(static_cast<ASSOCF>(0x1000),ASSOCSTR_EXECUTABLE,scheme,nullptr,executable,&length))) return false;
  wchar_t self[32768]{}; GetModuleFileNameW(nullptr,self,32768);
  if (_wcsicmp(executable,self)==0 || _wcsicmp(PathFindFileNameW(executable),L"kelpie.exe")==0) return false;
  return reinterpret_cast<INT_PTR>(ShellExecuteW(nullptr,L"open",wide.c_str(),nullptr,nullptr,SW_SHOWNORMAL))>32;
}
namespace {
std::wstring MenuLabel(const std::string& text) {
  std::wstring result;
  for (auto c:utf::Utf8ToWideDisplay(text)) { result+=c; if (c==L'&') result+=c; }
  return result;
}
}
void WindowsApp::OnAccountRequested() {
  if (!account_) return;
  const auto state=account_->State();
  if (!state.signed_in && !state.signing_in) {
    if (!account_->StartSignIn(config_.profile_dir,[this](const std::string& url) {
      const auto window=[this](const std::string& login) {
        return OpenAccountLoginWindow(login,[this] { if(connection_)connection_->SignOut();if (account_) account_->SignOut(); });
      };
      return account::OpenLoginSurface(url,/*app_window_allowed=*/true,window,OpenSystemBrowser)!=account::LoginSurface::kNone;
    })) MessageBeep(MB_OK);
    return;
  }
  HMENU menu=CreatePopupMenu();
  AppendMenuW(menu,MF_STRING|MF_DISABLED,0,L"Account");
  if (state.signed_in) {
    AppendMenuW(menu,MF_STRING|MF_DISABLED,0,MenuLabel(state.name.empty()?state.email:state.name).c_str());
    AppendMenuW(menu,MF_STRING|(state.busy?MF_DISABLED:0),2,state.busy?L"Syncing favorites...":L"Refresh favorites");
    AppendMenuW(menu,MF_STRING,3,L"Sign out");
    if(connection_) {
      AppendMenuW(menu,MF_STRING|MF_DISABLED,0,MenuLabel(connection_->Status()).c_str());
      AppendMenuW(menu,MF_STRING,4,connection_->paused()?L"Resume Nessie work":L"Pause Nessie work");
      AppendMenuW(menu,MF_STRING,5,connection_->enabled()?L"Stop Nessie connection":L"Connect to Nessie");
      AppendMenuW(menu,MF_STRING,6,L"Sign in again to grant Nessie access");
    }
  } else if (state.signing_in) {
    AppendMenuW(menu,MF_STRING|MF_DISABLED,0,L"Complete login/register");
    AppendMenuW(menu,MF_STRING,3,L"Cancel sign-in");
  }
  if (!state.error.empty()) AppendMenuW(menu,MF_STRING|MF_DISABLED,0,MenuLabel(state.error).c_str());
  RECT bounds{}; GetWindowRect(GetDlgItem(shell_->hwnd(),IDC_ACCOUNT_BUTTON),&bounds);
  const auto selected=TrackPopupMenu(menu,TPM_RETURNCMD|TPM_RIGHTALIGN,bounds.right,bounds.bottom,0,shell_->hwnd(),nullptr);
  DestroyMenu(menu);
  if (selected==2) account_->StartBookmarkAction("refresh");
  if (selected==3 || selected==6) { if(connection_)connection_->SignOut(); account_->SignOut(); }
  if (selected==4 && connection_)connection_->Pause(!connection_->paused());
  if (selected==5 && connection_)connection_->Enable(!connection_->enabled());
  if (selected==6)OnAccountRequested();
}
}  // namespace kelpie::windows
