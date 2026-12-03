# Kelpie — Agent Guide

> Read CLAUDE.md and AGENTS.md before starting any work. Update both when policy changes.

The complete embeddable browser and thin standalone host boundary follow [core/README.md](core/README.md). Apple Store builds use `TUIST_KELPIE_WEBKIT_ONLY=true tuist generate` as documented there. Shared C++ lives in `core/native`; browser UI, tabs and behavior belong to the platform core, and embedded hosts supply only their UOA session. `pnpm check:embedding` checks that ownership boundary locally and in CI.

Direct Mac artifacts use the inside-out signer and notarization checks in [Mac releases](docs/macos-release.md); `pnpm check:macos-signing` checks the signing plan without credentials.

## Source of Truth

**Static docs — read these to understand the project:**
- Product brief: [docs/brief.md](docs/brief.md) — what, why, how, MVP scope
- System architecture: [docs/architecture.md](docs/architecture.md) — components, data flow, protocols
- Tech stack: [docs/tech-stack.md](docs/tech-stack.md) — platform choices, dependencies, repo structure
- Feature catalogue: [docs/functionality.md](docs/functionality.md) — description of every user-facing feature
- Shared browser core: [docs/api/browser-control.md](docs/api/browser-control.md); native HTTP/MCP and CLI forwarding share one persistent gateway with compact extension discovery; portable schemas and adapters live only in `packages/shared/src/browser-control`, and real headless conformance is a separate `test:browser` command.
- API reference: [docs/api/](docs/api/) — all HTTP/MCP methods (core, LLM-optimized, devtools, browser management)
- Android JNI/HTTP/MCP and inference: [docs/api/native-browser-gateway-android.md](docs/api/native-browser-gateway-android.md); builds need Node 20+ and pnpm alongside Java/SDK.
- CLI reference: [docs/cli.md](docs/cli.md) — commands, flags, group operations, LLM help system
- Persistent pairing and exact-socket token reuse: [docs/functionality.md](docs/functionality.md#pairing--authentication).
- Native UOA-backed outbound Nessie connectivity, document pins, and durable job results: [docs/nessie-connect.md](docs/nessie-connect.md).
- Windows/Linux outbound Nessie account connections and native verification: [docs/desktop-nessie-connect.md](docs/desktop-nessie-connect.md).
- UI documentation: [docs/ui/](docs/ui/) — browser app screens, settings panel, platform specifics
- Website: [docs/website.md](docs/website.md) — the static `site/` folder, store links and publishing to kelpie.rocks

**Evolving docs — created as needed when work begins (do not auto-load):**
- Design plans: `docs/plans/` (active) / `docs/done/` (completed)
- Feature specs: `docs/specs/`
- Task breakdowns: `docs/to-do/`

When controlling Kelpie over MCP, HTTP or CLI, pass your tab ID to each page command. Select a tab only when the person asks to see it. Use a page snapshot if a background screenshot is unavailable.

## Platform Parity (CRITICAL)

iOS and Android must be kept as absolute mirrors with full feature parity. Every feature, UI element, and behavior implemented on one platform must be implemented identically on the other in the same commit or PR.

Shared browser behavior must have equivalent user-visible outcomes on iOS, Android, macOS, Windows, and Linux. Check all five platforms in each browser-behavior PR and identify which need a change, which already match, and which are outside the scope of a platform-specific fix. Use the native API that preserves the shared behavior on each platform.

## Code Rules

- 500-line file limit — split along responsibility seams, not arbitrarily. Never trim comments or blank lines to fit.
- Documentation: 1,000-line limit — exceeding requires a dedicated folder with README.md linking sub-files.
- No persistent content scripts — interaction via native WebView APIs and CDP. Some iOS features use ephemeral bridge scripts (see architecture.md).
- All browser-CLI communication over HTTP/JSON with `/v1/` prefix.
- MCP tools use `kelpie_` prefix.
- mDNS service type: `_kelpie._tcp`.
- Default port: `8420`.
- Package manager: pnpm.
- CLI: TypeScript, native apps: Swift (iOS) / Kotlin (Android).
- npm scope: `@unlikeotherai/kelpie`.
- Company name: **UnlikeOtherAI** — no spaces, always one word.

## Agent Behavior Rules

### Root-Cause First (CRITICAL)

Do not patch around a failure before understanding the defect. Diagnose and document the root cause first; fix the broken invariant directly.

### Simplification First (CRITICAL)

Before patching, ask whether the right fix is to simplify. Every change must reduce or hold total system complexity — never increase it.

### No Keychain (CRITICAL)

Never use the macOS Keychain for storage. Use UserDefaults or file-based storage. CEF must use `--use-mock-keychain` to avoid Chromium Safe Storage prompts.

### No Manual Recovery (CRITICAL)

Never manually fix state to work around a bug. Fix the code so the system self-heals.

### Kill Stale Browser Instances (CRITICAL)

During debugging or verification, always terminate any existing Kelpie browser app instance that could block ports, AppReveal, or interaction testing before launching the build you intend to test. Do not work around stale processes by guessing which instance responded — ensure there is one known-good target.

### Documentation Alignment (CRITICAL)

Feature work is incomplete until docs are updated. When adding or changing API endpoints, CLI commands, or MCP tools, update the relevant docs in the same commit. Every user-facing feature must be described in [docs/functionality.md](docs/functionality.md) — update it when adding or changing features.

### macOS: SwiftUI Buttons in WebView Windows (CRITICAL)

Three distinct mechanisms can silently kill SwiftUI button clicks. All three have hit this codebase.

**1 — WebView first-responder steals mouseDown (the hardest to debug)**
Once WKWebView or CEF becomes first responder, macOS dispatches all subsequent `mouseDown` events through the AppKit responder chain starting at the WebView. SwiftUI `Button` views live in NSHostingView's gesture layer and lose the race — they never receive the event. `.contentShape(Rectangle())` does NOT fix this.

**Rule: Every toolbar/UI control in a window that contains a WebView MUST be an AppKit-backed `NSButton` subclass via NSViewRepresentable.** AppKit resolves these at the `hitTest` level before the responder chain runs, so WebView focus cannot block them. Follow the `AppKitToolbarButton` / `AppKitSegmentedStrip` pattern in `URLBarView.swift`. Never add a new SwiftUI `Button` to the URL bar or any chrome area adjacent to the renderer.

**2 — Full-window NSViewRepresentable overlays block SwiftUI gestures**
SwiftUI's gesture pipeline does not forward `mouseDown` through NSViewRepresentable views even when the underlying NSView returns `nil` from `hitTest`. A full-window overlay kills every SwiftUI control behind it.

**Rule:** Scope NSViewRepresentable overlays to the smallest possible area. `FloatingMenuView` is scoped to the renderer ZStack only — not the full window. Never use `.frame(maxWidth: .infinity, maxHeight: .infinity)` on an NSViewRepresentable that sits above SwiftUI buttons.

**3 — `.buttonStyle(.plain)` hit areas are label-only**
`.frame()`, `.padding()`, `.background()`, and `.contentShape()` on the Button wrapper do not expand the clickable area — only what is inside the `label:` closure counts.

**Rule:** Put all visual modifiers inside the `label:` closure and end with `.contentShape(Rectangle())`. The Button wrapper should only carry `.buttonStyle(.plain)`, `.disabled()`, and `.accessibilityIdentifier()`.

### Architecture and Quality

- Prefer single-responsibility functions. When touching a method that mixes responsibilities, split it before adding more logic.
- Include targeted tests for bug fixes and new logic.
- Keep work in small isolated commits and push promptly.

### What Belongs in the Repo (CRITICAL)

Only commit permanent, hand-authored files. If it can be regenerated, do not commit it.

**Never commit:** build output (`dist/`, `*.tsbuildinfo`), generated Xcode projects (`*.xcodeproj`, `*.xcworkspace` — use `tuist generate`), one-off scripts, backup files, temporary notes.

**Always commit:** source, config, AI config (`CLAUDE.md`, `AGENTS.md`), migrations, permanent docs.

## Verification

- **Generate Xcode projects first**: `tuist generate` (requires mise + tuist — see `.mise.toml`)
- CLI: `pnpm lint && pnpm build && pnpm test` must pass before committing
- iOS: `make lint-swift` must pass, then Xcode build succeeds, no warnings
- Android: `cd apps/android && ./gradlew build` succeeds (includes ktlint)
- macOS: `make lint-swift` must pass, then rebuild and launch the app to verify. Kill any stale instance first, then keep the new one running until the next build replaces it.

## Versioning

Each component owns its version in its own manifest — do not create a central version file:

| Component | Version location |
|-----------|-----------------|
| macOS app | `apps/macos/Kelpie/Info.plist` → `CFBundleShortVersionString` |
| iOS app   | `apps/ios/Project.swift` → `MARKETING_VERSION` build setting |
| Android   | `apps/android/app/build.gradle.kts` → `versionName` |
| Windows   | `apps/windows/CMakeLists.txt` → `project(kelpie_windows VERSION …)`, mirrored in `resources/kelpie.rc`, `core/windows/src/device_info_windows.h` and `core/windows/src/windows_runtime.cpp` |
| Linux     | `apps/linux/CMakeLists.txt` → `KELPIE_LINUX_VERSION` |
| CLI       | `packages/cli/package.json` → `version` |

- Published npm packages declare the canonical repository URL and package directory in their manifests; the release workflow verifies GitHub provenance during publication.
- Android release signing requires all four configured secrets and verified APK/AAB signatures, with no unsigned fallback; follow [Android release signing](docs/api/native-browser-gateway-android.md#release-signing).
- Bump only the component(s) being released — other components stay at their current version.
- GitHub releases use a date tag (`release/YYYY-MM-DD`). The tag description must list every component version included in that release.
- Every pushed fix, no matter how small, requires a full release/publish cycle. Do not push a fix without releasing it.
- The full cycle means: bump the affected component version, publish the affected artifact(s) including npm patch releases when the CLI/package changes, create the GitHub release, then install the published artifact locally and verify that installed release.
- After every release that includes the macOS app, install the latest build on this Mac: kill any running instance, replace `/Applications/Kelpie.app` with the freshly built bundle (`ditto <build-product> /Applications/Kelpie.app`), and relaunch from `/Applications`. The running app on this Mac must always match the latest release — a GitHub release alone does not update the installed app.

## Commits

- Small, focused commits — one concern per commit
- Push after each meaningful change

## Windows release ownership

- Windows desktop version is `project(kelpie_windows VERSION …)` in `apps/windows/CMakeLists.txt`; keep `resources/kelpie.rc`, `core/windows/src/device_info_windows.h` and `core/windows/src/windows_runtime.cpp`
  in step with it.
- Build/package through the Windows CEF bootstrap path; a release must retain the sandbox and
  include matching CEF runtime assets.
- Verify direct `/mcp`, `kelpie --browser <alias> mcp`, native tabs/navigation/autocomplete, and
  readiness cleanup before publishing.

Native browser gateway bindings and reproducible generated contract builds follow [docs/api/native-browser-gateway.md](docs/api/native-browser-gateway.md).

Windows release CI retains unsigned candidates; sign and launch the complete CEF package before publication using [Windows releases](docs/windows-release.md).

Build Apple apps from their generated `.xcworkspace` so Xcode includes the separate browser library; see [embedding](core/README.md).

Apple containing-app SDK packaging uses `scripts/build-apple-sdk.sh`; see
[embedding verification](docs/embedding-verification.md#apple-consumer-modules).

Direct macOS library tests use `scripts/test-macos-library.sh` with its explicit
environment allowlist; see [embedding verification](docs/embedding-verification.md).
