#pragma once

#include "kelpie/desktop_router.h"
#include "handler_support.h"

namespace kelpie {

class CertificateHandler {
 public:
  explicit CertificateHandler(DesktopHandlerRuntime runtime) : runtime_(std::move(runtime)) {}
  void Register(DesktopRouter& router) const;

 private:
  nlohmann::json Get(const nlohmann::json& params) const;
  nlohmann::json Handle(const nlohmann::json& params) const;

  DesktopHandlerRuntime runtime_;
};

}  // namespace kelpie
