#pragma once

#include "kelpie/browser_compatibility.h"

namespace kelpie::compatibility {

constexpr std::size_t kMaxRequest = 32768;
bool IdentityHeader(const std::string& name);
bool ValidHeader(const std::string& value);
nlohmann::json Probe(const BrowserLauncher& launch, std::chrono::milliseconds timeout);
nlohmann::json Overrides(const nlohmann::json& headers);

}  // namespace kelpie::compatibility
