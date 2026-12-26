#include "desktop_devtools.h"

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cmath>
#include <ctime>
#include <iomanip>
#include <limits>
#include <sstream>
#include <utility>
#include <vector>

#include "include/cef_task.h"
#include "include/cef_values.h"

namespace kelpie {
namespace {

DesktopDevToolsSession::Result Failure(std::string code, std::string message, bool may_have_completed = false) {
  return {false, std::move(code), std::move(message), nlohmann::json::object(), may_have_completed};
}

int ModifierMask(const nlohmann::json& input) {
  int mask = 0;
  for (const auto& item : input.value("modifiers", nlohmann::json::array())) {
    if (!item.is_string()) continue;
    if (item == "Alt") mask |= 1;
    if (item == "Control") mask |= 2;
    if (item == "Meta") mask |= 4;
    if (item == "Shift") mask |= 8;
  }
  return mask;
}

std::optional<std::string> StringMember(const nlohmann::json& object, const char* key) {
  const auto value = object.find(key);
  if (value == object.end() || !value->is_string()) return std::nullopt;
  return value->get<std::string>();
}

double NumberMember(const nlohmann::json& object, const char* key, double fallback = 0) {
  const auto value = object.find(key);
  return value != object.end() && value->is_number() ? value->get<double>() : fallback;
}

std::string IsoUtc(double seconds) {
  if (!std::isfinite(seconds)) {
    seconds = std::chrono::duration<double>(std::chrono::system_clock::now().time_since_epoch()).count();
  }
  std::time_t whole = static_cast<std::time_t>(std::floor(seconds));
  int millis = static_cast<int>(std::llround((seconds - std::floor(seconds)) * 1000));
  if (millis == 1000) { ++whole; millis = 0; }
  std::tm utc{};
#if defined(_WIN32)
  if (gmtime_s(&utc, &whole) != 0) return "";
#else
  if (!gmtime_r(&whole, &utc)) return "";
#endif
  char buffer[32] = {};
  if (std::strftime(buffer, sizeof(buffer), "%Y-%m-%dT%H:%M:%S", &utc) == 0) return "";
  std::ostringstream output;
  output << buffer << '.' << std::setw(3) << std::setfill('0') << millis << 'Z';
  return output.str();
}

}  // namespace

std::optional<DesktopNetworkEventAdapter::Json> DesktopNetworkEventAdapter::Observe(
    const std::string& method, const Json& params) {
  if (!params.is_object()) return std::nullopt;
  const auto request_id = StringMember(params, "requestId");
  if (!request_id || request_id->empty()) return std::nullopt;

  if (method == "Network.requestWillBeSent") {
    const auto request = params.find("request");
    if (request == params.end() || !request->is_object()) return std::nullopt;
    const auto url = StringMember(*request, "url");
    if (!url || url->empty()) return std::nullopt;
    if (requests_.size() >= kMaxPendingRequests && requests_.find(*request_id) == requests_.end()) {
      requests_.erase(requests_.begin());
    }
    Request state;
    state.url = *url;
    state.method = StringMember(*request, "method").value_or("");
    state.type = StringMember(params, "type").value_or("Other");
    state.started_at = NumberMember(params, "timestamp");
    state.timestamp = IsoUtc(NumberMember(params, "wallTime", std::numeric_limits<double>::quiet_NaN()));
    const auto initiator = params.find("initiator");
    if (initiator != params.end() && initiator->is_object()) {
      const auto type = StringMember(*initiator, "type");
      if (type && *type == "script") state.initiator = "js";
    }
    requests_[*request_id] = std::move(state);
    return std::nullopt;
  }

  const auto pending = requests_.find(*request_id);
  if (pending == requests_.end()) return std::nullopt;
  if (method == "Network.responseReceived") {
    const auto response = params.find("response");
    if (response == params.end() || !response->is_object()) return std::nullopt;
    if (const auto status = response->find("status"); status != response->end() && status->is_number()) {
      pending->second.status = static_cast<int>(status->get<double>());
    }
    pending->second.status_text = StringMember(*response, "statusText").value_or("");
    pending->second.content_type = StringMember(*response, "mimeType").value_or("");
    pending->second.type = StringMember(params, "type").value_or(pending->second.type);
    return std::nullopt;
  }

  const bool finished = method == "Network.loadingFinished";
  const bool failed = method == "Network.loadingFailed";
  if (!finished && !failed) return std::nullopt;
  Request state = std::move(pending->second);
  requests_.erase(pending);
  state.type = StringMember(params, "type").value_or(state.type);
  const double completed_at = NumberMember(params, "timestamp", state.started_at);
  const auto duration = static_cast<int>(std::clamp(
      std::llround(std::max(0.0, completed_at - state.started_at) * 1000.0), 0LL,
      static_cast<long long>(std::numeric_limits<int>::max())));
  Json event = {
      {"id", *request_id}, {"method", state.method}, {"url", state.url},
      {"status", state.status}, {"statusText", state.status_text}, {"contentType", state.content_type}, {"type", state.type},
      {"duration", duration}, {"size", 0}, {"initiator", state.initiator}, {"timestamp", state.timestamp},
  };
  if (finished) {
    const auto bytes = params.find("encodedDataLength");
    if (bytes != params.end() && bytes->is_number()) {
      event["size"] = static_cast<long long>(std::max(0.0, bytes->get<double>()));
    }
  } else {
    const std::string failure = StringMember(params, "errorText").value_or("Network request failed");
    // Chromium can abort its body loader after a complete response that has no body.
    const bool no_body = (state.method == "HEAD" && state.status > 0) ||
                         state.status == 204 || state.status == 205 || state.status == 304;
    if (failure != "net::ERR_ABORTED" || !no_body) event["failure"] = failure;
  }
  return event;
}

void DesktopNetworkEventAdapter::Clear() { requests_.clear(); }

DesktopDevToolsSession::DesktopDevToolsSession(std::shared_ptr<std::atomic<std::size_t>> unknown_operations)
    : unknown_operations_(std::move(unknown_operations)) {}
DesktopDevToolsSession::~DesktopDevToolsSession() { CancelAll(); }

void DesktopDevToolsSession::Attach(CefRefPtr<CefBrowser> browser, NetworkEventSink network_sink) {
  if (!browser || !CefCurrentlyOn(TID_UI)) return;
  CefRefPtr<CefBrowserHost> host = browser->GetHost();
  if (!host) return;
  int enable_id = 0;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (browser_ && !browser_->IsSame(browser)) return;
    browser_ = browser;
    network_sink_ = std::move(network_sink);
    if (!registration_) registration_ = host->AddDevToolsMessageObserver(this);
    if (!registration_) return;
    enable_id = next_message_id_++;
  }
  auto params = CefDictionaryValue::Create();
  // Kelpie records network metadata only and never calls Network.getResponseBody.
  // Zeroing Blink's DevTools body buffers avoids up to 100 MB/tab of idle RAM.
  params->SetInt("maxTotalBufferSize", 0);
  params->SetInt("maxResourceBufferSize", 0);
  params->SetInt("maxPostDataSize", 0);
  host->ExecuteDevToolsMethod(enable_id, "Network.enable", params);
}

std::shared_ptr<DesktopDevToolsSession::Operation> DesktopDevToolsSession::Begin(
    CefRefPtr<CefBrowser> browser, const std::string& method, const Json& params,
    bool fences_actions, std::function<void(const Result&)> on_complete) {
  int message_id = 0;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    message_id = next_message_id_++;
  }
  auto operation = std::shared_ptr<Operation>(new Operation(message_id, unknown_operations_, fences_actions));
  operation->on_complete_ = std::move(on_complete);
  if (!browser || method.empty() || !CefCurrentlyOn(TID_UI)) {
    Complete(operation, Failure("INTERNAL", "DevTools methods must begin on the CEF UI thread"));
    return operation;
  }
  if (unknown_operations_->load() != 0) {
    Complete(operation, Failure("BUSY", "A prior renderer operation is still pending"));
    return operation;
  }
  CefRefPtr<CefBrowserHost> host = browser->GetHost();
  if (!host) {
    Complete(operation, Failure("TAB_NOT_FOUND", "The tab has no CEF browser host"));
    return operation;
  }
  std::optional<Result> setup_error;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (browser_ && !browser_->IsSame(browser)) {
      setup_error = Failure("INTERNAL", "A DevTools session may only serve its owning tab");
    } else {
      browser_ = browser;
      if (!registration_) registration_ = host->AddDevToolsMessageObserver(this);
      if (!registration_) {
        setup_error = Failure("INTERNAL", "CEF did not register the DevTools observer");
      } else {
        pending_.emplace(message_id, operation);
      }
    }
  }
  if (setup_error) { Complete(operation, std::move(*setup_error)); return operation; }
  const int assigned = host->ExecuteDevToolsMethod(message_id, method, ToCefDictionary(params));
  if (assigned == 0) {
    { std::lock_guard<std::mutex> lock(mutex_); pending_.erase(message_id); }
    Complete(operation, Failure("DEVTOOLS_REJECTED", "CEF rejected the DevTools method"));
  } else if (assigned != message_id) {
    std::lock_guard<std::mutex> lock(mutex_);
    pending_.erase(message_id);
    pending_.emplace(assigned, operation);
    next_message_id_ = std::max(next_message_id_, assigned + 1);
  }
  return operation;
}

DesktopDevToolsSession::Result DesktopDevToolsSession::Wait(const std::shared_ptr<Operation>& operation,
                                                             std::chrono::milliseconds timeout,
                                                             const std::function<bool()>& interrupted) {
  if (!operation) return Failure("INTERNAL", "DevTools operation is required");
  if (CefCurrentlyOn(TID_UI)) return Failure("INTERNAL", "Waiting for DevTools on the CEF UI thread is forbidden");
  constexpr auto kInterruptPoll = std::chrono::milliseconds(25);
  const auto deadline = std::chrono::steady_clock::now() + timeout;
  const auto done = [&] { return operation->done_; };
  std::unique_lock<std::mutex> lock(operation->mutex_);
  bool stopped = false;
  while (!stopped) {
    if (done()) return operation->result_;
    const auto now = std::chrono::steady_clock::now();
    if (now >= deadline) break;
    auto slice = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now);
    if (interrupted) slice = std::min(slice, kInterruptPoll);
    if (operation->completed_.wait_for(lock, slice, done)) return operation->result_;
    if (!interrupted) continue;
    // Complete() takes this mutex on the UI thread; never hold it while the
    // predicate may be waiting on that thread.
    lock.unlock();
    stopped = interrupted();
    lock.lock();
    if (operation->done_) return operation->result_;
  }
  // Keep the real operation owned after returning uncertainty. A late result or
  // confirmed tab teardown retires it; a timeout cannot admit a second action.
  operation->ownership_.MarkUncertain();
  return stopped ? Failure("INTERRUPTED", "DevTools operation was interrupted", true)
                 : Failure("TIMEOUT", "DevTools operation timed out", true);
}

void DesktopDevToolsSession::CancelAll() {
  std::vector<std::shared_ptr<Operation>> operations;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    for (const auto& [_, operation] : pending_) operations.push_back(operation);
    pending_.clear();
    registration_ = nullptr;
    browser_ = nullptr;
    network_events_.Clear();
    network_sink_ = nullptr;
  }
  for (const auto& operation : operations) Complete(operation, Failure("CANCELLED", "Tab closed or browser shut down"));
}

DesktopDevToolsSession::Json DesktopDevToolsSession::EvaluateParams(const std::string& expression) {
  const std::string source = Json(expression).dump();
  const std::string wrapper =
      "(async()=>{const __kelpieSource=" + source + ";"
      "const __kelpieEnvelope=(kind,extra)=>Object.assign({__kelpieRuntimeEnvelope:1,kind:kind},extra||{});"
      "try{const value=await (0,eval)(__kelpieSource);"
      "if(value===undefined)return __kelpieEnvelope('undefined');"
      "if(typeof value==='bigint')return __kelpieEnvelope('bigint',{value:value.toString()});"
      "if(typeof value==='number'&&!Number.isFinite(value))return __kelpieEnvelope('nonfinite',{value:String(value)});"
      "if(typeof Node!=='undefined'&&value instanceof Node)return __kelpieEnvelope('node',{nodeName:value.nodeName,nodeType:value.nodeType});"
      "if(typeof value==='function'||typeof value==='symbol')return __kelpieEnvelope('non_json',{valueType:typeof value,description:String(value)});"
      "try{const encoded=JSON.stringify(value);if(encoded===undefined)return __kelpieEnvelope('non_json',{valueType:typeof value});"
      "return __kelpieEnvelope('json',{value:JSON.parse(encoded)});}catch(error){return __kelpieEnvelope(/circular/i.test(String(error))?'cyclic':'non_json',{description:String(error)});}}"
      "catch(error){return __kelpieEnvelope('exception',{name:String(error&&error.name||'Error'),message:String(error&&error.message||error),stack:String(error&&error.stack||'')});}})()";
  return {{"expression", wrapper}, {"awaitPromise", true}, {"returnByValue", true}, {"userGesture", true}};
}

DesktopDevToolsSession::Result DesktopDevToolsSession::ParseEvaluateResult(const Result& protocol_result) {
  if (!protocol_result.ok) return protocol_result;
  if (!protocol_result.value.is_object()) return Failure("CDP_MALFORMED_RESULT", "Runtime.evaluate did not return an object");
  if (protocol_result.value.contains("exceptionDetails")) {
    const auto& details = protocol_result.value["exceptionDetails"];
    return Failure("JAVASCRIPT_ERROR", details.is_object() && details.contains("text") && details["text"].is_string()
        ? details["text"].get<std::string>() : "JavaScript evaluation failed");
  }
  const auto remote_it = protocol_result.value.find("result");
  if (remote_it == protocol_result.value.end() || !remote_it->is_object()) {
    return Failure("CDP_MALFORMED_RESULT", "Runtime.evaluate did not return a remote object");
  }
  const auto& remote = *remote_it;
  if (!remote.contains("value") || !remote["value"].is_object()) {
    return Failure("CDP_MALFORMED_RESULT", "Runtime.evaluate did not return the Kelpie result envelope");
  }
  const auto& envelope = remote["value"];
  const auto marker = envelope.find("__kelpieRuntimeEnvelope");
  const auto kind_value = envelope.find("kind");
  if (marker == envelope.end() || !marker->is_number_integer() || marker->get<int>() != 1 ||
      kind_value == envelope.end() || !kind_value->is_string()) {
    return Failure("CDP_MALFORMED_RESULT", "Runtime.evaluate returned an invalid Kelpie result envelope");
  }
  const std::string kind = kind_value->get<std::string>();
  if (kind == "exception") {
    const auto message = envelope.find("message");
    return Failure("JAVASCRIPT_ERROR", message != envelope.end() && message->is_string()
        ? message->get<std::string>() : "JavaScript evaluation failed");
  }
  if (kind == "json") {
    if (!envelope.contains("value")) return Failure("CDP_MALFORMED_RESULT", "JSON evaluation result is missing value");
    return {true, {}, {}, envelope["value"], false};
  }
  if (kind == "undefined" || kind == "nonfinite" || kind == "bigint" || kind == "cyclic" ||
      kind == "node" || kind == "non_json") {
    Json descriptor = envelope;
    descriptor.erase("__kelpieRuntimeEnvelope");
    descriptor["type"] = kind;
    descriptor.erase("kind");
    return {true, {}, {}, std::move(descriptor), false};
  }
  return Failure("CDP_MALFORMED_RESULT", "Runtime.evaluate returned an unknown result descriptor");
}

std::optional<DesktopDevToolsSession::Json> DesktopDevToolsSession::ScreenshotParams(const Json& options) {
  if (!options.is_object()) return std::nullopt;
  const auto format_value = options.find("format");
  if (format_value != options.end() && !format_value->is_string()) return std::nullopt;
  const std::string format = format_value == options.end() ? "png" : format_value->get<std::string>();
  if (format != "png" && format != "jpeg") return std::nullopt;
  Json params = {{"format", format}, {"fromSurface", true}, {"captureBeyondViewport", false}};
  if (const auto quality = options.find("quality"); quality != options.end() && !quality->is_null()) {
    // CDP ignores quality for PNG; reject it rather than pretend it applied.
    if (format != "jpeg" || !quality->is_number_integer() || *quality < 1 || *quality > 100) return std::nullopt;
    params["quality"] = *quality;
  }
  return params;
}

DesktopDevToolsSession::Result DesktopDevToolsSession::ParseScreenshotResult(const Result& protocol_result,
                                                                             const std::string& format) {
  if (!protocol_result.ok) return protocol_result;
  if (!protocol_result.value.is_object()) return Failure("CDP_MALFORMED_RESULT", "Page.captureScreenshot did not return an object");
  const auto data = protocol_result.value.find("data");
  if (data == protocol_result.value.end() || !data->is_string() || data->get<std::string>().empty()) {
    return Failure("CDP_MALFORMED_RESULT", "Page.captureScreenshot did not return encoded image data");
  }
  return {true, {}, {}, {{"mimeType", "image/" + format}, {"data", *data}}, false};
}

DesktopDevToolsSession::Json DesktopDevToolsSession::TrustedKeyParams(const Json& input, bool key_up) {
  const std::string key = input.value("key", "");
  Json params = {{"type", key_up ? "keyUp" : "keyDown"}, {"key", key},
                 {"code", input.value("code", "")}, {"modifiers", ModifierMask(input)}};
  if (input.contains("windowsVirtualKeyCode")) params["windowsVirtualKeyCode"] = input["windowsVirtualKeyCode"];
  return params;
}

void DesktopDevToolsSession::OnDevToolsMethodResult(CefRefPtr<CefBrowser>, int message_id, bool success,
                                                    const void* result, size_t result_size) {
  std::shared_ptr<Operation> operation;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    const auto it = pending_.find(message_id);
    if (it == pending_.end()) return;
    operation = it->second;
    pending_.erase(it);
  }
  Complete(operation, ParseProtocolResult(success, result, result_size));
}

void DesktopDevToolsSession::OnDevToolsEvent(CefRefPtr<CefBrowser> browser, const CefString& method,
                                             const void* params, size_t params_size) {
  const std::string name = method.ToString();
  if (name != "Network.requestWillBeSent" && name != "Network.responseReceived" &&
      name != "Network.loadingFinished" && name != "Network.loadingFailed") {
    return;
  }
  const std::string raw = params == nullptr ? std::string()
                                            : std::string(static_cast<const char*>(params), params_size);
  const Json parsed = Json::parse(raw, nullptr, false);
  if (parsed.is_discarded() || !parsed.is_object()) return;
  NetworkEventSink sink;
  std::optional<Json> event;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!browser_ || !browser_->IsSame(browser) || !network_sink_) return;
    event = network_events_.Observe(name, parsed);
    sink = network_sink_;
  }
  if (event) sink(*event);
}

void DesktopDevToolsSession::OnDevToolsAgentDetached(CefRefPtr<CefBrowser>) {
  // Detaching a transport does not prove JavaScript stopped. Preserve ownership
  // until the owning tab's confirmed OnBeforeClose callback calls CancelAll().
}

CefRefPtr<CefDictionaryValue> DesktopDevToolsSession::ToCefDictionary(const Json& object) {
  if (!object.is_object()) return nullptr;
  auto dictionary = CefDictionaryValue::Create();
  for (auto it = object.begin(); it != object.end(); ++it) dictionary->SetValue(it.key(), ToCefValue(it.value()));
  return dictionary;
}

CefRefPtr<CefValue> DesktopDevToolsSession::ToCefValue(const Json& value) {
  auto output = CefValue::Create();
  if (value.is_null()) output->SetNull();
  else if (value.is_boolean()) output->SetBool(value.get<bool>());
  else if (value.is_number_integer()) {
    const auto number = value.get<std::int64_t>();
    if (number >= std::numeric_limits<int>::min() && number <= std::numeric_limits<int>::max()) output->SetInt(static_cast<int>(number));
    else output->SetDouble(static_cast<double>(number));
  }
  else if (value.is_number_unsigned()) output->SetDouble(value.get<double>());
  else if (value.is_number_float()) output->SetDouble(value.get<double>());
  else if (value.is_string()) output->SetString(value.get<std::string>());
  else if (value.is_array()) {
    auto list = CefListValue::Create();
    for (const auto& item : value) list->SetValue(list->GetSize(), ToCefValue(item));
    output->SetList(list);
  } else if (value.is_object()) output->SetDictionary(ToCefDictionary(value));
  else output->SetNull();
  return output;
}

DesktopDevToolsSession::Result DesktopDevToolsSession::ParseProtocolResult(bool success, const void* result, size_t result_size) {
  const std::string raw = result == nullptr ? std::string() : std::string(static_cast<const char*>(result), result_size);
  const Json parsed = Json::parse(raw, nullptr, false);
  if (parsed.is_discarded() || !parsed.is_object()) return Failure("CDP_MALFORMED_RESULT", "CEF returned malformed DevTools JSON");
  if (!success) {
    const auto message = parsed.find("message");
    return Failure("DEVTOOLS_ERROR", message != parsed.end() && message->is_string()
        ? message->get<std::string>() : "DevTools method failed");
  }
  return {true, {}, {}, parsed, false};
}

std::optional<DesktopDevToolsSession::Result> DesktopDevToolsSession::ReadCompleted(
    const std::shared_ptr<Operation>& operation) {
  std::lock_guard<std::mutex> lock(operation->mutex_);
  if (!operation->done_) return std::nullopt;
  return operation->result_;
}

void DesktopDevToolsSession::Complete(const std::shared_ptr<Operation>& operation, Result result) {
  std::function<void(const Result&)> callback;
  {
    std::lock_guard<std::mutex> lock(operation->mutex_);
    if (operation->done_) return;
    operation->ownership_.Retire();
    operation->result_ = std::move(result);
    operation->done_ = true;
    callback = std::move(operation->on_complete_);
    operation->completed_.notify_all();
  }
  if (callback) callback(operation->result_);
}

bool DesktopDialogAdapter::Observe(CefRefPtr<CefBrowser> browser, cef_jsdialog_type_t type, const CefString& origin,
                                   const CefString& message, const CefString& default_prompt,
                                   CefRefPtr<CefJSDialogCallback> callback) {
  if (dialog_) {
    if (callback) callback->Continue(false, "");
    return true;
  }
  // The documented get-dialog shape (docs/api/browser.md): `showing` beside a
  // `dialog` object whose type is named, not CEF's enum value.
  const char* kind = type == JSDIALOGTYPE_CONFIRM ? "confirm" : type == JSDIALOGTYPE_PROMPT ? "prompt" : "alert";
  Json details = {{"type", kind}, {"message", message.ToString()}, {"origin", origin.ToString()},
                  {"defaultValue", type == JSDIALOGTYPE_PROMPT ? Json(default_prompt.ToString()) : Json(nullptr)}};
  dialog_ = Dialog{browser, callback, {{"showing", true}, {"dialog", std::move(details)}}};
  return true;
}

DesktopDialogAdapter::Json DesktopDialogAdapter::Current(CefRefPtr<CefBrowser> browser) const {
  if (!browser || !dialog_ || !dialog_->browser || !dialog_->browser->IsSame(browser)) return {{"showing", false}};
  return dialog_->value;
}

bool DesktopDialogAdapter::Handle(CefRefPtr<CefBrowser> browser, const Json& action, Json* result) {
  if (!browser || !dialog_ || !dialog_->browser || !dialog_->browser->IsSame(browser) || !dialog_->callback) return false;
  const bool accept = action.value("action", "dismiss") == "accept";
  const Json handled = {{"action", accept ? "accept" : "dismiss"}, {"dialogType", dialog_->value["dialog"]["type"]}};
  dialog_->callback->Continue(accept, action.value("promptText", ""));
  dialog_.reset();
  if (result) *result = handled;
  return true;
}

void DesktopDialogAdapter::Reset(CefRefPtr<CefBrowser> browser) {
  if (browser && dialog_ && dialog_->browser && dialog_->browser->IsSame(browser)) dialog_.reset();
}

}  // namespace kelpie
