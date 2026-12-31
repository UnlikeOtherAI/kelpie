# Kelpie Browser — Mobile UI Specification

## Screen Inventory

| Screen | Description | Platform |
|---|---|---|
| **Browser** | Main screen — URL bar, WebView, status bar | iOS + Android |
| **Settings Panel** | Slide-in panel from right — device info, connection details | iOS + Android |

---

## Browser Screen (Main)

The iOS and Android shells use a persistent top tab strip on tablets and a
collapsing bottom address toolbar on phones and tablets. The tab overview opens
through Tabs in More, and on phones through an upward address drag too. A phone
shows two cards across. A tablet shows as many as fit, each at least 220
points/dp wide. A card's picture has the shape of the page area it was taken
from, between 0.7 and 2 times as wide as it is tall, so a wide page is not cut
down to a tall card. Tabs
can be selected, closed with their close button, or dismissed horizontally.
Previews stay in memory, with a maximum of 12; restored pages use a title/domain
placeholder until viewed.

The toolbar has 44-point/dp controls and a capsule address field. Its expanded
height is 62 points/dp, collapsing to a 34-point/dp domain lane after deliberate
finger scrolling. Programmatic scrolling does not change chrome geometry. The
bar stays above system navigation and the keyboard, and expands on tab changes.
During navigation, the address capsule shows a three-point/dp blue outline
that grows from its left edge along both sides and fades when loading ends.
Android retains history autocomplete and reload/stop in the address field.
Tablet address fields are centered and capped at 620 points/dp. Account, Share,
Bookmarks and More remain directly accessible beside them; phones put Share and
Bookmarks in More to preserve typing space. A signed-out account button starts
Login/register immediately in the system browser, with an isolated hosted-page
fallback on Android when no browser is available.

Tablet tabs remain visible with one tab and in narrow windows. The plus button
sits at the far left. Each tab can close; closing the last creates a replacement.
The strip and inactive tabs stay neutral grey. Only the selected tab takes the
visible page-edge colour, with an animated transition and a 10% inverse hairline.
Android samples the rendered hardware surface with PixelCopy; iOS uses WebKit
snapshots. Neither needs a persistent page script. System reduced-animation
preferences are respected.

More contains Tabs, New tab, Bookmarks, Share, History, external-browser page
sign-in, AI, inspectors, tablet viewport presets, Settings, and Welcome. The
floating fan menu is no longer used. Connection and pairing details remain in
Settings.

### WebView (Center)

- Takes all remaining space above the bottom toolbar
- Standard web content rendering
- No custom overlays, no injected UI elements
- Handles all gestures normally (scroll, pinch zoom, tap)

---

## Settings Panel

Slides in from the right edge when the settings icon is tapped. Covers approximately 80% of the screen width on phones, 40% on tablets.

Under **This tab**, turn on [compatibility mode](../api/compatibility.md) to
use the default browser's user agent. On first use, a local page opens in that
browser. Return to Kelpie and reload or navigate. **Refresh browser identity**
repeats the capture for this tab. Turn the switch off to restore its original
user agent. Other tabs retain their own settings.

### Layout

```
┌──────────────────────────────────────────┐
│                          ┌──────────────┐│
│                          │  Settings    ││
│                          │              ││
│   (dimmed                │  Device      ││
│    WebView)              │  ──────────  ││
│                          │  Name: My iP ││
│                          │  Model: iPho ││
│                          │  Platform: i ││
│                          │  OS: 17.4    ││
│                          │  App: 1.0.0  ││
│                          │              ││
│                          │  Connection  ││
│                          │  ──────────  ││
│                          │  IP: 192.168 ││
│                          │  Port: 8420  ││
│                          │  mDNS: ● Act ││
│                          │  MCP: ● Acti ││
│                          │              ││
│                          │  Connect     ││
│                          │  ──────────  ││
│                          │  HTTP:       ││
│                          │  http://192. ││
│                          │  MCP:        ││
│                          │  http://192. ││
│                          │              ││
│                          │  [QR Code]   ││
│                          │              ││
│                          │  Settings    ││
│                          │  ──────────  ││
│                          │  Port: [8420]││
│                          │  Name: [My i]││
│                          └──────────────┘│
└──────────────────────────────────────────┘
```

### Sections

**Device Info**
- Device name (user-configurable)
- Model (e.g., "iPhone 15 Pro", "Pixel 8")
- Platform (iOS / Android)
- OS version
- App version
- Viewport resolution
- Device pixel ratio

**Connection Status**
- IP address
- Port number
- mDNS status (active/inactive) with service name
- MCP server status (active/inactive)
- HTTP server status (active/inactive)

**How to Connect**
- HTTP base URL (copyable): `http://192.168.1.42:8420/v1/`
- MCP endpoint (copyable): `http://192.168.1.42:8420/mcp`
- QR code encoding the HTTP base URL (for quick scanning)
- CLI discovery command: `kelpie discover`

**Settings**
- Port number (editable, requires restart)
- Device name (editable)

**OpenAI-compatible endpoints** (iOS)
- Explanation, above the list, that `localhost`, `127.0.0.1` and `[::1]` mean the iPhone or iPad running Kelpie — not the person's computer — and that a server on a computer must be entered by its LAN or `.local` address and listen on the network
- One row per saved endpoint: name, normalised base URL, selected model, an `In use` marker for the active endpoint, and a health badge (`ready` green; `busy`, `loading`, `no model`, `model missing` orange; `unreachable`, `auth failed` red; `unknown` grey — results older than 90 s read as `unknown`)
- `Add Endpoint` and tapping a row open the endpoint sheet:
  - **Endpoint**: Name, Base URL (the loopback explanation repeats under the field when the URL is a loopback address), optional API key `SecureField` that shows `Saved` when a key is stored, and `Clear Key` to remove it on the next save
  - **Model**: Model ID text field plus a menu of the models discovered from the server (IDs shown exactly as listed)
  - **Capabilities**: context window (tokens), Vision and Tool calling as `Unknown` / `Yes` / `No` overrides; the footer shows the values in effect and their source (`server`, `user`, `test`)
  - **Actions** (saved endpoints only): health badge, `Refresh Models`, `Test` (discovery, a short generation and a tool-calling probe), `Use` (selects the endpoint and model as the active AI backend after a live check), `Remove` (with confirmation; also deletes the stored key and stops using the endpoint if it was active); the last result is shown under the actions
- `Save` stores the configuration only and never connects; only Refresh Models, Test and Use contact the server
- Accessibility identifiers use the `settings.ai.openai.*` prefix (`add`, `row.<name>`, `name`, `baseURL`, `apiKey`, `clearKey`, `model`, `modelPicker`, `contextWindow`, `vision`, `toolCalling`, `save`, `close`, `refreshModels`, `test`, `use`, `remove`, `status`, `health`, `loopbackNote`, `urlLoopbackNote`)

**Help**
- Show Welcome Screen
- Open Kelpie Website
- Open GitHub Repository
- Open UnlikeOtherAI

### Interactions

- **Open**: Tap settings gear icon — panel slides in from right
- **Close**: Tap dimmed area outside panel, or swipe right on panel
- **Copy URLs**: Tap any URL to copy to clipboard
- **QR Code**: Always visible, updates if port changes
- **Help / Welcome**: `Show Welcome Screen` reopens the welcome card even if automatic launch presentation was disabled earlier
- **iPad App Menu**: The same welcome and support links are also available directly under the app menu's `Settings` item
- **iPad View Menu**: `Full Width` and the currently fitting staged phone, tablet, and laptop viewport presets are available directly in the `View` menu

---

## Tablet Adaptations

On iPads and Android tablets:

- Status bar text can be larger
- Settings panel is narrower (40% width) since there's more space
- WebView remains the dominant element
- No split-view or multi-window support (keep it simple)
- Back and forward controls use full 44-point button targets instead of icon-only tap slivers.

On iPad specifically:

- The first-launch welcome card should cap its width to a modal-like width instead of expanding across the whole tablet.
- The whole "Don't show this again" row toggles the preference, not only the switch. `Get Started` uses a deeper Kelpie blue (`#266ED6`) so its white title stays legible; the same colour marks the switch's on state on iOS, Android and macOS.
- The settings help section can reopen the welcome card even when automatic launch presentation was previously disabled.
- The app menu also exposes `Show Welcome Screen`, `Open Kelpie Website`, `Open GitHub Repository`, and `Open UnlikeOtherAI` directly under `Settings`.
- The `View` menu lists `Full Width` plus every staged phone, tablet, and laptop viewport preset that currently fits the tablet geometry.
- At 600 points or dp and above on tablets, the icon-only 3D inspector sits immediately left of More on the expanded bottom toolbar. The account control also stays on the toolbar.
- On phones and narrower tablet windows, the More menu holds the account control and a labeled `3D inspector` row directly above `Network inspector`. The account entry shows the signed-in user's profile or offers login and registration.
- More → Viewport opens the fitting device-class presets.
- The Viewport submenu uses the shared fitting preset list, sorted by screen size, with labels such as `6.1" Compact`, `11" iPad Pro`, and `13" Laptop`.
- When a preset is enabled, the browser renders inside a centered phone-sized stage instead of taking the full tablet width.
- The staged viewport follows tablet orientation: portrait tablet -> phone portrait frame, landscape tablet -> phone landscape frame.
- The staged viewport shows a persistent black close button with a white border above and to the left of the browser frame, so the smaller viewport can always be dismissed directly without sharing the browser edge.
- A centered pill sits above the staged viewport with clear spacing and shows the simulated inches band and pixel range for the active preset.
- While the 3D DOM inspector is active, iPad shows a native bottom control strip with rotate mode (`hand`), scroll mode (`vertical arrows`), zoom in, zoom out, reset, and exit buttons.
- In rotate mode, one-finger drag rotates the 3D scene; in scroll mode, one-finger vertical drag scrolls the underlying page without leaving 3D.
- Pinch still zooms the 3D camera on iPad in either mode.
- Android tablets mirror the same staged viewport picker, colors, close button, summary pill, and larger navigation targets.
- Android mirrors the same settings help actions and welcome-screen trigger behavior as iPad.
- Android mirrors the same AI entry points, 3D inspector toolbar placement, and native 3D control strip behavior as iPad.

---

## Platform-Specific Notes

### iOS (SwiftUI)
- Use `NavigationStack` for settings presentation, or a custom sheet
- `WKWebView` wrapped in `UIViewRepresentable`
- Status bar uses SF Symbols for indicators
- Settings panel via `.sheet` or custom slide-over

### Android (Jetpack Compose)
- Use `ModalNavigationDrawer` (end-aligned) for settings panel
- `AndroidView` wrapping `WebView`
- Material 3 icons for indicators
- Bottom bar as a custom `BottomAppBar` or simple `Row`

---

## Theme

- iOS uses native light/dark materials and page-adaptive iPad tabs.
- A switch between light and dark changes the colours in place on both platforms: the page, the
  open panel and anything being typed stay as they were.
- System font throughout
- Minimal color: mostly neutral with green/red status indicators
- No branding in the browser chrome — the app icon and name handle branding

The iOS address capsule retains one view identity during collapse: its width,
height and center animate into the compact position while the surrounding
controls and toolbar material fade away. The unfocused address stays centered
on the domain; focusing it reveals the complete editable URL. Tapping the
compact capsule reverses the same geometry animation.

On iPad only the active tab inherits the page color and foreground contrast.
Inactive tabs, the add button and the strip behind them retain native neutral
greys. The bottom toolbar follows UIKit's docked keyboard guide; floating and
undocked keyboards leave it at the bottom of the browser window. Without a docked
keyboard the toolbar sinks into the home-indicator safe area, keeping 11 points
clear above the screen edge, and page content clearance shrinks by the same amount.

## Panels

History, the network inspector, Settings, Paired Clients, AI and the More menu
open as panels over the browser. iOS and Android give them the same parts in
the same places.

- Every panel has a title. The panel's own action (Clear in History and the
  network inspector, add in Favourites) and Done sit in the header: on iOS the
  action is leading and Done trailing in the navigation bar; on Android the
  title is leading and the action, then Done, trailing in one row.
- Content shares one horizontal gutter with the header: 20 dp on Android, the
  system list inset on iOS.
- On Android a panel's surface reaches the bottom edge of the display behind
  the navigation bar while its content stays above it, and the dimming behind a
  panel covers the status bar. History, the network inspector, Settings and
  Paired Clients open at full height and keep that height while their list is
  filtered or cleared.
- The Android status bar area takes the page colour and the navigation bar area
  takes the toolbar colour, each with icons that stay readable on it.
- History lists the newest visit first with its title, address and visit time,
  and keeps address sync at the bottom edge.
- The network inspector lists requests and pushes the selected request onto
  its own navigation, with Back to the list (see
  [Network Inspector](../functionality.md#network-inspector)).

## Favourites

The bookmarks entry opens Favourites as a full-screen tree on narrow windows and a left drawer at 600 points/dp or wider. iOS and Android mirror the same actions and hierarchy. Expand folders, drag the handle to reorder/nest (row edges insert before/after; the middle of a folder nests), or use Move to choose a folder and sibling position. Top Level is an explicit root drop target. Edit changes the name and page URL. New Folder and Add Current Page are available globally and inside folders. Remove confirms folder contents; Undo Remove restores the removed subtree. Sync errors remain on this surface. A phone closes the screen when opening a page; a tablet leaves the drawer open.

## Screen tour

`apps/ios/UITests/ScreenTourUITests.swift` opens every screen and panel on the
simulator it runs on and attaches a numbered screenshot of each to the test
result: the page, the collapsed bar, address editing, More, the tab overview,
Favourites, History, the network inspector and one request, AI, the welcome
card, every Settings page and Paired Clients, then dark mode, landscape on a
phone and the start page. Run `KelpieUITests/ScreenTourUITests` on an iPhone
and an iPad simulator to review the layout of the whole app, and export the
pictures with `xcrun xcresulttool export attachments`. The tour loads its own
page unless `TEST_RUNNER_KELPIE_TOUR_URL` names another. Android has no
equivalent yet.
