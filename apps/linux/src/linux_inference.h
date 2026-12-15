#pragma once
#include "encrypted_blob_store.h"
#include "inference_endpoint.h"
#include "kelpie/desktop_router.h"
#include "kelpie/local_inference.h"
#include <mutex>

namespace kelpie::linuxapp {
class LinuxInference {
 public:
  using json = nlohmann::json;
  explicit LinuxInference(const std::filesystem::path& profile);
  void Register(DesktopRouter& router);
  json Run(const std::string& method, json body, Cancellation owner = {}, bool native_only = false);
  void Cancel(const Cancellation& owner = {});
  bool ready() const { return ready_; }
  bool installed() const { return installed_; }

 private:
  json Dispatch(const std::string& method, json& body);
  json SaveEndpoint(const json& body);
  json Endpoint(const std::string& id) const;
  json Public(json endpoint) const;
  json Probe(const json& endpoint, bool generate);
  json Status() const;
  json Ask(json body);
  json Load(const json& body);
  void Save(json next);

  std::filesystem::path profile_;
  DesktopRouter* router_ = nullptr;
  std::shared_ptr<account::EncryptedBlobStore> store_;
  json settings_, health_ = json::object();
  std::mutex work_, ownership_;
  Cancellation owner_;
  std::shared_ptr<std::atomic<bool>> authority_;
  std::atomic<bool> cancelled_{false}, ready_{false}, installed_{false};
  ai::LocalInference local_;
};
}
