# Linux native acceptance

Run on a Linux desktop with a built CEF app:

```sh
GDK_BACKEND=x11 DISPLAY=:2 node tests/linux/run-release-acceptance.mjs /absolute/path/kelpie-linux
```

On a build worker without a desktop session, give GTK and Chromium a session
bus as well as a virtual display. With Xvfb alone, the first page can time out
before the fixture receives its first request.

```sh
dbus-run-session -- xvfb-run -a node tests/linux/run-release-acceptance.mjs /absolute/path/kelpie-linux
```

The harness owns a temporary profile, checks restrictive permissions and profile
locking, exercises shared Windows/Linux HTTP and direct MCP acceptance, then
checks persistent/transient tab restoration and graceful readiness cleanup.
It does not alter the normal user profile. GTK input and visual checks still
require the desktop: verify typing, IME, tab focus, select popups, conditional
favorites, and active-only animated page colors.

Use the CLI alias lifecycle separately to verify its local stdio bridge.

## Compatibility mode

Give the test a standalone Chrome Headless Shell that supports `--accept-lang`.
It registers that executable as the HTTP handler in temporary XDG directories
for the test process and its children. Your desktop browser preference stays
unchanged. The test starts a loopback site and checks the user agent, language
and negotiated client hints on the wire. It also checks the page's JavaScript
values, isolation between tabs, MCP refresh, cache reuse and restoration.

```sh
KELPIE_LINUX_BINARY=/absolute/path/kelpie-linux \
KELPIE_COMPATIBILITY_BROWSER=/absolute/path/chrome-headless-shell \
  xvfb-run -a node --test tests/packaging/linux-compatibility.test.mjs
```

## Session recovery

Run `node tests/linux/session-restore-failure.mjs /absolute/path/kelpie-linux`
in the same desktop environment to verify failed isolated-store restoration.
It injects a file at a profile-directory path in its own temporary profiles,
checks that no restored page opens and the saved session stays unchanged, then
removes that injected fault and verifies recovery without rewriting the session.
