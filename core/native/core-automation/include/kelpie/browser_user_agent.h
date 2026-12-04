#pragma once

#include <algorithm>
#include <array>
#include <string_view>

namespace kelpie {

inline constexpr std::array<std::string_view, 4> kUserAgentChoices{
    "Engine default", "Kelpie test", "Kelpie automation", "Custom"
};
inline constexpr std::array<std::string_view, 3> kUserAgentPresets{"", "Kelpie-Test/1.0", "Kelpie-Automation/1.0"};
inline constexpr auto kCustomUserAgent = kUserAgentPresets.size();

inline std::size_t UserAgentChoice(std::string_view value) {
  return std::find(kUserAgentPresets.begin(), kUserAgentPresets.end(), value) - kUserAgentPresets.begin();
}

inline bool IsValidUserAgent(std::string_view value) {
  return value.empty() || (value.front() != ' ' && value.back() != ' ' &&
      std::all_of(value.begin(), value.end(), [](unsigned char c) { return c >= 32 && c <= 126; }));
}

}  // namespace kelpie
