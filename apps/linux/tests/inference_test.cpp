#include "linux_inference.h"
#include <cassert>
#include <filesystem>
#include <fstream>
#include <httplib.h>
#include <thread>
#include <unistd.h>

using namespace kelpie::linuxapp;
using json = nlohmann::json;

int main() {
  auto folder = std::filesystem::temp_directory_path() / ("kelpie-inference-" + std::to_string(getpid()));
  assert(std::filesystem::create_directory(folder));
  httplib::Server fixture;
  fixture.Get("/v1/models", [](const auto&, auto& response) {
    response.set_content(R"({"data":[{"id":"fixture"}]})", "application/json");
  });
  fixture.Post("/v1/chat/completions", [](const auto& request, auto& response) {
    const auto body = json::parse(request.body);
    assert(body.at("model") == "fixture");
    assert(body.at("messages").back().at("content") == "hello");
    response.set_content(R"({"choices":[{"message":{"content":"world"}}]})", "application/json");
  });
  auto port = fixture.bind_to_any_port("127.0.0.1");
  assert(port > 0);
  std::thread server([&] { fixture.listen_after_bind(); });
  fixture.wait_until_ready();
  const auto host = "http://127.0.0.1:" + std::to_string(port);
  assert(InferenceEndpoint::Parse(host + "/v1/chat/completions/").base == host + "/v1");
  for (const auto* invalid : {"file:///tmp/model", "https://user:password@example.test", "http://localhost?key=x"}) {
    try { InferenceEndpoint::Parse(invalid); assert(false); } catch (const InferenceError&) {}
  }
  json body{{"name","fixture"},{"baseURL",host},{"model","fixture"},{"apiKey","test-only"}};
  std::string id;
  {
    kelpie::DesktopRouter router;
    LinuxInference service(folder);
    service.Register(router);
    assert(!router.Dispatch("ai-endpoint-save", body).body.at("success").get<bool>());
    auto saved = service.Run("ai-endpoint-save", body);
    assert(saved.dump().find("test-only") == std::string::npos);
    id = saved.at("endpoint").at("id");
    assert(service.Run("ai-endpoint-models", {{"id",id}}).at("models").size() == 1);
    assert(service.Run("ai-load", {{"backend","openai"},{"endpoint",id}}).at("loaded").get<bool>());
    assert(service.Run("ai-infer", {{"prompt","hello"}}).at("response") == "world");
    assert(service.Run("ai-infer", {{"prompt","hello"}}, {}, true).at("error").at("code") == "NO_MODEL_LOADED");
    assert(service.Run("ai-infer", {{"prompt","hello"}}, std::make_shared<std::atomic<bool>>(true))
        .at("error").at("code") == "INFERENCE_CANCELLED");
  }
  LinuxInference service(folder);
  auto saved = service.Run("ai-endpoints", json::object());
  assert(saved.at("activeEndpointId") == id && saved.at("endpoints").front().at("hasApiKey").get<bool>());
  assert(saved.dump().find("test-only") == std::string::npos);
  body.erase("apiKey");
  body["id"] = id;
  body["baseURL"] = "https://other.invalid";
  assert(!service.Run("ai-endpoint-save", body).at("endpoint").at("hasApiKey").get<bool>());
  assert(service.Run("ai-status", json::object()).at("backend") == "none");
  assert(service.Run("ai-endpoint-remove", {{"id",id}}).at("removed").get<bool>());
  std::ofstream(folder / "uoa" / "inference") << "unreadable";
  LinuxInference damaged(folder);
  assert(damaged.Run("ai-status", json::object()).at("backend") == "none");
  body.erase("id");
  assert(damaged.Run("ai-endpoint-save", body).at("error").at("code") == "STORAGE_ERROR");
  assert(std::filesystem::file_size(folder / "uoa" / "inference") == 10);
  fixture.stop();
  server.join();
  std::filesystem::remove_all(folder);
}
