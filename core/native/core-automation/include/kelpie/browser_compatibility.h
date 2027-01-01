#pragma once

#include <chrono>
#include <filesystem>
#include <functional>
#include <string>

#include <nlohmann/json.hpp>

namespace kelpie {

// Runs on a worker. The launcher only ever receives a fresh loopback URL.
// The returned profile is a value: a refresh must never modify another tab.
using BrowserLauncher = std::function<bool(const std::string&)>;
nlohmann::json CaptureCompatibility(const std::filesystem::path& cache, bool refresh,
                                    const BrowserLauncher& launch,
                                    std::chrono::milliseconds timeout = std::chrono::seconds(12));

}  // namespace kelpie
