#pragma once
#include <string>
#include <string_view>
#include <algorithm>
#include <cctype>
#include <vector>

namespace kelpie::linuxapp {
inline bool DesktopUri(std::string_view uri) {
  if (uri.empty() || uri.size() > 65536 || uri.find_first_of(" \r\n\t\\") != uri.npos) return false;
  const auto colon = uri.find("://");
  if (colon == uri.npos || colon + 3 == uri.size()) return false;
  std::string scheme(uri.substr(0, colon));
  std::transform(scheme.begin(), scheme.end(), scheme.begin(), [](unsigned char ch) { return std::tolower(ch); });
  if (scheme == "file") return uri[colon + 3] == '/';
  return (scheme == "http" || scheme == "https") && uri[colon + 3] != '/';
}

// Chromium changes argv storage and /proc/self/cmdline. Keep owned launch tokens
// before entering Chromium so an update can restart the same profile and port.
inline std::vector<std::string> CaptureLaunchArguments(int argc, char* const argv[]) {
  std::vector<std::string> arguments;
  for (int index = 1; index < argc; ++index) arguments.emplace_back(argv[index]);
  return arguments;
}
}
