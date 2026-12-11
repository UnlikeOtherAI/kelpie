#include "certificate_warning.h"

#include <cassert>
#include <cstring>
#include <iostream>
#include <optional>
#include <string>
#include <vector>

#include "handlers/certificate_handler.h"
#include "handlers/handler_support.h"
#include "handlers/navigation_handler.h"
#include "kelpie/desktop_browser_control.h"
#include "kelpie/desktop_router.h"
#include "kelpie/internal_scheme.h"

namespace {

using nlohmann::json;

class FakeCertificateControl final : public kelpie::DesktopBrowserControl {
 public:
  bool has_warning = false;
  bool warning_proceeded = false;
  bool warning_cancelled = false;
  std::uint64_t nav_requested = 1;
  std::uint64_t nav_completed = 1;
  kelpie::TabSnapshot tab{"tab-1", 1, "https://192.168.1.105/", "NanoKVM", true};
  std::string last_action;

  kelpie::BrowserControlResult GetTabs(std::vector<kelpie::TabSnapshot>* tabs, Timeout) override {
    *tabs = {tab};
    return kelpie::BrowserControlResult::Success();
  }
  kelpie::BrowserControlResult GetNavigationState(kelpie::TabLease,
                                                  kelpie::BrowserNavigationState* state,
                                                  Timeout) override {
    kelpie::TabSnapshot current = tab;
    if (has_warning) {
      current.url = "kelpie://certificate-warning/view?tab=tab-1&nonce=abc";
      current.title = "Certificate Warning";
    }
    *state = {current, nav_requested, nav_completed, ""};
    if (has_warning) {
      state->certificate_warning = {
          {"url", "https://192.168.1.105/"},
          {"host", "192.168.1.105"},
          {"port", 443},
          {"reason", "untrusted_root"},
          {"reasons", {"untrusted_root", "hostname_mismatch"}},
          {"message", "Self-signed certificate for CN=localhost"},
          {"subject", "CN=localhost"},
          {"issuer", "CN=localhost"},
          {"fingerprint", "AABBCCDD"}};
      state->certificate_warning_message = "Certificate warning for https://192.168.1.105/";
    }
    return kelpie::BrowserControlResult::Success(current);
  }
  kelpie::BrowserControlResult ResolveTab(const std::optional<std::string>&,
                                          const std::optional<std::uint64_t>&,
                                          kelpie::TabLease* lease,
                                          Timeout) override {
    *lease = {tab.id, tab.generation};
    return kelpie::BrowserControlResult::Success(tab);
  }
  kelpie::BrowserControlResult CreateTab(const kelpie::NewTabRequest&,
                                         kelpie::TabSnapshot* out,
                                         Timeout) override {
    *out = tab;
    return kelpie::BrowserControlResult::Success(tab);
  }
  kelpie::BrowserControlResult ActivateTab(kelpie::TabLease, Timeout) override {
    return kelpie::BrowserControlResult::Success(tab);
  }
  kelpie::BrowserControlResult CloseTab(kelpie::TabLease, Timeout) override {
    return kelpie::BrowserControlResult::Success(tab);
  }
  kelpie::BrowserControlResult Navigate(std::optional<kelpie::TabLease>,
                                        std::string url,
                                        kelpie::TabSnapshot* out,
                                        Timeout) override {
    tab.url = std::move(url);
    ++nav_requested;
    nav_completed = nav_requested;
    *out = tab;
    return kelpie::BrowserControlResult::Success(tab);
  }
  kelpie::BrowserControlResult Back(kelpie::TabLease, kelpie::TabSnapshot* out, Timeout) override {
    *out = tab;
    return kelpie::BrowserControlResult::Success(tab);
  }
  kelpie::BrowserControlResult Forward(kelpie::TabLease,
                                       kelpie::TabSnapshot* out,
                                       Timeout) override {
    *out = tab;
    return kelpie::BrowserControlResult::Success(tab);
  }
  kelpie::BrowserControlResult Reload(kelpie::TabLease, kelpie::TabSnapshot* out, Timeout) override {
    *out = tab;
    return kelpie::BrowserControlResult::Success(tab);
  }
  kelpie::BrowserControlResult Evaluate(kelpie::TabLease,
                                        std::string,
                                        Json* value,
                                        Timeout) override {
    *value = "complete";
    return kelpie::BrowserControlResult::Success(tab);
  }
  kelpie::BrowserControlResult Screenshot(kelpie::TabLease,
                                          kelpie::BrowserScreenshot*,
                                          Timeout) override {
    return kelpie::BrowserControlResult::Success(tab);
  }
  kelpie::BrowserControlResult GetCookies(kelpie::TabLease,
                                          const Json&,
                                          Json* out,
                                          Timeout) override {
    *out = json::array();
    return kelpie::BrowserControlResult::Success(tab);
  }
  kelpie::BrowserControlResult SetCookies(kelpie::TabLease,
                                          const Json&,
                                          Json* out,
                                          Timeout) override {
    *out = {{"set", true}};
    return kelpie::BrowserControlResult::Success(tab);
  }
  kelpie::BrowserControlResult DeleteCookies(kelpie::TabLease,
                                             const Json&,
                                             Json* out,
                                             Timeout) override {
    *out = {{"deleted", 0}};
    return kelpie::BrowserControlResult::Success(tab);
  }
  kelpie::BrowserControlResult DispatchTrustedInput(kelpie::TabLease,
                                                    const Json&,
                                                    Json* out,
                                                    Timeout) override {
    *out = {{"trusted", true}};
    return kelpie::BrowserControlResult::Success(tab);
  }
  kelpie::BrowserControlResult GetDialog(kelpie::TabLease, Json* dialog, Timeout) override {
    *dialog = {{"showing", false}, {"dialog", nullptr}};
    return kelpie::BrowserControlResult::Success(tab);
  }
  kelpie::BrowserControlResult HandleDialog(kelpie::TabLease,
                                            const Json&,
                                            Json*,
                                            Timeout) override {
    return kelpie::BrowserControlResult::Success(tab);
  }
  kelpie::BrowserControlResult GetCertificateWarning(kelpie::TabLease,
                                                     Json* warning,
                                                     Timeout) override {
    if (!has_warning) {
      *warning = {{"showing", false}, {"warning", nullptr}};
      return kelpie::BrowserControlResult::Success(tab);
    }
    *warning = {
        {"showing", true},
        {"warning",
         {{"url", "https://192.168.1.105/"},
          {"host", "192.168.1.105"},
          {"port", 443},
          {"reason", "untrusted_root"},
          {"reasons", {"untrusted_root", "hostname_mismatch"}},
          {"message", "Self-signed certificate for CN=localhost"},
          {"subject", "CN=localhost"},
          {"issuer", "CN=localhost"},
          {"fingerprint", "AABBCCDD"}}}};
    return kelpie::BrowserControlResult::Success(tab);
  }
  kelpie::BrowserControlResult HandleCertificateWarning(kelpie::TabLease,
                                                        const Json& action,
                                                        Json* result,
                                                        Timeout) override {
    if (!has_warning) {
      return kelpie::BrowserControlResult::Failure("NO_CERTIFICATE_WARNING",
                                                   "No TLS certificate warning is active for this tab");
    }
    last_action = action.value("action", "");
    has_warning = false;
    if (last_action == "proceed") {
      warning_proceeded = true;
      ++nav_requested;
      nav_completed = nav_requested;
      *result = {{"action", "proceed"},
                 {"url", "https://192.168.1.105/"},
                 {"host", "192.168.1.105"},
                 {"port", 443},
                 {"fingerprint", "AABBCCDD"},
                 {"trustedForSession", true},
                 {"navigationRequested", nav_requested}};
      return kelpie::BrowserControlResult::Success(tab);
    }
    warning_cancelled = true;
    *result = {{"action", "cancel"},
               {"url", "https://192.168.1.105/"},
               {"host", "192.168.1.105"},
               {"port", 443},
               {"fingerprint", "AABBCCDD"},
               {"trustedForSession", false}};
    return kelpie::BrowserControlResult::Success(tab);
  }
  kelpie::BrowserControlResult DevTools(kelpie::TabLease,
                                        std::string,
                                        const Json&,
                                        Json* out,
                                        Timeout) override {
    *out = json::object();
    return kelpie::BrowserControlResult::Success(tab);
  }
};

void TestSha256() {
  const auto empty = kelpie::Sha256Hex(nullptr, 0);
  assert(empty == "E3B0C44298FC1C149AFBF4C8996FB92427AE41E4649B934CA495991B7852B855");
  const char* abc = "abc";
  const auto hash = kelpie::Sha256Hex(reinterpret_cast<const std::uint8_t*>(abc), std::strlen(abc));
  assert(hash == "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD");
}

void TestExtractHttpsHostPort() {
  const auto ip = kelpie::ExtractHttpsHostPort("https://192.168.1.105/");
  assert(ip.has_value() && ip->host == "192.168.1.105" && ip->port == 443);

  const auto custom = kelpie::ExtractHttpsHostPort("HTTPS://Example.LOCAL:8443/login?a=1");
  assert(custom.has_value() && custom->host == "example.local" && custom->port == 8443);

  const auto ipv6 = kelpie::ExtractHttpsHostPort("https://[::1]:9443/status");
  assert(ipv6.has_value() && ipv6->host == "::1" && ipv6->port == 9443);

  const auto wss = kelpie::ExtractHttpsHostPort("wss://192.168.1.105/ws");
  assert(wss.has_value() && wss->host == "192.168.1.105" && wss->port == 443);

  assert(!kelpie::ExtractHttpsHostPort("http://192.168.1.105/").has_value());
  assert(!kelpie::ExtractHttpsHostPort("kelpie://start/").has_value());
}

void TestTrustStore() {
  kelpie::CertificateTrustStore store;
  assert(!store.IsAllowed(std::nullopt, "192.168.1.105", 443, "aabb"));
  store.Allow(std::nullopt, "192.168.1.105", 443, "aabb");
  assert(store.IsAllowed(std::nullopt, "192.168.1.105", 443, "AABB"));
  assert(!store.IsAllowed(std::nullopt, "192.168.1.105", 8443, "AABB"));
  assert(!store.IsAllowed(std::nullopt, "192.168.1.105", 443, "CCDD"));
  assert(!store.IsAllowed(std::string("work"), "192.168.1.105", 443, "AABB"));

  store.Allow(std::string("work"), "Local.Host", 443, "1122");
  assert(store.IsAllowed(std::string("work"), "local.host", 443, "1122"));
  store.ClearPartition("work");
  assert(!store.IsAllowed(std::string("work"), "local.host", 443, "1122"));
  assert(store.IsAllowed(std::nullopt, "192.168.1.105", 443, "AABB"));

  store.Clear();
  assert(!store.IsAllowed(std::nullopt, "192.168.1.105", 443, "AABB"));
}

void TestInterstitialUrlsAndHtml() {
  const auto nonce = kelpie::GenerateCertificateWarningNonce();
  assert(nonce.size() == 32);
  const auto view_url = kelpie::BuildCertificateWarningUrl("tab-1", nonce);
  assert(kelpie::IsCertificateWarningUrl(view_url));
  const auto parsed_view = kelpie::ParseCertificateWarningViewUrl(view_url);
  assert(parsed_view.has_value());
  assert(parsed_view->tab_id == "tab-1");
  assert(parsed_view->nonce == nonce);

  const auto proceed = kelpie::ParseCertificateWarningActionUrl(
      "kelpie://certificate-warning/proceed?tab=tab-1&nonce=" + nonce);
  assert(proceed.has_value() && proceed->action == "proceed" && proceed->tab_id == "tab-1" &&
         proceed->nonce == nonce);
  const auto cancel = kelpie::ParseCertificateWarningActionUrl(
      "kelpie://certificate-warning/cancel?tab=tab-1&nonce=" + nonce);
  assert(cancel.has_value() && cancel->action == "cancel");
  assert(!kelpie::ParseCertificateWarningActionUrl(
              "kelpie://certificate-warning/view?tab=tab-1&nonce=" + nonce)
              .has_value());

  kelpie::CertificateWarning warning;
  warning.url = "https://192.168.1.105/<script>alert(1)</script>";
  warning.host = "192.168.1.105";
  warning.port = 443;
  warning.reason = "untrusted_root";
  warning.reasons = {"untrusted_root", "hostname_mismatch"};
  warning.message = "Untrusted <cert>";
  warning.subject = "CN=localhost";
  warning.issuer = "CN=localhost";
  warning.fingerprint = "AABBCC";
  warning.nonce = nonce;
  const auto html = kelpie::RenderCertificateWarningHtml(warning, "tab-1");
  assert(html.find("<script>") == std::string::npos);
  assert(html.find("&lt;script&gt;") != std::string::npos);
  assert(html.find("kelpie://certificate-warning/proceed?tab=tab-1&amp;nonce=" + nonce) !=
         std::string::npos);
  assert(html.find("kelpie://certificate-warning/cancel?tab=tab-1&amp;nonce=" + nonce) !=
         std::string::npos);
  assert(warning.NavigationErrorMessage().find("kelpie_handle_certificate_warning") !=
         std::string::npos);
}

void TestCertificateHandlersAndNavigation() {
  FakeCertificateControl control;
  kelpie::DesktopHandlerRuntime runtime;
  runtime.browser_control = &control;
  kelpie::DesktopRouter router;
  kelpie::CertificateHandler cert_handler(runtime);
  kelpie::NavigationHandler nav_handler(runtime);
  cert_handler.Register(router);
  nav_handler.Register(router);

  // No warning initially.
  auto check = router.Dispatch("get-certificate-warning", json::object());
  assert(check.status_code == 200 && check.body["showing"] == false);

  auto missing = router.Dispatch("handle-certificate-warning", {{"action", "proceed"}});
  assert(missing.status_code == 404 && missing.body["error"]["code"] == "NO_CERTIFICATE_WARNING");

  auto bad_action = router.Dispatch("handle-certificate-warning", {{"action", "ignore"}});
  assert(bad_action.status_code == 400 && bad_action.body["error"]["code"] == "INVALID_PARAMS");

  // Navigate surfaces CERTIFICATE_WARNING immediately when a warning is active.
  control.has_warning = true;
  auto nav = router.Dispatch("navigate", {{"url", "https://192.168.1.105/"}});
  assert(nav.status_code == 502 && nav.body["error"]["code"] == "CERTIFICATE_WARNING");

  // Check warning reports full metadata.
  check = router.Dispatch("get-certificate-warning", json::object());
  assert(check.status_code == 200 && check.body["showing"] == true);
  assert(check.body["warning"]["host"] == "192.168.1.105");
  assert(check.body["warning"]["fingerprint"] == "AABBCCDD");

  // Cancel dismisses without trusting.
  auto cancelled = router.Dispatch("handle-certificate-warning", {{"action", "cancel"}});
  assert(cancelled.status_code == 200 && cancelled.body["action"] == "cancel" &&
         cancelled.body["trustedForSession"] == false && control.warning_cancelled);

  // Proceed trusts and awaits reloaded page.
  control.has_warning = true;
  auto proceeded = router.Dispatch("handle-certificate-warning", {{"action", "proceed"}});
  assert(proceeded.status_code == 200 && proceeded.body["action"] == "proceed" &&
         proceeded.body["trustedForSession"] == true && proceeded.body["title"] == "NanoKVM" &&
         control.warning_proceeded);
}

}  // namespace

int main() {
  TestSha256();
  TestExtractHttpsHostPort();
  TestTrustStore();
  TestInterstitialUrlsAndHtml();
  TestCertificateHandlersAndNavigation();
  std::cout << "Certificate warning tests passed\n";
  return 0;
}
