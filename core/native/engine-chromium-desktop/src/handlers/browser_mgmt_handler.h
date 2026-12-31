#pragma once

#include <mutex>

#include "handler_support.h"
#include "kelpie/desktop_router.h"

namespace kelpie {

class BrowserManagementHandler {
 public:
  explicit BrowserManagementHandler(DesktopHandlerRuntime runtime);

  void Register(DesktopRouter& router) const;

 private:
  nlohmann::json GetTabs(const nlohmann::json& params) const;
  nlohmann::json NewTab(const nlohmann::json& params) const;
  nlohmann::json SwitchTab(const nlohmann::json& params) const;
  nlohmann::json CloseTab(const nlohmann::json& params) const;
  nlohmann::json Compatibility(const nlohmann::json& params, std::string_view method) const;

  DesktopHandlerRuntime runtime_;
  mutable std::mutex changing_compatibility_;
};

}  // namespace kelpie
