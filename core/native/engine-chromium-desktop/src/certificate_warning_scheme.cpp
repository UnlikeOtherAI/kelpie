#include "certificate_warning_scheme.h"

#include <algorithm>
#include <cstring>
#include <mutex>
#include <string>
#include <utility>

#include "certificate_warning.h"
#include "include/cef_request.h"
#include "include/cef_resource_handler.h"
#include "include/cef_response.h"
#include "include/cef_scheme.h"
#include "kelpie/internal_scheme.h"

namespace kelpie {
namespace {

std::mutex g_supplier_mutex;
CertificateWarningPageSupplier g_page_supplier;

class CertificateWarningResourceHandler final : public CefResourceHandler {
 public:
  explicit CertificateWarningResourceHandler(std::string body) : body_(std::move(body)) {}

  bool Open(CefRefPtr<CefRequest>, bool& handle_request, CefRefPtr<CefCallback>) override {
    handle_request = true;
    return true;
  }

  void GetResponseHeaders(CefRefPtr<CefResponse> response,
                          int64_t& response_length,
                          CefString&) override {
    response->SetMimeType("text/html");
    response->SetCharset("utf-8");
    response->SetStatus(200);
    CefResponse::HeaderMap headers;
    headers.insert(std::make_pair("Cache-Control", "no-store"));
    headers.insert(std::make_pair("X-Content-Type-Options", "nosniff"));
    headers.insert(std::make_pair("Content-Security-Policy",
                                  "default-src 'none'; style-src 'unsafe-inline'; img-src data:"));
    response->SetHeaderMap(headers);
    response_length = static_cast<int64_t>(body_.size());
  }

  bool Read(void* data_out,
            int bytes_to_read,
            int& bytes_read,
            CefRefPtr<CefResourceReadCallback>) override {
    bytes_read = 0;
    if (offset_ >= body_.size() || bytes_to_read <= 0) return false;
    const std::size_t count = std::min(body_.size() - offset_, static_cast<std::size_t>(bytes_to_read));
    std::memcpy(data_out, body_.data() + offset_, count);
    offset_ += count;
    bytes_read = static_cast<int>(count);
    return true;
  }

  void Cancel() override {}

 private:
  std::string body_;
  std::size_t offset_ = 0;
  IMPLEMENT_REFCOUNTING(CertificateWarningResourceHandler);
};

class CertificateWarningSchemeHandlerFactory final : public CefSchemeHandlerFactory {
 public:
  CefRefPtr<CefResourceHandler> Create(CefRefPtr<CefBrowser>,
                                       CefRefPtr<CefFrame>,
                                       const CefString&,
                                       CefRefPtr<CefRequest> request) override {
    const std::string url = request ? request->GetURL().ToString() : std::string();
    const auto query = ParseCertificateWarningViewUrl(url);
    CertificateWarningPageSupplier supplier;
    {
      std::lock_guard<std::mutex> lock(g_supplier_mutex);
      supplier = g_page_supplier;
    }
    if (query && supplier) {
      return new CertificateWarningResourceHandler(supplier(query->tab_id, query->nonce));
    }
    return new CertificateWarningResourceHandler(RenderCertificateWarningUnavailableHtml());
  }

 private:
  IMPLEMENT_REFCOUNTING(CertificateWarningSchemeHandlerFactory);
};

}  // namespace

void SetCertificateWarningPageSupplier(CertificateWarningPageSupplier supplier) {
  std::lock_guard<std::mutex> lock(g_supplier_mutex);
  g_page_supplier = std::move(supplier);
}

bool RegisterCertificateWarningSchemeHandler(CefRefPtr<CefRequestContext> context) {
  CefRefPtr<CefSchemeHandlerFactory> factory = new CertificateWarningSchemeHandlerFactory();
  if (context) {
    return context->RegisterSchemeHandlerFactory(
        std::string(kInternalScheme), std::string(kCertificateWarningHost), factory);
  }
  return CefRegisterSchemeHandlerFactory(
      std::string(kInternalScheme), std::string(kCertificateWarningHost), factory);
}

}  // namespace kelpie
