#include "kelpie/console_store.h"
#include "kelpie/state_c_api.h"

#include <cassert>
#include <iostream>

#include <nlohmann/json.hpp>

namespace {

using json = nlohmann::json;

void TestAppendFilteringAndErrorsOnly() {
  kelpie::ConsoleStore store;
  store.Append(kelpie::ConsoleEntry{
      "",
      kelpie::ConsoleLevel::kLog,
      "plain log",
      "app.js",
      4,
      2,
      "2026-04-01T12:00:00Z",
      std::nullopt,
  });
  store.Append(kelpie::ConsoleEntry{
      "",
      kelpie::ConsoleLevel::kError,
      "boom",
      "app.js",
      8,
      3,
      "2026-04-01T12:00:01Z",
      std::string("Error: boom"),
  });

  const json all_entries = json::parse(store.ToJson());
  assert(all_entries.size() == 2);

  const json errors = json::parse(store.GetErrorsOnly());
  assert(errors.size() == 1);
  assert(errors[0]["level"] == "error");
  assert(errors[0]["stack_trace"] == "Error: boom");
}

void TestCapacityAndLoadJson() {
  kelpie::ConsoleStore store;
  for (int index = 0; index < 1005; ++index) {
    store.Append(kelpie::ConsoleEntry{
        "",
        kelpie::ConsoleLevel::kDebug,
        "message-" + std::to_string(index),
        "",
        0,
        0,
        "2026-04-01T12:00:00Z",
        std::nullopt,
    });
  }
  assert(store.Count() == 1000);

  const json debug_entries = json::parse(store.ToJson(std::string("debug")));
  assert(debug_entries.size() == 1000);
  assert(debug_entries[0]["text"] == "message-5");

  store.LoadJson(R"([
    {"id":"1","level":"warn","text":"warn","source":"app.js","line":1,"column":2,"timestamp":"2026-04-01T12:00:00Z","stack_trace":null},
    {"id":"2","level":"error","text":"error","source":"app.js","line":3,"column":4,"timestamp":"2026-04-01T12:00:01Z","stack_trace":"trace"}
  ])");
  assert(store.Count() == 2);
  assert(json::parse(store.ToJson("warn")).size() == 1);

  store.LoadJson("oops");
  assert(store.Count() == 0);
}

void TestCApiOperations() {
  KelpieConsoleStoreRef store = kelpie_console_store_create();
  assert(store != nullptr);

  assert(kelpie_console_store_append_json(
             store,
             R"({"level":"error","text":"ffi-error","source":"ffi.js","line":1,"column":2,"timestamp":"2026-04-01T12:00:00Z","stack_trace":"trace"})") == 1);
  assert(kelpie_console_store_append_json(
             store,
             R"({"level":"info","text":"ffi-info","source":"ffi.js","line":3,"column":4,"timestamp":"2026-04-01T12:00:01Z"})") == 1);

  char* errors = kelpie_console_store_get_errors_only(store);
  assert(errors != nullptr);
  const json error_entries = json::parse(errors);
  kelpie_free_string(errors);
  assert(error_entries.size() == 1);
  assert(error_entries[0]["text"] == "ffi-error");

  kelpie_console_store_destroy(store);
}

void TestPayloadBoundsAndClear() {
  kelpie::ConsoleStore store;
  std::string huge_text(32768, 'x');
  std::string huge_stack(32768, 's');
  store.Append(kelpie::ConsoleEntry{
      "",
      kelpie::ConsoleLevel::kError,
      huge_text,
      "huge.js",
      1,
      1,
      "2026-04-01T12:00:00Z",
      huge_stack,
  });

  const json entries = json::parse(store.ToJson());
  assert(entries.size() == 1);
  assert(entries[0]["text"].get<std::string>().size() == kelpie::ConsoleStore::kMaxFieldBytes);
  assert(entries[0]["stack_trace"].get<std::string>().size() == kelpie::ConsoleStore::kMaxFieldBytes);

  // Truncation must preserve UTF-8 code-point boundaries so strict JSON dumping never throws.
  std::string boundary_euro(kelpie::ConsoleStore::kMaxFieldBytes - 1, 'a');
  boundary_euro.append("\xE2\x82\xAC");  // U+20AC Euro sign (3 bytes)
  std::string boundary_emoji(kelpie::ConsoleStore::kMaxFieldBytes - 2, 'b');
  boundary_emoji.append("\xF0\x9F\x98\x80");  // U+1F600 emoji (4 bytes)
  store.Append(kelpie::ConsoleEntry{
      "",
      kelpie::ConsoleLevel::kLog,
      boundary_euro,
      "utf8.js",
      1,
      1,
      "2026-04-01T12:00:01Z",
      boundary_emoji,
  });
  const json utf8_entries = json::parse(store.ToJson());
  assert(utf8_entries.size() == 2);
  assert(utf8_entries[1]["text"].get<std::string>().size() == kelpie::ConsoleStore::kMaxFieldBytes - 1);
  assert(utf8_entries[1]["stack_trace"].get<std::string>().size() == kelpie::ConsoleStore::kMaxFieldBytes - 2);

  store.Clear();
  assert(store.Count() == 0);
}

}  // namespace

int main() {
  try {
    TestAppendFilteringAndErrorsOnly();
    TestCapacityAndLoadJson();
    TestCApiOperations();
    TestPayloadBoundsAndClear();
    return 0;
  } catch (const std::exception& exception) {
    std::cerr << exception.what() << '\n';
    return 1;
  }
}
