import AppKit
import Foundation
import SwiftUI

/// Tracks every open browser window and its per-window `TabStore` so HTTP
/// handlers can route `(windowId, tabId)` requests to the correct shell.
///
/// macOS Kelpie supports multiple top-level windows that share one HTTP server
/// but each owns an independent tab list. A single shared `TabStore` would
/// resolve `tabId=X` against the wrong window if X happens to exist in a
/// different window than the LLM intended. The registry fixes that by:
///
/// 1. Assigning every window a stable `windowId` (UUID) at construction time.
/// 2. Holding a weak reference to the `NSWindow` plus a strong reference to
///    the window's `TabStore` and its tab-mutation callbacks.
/// 3. Exposing lookups by `windowId`, by `tabId`, and a "current key window"
///    fallback for requests that do not specify a window.
@MainActor
final class WindowRegistry {
    static let shared = WindowRegistry()

    /// Mutation hooks the UI installs so HTTP handlers can drive the tab
    /// lifecycle without reaching directly into SwiftUI state. Each window
    /// owns its own callbacks because new-tab/switch-tab/close-tab must affect
    /// only the window the request targets.
    struct Callbacks {
        /// Opens a tab with the caller's name/partition/data-store choices. The
        /// spec is resolved before this runs so a bad partition never reaches
        /// the UI layer.
        var onNewTab: (TabSpec) -> Tab
        var onSwitchTab: (UUID) -> Void
        var onCloseTab: (UUID) -> Void
        var onWillLoad: () -> Void
    }

    final class Entry {
        let id: String
        weak var window: NSWindow?
        let tabStore: TabStore
        var callbacks: Callbacks?
        var ownsWindowChrome: Bool
        var isPopupWindow: Bool
        var ownedWindow: NSWindow? { ownsWindowChrome ? window : nil }

        init(
            id: String,
            window: NSWindow?,
            tabStore: TabStore,
            ownsWindowChrome: Bool,
            isPopupWindow: Bool = false
        ) {
            self.id = id
            self.window = window
            self.tabStore = tabStore
            self.ownsWindowChrome = ownsWindowChrome
            self.isPopupWindow = isPopupWindow
        }
    }

    private var entries: [String: Entry] = [:]
    private var registrationOrder: [String] = []

    private init() {}

    /// Register a window/tabStore pair. Returns the stable `windowId`. Safe to
    /// call repeatedly with the same id; subsequent calls refresh the weak
    /// window reference but preserve any installed callbacks.
    @discardableResult
    func register(
        id: String,
        window: NSWindow?,
        tabStore: TabStore,
        ownsWindowChrome: Bool = true,
        isPopupWindow: Bool = false
    ) -> String {
        if let existing = entries[id] {
            existing.window = window
            existing.ownsWindowChrome = ownsWindowChrome
            existing.isPopupWindow = isPopupWindow
            return id
        }
        entries[id] = Entry(
            id: id,
            window: window,
            tabStore: tabStore,
            ownsWindowChrome: ownsWindowChrome,
            isPopupWindow: isPopupWindow
        )
        registrationOrder.append(id)
        return id
    }

    /// Install or replace the mutation callbacks for a window.
    func installCallbacks(for id: String, callbacks: Callbacks) {
        entries[id]?.callbacks = callbacks
    }

    /// Remove a window from the registry. Called when the window closes.
    func unregister(id: String) {
        let entry = entries.removeValue(forKey: id)
        entry?.tabStore.tabs.forEach { $0.chatSession.close() }
        registrationOrder.removeAll { $0 == id }
    }

    /// Look up the entry for a specific window id.
    func entry(for windowId: String) -> Entry? {
        entries[windowId]
    }

    /// Look up the entry whose tab store currently contains `tabId`.
    /// Tab UUIDs are globally unique so this resolves a tab back to its window.
    func entry(containingTabId tabId: UUID) -> Entry? {
        for id in registrationOrder {
            guard let entry = entries[id] else { continue }
            if entry.tabStore.tabs.contains(where: { $0.id == tabId }) {
                return entry
            }
        }
        return nil
    }

    /// Entry to use when the request does not name a window. Prefers the key
    /// window, then the main window, then the most-recently-registered window.
    func defaultEntry() -> Entry? {
        if let key = NSApplication.shared.keyWindow,
           let entry = entries.values.first(where: { $0.window === key }) {
            return entry
        }
        if let main = NSApplication.shared.mainWindow,
           let entry = entries.values.first(where: { $0.window === main }) {
            return entry
        }
        for id in registrationOrder.reversed() {
            if let entry = entries[id], entry.window != nil {
                return entry
            }
        }
        return registrationOrder.last.flatMap { entries[$0] }
    }

    /// Resolves the non-popup host window that owns a pop-up window, if registered.
    func hostEntry(for entry: Entry) -> Entry? {
        guard entry.isPopupWindow else { return entry }
        if let hostStore = entry.tabStore.tabHost,
           let host = self.entry(hosting: hostStore),
           !host.isPopupWindow {
            return host
        }
        return nil
    }

    /// Non-popup browser window to target for operations such as `new-tab` when no
    /// `windowId` is supplied, even while a pop-up window is currently key.
    func defaultHostEntry() -> Entry? {
        if let current = defaultEntry() {
            if !current.isPopupWindow { return current }
            if let host = hostEntry(for: current) { return host }
        }
        if let main = NSApplication.shared.mainWindow,
           let entry = entries.values.first(where: { !$0.isPopupWindow && $0.window === main }) {
            return entry
        }
        for id in registrationOrder.reversed() {
            if let entry = entries[id], !entry.isPopupWindow, entry.window != nil {
                return entry
            }
        }
        for id in registrationOrder.reversed() {
            if let entry = entries[id], !entry.isPopupWindow {
                return entry
            }
        }
        return defaultEntry()
    }

    /// Resolve `(windowId?, tabId?)` to a registry entry, applying the same
    /// rules as the HTTP handlers:
    ///
    /// - Explicit `windowId`: must exist; otherwise `nil` (caller surfaces
    ///   `WINDOW_NOT_FOUND`).
    /// - Explicit `tabId` without `windowId`: locate the window that owns the
    ///   tab; fall back to the default window if no tab matches (caller will
    ///   surface `TAB_NOT_FOUND` after attempting tab resolution).
    /// - Neither specified: the default window.
    func resolveEntry(windowId: String?, tabId: String?) -> Entry? {
        if let windowId {
            return entries[windowId]
        }
        if let tabId, let uuid = UUID(uuidString: tabId),
           let entry = entry(containingTabId: uuid) {
            return entry
        }
        return defaultEntry()
    }

    /// Snapshot of every registered window, ordered by registration time
    /// (oldest first). Dead weak references are excluded.
    func allEntries() -> [Entry] {
        registrationOrder.compactMap { entries[$0] }.filter { $0.window != nil }
    }

    /// Every registered window, including one whose `NSWindow` has not been
    /// attached yet.
    ///
    /// `registerWindow()` installs an entry with `window: nil` and the real
    /// pointer only arrives later from `WindowRegistrationBridge`. Filtering on
    /// `window != nil` is right for listing windows to a caller, but wrong for
    /// tab bookkeeping: during that gap the window's tabs would be invisible,
    /// which would under-report a partition's tab count, skip its tabs during
    /// `delete-partition`, and let a blocked engine switch through.
    func allEntriesIncludingDetached() -> [Entry] {
        registrationOrder.compactMap { entries[$0] }
    }

    /// The window showing `tabStore`, attached or not.
    func entry(hosting tabStore: TabStore) -> Entry? {
        allEntriesIncludingDetached().first { $0.tabStore === tabStore }
    }

    func openPartitionNames() -> Set<String> {
        Set(allEntriesIncludingDetached().flatMap { $0.tabStore.tabs.compactMap(\.partition) })
    }
}

/// Keeps the registry attached to the current native window when a host reparents the browser.
struct WindowRegistrationBridge: NSViewRepresentable {
    let windowId: String
    let tabStore: TabStore
    let ownsWindowChrome: Bool

    func makeNSView(context: Context) -> NSView {
        let view = RegistrationView()
        configure(view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? RegistrationView else { return }
        configure(view)
    }

    private func configure(_ view: RegistrationView) {
        let id = windowId
        let store = tabStore
        let ownsWindow = ownsWindowChrome
        view.didMove = { [weak view] in
            guard !store.isClosed else { return }
            WindowRegistry.shared.register(id: id, window: view?.window, tabStore: store, ownsWindowChrome: ownsWindow)
            if ownsWindow {
                view?.observeWindowClose {
                    store.closeAll()
                    WindowRegistry.shared.unregister(id: id)
                }
            }
        }
        DispatchQueue.main.async { view.didMove?() }
    }
}

private final class RegistrationView: NSView {
    var didMove: (() -> Void)?
    private weak var observedWindow: NSWindow?
    private var closeObserver: NSObjectProtocol?

    deinit {
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
    }

    func observeWindowClose(_ close: @escaping @MainActor () -> Void) {
        guard window !== observedWindow else { return }
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        observedWindow = window
        closeObserver = window.map { window in
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                MainActor.assumeIsolated { close() }
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        didMove?()
    }
}
