# Kelpie API — Browser Management Methods

Dialogs/alerts, tabs, iframes, cookies (see [cookies.md](cookies.md)), storage, clipboard, geolocation, JS evaluation, bookmarks, history, fullscreen.

For protocol details, errors, and MCP tool names, see [README.md](README.md).

On Windows and Linux, `get-viewport`, `resize-viewport`, `reset-viewport`, console, and
network-log methods describe browser-wide shell state and reject `tabId` or
`generation`. Tab-scoped methods return the resolved tab lease. Windows and
Linux `screenshot` emit viewport images as PNG, or JPEG with an optional 1-100
`quality`; full-page and annotated screenshots are not available.

---

## Bookmarks

### `bookmarksAdd`
Add a bookmark and return the full bookmark list.

If `title` is omitted, Kelpie stores the `url` as the title.

```json
POST /v1/bookmarks-add
{
  "url": "https://example.com/docs",
  "title": "Example Docs"
}

Response:
{
  "success": true,
  "bookmarks": [
    {
      "id": "550e8400-e29b-41d4-a716-446655440000",
      "title": "Example Docs",
      "url": "https://example.com/docs",
      "createdAt": "2026-04-13T10:20:30Z"
    }
  ]
}
```

### `bookmarksRemove`
Remove a bookmark by bookmark UUID and return the remaining bookmark list.

```json
POST /v1/bookmarks-remove
{
  "id": "550e8400-e29b-41d4-a716-446655440000"
}

Response:
{
  "success": true,
  "bookmarks": []
}
```

If `id` is missing or not a valid UUID, the endpoint returns:

```json
{
  "success": false,
  "error": {
    "code": "MISSING_PARAM",
    "message": "id is required"
  }
}
```

### `bookmarksList`
List all saved bookmarks.

```json
POST /v1/bookmarks-list

Response:
{
  "success": true,
  "bookmarks": [
    {
      "id": "550e8400-e29b-41d4-a716-446655440000",
      "title": "Example Docs",
      "url": "https://example.com/docs",
      "createdAt": "2026-04-13T10:20:30Z"
    },
    {
      "id": "6ba7b810-9dad-11d1-80b4-00c04fd430c8",
      "title": "Kelpie",
      "url": "https://unlikeotherai.github.io/kelpie",
      "createdAt": "2026-04-13T10:21:11Z"
    }
  ]
}
```

### `bookmarksClear`
Remove all saved bookmarks.

```json
POST /v1/bookmarks-clear

Response:
{
  "success": true,
  "cleared": true
}
```

---

## History

### `historyList`
List browsing history entries, newest first.

`limit` is optional and defaults to `100`.

```json
POST /v1/history-list
{
  "limit": 2
}

Response:
{
  "success": true,
  "entries": [
    {
      "id": "550e8400-e29b-41d4-a716-446655440000",
      "url": "https://example.com/docs",
      "title": "Example Docs",
      "timestamp": "2026-04-13T10:33:12Z"
    },
    {
      "id": "6ba7b810-9dad-11d1-80b4-00c04fd430c8",
      "url": "https://example.com/",
      "title": "Example Domain",
      "timestamp": "2026-04-13T10:31:04Z"
    }
  ],
  "total": 24
}
```

### `historyClear`
Clear all browsing history.

```json
POST /v1/history-clear

Response:
{
  "success": true,
  "cleared": true
}
```

---

## Dialogs & Alerts

### `getDialog`
Check if a JavaScript dialog (alert, confirm, prompt) or browser-level popup is currently showing.

```json
POST /v1/get-dialog

Response:
{
  "success": true,
  "showing": true,
  "dialog": {
    "type": "confirm",         // "alert" | "confirm" | "prompt" | "beforeunload"
    "message": "Are you sure you want to leave?",
    "defaultValue": null        // only for prompt dialogs
  }
}
```

### `handleDialog`
Accept or dismiss the current dialog.

```json
POST /v1/handle-dialog
{
  "action": "accept",          // "accept" | "dismiss"
  "promptText": null            // optional, text to enter for prompt dialogs
}

Response:
{
  "success": true,
  "action": "accept",
  "dialogType": "confirm"
}
```

### `setDialogAutoHandler`
Configure automatic handling of dialogs so LLMs don't get blocked by unexpected alerts.

```json
POST /v1/set-dialog-auto-handler
{
  "enabled": true,
  "defaultAction": "accept",   // "accept" | "dismiss" | "queue"
  "promptText": ""              // default text for prompt dialogs
}

Response:
{
  "success": true,
  "enabled": true
}
```

When set to `"queue"`, dialogs are captured and returned by `getDialog` instead of being auto-handled.

Queued dialogs are tied to the current page. If a new navigation starts before the dialog is handled, Kelpie dismisses the pending dialog to avoid leaving the WebView blocked on a stale result.

JavaScript dialog handling (`get-dialog`, `handle-dialog`, `set-dialog-auto-handler`) is fully supported on iOS, Android, and macOS. On macOS the active WebKit renderer's `WKUIDelegate` enqueues alert/confirm/prompt dialogs into a shared store that the handler reads, so queued and auto-handled dialogs behave the same as on mobile.

On Windows and Linux, a trusted input call (`click`, `press-key`, `type`, …) whose page handler opens a dialog returns as soon as the dialog is showing, with `{"trusted": true, "dialogOpened": true}` in its `input` result, so the caller can read and answer it with `get-dialog` and `handle-dialog` instead of the input call blocking until it times out.

---

## TLS Certificate Warnings

When a main-frame HTTPS navigation hits an untrusted, self-signed, expired, or hostname-mismatched certificate, Kelpie pauses the load, displays a per-tab warning UI on all five platforms, and returns `CERTIFICATE_WARNING` from `/v1/navigate` (and `tab.goto`) with the structured `certificate` metadata.

### `getCertificateWarning`
Check whether a TLS/SSL certificate warning is currently showing on a tab.

```json
POST /v1/get-certificate-warning
{
  "tabId": "optional-tab-id"
}

Response:
{
  "success": true,
  "showing": true,
  "warning": {
    "url": "https://192.168.1.105/",
    "host": "192.168.1.105",
    "port": 443,
    "reason": "untrusted_root",
    "reasons": ["untrusted_root", "hostname_mismatch"],
    "message": "The server presented an untrusted certificate: ...",
    "subject": "CN=localhost",
    "issuer": "CN=localhost",
    "fingerprint": "9E7971C0..."
  }
}
```

### `handleCertificateWarning`
Proceed past or cancel an active TLS/SSL certificate warning.

```json
POST /v1/handle-certificate-warning
{
  "action": "proceed",          // "proceed" | "cancel"
  "tabId": "optional-tab-id",
  "timeout": 10000              // optional reload timeout in ms when proceeding
}

Response (proceed):
{
  "success": true,
  "action": "proceed",
  "url": "https://192.168.1.105/",
  "title": "NanoKVM",
  "loadTime": 312
}
```

`"proceed"` records an in-memory session exception keyed by `(partition, host, port, sha256Fingerprint)`, dismisses the warning UI, and reloads the blocked URL (allowing its subresources and WebSockets to connect with that certificate). `"cancel"` dismisses the warning without trusting the certificate. Returns `NO_CERTIFICATE_WARNING` if no warning is active.

---

## Tabs

Both macOS engines support listing, opening, selecting, and closing tabs, and WebKit and Chromium tabs can coexist in the same window. Each tab owns its engine (`webkit` or `chromium`), reported as `engine` in `get-tabs` and `new-tab` responses on macOS. Pass `engine: "chromium"` (or `"webkit"`) to `new-tab` or `tabs.new` to launch a tab on that engine without changing the user's active tab. Both WebKit and Chromium tabs on macOS support storage partitions (`partition` and `persistent`). Direct control opens tabs in the background without stealing focus. Pass the returned `tabId` to page commands. Use `switch-tab` only when the person asks to see the tab. If a screenshot needs a visible renderer, use a page snapshot for background work.

### Compatibility mode

Use [tab compatibility mode](compatibility.md) to test the same URL with the
default browser's identity in one tab and Kelpie's identity in another.
`setCompatibilityMode` and `getCompatibilityMode` require a tab ID.
`refreshCompatibilityMode` opens the system browser to capture a fresh profile.
Pass a tab ID to apply it immediately to that tab. Omit the ID to update only
the saved profile. Navigate or reload to send the new user agent.

### Per-window tab routing (macOS)

macOS supports multiple browser windows that share one HTTP server. Each
window owns its own tab list, so a `tabId` value is only unique within a
single window. To target a specific window, include an optional `windowId`
field in any tab-related request body.

- `get-tabs` without `windowId`: returns a `windows` array containing every
  window's tabs when more than one window is open, otherwise the single
  window's tab list as before.
- `get-tabs` with `windowId`: returns only that window's tabs.
- `new-tab`, `switch-tab`, `close-tab` with `windowId`: targets that window.
- `new-tab`, `switch-tab`, `close-tab` without `windowId`: target the
  currently focused (key) window. If a `tabId` is supplied without a
  `windowId`, the server locates the window that owns that tab.
- Unknown `windowId` values respond with `WINDOW_NOT_FOUND`.

iOS and Android report `windowId: "main"` for regular browser tabs and
`windowId: "popup-<id>"` for open website pop-ups.

### `getTabs`
List all open tabs.

```json
POST /v1/get-tabs
{"windowId": "<uuid>"}              // optional; macOS only

Response (single window or `windowId` supplied):
{
  "success": true,
  "windowId": "<uuid>",
  "tabs": [
    {"id": "550e8400-e29b-41d4-a716-446655440000", "windowId": "<uuid>", "url": "https://example.com", "title": "Example", "active": true, "isLoading": false, "name": "Sam (Engineering Lead)", "partition": "sam.eng-lead", "persistent": true},
    {"id": "6ba7b810-9dad-11d1-80b4-00c04fd430c8", "windowId": "<uuid>", "url": "https://example.com/about", "title": "About", "active": false, "isLoading": false}
  ],
  "count": 2,
  "activeTab": "550e8400-e29b-41d4-a716-446655440000"
}

`name`, `partition`, and `persistent` are present only on tabs created with
those fields; they are omitted otherwise. Open website pop-up windows (such as
OAuth sign-in dialogs) appear alongside regular tabs across all platforms with
`isPopup: true`, `openerTabId` (when known), and a pop-up `windowId`
(`"popup-<id>"`), while regular tabs omit `isPopup` and `openerTabId` and keep
the main window's `active` / `activeTab` selection. Passing a pop-up's `tabId`
to `switch-tab` focuses or brings that pop-up forward, and `close-tab` dismisses
the pop-up without disturbing regular tabs.

On macOS, each listed tab has a `rendererVisibility` of `visible` or `hidden`
from the native renderer view and window. An unselected tab or a Start Page has
no visible page renderer. A selected tab can remain `active: true` with
`rendererVisibility: "hidden"` when its window is fully covered, minimized,
or hidden.

Response (macOS only, multiple windows open, no `windowId`):
{
  "success": true,
  "windows": [
    {"windowId": "<uuid-1>", "tabs": [...], "count": 1, "activeTab": "..."},
    {"windowId": "<uuid-2>", "tabs": [...], "count": 2, "activeTab": "..."}
  ]
}
```

### `newTab`
Open a new tab, optionally navigating to a URL.

```json
POST /v1/new-tab
{"url": "https://example.com/page", "windowId": "<uuid>"}  // both optional

Response:
{
  "success": true,
  "tabId": "...",
  "tab": {"id": "...", "windowId": "<uuid>", "url": "https://example.com/page", "title": ""},
  "tabCount": 3,
  "windowId": "<uuid>"
}
```

`tabId` is the identifier to pass into later requests. It is the same value as `tab.id`.

| Field | Type | Required | Meaning |
|---|---|---|---|
| `url` | string | no | Initial URL |
| `engine` | `"webkit"` \| `"chromium"` | no | Rendering engine for this tab on macOS (defaults to the window's default engine). Other platforms accept only their native engine and return `ENGINE_UNAVAILABLE` otherwise. |
| `windowId` | string | no | Target window (macOS, multi-window only) |
| `name` | string, max 200 chars | no | Free-form display label, shown in the tab bar and echoed by `get-tabs` |
| `partition` | string, 1-128 chars | no | Storage container id. Tabs sharing a string share storage; different strings are isolated. Omit for the default container. |
| `persistent` | boolean | no | New macOS partitions default to memory-only and end on last close. Set `true` to save one. Omit to reuse an existing lifetime. Other platforms default to `true`. Mobile rejects `false`. See [partitions](partitions.md). |

```json
POST /v1/new-tab
{"url": "https://admin.example.com/", "name": "Sam (Engineering Lead)", "partition": "sam.eng-lead", "persistent": true}

Response:
{
  "success": true,
  "tabId": "550e...",
  "tab": {"id": "550e...", "windowId": "<uuid>", "url": "https://admin.example.com/", "title": "", "active": true, "name": "Sam (Engineering Lead)", "partition": "sam.eng-lead", "persistent": true},
  "tabCount": 3,
  "windowId": "<uuid>"
}
```

**Partition string rules** (identical in the CLI, the MCP schema, and every
platform handler — `packages/shared/src/partition.ts` is the source of truth):

- 1-128 ASCII characters
- character class `[A-Za-z0-9._-]`
- at least one alphanumeric character
- not `.` or `..`
- not `Default` / `default` / `DEFAULT` (case-insensitive)
- does not start with `ephemeral-` (reserved internal prefix)

---

## Partitions

Tabs can be bound to an isolated cookie / localStorage / IndexedDB container by
passing `partition` to `new-tab`. The `get-partitions` and `delete-partition`
endpoints, the error matrix, and the interaction with the shared cookie jar are
documented in [partitions.md](partitions.md).

---

## Iframe Access

> **Cross-origin limitation:** Same-origin iframes work on both platforms. Cross-origin iframes (Stripe, YouTube, etc.) have severe limitations: iOS cannot evaluate JS in cross-origin iframes at all; Android CDP can access them via `contextId` but only if the iframe's domain allows debugging. The `IFRAME_ACCESS_DENIED` error is returned when cross-origin access fails.

### `getIframes`
List all iframes on the current page.

```json
POST /v1/get-iframes

Response:
{
  "success": true,
  "iframes": [
    {
      "id": 0,
      "src": "https://payments.stripe.com/checkout",
      "name": "stripe-frame",
      "selector": "iframe[name='stripe-frame']",
      "rect": {"x": 20, "y": 400, "width": 350, "height": 300},
      "visible": true,
      "crossOrigin": true
    },
    {
      "id": 1,
      "src": "https://www.youtube.com/embed/abc123",
      "name": "",
      "selector": "iframe:nth-of-type(2)",
      "rect": {"x": 20, "y": 750, "width": 350, "height": 200},
      "visible": false,
      "crossOrigin": true
    }
  ],
  "count": 2
}
```

### `switchToIframe`
Switch command context into an iframe. All subsequent DOM/interaction commands operate within this iframe until `switchToMain` is called.

```json
POST /v1/switch-to-iframe
{
  "iframeId": 0                // or "selector": "iframe[name='stripe-frame']"
}

Response:
{
  "success": true,
  "iframe": {"id": 0, "src": "https://payments.stripe.com/checkout"},
  "context": "iframe:0"
}
```

### `switchToMain`
Switch command context back to the main page.

```json
POST /v1/switch-to-main

Response:
{
  "success": true,
  "context": "main"
}
```

### `getIframeContext`
Get the current command context (main page or which iframe).

```json
POST /v1/get-iframe-context

Response:
{
  "success": true,
  "context": "iframe:0",
  "iframe": {"id": 0, "src": "https://payments.stripe.com/checkout"}
}
```

---

## Cookies

`get-cookies`, `set-cookie`, `set-cookies`, `copy-cookies`, `delete-cookies` and
`get-cookie-sync-status` are documented in [cookies.md](cookies.md): cookie
stores (default, tab or partition), exporting a whole store with `all:true`,
copying synced sessions into an isolated tab, and peer-to-peer cookie sync
status. The sync protocol between devices is in [cookie-sync.md](cookie-sync.md).

---

## Storage

### `getStorage`
Read localStorage or sessionStorage.

```json
POST /v1/get-storage
{
  "type": "local",             // "local" | "session"
  "key": null                  // optional, specific key — returns all if null
}

Response:
{
  "success": true,
  "type": "local",
  "entries": {
    "user_preferences": "{\"theme\":\"dark\",\"lang\":\"en\"}",
    "auth_token": "eyJ...",
    "onboarding_complete": "true"
  },
  "count": 3
}
```

### `setStorage`
Write to localStorage or sessionStorage.

```json
POST /v1/set-storage
{
  "type": "local",
  "key": "theme",
  "value": "dark"
}

Response:
{
  "success": true
}
```

### `clearStorage`
Clear localStorage or sessionStorage.

```json
POST /v1/clear-storage
{
  "type": "local"              // "local" | "session" | "both"
}

Response:
{
  "success": true,
  "cleared": "local"
}
```

---

## Clipboard

> **Platform caveat:** Reading clipboard on iOS triggers a system paste permission banner. On Android 10+, background clipboard read is restricted. `getClipboard` may return empty or trigger a visible OS prompt. `setClipboard` works reliably on both platforms.

### `getClipboard`
Read the current clipboard contents.

```json
POST /v1/get-clipboard

Response:
{
  "success": true,
  "text": "copied text content",
  "hasImage": false
}
```

### `setClipboard`
Write to the clipboard.

```json
POST /v1/set-clipboard
{
  "text": "text to copy"
}

Response:
{
  "success": true
}
```

---

## Geolocation

> **Platform caveat:** Geolocation override is **not implemented on any platform**. `setGeolocation` and `clearGeolocation` return `PLATFORM_NOT_SUPPORTED` on iOS, Android, and macOS. (A future implementation would use CDP `Emulation.setGeolocationOverride` on Android and a bridge script overriding `navigator.geolocation` on iOS/macOS — none are currently wired up.)

### `setGeolocation`
Override the browser's geolocation. Useful for testing location-dependent content without physical movement.

```json
POST /v1/set-geolocation
{
  "latitude": 37.7749,
  "longitude": -122.4194,
  "accuracy": 10               // optional, meters
}

Response:
{
  "success": true,
  "geolocation": {"latitude": 37.7749, "longitude": -122.4194, "accuracy": 10}
}
```

### `clearGeolocation`
Remove the geolocation override, returning to real device location.

```json
POST /v1/clear-geolocation

Response:
{
  "success": true
}
```

---
## Page Evaluation

---

## Keyboard & Viewport Simulation

On Android, keyboard visibility and height are derived from live `WindowInsets` observation. Kelpie computes keyboard height as `ime.bottom - navigationBars.bottom`, clamps it at zero, and converts reported heights and visible viewport dimensions to dp.

### `showKeyboard`
Programmatically show the soft keyboard by focusing an input element. Simulates a real user tapping a text field — the keyboard appears, the viewport shrinks, and the page reflows exactly as it would on a real device. Essential for testing that form fields remain visible and accessible when the keyboard is open.

```json
POST /v1/show-keyboard
{
  "selector": "#email-input",  // optional, focus this element first
  "keyboardType": "default"    // optional, "default" | "email" | "number" | "phone" | "url"
}

Response:
{
  "success": true,
  "keyboardVisible": true,
  "keyboardHeight": 336,
  "visibleViewport": {"width": 390, "height": 508},
  "focusedElement": {"selector": "#email-input", "visibleInViewport": true}
}
```

### `hideKeyboard`
Dismiss the soft keyboard.

```json
POST /v1/hide-keyboard

Response:
{
  "success": true,
  "keyboardVisible": false,
  "visibleViewport": {"width": 390, "height": 844}
}
```

### `getKeyboardState`
Check whether the keyboard is currently showing and how it affects the viewport.

```json
POST /v1/get-keyboard-state

Response:
{
  "success": true,
  "visible": true,
  "height": 336,
  "type": "default",
  "visibleViewport": {"width": 390, "height": 508},
  "focusedElement": {
    "selector": "#email-input",
    "rect": {"x": 20, "y": 320, "width": 350, "height": 44},
    "visibleInViewport": true,
    "obscuredByKeyboard": false
  }
}
```

### `setFullscreen`
Enable or disable fullscreen mode for the desktop browser window. Embedded Mac
and Windows views leave containing-app window control to the host; fullscreen
requests require a browser-owned window.

This endpoint is macOS-only. It returns `NO_WINDOW` if there is no active browser window.

If `enabled` is omitted, Kelpie treats it as `true`.

```json
POST /v1/set-fullscreen
{
  "enabled": true
}

Response:
{
  "success": true,
  "enabled": true
}
```

### `getFullscreen`
Get whether the desktop browser window is currently fullscreen. An embedded Mac
view returns `PLATFORM_NOT_SUPPORTED` because its containing app controls the window.

This endpoint is macOS-only. It returns `NO_WINDOW` if there is no active browser window.

```json
POST /v1/get-fullscreen

Response:
{
  "success": true,
  "enabled": false
}
```

### `resizeViewport`
Simulate a reduced viewport size — shrink the visible area as if the keyboard, a toolbar, or another overlay is present. This does NOT change the actual device resolution; it constrains the WebView's visible bounds. Useful for testing responsive layouts at arbitrary viewport dimensions.

On macOS this updates the hosted viewport inside the browser shell and does not resize the native window. If the requested viewport is larger than the visible stage, Kelpie keeps the full requested size and makes the shell scrollable instead of scaling the viewport down.

Any `resize-viewport` call clears the active named viewport preset and enters raw custom viewport mode on macOS.

```json
POST /v1/resize-viewport
{
  "width": 390,               // optional, null = keep current
  "height": 500               // optional, null = keep current
}

Response:
{
  "success": true,
  "viewport": {"width": 390, "height": 500},
  "originalViewport": {"width": 390, "height": 844},
  "activePresetId": null
}
```

### `resetViewport`
Restore the viewport to its original full-screen dimensions.

On every supported platform this also clears the active named viewport preset. On macOS it returns to the full shell viewport instead of re-applying the last preset.

```json
POST /v1/reset-viewport

Response:
{
  "success": true,
  "viewport": {"width": 390, "height": 844},
  "activePresetId": null
}
```

### `setViewportPreset`
Activate one of the shared named viewport presets returned by `getViewportPresets`.

Supported on iPad, Android tablets, and macOS. Linux does not support named viewport presets yet.

```json
POST /v1/set-viewport-preset
{
  "presetId": "compact-base"
}

Response:
{
  "success": true,
  "activePresetId": "compact-base",
  "preset": {
    "id": "compact-base",
    "name": "Compact / Base",
    "inches": "6.1\" - 6.3\"",
    "pixels": "1170 x 2532 - 1206 x 2622"
  },
  "viewport": {"width": 393, "height": 852}
}
```

### `setOrientation`
Force the current browser orientation when the platform supports explicit orientation changes.

On macOS this does not rotate the native window. It only changes the staged viewport orientation when a named viewport preset is active. `full` mode and raw `custom` viewport mode return `INVALID_STATE` with an explanation instead of silently failing. `auto` is not supported on macOS staged presets.

macOS error reasons:
- `full-viewport`: a named preset is required before orientation can change
- `custom-viewport`: raw custom sizes have no orientation control
- `auto-unsupported`: staged macOS presets only accept explicit `portrait` or `landscape`

```json
POST /v1/set-orientation
{
  "orientation": "landscape"
}

Response:
{
  "success": true,
  "orientation": "landscape",
  "locked": "landscape",
  "activePresetId": "compact-base",
  "viewport": {"width": 852, "height": 393}
}
```

### `getOrientation`
Get the current browser orientation and lock state.

On macOS the reported orientation always matches the current hosted viewport dimensions. `locked` is only set when a named viewport preset is active; `full` and raw `custom` viewport modes return `null` because there is no separate lock state there.

```json
POST /v1/get-orientation

Response:
{
  "success": true,
  "orientation": "portrait",
  "locked": null
}
```

### `isElementObscured`
Check whether a specific element is currently obscured by the keyboard or out of the visible viewport. The LLM can use this to verify that form fields are accessible before trying to interact with them.

```json
POST /v1/is-element-obscured
{
  "selector": "#password-input"
}

Response:
{
  "success": true,
  "element": {
    "selector": "#password-input",
    "rect": {"x": 20, "y": 620, "width": 350, "height": 44}
  },
  "obscured": true,
  "reason": "keyboard",
  "keyboardOverlap": 128,
  "suggestion": "scroll up 128px or hide keyboard to reveal element"
}
```

---

## Page Evaluation

### `evaluate`
Evaluate JavaScript in the page and return the result. If the evaluation returns a Promise,
`/v1/evaluate` and the `kelpie_evaluate` MCP extension wait for it to settle.
A rejection returns an evaluation error with the rejection reason.

```json
POST /v1/evaluate
{
  "expression": "document.title"
}

Response:
{
  "success": true,
  "result": "Example Domain"
}
```

On iOS, Android and macOS, Promise evaluation has a 30-second safety limit.
When a page's Content Security Policy blocks JavaScript string compilation,
the WebKit and Android WebView renderers use their synchronous evaluator.
An asynchronous script on those pages can still change the page after the
request returns, so check the page state before retrying it.

---

### `get-links` (macOS and Linux Chromium)

Read up to 200 links with `href` and bounded text, preserving the local model's
existing link observation. Optional `tabId`/`windowId` target the owning WebKit
tab. Linux Chromium accepts a tab ID and optional generation without changing the selected tab. The shared `kelpie_get_links` extension
is read-only and remains admitted only by the local model profile, not the
narrower remote inference profile.

### Downloads (macOS)

A link or response that the site serves as a file is saved instead of shown:
`Content-Disposition: attachment`, a type the renderer cannot display (zip, dmg,
binary) or an `<a download>` link. Inline PDFs and images still render. The
navigation is cancelled, so the source tab keeps its current page. Files go to
the user's Downloads folder under the suggested name, numbered Finder-style when
the name is taken (`archive (1).zip`). Each download runs in the tab's renderer
(WebKit or Chromium), so it uses that tab's cookies, sign-ins and partition.

| HTTP method | MCP extension | Body |
| --- | --- | --- |
| `POST /v1/download` | `kelpie_download` | `url` (http/https), optional `tabId`/`windowId` |
| `POST /v1/get-downloads` | `kelpie_get_downloads` | optional `id` |

`download` returns at once with `{download: <record>}`. `get-downloads` returns
`{downloads: [<record>]}`, newest first, covering page-started and agent-started
downloads since the browser launched (at most 200 are kept). A record is:

```json
{
  "id": "6F1C…",
  "url": "https://example.com/archive.zip",
  "tabId": "A41E…",
  "origin": "page",
  "state": "complete",
  "filename": "archive.zip",
  "path": "/Users/me/Downloads/archive.zip",
  "mimeType": "application/zip",
  "bytesReceived": 10574958,
  "totalBytes": 10574958,
  "sha256": "9b1e…",
  "error": null,
  "startedAt": "2026-11-12T10:00:00Z",
  "finishedAt": "2026-11-12T10:00:03Z"
}
```

`origin` is `page` (a click or navigation) or `agent` (`download`). `state` is
`in-progress`, `complete` or `failed`. A download is `complete` only after the
file is on disk and its size and SHA-256 are measured. An HTTP error status fails
it with `error: "HTTP 403"`; an interrupted transfer fails with WebKit's reason.
A failed download removes its partial file and reports `path: null`. Retry by
calling `download` again. It creates a new record. Both WebKit and Chromium tabs
on macOS support page-initiated and agent-initiated (`download` / `get-downloads`)
downloads through the Downloads popup and MCP tools. The App Store build carries the sandbox
Downloads-folder entitlement.

macOS asks once before an app writes to the Downloads folder. Until the person
answers that prompt, the first download waits and the browser does not respond.
An embedding host can pass `downloadsDirectory:` to `KelpieBrowserSession` to
save downloads in a folder it may already write.

## Favourites tree (macOS, iOS and Android)

`bookmarksList` returns every node in sibling order, including folders. Each node adds `kind: "bookmark" | "folder"` and `parentId: UUID | null`; legacy flat entries are root bookmarks. Folder URLs are empty. `bookmarksAdd` accepts optional `parentId`.

| HTTP method | MCP tool | Body |
| --- | --- | --- |
| `POST /v1/bookmarks-create-folder` | `kelpie_bookmarks_create_folder` | `title`, optional `parentId` |
| `POST /v1/bookmarks-update` | `kelpie_bookmarks_update` | `id`, `title` and/or `url` |
| `POST /v1/bookmarks-move` | `kelpie_bookmarks_move` | `id`, required `parentId` (null for root), optional `beforeId` |

`beforeId` names a sibling in the destination folder; omit it or send null to append. Moves reject cycles, missing folders and stale sibling anchors. Updating a folder URL is invalid. Page URLs must be HTTP(S) with a host. These mutations return `{bookmarks: [...]}` from the acknowledged store. `bookmarksRemove` removes an entire folder subtree and rejects a concurrent change to those contents; `bookmarksClear` retains its `cleared: true` response field and also returns the remaining tree. Neither operation removes the underlying web pages. All existing device pairing and authorization rules apply.
