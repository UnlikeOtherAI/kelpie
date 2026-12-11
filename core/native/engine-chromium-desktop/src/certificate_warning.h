#pragma once

#include <cstddef>
#include <cstdint>
#include <mutex>
#include <optional>
#include <set>
#include <string>
#include <string_view>
#include <tuple>
#include <vector>

#include <nlohmann/json.hpp>

namespace kelpie {

struct HostPort {
  std::string host;
  int port = 443;
};

struct CertificateWarning {
  std::string url;
  std::string host;
  int port = 443;
  std::string reason = "invalid";
  std::vector<std::string> reasons;
  std::string message;
  std::string subject;
  std::string issuer;
  std::string fingerprint;
  std::string nonce;
  std::string previous_url;

  nlohmann::json ToJson() const;
  std::string NavigationErrorMessage() const;
};

struct CertificateWarningAction {
  std::string action;  // "proceed" or "cancel"
  std::string tab_id;
  std::string nonce;
};

struct CertificateWarningViewQuery {
  std::string tab_id;
  std::string nonce;
};

// In-memory session allowlist of approved untrusted certificates, scoped by
// storage partition, host, port, and leaf SHA-256 fingerprint.
class CertificateTrustStore {
 public:
  void Allow(const std::optional<std::string>& partition,
             const std::string& host,
             int port,
             const std::string& fingerprint);
  bool IsAllowed(const std::optional<std::string>& partition,
                 const std::string& host,
                 int port,
                 const std::string& fingerprint) const;
  void ClearPartition(const std::string& partition);
  void Clear();

 private:
  using Key = std::tuple<std::string, std::string, int, std::string>;
  static Key MakeKey(const std::optional<std::string>& partition,
                     const std::string& host,
                     int port,
                     const std::string& fingerprint);

  mutable std::mutex mutex_;
  std::set<Key> allowed_;
};

std::optional<HostPort> ExtractHttpsHostPort(std::string_view url);
std::string Sha256Hex(const std::uint8_t* data, std::size_t size);
std::string GenerateCertificateWarningNonce();
std::string BuildCertificateWarningUrl(std::string_view tab_id, std::string_view nonce);
std::optional<CertificateWarningViewQuery> ParseCertificateWarningViewUrl(std::string_view url);
std::optional<CertificateWarningAction> ParseCertificateWarningActionUrl(std::string_view url);
std::string RenderCertificateWarningHtml(const CertificateWarning& warning, std::string_view tab_id);
std::string RenderCertificateWarningUnavailableHtml();

}  // namespace kelpie
