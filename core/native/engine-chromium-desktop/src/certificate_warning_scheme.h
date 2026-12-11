#pragma once

#include <functional>
#include <string>

#include "include/cef_request_context.h"

namespace kelpie {

// Returns the rendered HTML for a `kelpie://certificate-warning/view?tab=...&nonce=...`
// URL, or an informational fallback when no matching warning is active. Called on the
// CEF IO thread; implementations must be thread-safe.
using CertificateWarningPageSupplier =
    std::function<std::string(const std::string& tab_id, const std::string& nonce)>;

void SetCertificateWarningPageSupplier(CertificateWarningPageSupplier supplier);
bool RegisterCertificateWarningSchemeHandler(CefRefPtr<CefRequestContext> context = nullptr);

}  // namespace kelpie
