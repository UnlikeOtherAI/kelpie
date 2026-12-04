#include "kelpie/browser_user_agent.h"

#include <cassert>

int main() {
  using kelpie::IsValidUserAgent;
  using kelpie::UserAgentChoice;
  assert(UserAgentChoice("") == 0);
  assert(UserAgentChoice("Kelpie-Test/1.0") == 1);
  assert(UserAgentChoice("Kelpie-Automation/1.0") == 2);
  assert(UserAgentChoice("Example/1.2 (integration test)") == kelpie::kCustomUserAgent);
  assert(IsValidUserAgent(""));
  assert(IsValidUserAgent("Example/1.2 (integration test)"));
  assert(!IsValidUserAgent("Example/1.2\r\nInjected: true"));
  assert(!IsValidUserAgent(" Example/1.2"));
  assert(!IsValidUserAgent("Example/1.2 "));
  assert(!IsValidUserAgent("Example/1.2 \xe2\x98\x83"));
}
