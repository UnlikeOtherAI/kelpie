#include "certificate_warning.h"

#include <algorithm>
#include <array>
#include <cctype>
#include <cstdio>
#include <random>
#include <sstream>

#include "kelpie/internal_scheme.h"

namespace kelpie {
namespace {

constexpr std::array<std::uint32_t, 64> kSha256K = {
    0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u, 0x3956c25bu, 0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u,
    0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u, 0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u,
    0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu, 0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
    0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u, 0xc6e00bf3u, 0xd5a79147u, 0x06ca6351u, 0x14292967u,
    0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u, 0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
    0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u, 0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
    0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u, 0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu, 0x682e6ff3u,
    0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u, 0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u,
};

inline std::uint32_t Rotr(std::uint32_t x, std::uint32_t n) { return (x >> n) | (x << (32u - n)); }

std::string Lowercase(std::string_view input) {
  std::string out(input);
  std::transform(out.begin(), out.end(), out.begin(),
                 [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
  return out;
}

std::string Uppercase(std::string_view input) {
  std::string out(input);
  std::transform(out.begin(), out.end(), out.begin(),
                 [](unsigned char c) { return static_cast<char>(std::toupper(c)); });
  return out;
}

std::string EscapeHtml(std::string_view input) {
  std::string out;
  out.reserve(input.size() + 16);
  for (char c : input) {
    switch (c) {
      case '&': out += "&amp;"; break;
      case '<': out += "&lt;"; break;
      case '>': out += "&gt;"; break;
      case '"': out += "&quot;"; break;
      case '\'': out += "&#39;"; break;
      default: out.push_back(c); break;
    }
  }
  return out;
}

std::string UrlEncode(std::string_view input) {
  static constexpr char kHex[] = "0123456789ABCDEF";
  std::string out;
  out.reserve(input.size());
  for (unsigned char c : input) {
    if (std::isalnum(c) || c == '-' || c == '_' || c == '.' || c == '~') {
      out.push_back(static_cast<char>(c));
    } else {
      out.push_back('%');
      out.push_back(kHex[(c >> 4) & 0xF]);
      out.push_back(kHex[c & 0xF]);
    }
  }
  return out;
}

std::string UrlDecode(std::string_view input) {
  std::string out;
  out.reserve(input.size());
  auto hex = [](char c) -> int {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return 10 + (c - 'a');
    if (c >= 'A' && c <= 'F') return 10 + (c - 'A');
    return -1;
  };
  for (std::size_t i = 0; i < input.size(); ++i) {
    if (input[i] == '%' && i + 2 < input.size()) {
      const int hi = hex(input[i + 1]);
      const int lo = hex(input[i + 2]);
      if (hi >= 0 && lo >= 0) {
        out.push_back(static_cast<char>((hi << 4) | lo));
        i += 2;
        continue;
      }
    }
    out.push_back(input[i]);
  }
  return out;
}

std::optional<std::pair<std::string, std::string>> ParseTabAndNonceQuery(std::string_view query) {
  std::string tab_id;
  std::string nonce;
  std::size_t start = 0;
  while (start <= query.size()) {
    const std::size_t amp = query.find('&', start);
    const std::string_view pair = amp == std::string_view::npos ? query.substr(start)
                                                                : query.substr(start, amp - start);
    const std::size_t eq = pair.find('=');
    if (eq != std::string_view::npos) {
      const std::string_view key = pair.substr(0, eq);
      const std::string value = UrlDecode(pair.substr(eq + 1));
      if (key == "tab") tab_id = value;
      else if (key == "nonce") nonce = value;
    }
    if (amp == std::string_view::npos) break;
    start = amp + 1;
  }
  if (tab_id.empty() || nonce.empty()) return std::nullopt;
  return std::make_pair(std::move(tab_id), std::move(nonce));
}

}  // namespace

nlohmann::json CertificateWarning::ToJson() const {
  return {
      {"url", url},
      {"host", host},
      {"port", port},
      {"reason", reason},
      {"reasons", reasons},
      {"message", message},
      {"subject", subject},
      {"issuer", issuer},
      {"fingerprint", fingerprint},
  };
}

std::string CertificateWarning::NavigationErrorMessage() const {
  std::string summary = message.empty() ? "The server certificate is not trusted." : message;
  if (!subject.empty() || !issuer.empty()) {
    summary += " [subject: " + (subject.empty() ? "unknown" : subject) +
               ", issuer: " + (issuer.empty() ? "unknown" : issuer) + "]";
  }
  return "Certificate warning for " + url + ": " + summary +
         " Call kelpie_handle_certificate_warning with action=\"proceed\" to trust this "
         "certificate for this session and continue, or action=\"cancel\" to dismiss.";
}

CertificateTrustStore::Key CertificateTrustStore::MakeKey(const std::optional<std::string>& partition,
                                                          const std::string& host,
                                                          int port,
                                                          const std::string& fingerprint) {
  return {partition ? *partition : std::string("default"), Lowercase(host), port > 0 ? port : 443,
          Uppercase(fingerprint)};
}

void CertificateTrustStore::Allow(const std::optional<std::string>& partition,
                                  const std::string& host,
                                  int port,
                                  const std::string& fingerprint) {
  if (host.empty() || fingerprint.empty()) return;
  std::lock_guard<std::mutex> lock(mutex_);
  allowed_.insert(MakeKey(partition, host, port, fingerprint));
}

bool CertificateTrustStore::IsAllowed(const std::optional<std::string>& partition,
                                      const std::string& host,
                                      int port,
                                      const std::string& fingerprint) const {
  if (host.empty() || fingerprint.empty()) return false;
  std::lock_guard<std::mutex> lock(mutex_);
  return allowed_.count(MakeKey(partition, host, port, fingerprint)) > 0;
}

void CertificateTrustStore::ClearPartition(const std::string& partition) {
  std::lock_guard<std::mutex> lock(mutex_);
  for (auto it = allowed_.begin(); it != allowed_.end();) {
    if (std::get<0>(*it) == partition) it = allowed_.erase(it);
    else ++it;
  }
}

void CertificateTrustStore::Clear() {
  std::lock_guard<std::mutex> lock(mutex_);
  allowed_.clear();
}

std::optional<HostPort> ExtractHttpsHostPort(std::string_view url) {
  const std::size_t sep = url.find("://");
  if (sep == std::string_view::npos) return std::nullopt;
  const std::string scheme = Lowercase(url.substr(0, sep));
  if (scheme != "https" && scheme != "wss") return std::nullopt;
  std::string_view rest = url.substr(sep + 3);
  const std::size_t auth_end = rest.find_first_of("/?#");
  std::string_view authority = auth_end == std::string_view::npos ? rest : rest.substr(0, auth_end);
  const std::size_t at = authority.rfind('@');
  if (at != std::string_view::npos) authority = authority.substr(at + 1);
  if (authority.empty()) return std::nullopt;

  HostPort out;
  if (authority.front() == '[') {
    const std::size_t close = authority.find(']');
    if (close == std::string_view::npos || close <= 1) return std::nullopt;
    out.host = Lowercase(authority.substr(1, close - 1));
    if (close + 1 < authority.size()) {
      if (authority[close + 1] != ':') return std::nullopt;
      try {
        const int parsed = std::stoi(std::string(authority.substr(close + 2)));
        if (parsed <= 0 || parsed > 65535) return std::nullopt;
        out.port = parsed;
      } catch (...) {
        return std::nullopt;
      }
    }
    return out;
  }

  const std::size_t colon = authority.rfind(':');
  if (colon != std::string_view::npos) {
    out.host = Lowercase(authority.substr(0, colon));
    try {
      const int parsed = std::stoi(std::string(authority.substr(colon + 1)));
      if (parsed <= 0 || parsed > 65535) return std::nullopt;
      out.port = parsed;
    } catch (...) {
      return std::nullopt;
    }
  } else {
    out.host = Lowercase(authority);
  }
  if (out.host.empty()) return std::nullopt;
  return out;
}

std::string Sha256Hex(const std::uint8_t* data, std::size_t size) {
  std::array<std::uint32_t, 8> h = {
      0x6a09e667u, 0xbb67ae85u, 0x3c6ef372u, 0xa54ff53au,
      0x510e527fu, 0x9b05688cu, 0x1f83d9abu, 0x5be0cd19u,
  };
  const std::uint64_t bit_len = static_cast<std::uint64_t>(size) * 8u;
  const std::size_t padded_size = ((size + 9u + 63u) / 64u) * 64u;
  std::vector<std::uint8_t> buf(padded_size, 0);
  if (data != nullptr && size > 0) std::copy_n(data, size, buf.begin());
  buf[size] = 0x80u;
  for (int i = 0; i < 8; ++i) {
    buf[padded_size - 1u - static_cast<std::size_t>(i)] = static_cast<std::uint8_t>((bit_len >> (i * 8)) & 0xFFu);
  }

  for (std::size_t chunk = 0; chunk < padded_size; chunk += 64) {
    std::array<std::uint32_t, 64> w{};
    for (std::size_t i = 0; i < 16; ++i) {
      w[i] = (static_cast<std::uint32_t>(buf[chunk + i * 4]) << 24) |
             (static_cast<std::uint32_t>(buf[chunk + i * 4 + 1]) << 16) |
             (static_cast<std::uint32_t>(buf[chunk + i * 4 + 2]) << 8) |
             static_cast<std::uint32_t>(buf[chunk + i * 4 + 3]);
    }
    for (std::size_t i = 16; i < 64; ++i) {
      const std::uint32_t s0 = Rotr(w[i - 15], 7) ^ Rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
      const std::uint32_t s1 = Rotr(w[i - 2], 17) ^ Rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
      w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    auto [a, b, c, d, e, f, g, hh] = h;
    for (std::size_t i = 0; i < 64; ++i) {
      const std::uint32_t S1 = Rotr(e, 6) ^ Rotr(e, 11) ^ Rotr(e, 25);
      const std::uint32_t ch = (e & f) ^ ((~e) & g);
      const std::uint32_t temp1 = hh + S1 + ch + kSha256K[i] + w[i];
      const std::uint32_t S0 = Rotr(a, 2) ^ Rotr(a, 13) ^ Rotr(a, 22);
      const std::uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
      const std::uint32_t temp2 = S0 + maj;
      hh = g; g = f; f = e; e = d + temp1;
      d = c; c = b; b = a; a = temp1 + temp2;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d;
    h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
  }

  char hex[65];
  for (std::size_t i = 0; i < 8; ++i) {
    std::snprintf(hex + i * 8, 9, "%08X", h[i]);
  }
  hex[64] = '\0';
  return std::string(hex, 64);
}

std::string GenerateCertificateWarningNonce() {
  std::random_device rd;
  char buf[33];
  for (int i = 0; i < 4; ++i) {
    std::snprintf(buf + i * 8, 9, "%08x", static_cast<unsigned int>(rd()));
  }
  buf[32] = '\0';
  return std::string(buf, 32);
}

std::string BuildCertificateWarningUrl(std::string_view tab_id, std::string_view nonce) {
  return std::string(kCertificateWarningPrefix) + "/view?tab=" + UrlEncode(tab_id) +
         "&nonce=" + UrlEncode(nonce);
}

std::optional<CertificateWarningViewQuery> ParseCertificateWarningViewUrl(std::string_view url) {
  if (!IsCertificateWarningUrl(url)) return std::nullopt;
  const std::size_t q = url.find('?');
  if (q == std::string_view::npos) return std::nullopt;
  const std::string_view path = url.substr(kCertificateWarningPrefix.size(), q - kCertificateWarningPrefix.size());
  if (path != "/view" && path != "/" && !path.empty()) return std::nullopt;
  const auto parsed = ParseTabAndNonceQuery(url.substr(q + 1));
  if (!parsed) return std::nullopt;
  return CertificateWarningViewQuery{parsed->first, parsed->second};
}

std::optional<CertificateWarningAction> ParseCertificateWarningActionUrl(std::string_view url) {
  if (!IsCertificateWarningUrl(url)) return std::nullopt;
  const std::size_t q = url.find('?');
  if (q == std::string_view::npos) return std::nullopt;
  const std::string_view path = url.substr(kCertificateWarningPrefix.size(), q - kCertificateWarningPrefix.size());
  std::string action;
  if (path == "/proceed") action = "proceed";
  else if (path == "/cancel") action = "cancel";
  else return std::nullopt;
  const auto parsed = ParseTabAndNonceQuery(url.substr(q + 1));
  if (!parsed) return std::nullopt;
  return CertificateWarningAction{std::move(action), parsed->first, parsed->second};
}

std::string RenderCertificateWarningHtml(const CertificateWarning& warning, std::string_view tab_id) {
  const std::string proceed_url = std::string(kCertificateWarningPrefix) + "/proceed?tab=" +
                                  UrlEncode(tab_id) + "&nonce=" + UrlEncode(warning.nonce);
  const std::string cancel_url = std::string(kCertificateWarningPrefix) + "/cancel?tab=" +
                                 UrlEncode(tab_id) + "&nonce=" + UrlEncode(warning.nonce);
  const std::string display_host = warning.port == 443
                                       ? warning.host
                                       : (warning.host + ":" + std::to_string(warning.port));
  std::ostringstream html;
  html << "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">"
       << "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
       << "<title>Not Secure — " << EscapeHtml(display_host) << "</title>"
       << "<style>"
       << ":root{color-scheme:light dark;--bg:#f6f7f9;--card:#fff;--fg:#111827;--muted:#6b7280;"
       << "--border:#e5e7eb;--warn:#d97706;--warn-bg:rgba(217,119,6,.12);--btn:#111827;--btn-fg:#fff;}"
       << "@media(prefers-color-scheme:dark){:root{--bg:#0f1115;--card:#181b22;--fg:#f3f4f6;--muted:#9ca3af;"
       << "--border:#2a2f3a;--warn:#f59e0b;--warn-bg:rgba(245,158,11,.15);--btn:#f3f4f6;--btn-fg:#111827;}}"
       << "*{box-sizing:border-box}body{margin:0;min-height:100vh;display:flex;align-items:center;"
       << "justify-content:center;padding:24px;background:var(--bg);color:var(--fg);"
       << "font:15px/1.5 -apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;}"
       << ".card{width:100%;max-width:520px;background:var(--card);border:1px solid var(--border);"
       << "border-radius:16px;padding:32px;box-shadow:0 12px 32px rgba(0,0,0,.12);}"
       << ".icon{width:52px;height:52px;border-radius:14px;background:var(--warn-bg);color:var(--warn);"
       << "display:flex;align-items:center;justify-content:center;margin-bottom:18px;}"
       << "h1{margin:0 0 8px;font-size:22px;line-height:1.25;}"
       << ".host{font:13px/1.4 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;color:var(--muted);"
       << "word-break:break-all;margin:0 0 14px;}"
       << ".desc{margin:0 0 20px;color:var(--muted);}"
       << ".meta{border:1px solid var(--border);border-radius:10px;padding:12px 14px;margin:0 0 24px;font-size:13px;}"
       << ".row{display:flex;gap:12px;justify-content:space-between;padding:4px 0;border-bottom:1px solid var(--border);}"
       << ".row:last-child{border-bottom:none}.label{color:var(--muted);flex:0 0 auto;}"
       << ".val{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;text-align:right;word-break:break-all;}"
       << ".actions{display:flex;gap:12px;flex-wrap:wrap;}"
       << "a.btn{flex:1 1 160px;text-align:center;text-decoration:none;padding:11px 16px;border-radius:10px;"
       << "font-weight:600;font-size:14px;border:1px solid var(--border);color:var(--fg);}"
       << "a.btn.primary{background:var(--warn);border-color:var(--warn);color:#111827;}"
       << "</style></head><body><main class=\"card\">"
       << "<div class=\"icon\" aria-hidden=\"true\"><svg width=\"28\" height=\"28\" viewBox=\"0 0 24 24\" fill=\"none\" "
       << "stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\">"
       << "<path d=\"M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z\"/>"
       << "<line x1=\"12\" y1=\"8\" x2=\"12\" y2=\"12\"/><line x1=\"12\" y1=\"16\" x2=\"12.01\" y2=\"16\"/></svg></div>"
       << "<h1>Your connection is not private</h1>"
       << "<p class=\"host\">" << EscapeHtml(warning.url) << "</p>"
       << "<p class=\"desc\">" << EscapeHtml(warning.message) << "</p>"
       << "<section class=\"meta\" aria-label=\"Certificate details\">"
       << "<div class=\"row\"><span class=\"label\">Host</span><span class=\"val\">" << EscapeHtml(display_host) << "</span></div>"
       << "<div class=\"row\"><span class=\"label\">Reason</span><span class=\"val\">" << EscapeHtml(warning.reason) << "</span></div>"
       << "<div class=\"row\"><span class=\"label\">Subject</span><span class=\"val\">" << EscapeHtml(warning.subject.empty() ? "Unknown" : warning.subject) << "</span></div>"
       << "<div class=\"row\"><span class=\"label\">Issuer</span><span class=\"val\">" << EscapeHtml(warning.issuer.empty() ? "Unknown" : warning.issuer) << "</span></div>"
       << "<div class=\"row\"><span class=\"label\">SHA-256</span><span class=\"val\">" << EscapeHtml(warning.fingerprint.empty() ? "Unavailable" : warning.fingerprint) << "</span></div>"
       << "</section>"
       << "<div class=\"actions\">"
       << "<a class=\"btn\" href=\"" << EscapeHtml(cancel_url) << "\">Go Back</a>"
       << "<a class=\"btn primary\" href=\"" << EscapeHtml(proceed_url) << "\">Continue Anyway (Unsafe)</a>"
       << "</div></main></body></html>";
  return html.str();
}

std::string RenderCertificateWarningUnavailableHtml() {
  return "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><title>Certificate Warning</title></head>"
         "<body style=\"font-family:sans-serif;padding:32px\"><h1>No active certificate warning</h1>"
         "<p>This warning has already been dismissed or superseded.</p></body></html>";
}

}  // namespace kelpie
