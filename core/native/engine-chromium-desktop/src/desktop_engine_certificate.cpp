#include "desktop_cef_client.h"

#include <algorithm>
#include <chrono>
#include <functional>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "certificate_warning.h"
#include "include/cef_ssl_info.h"
#include "include/cef_task.h"
#include "include/cef_x509_certificate.h"
#include "kelpie/internal_scheme.h"

namespace kelpie {
namespace {

class CertificateUiTask final : public CefTask {
 public:
  explicit CertificateUiTask(std::function<void()> body) : body_(std::move(body)) {}
  void Execute() override { body_(); }

 private:
  std::function<void()> body_;
  IMPLEMENT_REFCOUNTING(CertificateUiTask);
};

std::string PrincipalDisplayName(CefRefPtr<CefX509CertPrincipal> principal) {
  if (!principal) return {};
  const std::string cn = principal->GetCommonName().ToString();
  if (!cn.empty()) return "CN=" + cn;
  return principal->GetDisplayName().ToString();
}

std::string CertificateFingerprint(CefRefPtr<CefX509Certificate> cert) {
  if (!cert) return {};
  CefRefPtr<CefBinaryValue> der = cert->GetDEREncoded();
  if (!der || der->GetSize() == 0) return {};
  std::vector<std::uint8_t> bytes(der->GetSize());
  const std::size_t copied = der->GetData(bytes.data(), bytes.size(), 0);
  if (copied == 0) return {};
  return Sha256Hex(bytes.data(), copied);
}

void DescribeCertReasons(cef_cert_status_t status,
                         cef_errorcode_t cert_error,
                         std::string* primary_reason,
                         std::vector<std::string>* reasons,
                         std::string* message) {
  std::vector<std::string> list;
  std::vector<std::string> phrases;
  auto add = [&](const char* code, const char* phrase) {
    if (std::find(list.begin(), list.end(), code) == list.end()) {
      list.emplace_back(code);
      phrases.emplace_back(phrase);
    }
  };
  if (status & CERT_STATUS_AUTHORITY_INVALID || cert_error == ERR_CERT_AUTHORITY_INVALID) {
    add("untrusted_root", "certificate authority is not trusted (self-signed or unknown CA)");
  }
  if (status & CERT_STATUS_COMMON_NAME_INVALID || cert_error == ERR_CERT_COMMON_NAME_INVALID) {
    add("hostname_mismatch", "certificate name does not match this host");
  }
  if (status & CERT_STATUS_DATE_INVALID || cert_error == ERR_CERT_DATE_INVALID) {
    add("date_invalid", "certificate is expired or not yet valid");
  }
  if (status & CERT_STATUS_REVOKED || cert_error == ERR_CERT_REVOKED) {
    add("revoked", "certificate has been revoked");
  }
  if (status & CERT_STATUS_WEAK_SIGNATURE_ALGORITHM || status & CERT_STATUS_WEAK_KEY ||
      cert_error == ERR_CERT_WEAK_SIGNATURE_ALGORITHM || cert_error == ERR_CERT_WEAK_KEY) {
    add("weak_crypto", "certificate uses weak cryptography");
  }
  if (list.empty()) {
    add("invalid", "certificate failed TLS verification");
  }
  *primary_reason = list.front();
  *reasons = std::move(list);
  std::string summary = "The server presented an untrusted certificate: ";
  for (std::size_t i = 0; i < phrases.size(); ++i) {
    if (i > 0) summary += "; ";
    summary += phrases[i];
  }
  summary += ".";
  *message = std::move(summary);
}

bool SameHostPort(const std::string& url, const HostPort& target) {
  const auto parsed = ExtractHttpsHostPort(url);
  return parsed && parsed->host == target.host && parsed->port == target.port;
}

}  // namespace

void DesktopEngine::Impl::SetTabCertificateWarning(Tab& tab, CertificateWarning warning) {
  tab.certificate_warning = warning;
  std::lock_guard<std::mutex> lock(mutex);
  certificate_warning_pages[tab.id] = std::move(warning);
}

void DesktopEngine::Impl::ClearTabCertificateWarning(Tab& tab) {
  if (!tab.certificate_warning) return;
  tab.certificate_warning.reset();
  std::lock_guard<std::mutex> lock(mutex);
  certificate_warning_pages.erase(tab.id);
}

std::string DesktopEngine::Impl::RenderCertificateWarningPage(const std::string& tab_id,
                                                              const std::string& nonce) {
  std::optional<CertificateWarning> matched;
  {
    std::lock_guard<std::mutex> lock(mutex);
    const auto it = certificate_warning_pages.find(tab_id);
    if (it != certificate_warning_pages.end() && it->second.nonce == nonce) {
      matched = it->second;
    }
  }
  if (!matched) return RenderCertificateWarningUnavailableHtml();
  return RenderCertificateWarningHtml(*matched, tab_id);
}

BrowserControlResult DesktopEngine::Impl::ApplyCertificateWarningAction(
    Tab& tab, const std::string& action, nlohmann::json* output) {
  if (!tab.certificate_warning) {
    return BrowserControlResult::Failure("NO_CERTIFICATE_WARNING",
                                         "No TLS/SSL certificate warning is currently showing");
  }
  const CertificateWarning warning = *tab.certificate_warning;
  if (action == "proceed") {
    certificate_trust.Allow(tab.partition, warning.host, warning.port, warning.fingerprint);
    ClearTabCertificateWarning(tab);
    ++tab.navigation_requested;
    tab.navigation_error.clear();
    tab.loading = true;
    tab.load_progress = 0;
    tab.url = warning.url;
    tab.pending_navigation_url = warning.url;
    if (tab.browser && tab.browser->GetMainFrame()) {
      tab.browser->GetMainFrame()->LoadURL(warning.url);
    }
    UpdateActiveState();
    if (output) {
      *output = {{"action", "proceed"},
                 {"url", warning.url},
                 {"host", warning.host},
                 {"port", warning.port},
                 {"fingerprint", warning.fingerprint},
                 {"trustedForSession", true},
                 {"navigationRequested", tab.navigation_requested}};
    }
    return BrowserControlResult::Success(Snapshot(tab));
  }

  ClearTabCertificateWarning(tab);
  const std::string fallback =
      (!warning.previous_url.empty() && !IsCertificateWarningUrl(warning.previous_url))
          ? warning.previous_url
          : std::string(kStartPageUrl);
  tab.navigation_error.clear();
  tab.url = fallback;
  tab.pending_navigation_url = fallback;
  if (tab.browser && tab.browser->GetMainFrame()) {
    tab.browser->GetMainFrame()->LoadURL(fallback);
  }
  UpdateActiveState();
  if (output) {
    *output = {{"action", "cancel"},
               {"url", fallback},
               {"host", warning.host},
               {"port", warning.port},
               {"fingerprint", warning.fingerprint},
               {"trustedForSession", false}};
  }
  return BrowserControlResult::Success(Snapshot(tab));
}

bool DesktopCefClient::OnCertificateError(CefRefPtr<CefBrowser> browser,
                                          cef_errorcode_t cert_error,
                                          const CefString& request_url,
                                          CefRefPtr<CefSSLInfo> ssl_info,
                                          CefRefPtr<CefCallback> callback) {
  if (!owner_ || owner_->shutting_down) return false;
  const std::string url = request_url.ToString();
  const auto host_port = ExtractHttpsHostPort(url);
  if (!host_port) return false;

  CefRefPtr<CefX509Certificate> cert = ssl_info ? ssl_info->GetX509Certificate() : nullptr;
  const std::string fingerprint = CertificateFingerprint(cert);

  std::optional<std::string> partition;
  DesktopEngine::Impl::Tab* tab = nullptr;
  if (opener_ != 0) {
    for (auto& candidate : owner_->tabs) {
      if (!candidate.closing && candidate.browser && candidate.browser->GetIdentifier() == opener_) {
        partition = candidate.partition;
        break;
      }
    }
  } else {
    tab = owner_->FindTab(browser);
    if (tab) partition = tab->partition;
  }

  if (!fingerprint.empty() &&
      owner_->certificate_trust.IsAllowed(partition, host_port->host, host_port->port, fingerprint)) {
    if (callback) callback->Continue();
    return true;
  }

  if (!tab || tab->closing) return false;
  const bool matches_main =
      SameHostPort(tab->pending_navigation_url, *host_port) ||
      SameHostPort(tab->url, *host_port);
  if (!matches_main) return false;

  if (tab->certificate_warning &&
      tab->certificate_warning->host == host_port->host &&
      tab->certificate_warning->port == host_port->port &&
      tab->certificate_warning->fingerprint == fingerprint) {
    return false;
  }

  CertificateWarning warning;
  warning.url = url;
  warning.host = host_port->host;
  warning.port = host_port->port;
  warning.subject = PrincipalDisplayName(cert ? cert->GetSubject() : nullptr);
  warning.issuer = PrincipalDisplayName(cert ? cert->GetIssuer() : nullptr);
  warning.fingerprint = fingerprint;
  warning.nonce = GenerateCertificateWarningNonce();
  warning.previous_url = tab->last_committed_url;
  DescribeCertReasons(ssl_info ? ssl_info->GetCertStatus() : CERT_STATUS_NONE,
                      cert_error, &warning.reason, &warning.reasons, &warning.message);

  const std::string interstitial_url = BuildCertificateWarningUrl(tab->id, warning.nonce);
  owner_->SetTabCertificateWarning(*tab, std::move(warning));
  tab->url = url;
  tab->title = "Not Secure — " + host_port->host;
  tab->loading = false;
  tab->navigation_error.clear();
  owner_->UpdateActiveState();

  // Cancel the untrusted handshake now and show Kelpie's in-tab interstitial so
  // no network socket stalls while waiting for a human or MCP agent decision.
  const auto owner = owner_->weak_from_this();
  const TabLease lease{tab->id, tab->generation};
  CefPostTask(TID_UI, new CertificateUiTask([owner, lease, interstitial_url] {
    const auto engine = owner.lock();
    if (!engine || engine->shutting_down) return;
    auto* target = engine->FindTab(lease);
    if (!target || !target->certificate_warning || !target->browser || !target->browser->GetMainFrame()) return;
    target->browser->GetMainFrame()->LoadURL(interstitial_url);
  }));
  return false;
}

BrowserControlResult DesktopEngine::GetCertificateWarning(TabLease lease, Json* warning, Timeout timeout) {
  const auto impl = impl_;
  if (!warning) return BrowserControlResult::Failure("INTERNAL", "warning is required");
  auto state = std::make_shared<Json>();
  const auto result = impl->RunOnUi([impl, lease, state] {
    auto* tab = impl->FindTab(lease);
    if (!tab) return BrowserControlResult::Failure("TAB_NOT_FOUND", "The tab does not exist or is stale");
    if (tab->certificate_warning) {
      *state = {{"showing", true}, {"warning", tab->certificate_warning->ToJson()}};
    } else {
      *state = {{"showing", false}, {"warning", nullptr}};
    }
    return BrowserControlResult::Success(impl->Snapshot(*tab));
  }, timeout);
  if (result.ok) *warning = *state;
  return result;
}

BrowserControlResult DesktopEngine::HandleCertificateWarning(TabLease lease,
                                                             const Json& action,
                                                             Json* output,
                                                             Timeout timeout) {
  const auto impl = impl_;
  auto state = std::make_shared<Json>();
  const std::string decision = action.value("action", std::string());
  const auto result = impl->RunOnUi([impl, lease, decision, state] {
    auto* tab = impl->FindTab(lease);
    if (!tab) return BrowserControlResult::Failure("TAB_NOT_FOUND", "The tab does not exist or is stale");
    return impl->ApplyCertificateWarningAction(*tab, decision, state.get());
  }, timeout);
  if (result.ok && output) *output = *state;
  return result;
}

}  // namespace kelpie
