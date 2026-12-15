#include "network_detail.h"

#include <algorithm>
#include <cctype>
#include <cstdint>
#include <map>
#include <utility>
#include <vector>

#include <nlohmann/json.hpp>

#include "display_format.h"
#include "windows_utf.h"

namespace kelpie::windows {
namespace {

using nlohmann::json;

// Bodies longer than this are cut: the pane is for reading, not for archiving.
constexpr std::size_t kBodyPreviewLimit = 20000;
constexpr wchar_t kMissing[] = L"—";

// The reason phrase for a status the engine reported without one.
const wchar_t* Reason(int status) {
  switch (status) {
    case 200: return L"OK";
    case 201: return L"Created";
    case 202: return L"Accepted";
    case 204: return L"No Content";
    case 206: return L"Partial Content";
    case 301: return L"Moved Permanently";
    case 302: return L"Found";
    case 303: return L"See Other";
    case 304: return L"Not Modified";
    case 307: return L"Temporary Redirect";
    case 308: return L"Permanent Redirect";
    case 400: return L"Bad Request";
    case 401: return L"Unauthorized";
    case 403: return L"Forbidden";
    case 404: return L"Not Found";
    case 405: return L"Method Not Allowed";
    case 408: return L"Request Timeout";
    case 409: return L"Conflict";
    case 410: return L"Gone";
    case 422: return L"Unprocessable Content";
    case 429: return L"Too Many Requests";
    case 500: return L"Internal Server Error";
    case 501: return L"Not Implemented";
    case 502: return L"Bad Gateway";
    case 503: return L"Service Unavailable";
    case 504: return L"Gateway Timeout";
    default: return L"";
  }
}

std::wstring Wide(const std::string& text) { return utf::Utf8ToWideDisplay(text); }

std::wstring Status(const json& entry) {
  const int status = entry.value("status_code", 0);
  if (status <= 0) {
    const std::string failure = entry.value("failure", "");
    return failure.empty() ? L"(failed)" : L"(failed) " + Wide(failure);
  }
  const std::string reported = entry.value("status_text", "");
  const std::wstring reason = reported.empty() ? Reason(status) : Wide(reported);
  return reason.empty() ? std::to_wstring(status) : std::to_wstring(status) + L" " + reason;
}

int HexValue(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

std::string DecodeQuery(std::string_view text) {
  std::string decoded;
  decoded.reserve(text.size());
  for (std::size_t index = 0; index < text.size(); ++index) {
    const char c = text[index];
    if (c == '+') {
      decoded.push_back(' ');
    } else if (c == '%' && index + 2 < text.size() && HexValue(text[index + 1]) >= 0 &&
               HexValue(text[index + 2]) >= 0) {
      decoded.push_back(static_cast<char>(HexValue(text[index + 1]) * 16 + HexValue(text[index + 2])));
      index += 2;
    } else {
      decoded.push_back(c);
    }
  }
  return decoded;
}

// Decoded query pairs in the order the address lists them.
std::vector<std::pair<std::string, std::string>> QueryParameters(std::string_view url) {
  std::vector<std::pair<std::string, std::string>> pairs;
  url = url.substr(0, url.find('#'));
  const auto mark = url.find('?');
  if (mark == std::string_view::npos) return pairs;
  std::string_view query = url.substr(mark + 1);
  while (!query.empty()) {
    const auto end = query.find('&');
    const std::string_view pair = query.substr(0, end);
    if (!pair.empty()) {
      const auto equals = pair.find('=');
      pairs.emplace_back(DecodeQuery(pair.substr(0, equals)),
                         equals == std::string_view::npos ? std::string() : DecodeQuery(pair.substr(equals + 1)));
    }
    if (end == std::string_view::npos) break;
    query.remove_prefix(end + 1);
  }
  return pairs;
}

// JSON is indented for reading; anything else is shown as recorded.
std::string ReadableBody(const std::string& body) {
  const auto first = body.find_first_not_of(" \t\r\n");
  if (first == std::string::npos || (body[first] != '{' && body[first] != '[')) return body;
  const json parsed = json::parse(body, nullptr, false);
  return parsed.is_discarded() ? body : parsed.dump(2, ' ', false, json::error_handler_t::replace);
}

// The edit control breaks lines only at CRLF.
void AppendLines(std::wstring* out, const std::wstring& text) {
  for (const wchar_t c : text) {
    if (c == L'\r') continue;
    if (c == L'\n') out->append(L"\r\n");
    else out->push_back(c);
  }
  out->append(L"\r\n");
}

void AppendSection(std::wstring* out, const std::wstring& title) {
  out->append(L"\r\n");
  AppendLines(out, title);
}

void AppendPair(std::wstring* out, const std::wstring& name, const std::wstring& value) {
  AppendLines(out, L"    " + name + L":  " + (value.empty() ? std::wstring(kMissing) : value));
}

void AppendHeaders(std::wstring* out, const wchar_t* title, const json& entry, const char* key) {
  std::map<std::string, std::string> headers;
  const auto found = entry.find(key);
  if (found != entry.end() && found->is_object()) {
    for (auto header = found->begin(); header != found->end(); ++header) {
      if (!header.value().is_string()) continue;
      std::string name = header.key();
      std::transform(name.begin(), name.end(), name.begin(),
                     [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
      headers[name] = header.value().get<std::string>();
    }
  }
  if (headers.empty()) {
    AppendSection(out, title);
    AppendLines(out, L"    None recorded.");
    return;
  }
  AppendSection(out, std::wstring(title) + L" (" + std::to_wstring(headers.size()) + L")");
  for (const auto& [name, value] : headers) AppendPair(out, Wide(name), Wide(value));
}

void AppendBody(std::wstring* out, const wchar_t* title, const json& entry, const char* key) {
  const std::string body = entry.value(key, "");
  if (body.empty()) return;
  const std::wstring readable = Wide(ReadableBody(body));
  AppendSection(out, title);
  if (readable.size() <= kBodyPreviewLimit) {
    AppendLines(out, readable);
    return;
  }
  AppendLines(out, readable.substr(0, kBodyPreviewLimit));
  AppendLines(out, L"… (" + std::to_wstring(readable.size() - kBodyPreviewLimit) + L" more characters not shown)");
}

}  // namespace

std::wstring FormatNetworkDetail(const std::string& store_json, const std::string& id) {
  const json parsed = json::parse(store_json, nullptr, false);
  if (!parsed.is_array() || id.empty()) return {};
  const auto found = std::find_if(parsed.begin(), parsed.end(), [&](const json& entry) {
    return entry.is_object() && entry.value("id", "") == id;
  });
  if (found == parsed.end()) return {};
  const json& entry = *found;
  const std::string url = entry.value("url", "");
  const std::int64_t bytes = entry.value("size", static_cast<std::int64_t>(0));
  const std::int64_t duration = entry.value("duration", static_cast<std::int64_t>(0));

  std::wstring out;
  AppendLines(&out, Wide(entry.value("method", "GET")) + L"  " + Status(entry));
  AppendLines(&out, Wide(url));

  AppendSection(&out, L"General");
  AppendPair(&out, L"Type", Wide(entry.value("content_type", "")));
  AppendPair(&out, L"Size", bytes > 0 ? format::Bytes(bytes) : std::wstring());
  AppendPair(&out, L"Time", duration > 0 ? format::Duration(duration) : std::wstring());
  AppendPair(&out, L"Started", format::LocalTime(entry.value("start_time", "")));
  AppendPair(&out, L"Source", entry.value("initiator", "browser") == "js" ? L"Script (fetch or XHR)" : L"Page");

  const auto query = QueryParameters(url);
  if (!query.empty()) {
    AppendSection(&out, L"Query parameters");
    for (const auto& [name, value] : query) AppendPair(&out, Wide(name), Wide(value));
  }
  AppendHeaders(&out, L"Request headers", entry, "request_headers");
  AppendBody(&out, L"Request body", entry, "request_body");
  AppendHeaders(&out, L"Response headers", entry, "response_headers");
  AppendBody(&out, L"Response body", entry, "response_body");
  return out;
}

}  // namespace kelpie::windows
