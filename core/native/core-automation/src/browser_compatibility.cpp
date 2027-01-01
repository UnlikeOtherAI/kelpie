#include "kelpie/browser_compatibility.h"
#include "kelpie/compatibility_c_api.h"

#include <cstdlib>
#include <cstring>
#include <fstream>
#include <mutex>
#include <random>

#include "compatibility_probe.h"
#include "kelpie/response_helpers.h"

namespace kelpie {
namespace {
using Json = nlohmann::json;
namespace fs = std::filesystem;
// Two requests, with room for JSON escaping of visible ASCII.
constexpr auto kMaxCache = 4 * compatibility::kMaxRequest + 1024;

Json ReadProfile(const fs::path& path) {
  std::error_code error;
  const auto size = fs::file_size(path, error);
  if (error || !size || size > kMaxCache) return nullptr;
  std::ifstream input(path, std::ios::binary);
  std::string bytes(static_cast<std::size_t>(size), '\0');
  if (!input.read(bytes.data(), static_cast<std::streamsize>(size))) return nullptr;
  auto profile = Json::parse(bytes, nullptr, false);
  if (!profile.is_object() || profile.size() != 2 || !profile.contains("capturedAt") ||
      !profile.at("capturedAt").is_number_unsigned() || !profile.contains("headers")) return nullptr;
  const auto& headers = profile.at("headers");
  if (!headers.is_object() || !headers.contains("user-agent")) return nullptr;
  for (auto it = headers.begin(); it != headers.end(); ++it) {
    if (!compatibility::IdentityHeader(it.key()) || !it.value().is_string() ||
        !compatibility::ValidHeader(it.value().get_ref<const std::string&>())) return nullptr;
  }
  return profile;
}

bool SaveProfile(const fs::path& path, const Json& profile) {
  std::error_code error;
  fs::create_directories(path.parent_path(), error);
  if (error) return false;
  auto pending = path;
  pending += "." + std::to_string(std::random_device{}()) + ".tmp";
  std::ofstream file(pending, std::ios::binary);
  if (!file) return false;
#if !defined(_WIN32)
  fs::permissions(pending, fs::perms::owner_read | fs::perms::owner_write, error);
#endif
  if (!error) file << profile.dump();
  file.close();
  if (!error && file) {
    fs::rename(pending, path, error);
    if (!error) return true;
  }
  fs::remove(pending, error);
  return false;
}

}  // namespace

Json CaptureCompatibility(const fs::path& cache, bool refresh, const BrowserLauncher& launch,
                          std::chrono::milliseconds timeout) {
  static std::mutex capture;
  const std::unique_lock<std::mutex> guard(capture, std::try_to_lock);
  if (!guard) return ErrorResponse("BUSY", "A browser identity capture is already in progress");
  try {
    auto profile = refresh ? Json(nullptr) : ReadProfile(cache);
    const bool cached = !profile.is_null();
    if (!cached) {
      auto response = compatibility::Probe(launch, timeout);
      if (!response.at("success").get<bool>()) return response;
      const auto now = std::chrono::system_clock::now().time_since_epoch();
      profile = {{"capturedAt", std::chrono::duration_cast<std::chrono::milliseconds>(now).count()},
                 {"headers", std::move(response.at("headers"))}};
      if (!SaveProfile(cache, profile)) {
        return ErrorResponse("WEBVIEW_ERROR", "Could not save this profile's browser identity");
      }
    }
    // Rebuild renderer parameters even on a cache hit. Never accept arbitrary
    // DevTools parameters, URLs, or scripts from the cache or the caller.
    return SuccessResponse({{"profile", profile}, {"cached", cached},
                            {"overrides", compatibility::Overrides(profile.at("headers"))}});
  } catch (...) {
    return ErrorResponse("WEBVIEW_ERROR", "Could not capture the default browser's identity");
  }
}

}  // namespace kelpie

extern "C" char* kelpie_compatibility_capture(const char* path, int refresh, KelpieBrowserLauncher launch) {
  if (!path || !launch) return nullptr;
  try {
    const auto result = kelpie::CaptureCompatibility(path, refresh != 0, [launch](const std::string& url) {
      return launch(url.c_str()) != 0;
    }).dump();
    auto* bytes = static_cast<char*>(std::malloc(result.size() + 1));
    if (bytes) std::memcpy(bytes, result.c_str(), result.size() + 1);
    return bytes;
  } catch (...) {
    return nullptr;
  }
}

extern "C" void kelpie_compatibility_free(char* result) { std::free(result); }
