# Tab compatibility mode

Use compatibility mode to test how a server responds to the system default browser's
user agent. Create a blank tab, enable compatibility, then navigate to the page
under test. You can keep an ordinary tab open for comparison. The rendering engine,
cookies, storage partition and permissions stay the same.

In Settings, turn on **Compatibility mode** for the current tab. Use **Refresh
browser identity** there after updating or switching default browsers. On Windows,
choose **Refresh on save** and click **Save**. The separate profile-wide user
agent setting stays unchanged.

## Control

All five native platforms use the same authenticated POST routes and MCP extensions.
Use the tab ID from `get-tabs` or `new-tab`. No operation selects a tab.

| HTTP | MCP | JSON arguments |
| --- | --- | --- |
| `/v1/get-compatibility-mode` | `kelpie_get_compatibility_mode` | `{"tabId":"…"}` |
| `/v1/set-compatibility-mode` | `kelpie_set_compatibility_mode` | `{"tabId":"…","enabled":true}` or `false` |
| `/v1/refresh-compatibility-mode` | `kelpie_refresh_compatibility_mode` | `{}` for the saved profile alone, or `{"tabId":"…"}` to enable or update one tab as well |

For a compact MCP client call `kelpie_extension` with this payload to capture again
after a browser upgrade.

```json
{
  "name": "kelpie_refresh_compatibility_mode",
  "arguments": { "tabId": "tab-id-from-get-tabs" }
}
```

A successful enabled tab can return the following fields. The example shows a
browser that sent no client hints.

```json
{
  "success": true,
  "tabId": "tab-id-from-get-tabs",
  "enabled": true,
  "cached": false,
  "profile": {
    "capturedAt": 1798761600000,
    "headers": { "user-agent": "ExampleBrowser/1.0", "accept-language": "en-GB,en;q=0.9" }
  },
  "applied": ["userAgent"]
}
```

`capturedAt` is Unix time in milliseconds. `cached` is present on capture or reuse.
Status reports the snapshot currently used by that tab, even if the saved profile
has since changed. A disabled tab returns `enabled: false`, an empty `applied` list
and no profile. Refresh without a target returns the new profile and `cached: false`.
Disabling restores the tab's normal user agent, including a configured browser-wide
override. Kelpie does not replay the last navigation. Reload a safe page or
navigate to test the change.

## What the browser shares

On first enable or explicit refresh Kelpie starts a temporary HTTP listener on a
random port on IPv4 loopback. It asks the operating system to open a one-use URL
in the default browser. The first page requests UA client hints with `Accept-CH`.
A second same-origin navigation collects the headers that the browser supplies.
You can close the confirmation page and return to Kelpie. The listener closes
after capture, a launch failure or a 12-second wait. It does not expose the
control server or accept custom destinations.

The local profile retains only User-Agent, Accept, Accept-Language, Accept-Encoding,
DNT, Sec-GPC, Save-Data and supported Sec-CH-UA fields. The latter cover brands,
versions, mobile, platform and version, architecture, bitness, model, WoW64 and
form factors. The browser decides which it supplies. No cookies, authorization,
referrers, browsing history or page scripts are imported. The saved profile is
local to this installation and browser profile. Individual tab overrides last for
the session. Refreshing the cache leaves other tabs on their existing snapshots.

## Engine limits

| Renderer | Fields applied |
| --- | --- |
| iOS and macOS WebKit | Per-view `userAgent` |
| Android WebView | Per-view `userAgent` and supported `userAgentMetadata` on providers with the AndroidX metadata feature |
| macOS, Windows and Linux Chromium | Per-target `userAgent`, ordered `acceptLanguage` tags and `userAgentMetadata` when supplied |

The `applied` list names override categories. Engines control header serialization,
language quality weights, and which hints a site receives. Other captured headers
are available for inspection only. Compatibility mode does not emulate a browser's
TLS stack, JavaScript implementation, device hardware or fingerprint.

The device needs a usable system browser. A failed launch, timeout or invalid
capture leaves the last good profile and active overrides intact. When a tab
closes during capture Kelpie never falls back to the newly selected tab.
