#pragma once
#include <atomic>
#include <memory>
#include <stdexcept>
#include <nlohmann/json.hpp>

namespace kelpie::linuxapp {
struct InferenceError : std::runtime_error {
  std::string code;
  InferenceError(std::string code, const char* message) : std::runtime_error(message), code(std::move(code)) {}
};

struct InferenceEndpoint {
  std::string base;
  bool loopback;
  static InferenceEndpoint Parse(std::string address);
};

using Cancellation = std::shared_ptr<const std::atomic<bool>>;
nlohmann::json RequestModel(const nlohmann::json& endpoint, const nlohmann::json& payload,
                            const std::atomic<bool>& cancelled);
}
