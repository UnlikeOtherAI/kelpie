#include "computer_approval.h"
#include "theme/theme.h"
#include "windows_utf.h"
#include <algorithm>
#include <vector>

namespace kelpie::windows {
void PollComputerApproval(PeerApprovalQueue& approvals, HWND owner) {
  // MessageBox pumps the owner timer; a nested Tick must not open another gate.
  static bool presenting = false;
  if (presenting) return;
  approvals.SetAvailable(IsWindowVisible(owner));
  const auto request = approvals.Pending();
  if (request.is_null() || !IsWindowVisible(owner)) return;
  presenting = true;
  struct Reset { bool& value; ~Reset() { value = false; } } reset{presenting};
  const auto message = utf::Utf8ToWideDisplay(request.at("sourceAddress").get<std::string>() +
      "\n\nComputer key: " + request.at("publicKey").get<std::string>() + "\n\nName (self-reported): " + request.at("clientName").get<std::string>() +
      "\n\nAllow this computer to control Kelpie, even when its IP changes? This stays allowed until you revoke it in Settings.");
  const auto id = request.at("requestId").get<std::string>();
  if (MessageBoxW(owner, message.c_str(), L"Allow this computer?", MB_YESNO | MB_DEFBUTTON2 | MB_ICONQUESTION) == IDYES) {
    if (!approvals.Approve(id)) MessageBoxW(owner, L"Could not save approval, or the request expired. Try again.", L"Computer approval", MB_OK | MB_ICONERROR);
  } else approvals.Deny(id);
}

namespace {
constexpr int kRevokeId = 1001;

struct ComputerList {
  PeerTrustStore store;
  HWND list = nullptr;
  HWND revoke = nullptr;
  HFONT font = nullptr;
  UINT dpi = USER_DEFAULT_SCREEN_DPI;
  std::vector<std::string> addresses;
  bool done = false;
  // Every size in the dialog is given at 96 DPI and scaled for its monitor.
  int Px(int dip) const { return MulDiv(dip, static_cast<int>(dpi), USER_DEFAULT_SCREEN_DPI); }
  void Refresh() {
    SendMessageW(list, LB_RESETCONTENT, 0, 0);
    SendMessageW(list, LB_SETHORIZONTALEXTENT, 0, 0);
    addresses.clear();
    for (const auto& computer : store.List()) {
      const std::string address = computer.at("publicKey");
      addresses.push_back(address);
      const auto label = utf::Utf8ToWideDisplay(computer.at("name").get<std::string>() + "  " + computer.at("address").get<std::string>() + "  " + address);
      SendMessageW(list, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(label.c_str()));
      const auto context = GetDC(list);
      const HGDIOBJ previous = font != nullptr ? SelectObject(context, font) : nullptr;
      SIZE size{};
      GetTextExtentPoint32W(context, label.c_str(), static_cast<int>(label.size()), &size);
      if (previous != nullptr) SelectObject(context, previous);
      ReleaseDC(list, context);
      SendMessageW(list, LB_SETHORIZONTALEXTENT, std::max<LRESULT>(SendMessageW(list, LB_GETHORIZONTALEXTENT, 0, 0), size.cx + Px(16)), 0);
    }
    UpdateRevoke();
  }
  // Revoke acts on the selected computer, so it waits for one.
  void UpdateRevoke() const { EnableWindow(revoke, SendMessageW(list, LB_GETCURSEL, 0, 0) != LB_ERR); }
};

// A control in the dialog's own font. A control left without one draws in the
// bold bitmap system font.
HWND AddControl(const ComputerList& state, HWND parent, const wchar_t* type, const wchar_t* text, DWORD style,
                DWORD ex_style, RECT dip, int id) {
  HWND control = CreateWindowExW(ex_style, type, text, WS_CHILD | WS_VISIBLE | style, state.Px(dip.left),
                                 state.Px(dip.top), state.Px(dip.right - dip.left), state.Px(dip.bottom - dip.top),
                                 parent, reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)), nullptr, nullptr);
  if (control != nullptr && state.font != nullptr) {
    SendMessageW(control, WM_SETFONT, reinterpret_cast<WPARAM>(state.font), TRUE);
  }
  return control;
}

LRESULT CALLBACK ComputersProc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
  auto* state = reinterpret_cast<ComputerList*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
  if (message == WM_NCCREATE) {
    state = static_cast<ComputerList*>(reinterpret_cast<CREATESTRUCTW*>(lparam)->lpCreateParams);
    SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(state));
  }
  if (message == WM_CREATE) {
    AddControl(*state, hwnd, L"STATIC", L"Localhost is always allowed. Select a computer to revoke.", 0, 0,
               {16, 16, 496, 40}, 0);
    state->list = AddControl(*state, hwnd, L"LISTBOX", L"", WS_VSCROLL | WS_HSCROLL | WS_TABSTOP | LBS_NOTIFY,
                             WS_EX_CLIENTEDGE, {16, 48, 496, 288}, 0);
    state->revoke =
        AddControl(*state, hwnd, L"BUTTON", L"Revoke", WS_TABSTOP | BS_PUSHBUTTON, 0, {304, 304, 392, 334}, kRevokeId);
    AddControl(*state, hwnd, L"BUTTON", L"Close", WS_TABSTOP | BS_DEFPUSHBUTTON, 0, {408, 304, 496, 334}, IDCANCEL);
    try { state->Refresh(); } catch (...) { MessageBoxW(hwnd, L"Could not read trusted computers.", L"Storage error", MB_OK | MB_ICONERROR); }
    return 0;
  }
  if (message == WM_CTLCOLORSTATIC) {
    // The sentence sits on the dialog's own background, not on the grey band a
    // static control paints for itself.
    SetBkMode(reinterpret_cast<HDC>(wparam), TRANSPARENT);
    return reinterpret_cast<LRESULT>(GetSysColorBrush(COLOR_WINDOW));
  }
  if (message == WM_COMMAND && HIWORD(wparam) == LBN_SELCHANGE && reinterpret_cast<HWND>(lparam) == state->list) {
    state->UpdateRevoke();
    return 0;
  }
  if (message == WM_COMMAND && LOWORD(wparam) == kRevokeId) {
    const auto index = SendMessageW(state->list, LB_GETCURSEL, 0, 0);
    if (index != LB_ERR && static_cast<std::size_t>(index) < state->addresses.size()) {
      try { state->store.Revoke(state->addresses[index]); state->Refresh(); }
      catch (...) { MessageBoxW(hwnd, L"Could not revoke this computer.", L"Storage error", MB_OK | MB_ICONERROR); }
    }
    return 0;
  }
  if (message == WM_CLOSE || (message == WM_COMMAND && LOWORD(wparam) == IDCANCEL)) {
    DestroyWindow(hwnd); return 0;
  }
  // The message loop ends with the window, whichever way the window goes: closed
  // here, or destroyed along with the Settings window that owns it.
  if (message == WM_DESTROY && state != nullptr) { state->done = true; return 0; }
  return DefWindowProcW(hwnd, message, wparam, lparam);
}

}

void ShowTrustedComputers(HWND owner) {
  const auto instance = GetModuleHandleW(nullptr);
  WNDCLASSW window{};
  window.lpfnWndProc = ComputersProc; window.hInstance = instance;
  window.lpszClassName = L"KelpieTrustedComputers";
  window.hCursor = LoadCursorW(nullptr, IDC_ARROW);
  window.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_WINDOW + 1);
  RegisterClassW(&window);
  ComputerList state;
  if (owner != nullptr && GetDpiForWindow(owner) != 0) state.dpi = GetDpiForWindow(owner);
  NONCLIENTMETRICSW metrics{sizeof(metrics)};
  if (SystemParametersInfoForDpi(SPI_GETNONCLIENTMETRICS, sizeof(metrics), &metrics, 0, state.dpi)) {
    state.font = CreateFontIndirectW(&metrics.lfMessageFont);
  }
  // A popup has no default position: left to the system it opens at the corner
  // of the screen. This centres it over the window it was opened from.
  const DWORD style = WS_POPUP | WS_CAPTION | WS_SYSMENU;
  const RECT frame = ui::OwnedWindowRect(owner, {512, 350}, style, WS_EX_DLGMODALFRAME);
  HWND dialog = CreateWindowExW(WS_EX_DLGMODALFRAME, window.lpszClassName, L"Trusted computers", style, frame.left,
      frame.top, frame.right - frame.left, frame.bottom - frame.top, owner, nullptr, instance, &state);
  if (dialog != nullptr) {
    EnableWindow(owner, FALSE); ShowWindow(dialog, SW_SHOW);
    MSG message{};
    while (!state.done && GetMessageW(&message, nullptr, 0, 0) > 0) {
      if (!IsDialogMessageW(dialog, &message)) { TranslateMessage(&message); DispatchMessageW(&message); }
    }
    EnableWindow(owner, TRUE); SetActiveWindow(owner);
  }
  if (state.font != nullptr) DeleteObject(state.font);
}
}  // namespace kelpie::windows
