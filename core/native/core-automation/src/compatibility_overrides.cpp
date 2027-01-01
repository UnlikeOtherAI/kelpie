#include "compatibility_probe.h"

#include <optional>
#include <string_view>

namespace kelpie::compatibility {
namespace {
using Json = nlohmann::json;

// The brand list is a Structured Field. GREASE brands can contain punctuation,
// including commas and semicolons inside a quoted name.
bool Consume(std::string_view& text, std::string_view prefix) {
  if (text.substr(0, prefix.size()) != prefix) return false;
  text.remove_prefix(prefix.size());
  return true;
}

std::optional<std::string> Quoted(std::string_view& text) {
  if (!Consume(text, "\"")) return std::nullopt;
  std::string value;
  while (!text.empty()) {
    if (Consume(text, "\"")) return value;
    if (Consume(text, "\\") && (text.empty() || (text.front() != '"' && text.front() != '\\'))) {
      return std::nullopt;
    }
    value += text.front();
    text.remove_prefix(1);
  }
  return std::nullopt;
}

std::string Hint(const Json& headers, const std::string& name) {
  const auto field = headers.value("sec-ch-ua-" + name, std::string());
  std::string_view text(field);
  auto value = Quoted(text);
  return text.empty() ? value.value_or("") : "";
}

Json List(std::string_view text, bool brands) {
  Json entries = Json::array();
  while (!text.empty()) {
    const auto item = Quoted(text);
    if (!item || item->empty()) return nullptr;
    if (brands) {
      if (!Consume(text, ";v=")) return nullptr;
      const auto version = Quoted(text);
      if (!version || version->empty()) return nullptr;
      entries.push_back({{"brand", *item}, {"version", *version}});
    } else {
      entries.push_back(*item);
    }
    if (text.empty()) break;
    if (!Consume(text, ",")) return nullptr;
    while (Consume(text, " ")) {}
    if (text.empty()) return nullptr;
  }
  return entries;
}

Json Metadata(const Json& headers) {
  const auto platform = Hint(headers, "platform");
  const auto mobile = headers.value("sec-ch-ua-mobile", std::string());
  auto brands = List(headers.value("sec-ch-ua", std::string()), true);
  if (platform.empty() || brands.empty() || (mobile != "?1" && mobile != "?0")) return nullptr;
  Json data = {{"brands", brands}, {"platform", platform}, {"mobile", mobile == "?1"},
               {"platformVersion", Hint(headers, "platform-version")}, {"architecture", Hint(headers, "arch")},
               {"model", Hint(headers, "model")}};
  const auto bitness = Hint(headers, "bitness");
  if (!bitness.empty()) data["bitness"] = bitness;
  const auto full = Hint(headers, "full-version");
  if (!full.empty()) data["fullVersion"] = full;
  auto versions = List(headers.value("sec-ch-ua-full-version-list", std::string()), true);
  if (!versions.empty()) data["fullVersionList"] = versions;
  const auto wow = headers.value("sec-ch-ua-wow64", std::string());
  if (wow == "?0" || wow == "?1") data["wow64"] = wow == "?1";
  auto factors = List(headers.value("sec-ch-ua-form-factors", std::string()), false);
  if (!factors.empty()) data["formFactors"] = factors;
  return data;
}

// Chromium takes ordered language tags and generates HTTP quality values itself.
std::string Languages(std::string_view field) {
  std::string result;
  while (!field.empty()) {
    const auto comma = field.find(',');
    auto token = field.substr(0, comma);
    while (Consume(token, " ")) {}
    const auto tag = token.substr(0, token.find_first_of("; "));
    if (tag.empty() || tag.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-") !=
        std::string_view::npos) return {};
    if (!result.empty()) result += ',';
    result.append(tag);
    if (comma == std::string_view::npos) break;
    field.remove_prefix(comma + 1);
  }
  return result;
}

}  // namespace

Json Overrides(const Json& headers) {
  Json params = {{"userAgent", headers.at("user-agent")}};
  const auto languages = Languages(headers.value("accept-language", std::string()));
  if (!languages.empty()) params["acceptLanguage"] = languages;
  auto metadata = Metadata(headers);
  if (!metadata.is_null()) params["userAgentMetadata"] = std::move(metadata);
  return params;
}

}  // namespace kelpie::compatibility
