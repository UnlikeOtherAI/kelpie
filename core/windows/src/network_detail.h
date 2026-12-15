#pragma once

#include <string>

namespace kelpie::windows {

// Everything recorded about the request `id` in the network store's JSON, as
// the text of the detail pane: method and status, the address, then General,
// Query parameters, Request headers, Request body, Response headers and
// Response body, in the order a person debugging reads them. Lines end in
// CRLF for the edit control that shows them. Empty when the request is gone.
std::wstring FormatNetworkDetail(const std::string& store_json, const std::string& id);

}  // namespace kelpie::windows
