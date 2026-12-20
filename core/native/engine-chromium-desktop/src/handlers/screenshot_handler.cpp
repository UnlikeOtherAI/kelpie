#include "screenshot_handler.h"

#include <array>
#include <cstdint>
#include <optional>
#include <utility>

#include "kelpie/element_selector_script.h"
#include "site_preview_image.h"

namespace kelpie {
namespace {

std::optional<std::pair<int, int>> ParsePngDimensions(const std::string& base64_data) {
  // PNG signature (8) + IHDR length (4) + "IHDR" (4) + width (4) + height (4) = 24 bytes (32 base64 chars).
  if (base64_data.size() < 32) return std::nullopt;
  const auto header = site_preview::DecodeBase64(base64_data.substr(0, 32));
  if (!header || header->size() < 24) return std::nullopt;
  static constexpr std::array<std::uint8_t, 8> kPngSig = {0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A};
  for (std::size_t i = 0; i < kPngSig.size(); ++i) {
    if ((*header)[i] != kPngSig[i]) return std::nullopt;
  }
  if ((*header)[12] != 'I' || (*header)[13] != 'H' || (*header)[14] != 'D' || (*header)[15] != 'R') {
    return std::nullopt;
  }
  const auto read_be32 = [&](std::size_t offset) -> std::uint32_t {
    return (static_cast<std::uint32_t>((*header)[offset]) << 24U) |
           (static_cast<std::uint32_t>((*header)[offset + 1]) << 16U) |
           (static_cast<std::uint32_t>((*header)[offset + 2]) << 8U) |
           static_cast<std::uint32_t>((*header)[offset + 3]);
  };
  const std::uint32_t width = read_be32(16);
  const std::uint32_t height = read_be32(20);
  if (width == 0 || height == 0 || width > 65536 || height > 65536) return std::nullopt;
  return std::pair<int, int>{static_cast<int>(width), static_cast<int>(height)};
}

}  // namespace

ScreenshotHandler::ScreenshotHandler(DesktopHandlerRuntime runtime)
    : runtime_(std::move(runtime)) {}

void ScreenshotHandler::Register(DesktopRouter& router) const {
  router.Register("screenshot",
                  [this](const nlohmann::json& params) { return Screenshot(params, false); });
  router.Register("screenshot-annotated",
                  [this](const nlohmann::json& params) { return Screenshot(params, true); }, false);
}

nlohmann::json ScreenshotHandler::Screenshot(const nlohmann::json& params, bool annotated) const {
  if (params.contains("fullPage")) return InvalidParams("fullPage screenshots are not supported");
  BrowserScreenshot image;
  if (const auto format = params.find("format"); format != params.end()) {
    if (!format->is_string() || (*format != "png" && *format != "jpeg")) return InvalidParams("format must be png or jpeg");
    image.format = format->get<std::string>();
  }
  if (const auto quality = params.find("quality"); quality != params.end()) {
    if (image.format != "jpeg" || !quality->is_number_integer() || *quality < 1 || *quality > 100)
      return InvalidParams("quality must be an integer from 1 to 100 with jpeg");
    image.quality = quality->get<int>();
  }
  TabLease lease;
  auto result = ResolveTabForRequest(RequireBrowserControl(runtime_), params, &lease, ControlTimeout(params));
  if (!result.ok) return ControlError(result);
  result = RequireBrowserControl(runtime_).Screenshot(lease, &image, ControlTimeout(params));
  if (!result.ok) return ControlError(result);

  nlohmann::json response = {
      {"image", image.base64_data},
      {"format", image.mime_type == "image/jpeg" ? "jpeg" : "png"},
      {"tab", result.tab ? TabJson(*result.tab) : nlohmann::json::object()},
  };
  if (image.mime_type == "image/png") {
    if (const auto dims = ParsePngDimensions(image.base64_data)) {
      response["width"] = dims->first;
      response["height"] = dims->second;
    }
  }
  if (!response.contains("width")) {
    if (runtime_.viewport_supplier) {
      const nlohmann::json viewport = runtime_.viewport_supplier();
      response["width"] = viewport.value("width", 0);
      response["height"] = viewport.value("height", 0);
    } else {
      response["width"] = 0;
      response["height"] = 0;
    }
  }

  if (!annotated) {
    return SuccessResponse(response);
  }

  const std::string script =
      "(() => {" + ElementSelectorBuilderScript() +
      "return Array.from(document.querySelectorAll('a,button,input,select,textarea,[role=button]')).map((node, index) => {"
      "const rect = node.getBoundingClientRect();"
      "return {"
      "index: index + 1,"
      "role: node.getAttribute('role') || (node.tagName || '').toLowerCase(),"
      "name: (node.innerText || node.textContent || node.getAttribute('aria-label') || '').trim(),"
      "selector: kelpieBuildSelector(node),"
      "rect: {x: rect.x, y: rect.y, width: rect.width, height: rect.height}"
      "};"
      "}); })()";
  nlohmann::json annotations;
  const BrowserControlResult evaluated = RequireBrowserControl(runtime_).Evaluate(lease, script, &annotations, ControlTimeout(params));
  if (!evaluated.ok) return ControlError(evaluated);
  response["annotations"] = annotations;
  return SuccessResponse(response);
}

}  // namespace kelpie
