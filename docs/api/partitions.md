# Kelpie API — Storage Partitions

Per-tab storage isolation: `get-partitions`, `delete-partition`, and the
`partition` / `persistent` fields on `new-tab`.

For protocol details, errors, and MCP tool names, see [README.md](README.md).
For the rest of the tab lifecycle, see [browser.md](browser.md).

---

## Partitions

A partition is an isolated cookie / localStorage / IndexedDB container. It
exists implicitly from the moment the first tab is created with that
`partition` string, and is destroyed by `delete-partition` (or, for
non-persistent partitions, when its last tab closes).

**Isolation, not parallelism.** N partitions give one device N independent
storage identities. They do **not** give N parallel command streams — handlers
still serialise on each platform's main thread, so an orchestrator drives each
partition in turn.

**Platform support:** macOS on the WebKit engine, and Windows and Linux on the Chromium
(CEF) engine, plus named persistent partitions on iOS 17+ and Android WebViews
with `MULTI_PROFILE`. macOS on the Chromium engine, older mobile runtimes, and
mobile `persistent:false` requests return `PARTITION_UNSUPPORTED` before a tab is
created. Ordinary tabs and native UOA/Google login share the default profile.

### Partition errors

| Code | HTTP | When |
|---|---|---|
| `INVALID_PARTITION` | 400 | The partition string fails the shared validator. |
| `PARTITION_UNSUPPORTED` | 501 | The platform or engine cannot honour partitions. |
| `PARTITION_DELETING` | 409 | `new-tab` named a partition that is mid-teardown. Retry. |
| `PARTITION_IN_USE` | 409 | The engine retained the store after its tabs closed. Desktop and Android retire its public id; iOS retains the mapping for retry. See platform details below. |
| `ENGINE_SWITCH_BLOCKED_BY_PARTITION` | 409 | `set-renderer` to `chromium` was called while partitioned tabs are open. |

`PARTITION_UNSUPPORTED` carries diagnostic context so a caller can recover
without guessing. A single error code with a `reason` discriminator:

```json
{
  "success": false,
  "error": {
    "code": "PARTITION_UNSUPPORTED",
    "message": "...",
    "reason": "chromium-engine",
    "activeEngine": "chromium",
    "hint": "switch to webkit via set-renderer"
  }
}
```

| `reason` | Platform | Recovery |
|---|---|---|
| `chromium-engine` | macOS running CEF | `set-renderer` with `{"engine": "webkit"}`, then retry. |
| `webview-multi-profile-missing` | Android | Update Android System WebView to M114 or later. |

Mobile errors explain unavailable OS/WebView support or the memory-only request
in `message`; the legacy `platform-single-tab` reason no longer describes iOS.

### `getPartitions`
List live partitions.

```json
POST /v1/get-partitions
{}

Response:
{
  "success": true,
  "partitions": [
    {"id": "sam.eng-lead", "tabCount": 2, "persistent": true},
    {"id": "morgan.product", "tabCount": 1, "persistent": false}
  ]
}
```

Omit `partition` to use the shared session. On macOS WebKit, a new name
defaults to `persistent: false`. Closing the last tab or window using a temporary
partition releases its store and clears its certificate exceptions. Reusing the
name starts a clean session. Use `persistent: true` when creating a saved profile.
Omitting the lifetime joins an open or previously saved profile, including ones
created before this change. A conflicting explicit lifetime returns `INVALID_PARAMS`.
Browser history remains separate from this storage lifetime.

Other platforms default to persistent storage. `get-tabs` reports the actual
lifetime of a named partition.

`tabCount` is rebuilt from the live tab list, never trusted from persisted
state. `sizeBytes` is best-effort and omitted when the engine cannot report it
cheaply — neither macOS WebKit nor Windows Chromium has a cheap size API, so
both always omit it.

Non-persistent partitions appear here with `persistent: false` for the lifetime
of their tabs.

Orphaned stores — an engine-level data store with no registry entry, which a
crash or a partial uninstall can leave behind — are surfaced under the
synthesised id `orphan:<uuid>` so an operator can clean them up with
`delete-partition`.

### `deletePartition`
Close every tab bound to a partition, then remove its data store.

```json
POST /v1/delete-partition
{"id": "sam.eng-lead"}

Response (partition existed):
{"success": true, "deleted": "sam.eng-lead", "tabsClosed": 2, "existed": true}

Response (unknown id — still a success):
{"success": true, "deleted": "sam.eng-lead", "tabsClosed": 0, "existed": false}
```

`deleted` always echoes the requested id. The call is idempotent: a second
delete for the same id returns `existed: false` without touching the engine.

The teardown sequence is: mark the partition `deleting`, close its tabs, await
the engine's storage removal, then drop the registry entry. While the flag is
set, a `new-tab` naming the same partition fails with `PARTITION_DELETING`
rather than binding to a store that is about to disappear. Once the delete
successfully returns, a retry creates a fresh store under a fresh engine handle.

### Windows and Linux (Chromium/CEF)

Windows and Linux map one partition onto one `CefRequestContext`. A persistent partition
gets `CefRequestContextSettings.cache_path = <profile>/cache/partition-<id>`;
a
non-persistent one is created with an empty `cache_path`, which is CEF's
in-memory context — the data never reaches the disk. A tab with no `partition`
is created with a null request context, which is the global store every
ordinary Chrome tab shares. Cookies, `localStorage`, IndexedDB, and the HTTP
cache all follow the context, so `get-cookies` / `set-cookie` and `evaluate`
are partition-scoped without any special casing.

**The store must be a direct child of `root_cache_path`.** CEF reads a
request-context `cache_path` as a Chromium profile directory immediately under
`CefSettings.root_cache_path`, and silently ignores any other path -- the
partition then falls back to memory and loses its data on exit, with no error
anywhere. Windows therefore pins `root_cache_path` to the Chromium cache
directory it already uses (`<profile>/cache`) and names each store
`partition-<id>` beside the `Default` profile, rather than the nested
`<profile>/partitions/<id>` the design sketch assumed. The prefix keeps a
partition id from colliding with Chromium's own directories, and leaving
`root_cache_path` on the cache directory means no existing profile's default
store moves.

**The first tab in a new persistent partition waits for its store.** Chromium
loads the profile asynchronously and refuses to create a browser in a context
that has not finished, so `new-tab` blocks until the store is ready, within the
request's `timeout`. Later tabs in the same partition return immediately. A
non-persistent partition has nothing to load.

**Session cookies are not persisted**, in a partition or in the default store —
that is Chromium's own behaviour, not a partition limitation. A login that must
survive a restart needs a cookie with an expiry; `localStorage` and IndexedDB
persist either way.

A sized pop-up (`window.open` with a width or height, such as a sign-in provider)
keeps CEF's own window and inherits the opener's context. Any other new window
with an http(s) address is cancelled and reopened as one of Kelpie's tabs, so the
opener's partition is copied onto the new tab explicitly — an isolated tab cannot
open its way out of its partition. A native pop-up's new windows use the
partition of the tab that opened the pop-up. If that tab is closing or its
partition is being deleted, nothing opens.

Each tab's `name` and `partition` are recorded in the Windows session snapshot
(`session.json`) and rebound on restore, so a persistent partition's logins
survive a restart. The snapshot parser is strict: a snapshot carrying a
partition string the shared validator would reject is discarded whole rather
than restored into the default store.

`delete-partition` marks the partition deleting, force-closes its tabs, waits
for CEF to report every `OnBeforeClose`, releases the context, and then removes
the directory. If Chromium still holds file handles, the directory is renamed
to `<profile>/cache/.kelpie-partition-trash/partition-<id>-<epoch>` and purged
on the next launch;
the call then returns `PARTITION_IN_USE` rather than a success that left the
data in place. The id is freed either way, and the response carries the honest
`tabsClosed` and `existed` values alongside the error.

Deleting the partition that owns every open tab leaves a fresh `about:blank`
tab in the default store, the same rule `close-tab` follows.

### iOS and Android

Named mobile partitions are persistent. The name maps to a durable UUID: an iOS
website-data-store identifier or a generation-specific Android WebView profile.
The first view receives that store before it loads any page. Popups continue in
the opener's view. Cookie endpoints use the selected view's store, including
HttpOnly cookies. The native account login always uses the default profile, even
when an isolated browser tab is active.

A versioned session snapshot stores each tab's partition and name. Restoring an
invalid or missing mapping skips that isolated tab; it never restores the URL in
the default profile. Legacy URL snapshots remain default tabs. The legacy snapshot
written for older app versions contains ordinary tabs only.

`persistent:false` is rejected on both mobile apps. Android's profile API does not
provide memory-only stores, and deleting a disk profile later would not honour
that guarantee. Desktop memory-only behavior is unchanged.

Android cannot physically delete a profile already loaded in the current process.
Deletion closes its tabs, durably retires its mapping, and attempts removal. If the
engine retains it, the response is `PARTITION_IN_USE`; `get-partitions` lists the
pending profile as `orphan:kelpie-<uuid>`. Deleting that orphan retries removal.
Startup retries pending purges before login or tab views load a profile. Reusing
the original public name creates a fresh UUID and cannot recover the retired
cookies. iOS removal errors retain the mapping for retry and report
`PARTITION_IN_USE`. Normal iOS view teardown gets one bounded retry before
that error. CLI and MCP deletion accept the orphan IDs returned by listing;
those IDs remain invalid for creating tabs.

### Cookie endpoints and partitioned tabs

On macOS, a renderer switch starts the incoming engine before copying cookies
between the WebKit default store and Chromium's global cookie store. If Chromium
cannot start, the switch returns `ENGINE_UNAVAILABLE` and WebKit stays active. Partitioned tabs
never take part in that copy. `get-cookies`, `set-cookie`, and `delete-cookies`
targeting a partitioned tab operate directly on that tab's own cookie store.

`get-cookies`, `set-cookies` and `copy-cookies` also take a `partition` target,
so an agent can read or fill a partition's store, or copy the default store's
cookies into it, without going through a tab. See [cookies.md](cookies.md).
Partitions never take part in peer-to-peer cookie sync.

The renderer-switch copy and the block below are macOS-specific. Windows and
Linux have a single engine, so neither applies there.

For the same reason, `set-renderer` to `chromium` is **rejected** with
`ENGINE_SWITCH_BLOCKED_BY_PARTITION` while any partitioned tab is open:
partitioned WebKit stores cannot be losslessly migrated into CEF's single
browser. Close or delete the partitions first. Switching back to `webkit` is
always allowed, so a session that restored partitioned tabs under Chromium can
still reach the engine those tabs need.

### `switchTab`
Switch the active tab by UUID.

```json
POST /v1/switch-tab
{"tabId": "6ba7b810-9dad-11d1-80b4-00c04fd430c8", "windowId": "<uuid>"}  // windowId optional

Response:
{
  "success": true,
  "tab": {"id": "6ba7b810-9dad-11d1-80b4-00c04fd430c8", "windowId": "<uuid>", "url": "https://example.com/about", "title": "About", "active": true},
  "windowId": "<uuid>"
}
```

### `closeTab`
Close a tab by UUID.

```json
POST /v1/close-tab
{"tabId": "6ba7b810-9dad-11d1-80b4-00c04fd430c8", "windowId": "<uuid>"}  // windowId optional

Response:
{
  "success": true,
  "closed": "6ba7b810-9dad-11d1-80b4-00c04fd430c8",
  "tabCount": 1,
  "windowId": "<uuid>"
}
```

If the last tab is closed, a new blank tab replaces it — `tabCount` will be `1`, not `0`.

Linux uses the same partition implementation under <profile>/cef-cache to preserve its existing profile location.
