#pragma once

#include <string>
#include <functional>
#include <optional>

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

namespace kelpie::windows {

struct SettingsValues {
  int port = 8420;
  std::wstring profile_dir;
  std::wstring startup_url;
  // Off by default. Isolating every tab breaks ordinary browsing — a login
  // would not carry into a link-opened tab — so the shared store stays the
  // default and this is the opt-in for Nessie-style separate identities.
  bool isolate_new_tabs = false;
  std::string user_agent_override;
  // These fields are scoped to the tab that opened Settings, never persisted.
  std::optional<bool> compatibility;
  bool refresh_identity = false;
};

class SettingsView {
 public:
  bool ShowModal(HINSTANCE instance,
                 HWND owner,
                 const SettingsValues& initial_values,
                 SettingsValues& updated_values,
                 std::function<void(HWND)> show_ai = {});
};

}  // namespace kelpie::windows
