#include "kelpie/browser_compatibility.h"

#if defined(_WIN32)
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#include <arpa/inet.h>
#include <sys/socket.h>
#include <unistd.h>
#endif

#include <cassert>
#include <fstream>
#include <thread>

#include "../src/compatibility_probe.h"

namespace {
using namespace std::chrono_literals;
using kelpie::CaptureCompatibility;
using Json = nlohmann::json;

std::string Request(int port, const std::string& host, const std::string& path, const std::string& fields) {
  const auto client = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  sockaddr_in address{};
  address.sin_family = AF_INET;
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  address.sin_port = htons(static_cast<unsigned short>(port));
  assert(connect(client, reinterpret_cast<sockaddr*>(&address), sizeof(address)) == 0);
  const std::string request = "GET " + path + " HTTP/1.1\r\nHost: " + host + "\r\n" + fields + "\r\n";
  assert(send(client, request.data(), static_cast<int>(request.size()), 0) == static_cast<int>(request.size()));
  std::string response;
  char buffer[1024];
  for (;;) {
    const auto n = recv(client, buffer, sizeof(buffer), 0);
    if (n <= 0) break;
    response.append(buffer, static_cast<std::size_t>(n));
  }
#if defined(_WIN32)
  closesocket(client);
#else
  close(client);
#endif
  return response;
}

void Visit(const std::string& url, const std::string& agent) {
  assert(url.find("http://127.0.0.1:") == 0);
  const auto slash = url.find('/', 7);
  const auto host = url.substr(7, slash - 7);
  const int port = std::stoi(host.substr(host.find(':') + 1));
  const auto path = url.substr(slash);
  const std::string headers = "User-AGENT: " + agent + "\r\nAccept-Language: fr-CA, fr;q=0.9\r\n"
      "Cookie: private\r\nAuthorization: private\r\nX-Custom: private\r\nReferer: private\r\n";
  assert(Request(port, host, "/favicon.ico", headers).find("404") != std::string::npos);
  assert(Request(port, "wrong.invalid", path, headers).find("404") != std::string::npos);
  assert(Request(port, host, path, headers + "user-agent: again\r\n").find("404") != std::string::npos);
  assert(Request(port, host, path, "Accept: html\r\n").find("404") != std::string::npos);
  const auto first = Request(port, host, path, headers + "DNT: 1\r\n");
  assert(first.find("Accept-CH:") != std::string::npos);
  assert(Request(port, host, path, headers).find("404") != std::string::npos);
  const auto start = first.find("url=/v1/compatibility/");
  assert(start != std::string::npos);
  const auto next = first.substr(start + 4, first.find('"', start) - start - 4);
  assert(next != path);
  const auto done = Request(port, host, next, headers +
      "Sec-CH-UA: \"Not;A,Brand\";v=\"8\", \"Test\";v=\"141\"\r\n"
      "Sec-CH-UA-Platform: \"Linux\"\r\nSec-CH-UA-Mobile: ?0\r\n"
      "Sec-CH-UA-Full-Version-List: \"Test\";v=\"141.0.1.2\"\r\n"
      "Sec-CH-UA-Form-Factors: \"Desktop\"\r\nSec-CH-UA-Model: \"\"\r\n");
  assert(done.find("200 OK") != std::string::npos);
  assert(done.find("private") == std::string::npos);
}

void VerifyCapture() {
  const auto path = std::filesystem::temp_directory_path() /
      ("kelpie-compatibility-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()) + ".json");
  int opens = 0;
  std::thread client;
  const auto launch = [&](const std::string& url) {
    client = std::thread([&, url, agent = "Browser/" + std::to_string(++opens)] {
      assert(CaptureCompatibility(path, true, {})["error"]["code"] == "BUSY");
      Visit(url, agent);
    });
    return true;
  };
  const auto first = CaptureCompatibility(path, false, launch);
  client.join();
  assert(first.at("success") && !first.at("cached"));
  assert(first.dump().find("private") == std::string::npos);
  assert(first["profile"]["headers"]["dnt"] == "1");
  const auto& params = first.at("overrides");
  assert(params.at("userAgent") == "Browser/1");
  assert(params.at("acceptLanguage") == "fr-CA,fr");
  const auto& metadata = params.at("userAgentMetadata");
  assert(metadata.at("brands").at(0).at("brand") == "Not;A,Brand");
  assert(metadata.at("fullVersionList").at(0).at("version") == "141.0.1.2");
  assert(metadata.at("platform") == "Linux" && !metadata.at("mobile"));
  assert(metadata.at("formFactors").at(0) == "Desktop");

  const auto cached = CaptureCompatibility(path, false, launch);
  assert(cached.at("cached") && cached.at("profile") == first.at("profile") && opens == 1);
  assert(!CaptureCompatibility(path, true, [](const auto&) { return false; }).at("success"));
  assert(CaptureCompatibility(path, true, [](const auto&) { return true; }, 35ms)["error"]["code"] == "TIMEOUT");
  assert(CaptureCompatibility(path, false, launch).at("profile") == first.at("profile"));
  const auto refreshed = CaptureCompatibility(path, true, launch);
  client.join();
  assert(refreshed.at("overrides").at("userAgent") == "Browser/2" && opens == 2);
  assert(CaptureCompatibility(path, false, launch).at("profile") == refreshed.at("profile"));
  auto poisoned = first.at("profile");
  poisoned["headers"]["user-agent"] = "unsafe\r\nheader: value";
  std::ofstream(path) << poisoned.dump();
  const auto repaired = CaptureCompatibility(path, false, launch);
  client.join();
  assert(!repaired.at("cached") && repaired.at("overrides").at("userAgent") == "Browser/3");
  // A cached profile may only supply the same fields as the loopback request.
  auto untrusted = first.at("profile");
  untrusted["headers"]["cookie"] = "private";
  std::ofstream(path) << untrusted.dump();
  const auto recaptured = CaptureCompatibility(path, false, launch);
  client.join();
  assert(!recaptured.at("cached") && recaptured.dump().find("private") == std::string::npos);
  assert(recaptured.at("overrides").at("userAgent") == "Browser/4");
  std::filesystem::remove(path);
}

}  // namespace

int main() {
#if defined(_WIN32)
  WSADATA data{};
  assert(WSAStartup(MAKEWORD(2, 2), &data) == 0);
#endif
  VerifyCapture();
  const auto minimal = kelpie::compatibility::Overrides({{"user-agent", "Test"}, {"sec-ch-ua", "malformed"}});
  assert(minimal.size() == 1 && minimal.at("userAgent") == "Test");
#if defined(_WIN32)
  WSACleanup();
#endif
}
