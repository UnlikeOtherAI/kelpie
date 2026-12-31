#include "compatibility_probe.h"

#if defined(_WIN32)
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#include <arpa/inet.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>
#endif

#include <algorithm>
#include <array>
#include <random>
#include <string_view>

#include "kelpie/browser_user_agent.h"
#include "kelpie/response_helpers.h"

namespace kelpie::compatibility {
namespace {
using Clock = std::chrono::steady_clock;
using Json = nlohmann::json;

#if defined(_WIN32)
using Handle = SOCKET;
constexpr Handle kInvalid = INVALID_SOCKET;
struct Network {
  WSADATA data{};
  bool ready = WSAStartup(MAKEWORD(2, 2), &data) == 0;
  ~Network() { if (ready) WSACleanup(); }
};
#else
using Handle = int;
constexpr Handle kInvalid = -1;
#endif

class Socket {
 public:
  explicit Socket(Handle handle) : fd(handle) {}
  Socket(const Socket&) = delete;
  Socket& operator=(const Socket&) = delete;
  ~Socket() {
    if (fd == kInvalid) return;
#if defined(_WIN32)
    closesocket(fd);
#else
    close(fd);
#endif
  }

  bool Prepare() const {
    if (fd == kInvalid) return false;
#if defined(_WIN32)
    u_long mode = 1;
    return ioctlsocket(fd, FIONBIO, &mode) == 0;
#else
#if defined(__APPLE__)
    int enabled = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled)) != 0) return false;
#endif
    return fcntl(fd, F_SETFD, FD_CLOEXEC) != -1 && fcntl(fd, F_SETFL, O_NONBLOCK) != -1;
#endif
  }

  bool Readable(Clock::time_point until) const {
    const auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(until - Clock::now());
    if (ms.count() <= 0) return false;
#if defined(_WIN32)
    WSAPOLLFD entry{fd, POLLRDNORM, 0};
    return WSAPoll(&entry, 1, static_cast<int>(ms.count())) > 0;
#else
    pollfd entry{fd, POLLIN, 0};
    return poll(&entry, 1, static_cast<int>(ms.count())) > 0;
#endif
  }

  std::string Request(Clock::time_point deadline) const {
    std::string bytes;
    std::array<char, 4096> buffer{};
    while (bytes.size() < kMaxRequest && Readable(deadline)) {
      const auto n = recv(fd, buffer.data(), static_cast<int>(buffer.size()), 0);
      if (n <= 0) break;
      bytes.append(buffer.data(), static_cast<std::size_t>(n));
      const auto end = bytes.find("\r\n\r\n");
      if (end != std::string::npos && end + 4 <= kMaxRequest) return bytes.substr(0, end + 2);
    }
    return {};
  }

  bool Reply(const std::string& status, const std::string& extra, const std::string& body) const {
    const std::string response = "HTTP/1.1 " + status +
        "\r\nConnection: close\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n"
        "Content-Security-Policy: default-src 'none'; frame-ancestors 'none'; base-uri 'none'\r\n"
        "Content-Type: text/html; charset=utf-8\r\nX-Content-Type-Options: nosniff\r\n" +
        extra + "Content-Length: " + std::to_string(body.size()) + "\r\n\r\n" + body;
#if defined(MSG_NOSIGNAL)
    constexpr int flags = MSG_NOSIGNAL;
#else
    constexpr int flags = 0;
#endif
    std::size_t sent = 0;
    while (sent < response.size()) {
      const auto n = send(fd, response.data() + sent, static_cast<int>(response.size() - sent), flags);
      if (n <= 0) return false;
      sent += static_cast<std::size_t>(n);
    }
    return true;
  }

  const Handle fd;
};

std::string NewPath() {
  std::random_device random;
  std::uniform_int_distribution<unsigned> digit(0, 15);
  std::string path = "/v1/compatibility/";
  for (int i = 0; i < 32; ++i) path += "0123456789abcdef"[digit(random)];
  return path;
}

// Deliberately do not create a general header map. Nothing except browser
// identity and content negotiation fields may leave the request buffer.
Json ReadIdentity(std::string_view request, const std::string& host, const std::string& path) {
  const auto line = [&request]() {
    const auto end = request.find("\r\n");
    const auto value = request.substr(0, end);
    request.remove_prefix(end == std::string_view::npos ? request.size() : end + 2);
    return value;
  };
  if (line() != "GET " + path + " HTTP/1.1") return nullptr;
  bool matched = false;
  Json headers = Json::object();
  while (!request.empty()) {
    auto field = line();
    const auto colon = field.find(':');
    if (!colon || colon == std::string_view::npos) return nullptr;
    std::string name(field.substr(0, colon));
    for (auto& c : name) {
      if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    }
    field.remove_prefix(colon + 1);
    while (!field.empty() && (field.front() == ' ' || field.front() == '\t')) field.remove_prefix(1);
    while (!field.empty() && (field.back() == ' ' || field.back() == '\t')) field.remove_suffix(1);
    if (name == "host") {
      if (matched || field != host) return nullptr;
      matched = true;
    } else if (IdentityHeader(name)) {
      const std::string value(field);
      if (headers.contains(name) || !ValidHeader(value)) return nullptr;
      headers[name] = value;
    }
  }
  return matched && headers.contains("user-agent") ? headers : Json(nullptr);
}

constexpr char kHints[] =
    "Accept-CH: Sec-CH-UA, Sec-CH-UA-Mobile, Sec-CH-UA-Platform, Sec-CH-UA-Platform-Version, "
    "Sec-CH-UA-Arch, Sec-CH-UA-Bitness, Sec-CH-UA-Model, Sec-CH-UA-WoW64, Sec-CH-UA-Full-Version, "
    "Sec-CH-UA-Full-Version-List, Sec-CH-UA-Form-Factors\r\n";
constexpr char kPage[] = "<!doctype html><meta name=viewport content=\"width=device-width, initial-scale=1\">"
    "<title>Kelpie compatibility mode</title>";
}  // namespace

bool IdentityHeader(const std::string& name) {
  static constexpr std::string_view supported[] = {
      "user-agent", "accept", "accept-language", "accept-encoding", "dnt", "sec-gpc", "save-data",
      "sec-ch-ua", "sec-ch-ua-mobile", "sec-ch-ua-platform", "sec-ch-ua-platform-version",
      "sec-ch-ua-arch", "sec-ch-ua-bitness", "sec-ch-ua-model", "sec-ch-ua-wow64",
      "sec-ch-ua-full-version", "sec-ch-ua-full-version-list", "sec-ch-ua-form-factors"};
  return std::find(std::begin(supported), std::end(supported), name) != std::end(supported);
}

bool ValidHeader(const std::string& value) {
  return !value.empty() && value.size() <= 4096 && IsValidUserAgent(value);
}

Json Probe(const BrowserLauncher& launch, std::chrono::milliseconds timeout) {
  const auto unavailable = [] {
    return ErrorResponse("WEBVIEW_ERROR", "Could not start the local browser identity listener");
  };
#if defined(_WIN32)
  Network network;
  if (!network.ready) return unavailable();
  int length = sizeof(sockaddr_in);
#else
  socklen_t length = sizeof(sockaddr_in);
#endif
  Socket server(socket(AF_INET, SOCK_STREAM, IPPROTO_TCP));
  sockaddr_in address{};
  address.sin_family = AF_INET;
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  auto* endpoint = reinterpret_cast<sockaddr*>(&address);
  if (!server.Prepare() || bind(server.fd, endpoint, sizeof(address)) != 0 ||
      getsockname(server.fd, endpoint, &length) != 0 || listen(server.fd, 4) != 0) return unavailable();

  const std::string host = "127.0.0.1:" + std::to_string(ntohs(address.sin_port));
  const std::string path = NewPath();
  const std::string next = NewPath();
  if (!launch("http://" + host + path)) {
    return ErrorResponse("WEBVIEW_ERROR", "Could not open the system default browser");
  }
  const auto deadline = Clock::now() + timeout;
  Json initial;
  while (server.Readable(deadline)) {
    Socket client(accept(server.fd, nullptr, nullptr));
    if (!client.Prepare()) continue;
    // Speculative connections must not monopolize the one-use listener.
    const auto request = client.Request((std::min)(deadline, Clock::now() + std::chrono::milliseconds(750)));
    if (request.empty()) continue;
    if (!initial.is_null()) {
      auto identity = ReadIdentity(request, host, next);
      if (!identity.is_null()) {
        // Preserve identity fields unique to the opening navigation. The
        // second request adds hints and takes precedence for repeated fields.
        initial.update(identity);
        client.Reply("200 OK", "Accept-CH:\r\n", std::string(kPage) +
            "<h1>Browser details captured</h1><p>Return to Kelpie. You can close this tab.</p>");
        return SuccessResponse({{"headers", std::move(initial)}});
      }
    }
    auto first = initial.is_null() ? ReadIdentity(request, host, path) : Json(nullptr);
    if (!first.is_null()) {
      // A second top-level navigation allows browsers to send the optional
      // client hints. There is no script and no dependency on JavaScript.
      if (client.Reply("200 OK", kHints, std::string(kPage) +
          "<meta http-equiv=refresh content=\"0;url=" + next + "\"><p>Reading browser details for Kelpie...</p>")) {
        initial = std::move(first);
      }
    } else {
      client.Reply("404 Not Found", "", "");
    }
  }
  return ErrorResponse("TIMEOUT", "The default browser did not return its identity in time");
}

}  // namespace kelpie::compatibility
