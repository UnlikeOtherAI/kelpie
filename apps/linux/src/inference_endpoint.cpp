#include "inference_endpoint.h"
#include <curl/curl.h>
#include <algorithm>
#include <cctype>

namespace kelpie::linuxapp {
namespace {
using json = nlohmann::json;
constexpr std::size_t kResponseLimit = 4 * 1024 * 1024;
std::size_t Append(char* data, std::size_t size, std::size_t count, void* raw) {
  auto& response = *static_cast<std::string*>(raw);
  if (size && count > (kResponseLimit - response.size()) / size) return 0;
  try { response.append(data, size * count); }
  catch (...) { return 0; }
  return size * count;
}
int Progress(void* raw, curl_off_t, curl_off_t, curl_off_t, curl_off_t) {
  return static_cast<const std::atomic<bool>*>(raw)->load() ? 1 : 0;
}
std::string Part(CURLU* url, CURLUPart part) {
  char* value = nullptr;
  if (curl_url_get(url, part, &value, CURLU_NO_DEFAULT_PORT) != CURLUE_OK) return {};
  std::unique_ptr<char, decltype(&curl_free)> owned(value, curl_free);
  return value;
}
}

InferenceEndpoint InferenceEndpoint::Parse(std::string address) {
  std::unique_ptr<CURLU, decltype(&curl_url_cleanup)> url(curl_url(), curl_url_cleanup);
  address.erase(0, address.find_first_not_of(" \t\n\r"));
  address.erase(address.find_last_not_of(" \t\n\r") + 1);
  if (!url || address.find_first_of("?#\\ \t\n\r") != std::string::npos ||
      address.find('\0') != std::string::npos ||
      curl_url_set(url.get(), CURLUPART_URL, address.c_str(), CURLU_DISALLOW_USER) != CURLUE_OK)
    throw InferenceError("INVALID_ENDPOINT_URL", "Enter an HTTP or HTTPS URL without credentials, query or fragment.");
  auto scheme = Part(url.get(), CURLUPART_SCHEME);
  auto host = Part(url.get(), CURLUPART_HOST);
  auto port = Part(url.get(), CURLUPART_PORT);
  if ((scheme != "https" && scheme != "http") || host.empty() || port == "0")
    throw InferenceError("INVALID_ENDPOINT_URL", "Enter an HTTP or HTTPS server address.");
  std::transform(host.begin(), host.end(), host.begin(), [](unsigned char ch) { return std::tolower(ch); });
  auto path = Part(url.get(), CURLUPART_PATH);
  while (path.ends_with('/')) path.pop_back();
  for (std::string_view suffix : {"/chat/completions", "/models", "/completions", "/embeddings"}) {
    if (path.ends_with(suffix)) { path.resize(path.size() - suffix.size()); break; }
  }
  if (path.empty()) path = "/v1";
  return {scheme + "://" + host + (port.empty() ? "" : ":" + port) + path,
          host == "localhost" || host == "127.0.0.1" || host == "[::1]"};
}

json RequestModel(const json& endpoint, const json& payload, const std::atomic<bool>& cancelled) {
  auto base = InferenceEndpoint::Parse(endpoint.at("baseURL")).base;
  const auto url = base + (payload.is_null() ? "/models" : "/chat/completions");
  const auto key = endpoint.value("apiKey", "");
  std::unique_ptr<CURL, decltype(&curl_easy_cleanup)> curl(curl_easy_init(), curl_easy_cleanup);
  if (!curl) throw InferenceError("ENDPOINT_UNREACHABLE", "Cannot start a connection.");
  std::unique_ptr<curl_slist, decltype(&curl_slist_free_all)> headers(
      curl_slist_append(nullptr, "Content-Type: application/json"), curl_slist_free_all);
  if (!headers) throw std::bad_alloc();
  if (!key.empty()) {
    auto* list = curl_slist_append(headers.get(), ("Authorization: Bearer " + key).c_str());
    if (!list) throw std::bad_alloc();
    headers.release();
    headers.reset(list);
  }
  auto* handle = curl.get();
  const std::string body = payload.dump();
  std::string response;
  curl_easy_setopt(handle, CURLOPT_URL, url.c_str());
  curl_easy_setopt(handle, CURLOPT_HTTPHEADER, headers.get());
  curl_easy_setopt(handle, CURLOPT_FOLLOWLOCATION, 0L);
  curl_easy_setopt(handle, CURLOPT_NOSIGNAL, 1L);
  curl_easy_setopt(handle, CURLOPT_CONNECTTIMEOUT, 10L);
  curl_easy_setopt(handle, CURLOPT_TIMEOUT, payload.is_null() ? 20L : 120L);
  curl_easy_setopt(handle, CURLOPT_WRITEFUNCTION, Append);
  curl_easy_setopt(handle, CURLOPT_WRITEDATA, &response);
  curl_easy_setopt(handle, CURLOPT_NOPROGRESS, 0L);
  curl_easy_setopt(handle, CURLOPT_XFERINFOFUNCTION, Progress);
  curl_easy_setopt(handle, CURLOPT_XFERINFODATA, &cancelled);
  if (!payload.is_null()) curl_easy_setopt(handle, CURLOPT_POSTFIELDS, body.c_str());
  const auto result = curl_easy_perform(handle);
  if (cancelled) throw InferenceError("INFERENCE_CANCELLED", "Request cancelled.");
  if (result == CURLE_OPERATION_TIMEDOUT) throw InferenceError("ENDPOINT_TIMEOUT", "Server timed out.");
  if (result != CURLE_OK) throw InferenceError("ENDPOINT_UNREACHABLE", "Cannot read the server response.");
  long status = 0;
  curl_easy_getinfo(handle, CURLINFO_RESPONSE_CODE, &status);
  if (status == 401 || status == 403) throw InferenceError("ENDPOINT_AUTH_FAILED", "Check the API key in Settings.");
  if (status == 404 || status == 405) throw InferenceError("ENDPOINT_PATH_NOT_FOUND", "This API route is unavailable.");
  if (status == 503) throw InferenceError("ENDPOINT_LOADING", "The server is not ready.");
  if (status < 200 || status >= 300) throw InferenceError("ENDPOINT_HTTP_ERROR", "Server refused the request.");
  auto parsed = json::parse(response, nullptr, false);
  if (!parsed.is_object()) throw InferenceError("ENDPOINT_MALFORMED_RESPONSE", "Expected a JSON object.");
  return parsed;
}
}
