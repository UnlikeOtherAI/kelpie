#if !KELPIE_WEBKIT_ONLY
@_implementationOnly import KelpieChromium
#endif
import Foundation
import WebKit

extension Notification.Name {
    /// Posted when the Chromium renderer finishes loading a document. Chromium has no
    /// cookie observer, so this is the signal that its store may have changed.
    static let kelpieChromiumDocumentLoaded = Notification.Name("kelpie.chromiumDocumentLoaded")
}

/// The one default cookie store ordinary tabs share, whichever engine draws them.
///
/// WebKit and Chromium each keep their own copy, and `EngineCookieExchange` keeps the two the
/// same: before a tab opens or changes engine, and within about a second of a page, an agent
/// or device sync changing a cookie in either. Partitioned tabs never resolve here.
///
/// Every programmatic access goes through one gate, one operation at a time, so a sync
/// write and its read-back, an agent's import and a renderer switch never interleave.
@MainActor
final class DefaultCookieStore {
    enum Engine: Equatable {
        case webkit
        case chromium

        var other: Self { self == .webkit ? .chromium : .webkit }
    }

    /// The running browser's store, for code that loads pages without a handler context.
    private(set) static weak var current: DefaultCookieStore?

    private(set) var engine: Engine
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    #if !KELPIE_WEBKIT_ONLY
    /// Chromium reports no cookie changes, so its store is read this often while a page of its is open.
    private static let chromiumPollInterval: Duration = .seconds(1)
    /// A page load changes many cookies in a row; they travel together.
    private static let settleDelay: Duration = .milliseconds(300)

    private lazy var exchange = EngineCookieExchange(folder: CEFBridge.storageDirectory(forPartition: nil))
    private var webKitChanges: WebKitCookieChanges?
    private var documentLoads: NSObjectProtocol?
    private var chromiumPoll: Task<Void, Never>?
    private var pendingSync: Task<Void, Never>?
    private var lastChromiumRead: Int?
    /// Set once the stores were compared in this run of the app. The first ordinary Chromium
    /// page waits for it, so a restored tab does not reach its site without its login.
    private(set) var isReadyForChromium = false
    #endif

    init(engine: Engine) {
        self.engine = engine
    }

    /// Deletes the file the retired shared cookie jar kept: a plaintext copy of every cookie
    /// that nothing reads any more.
    static func removeRetiredJar() {
        let jar = KelpieStorage.homeDirectory
            .appendingPathComponent(".kelpie/session/cookies.json", isDirectory: false)
        try? FileManager.default.removeItem(at: jar)
    }

    /// Records the engine the session starts with, before any cookie access, and starts
    /// carrying changes between the engines.
    func start(engine initial: Engine) {
        engine = initial
        Self.current = self
        #if !KELPIE_WEBKIT_ONLY
        webKitChanges = WebKitCookieChanges(store: KelpieWebsiteData.store.httpCookieStore) { [weak self] in
            self?.synchronizeSoon()
        }
        documentLoads = NotificationCenter.default.addObserver(
            forName: .kelpieChromiumDocumentLoaded, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.synchronizeSoon() }
        }
        chromiumPoll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.chromiumPollInterval)
                await self?.readChromiumChanges()
            }
        }
        // Versions without a ledger, or a crash after Chromium wrote cookies, left changes
        // only Chromium has. Merge once without waiting for a Chromium tab to open.
        if needsChromiumCatchUp {
            Task { await prepareForTab(.chromium) }
        }
        #endif
    }

    func stop() {
        if Self.current === self { Self.current = nil }
        #if !KELPIE_WEBKIT_ONLY
        webKitChanges?.stop()
        webKitChanges = nil
        if let documentLoads { NotificationCenter.default.removeObserver(documentLoads) }
        documentLoads = nil
        chromiumPoll?.cancel()
        pendingSync?.cancel()
        #endif
    }

    /// The store for the active engine.
    var jar: CookieJar {
        switch engine {
        case .webkit:
            return .webKit(KelpieWebsiteData.store.httpCookieStore)
        case .chromium:
            #if KELPIE_WEBKIT_ONLY
            preconditionFailure("Chromium is unavailable in this build")
            #else
            return .chromium
            #endif
        }
    }

    // MARK: - Access

    /// Runs `body` with sole access to the live store. Device sync uses this for every small
    /// step, so the other engine follows shortly afterwards rather than within the call.
    func exclusive<T>(_ body: (CookieJar) async throws -> T) async rethrows -> T {
        #if !KELPIE_WEBKIT_ONLY
        defer { if engine == .chromium { synchronizeSoon() } }
        #endif
        return try await alone {
            #if !KELPIE_WEBKIT_ONLY
            if engine == .chromium, !isReadyForChromium, CEFGlobalCookies.isAvailable {
                await reconcileEngines()
            }
            #endif
            return try await body(jar)
        }
    }

    /// Runs `body` on one engine's copy of the shared store, with both engines in step before
    /// it starts and after it returns.
    func synchronized<T>(_ jar: CookieJar, _ body: (CookieJar) async throws -> T) async rethrows -> T {
        try await alone {
            await reconcileEngines()
            let result = try await body(jar)
            await reconcileEngines()
            return result
        }
    }

    /// Brings both engines in step. Does nothing until Chromium has started.
    func synchronize() async {
        await alone { await reconcileEngines() }
    }

    /// Empties the shared store in both engines, so neither can give a cookie back.
    func deleteAll() async throws {
        #if !KELPIE_WEBKIT_ONLY
        if hasSavedChromiumCookies { CEFRenderer.ensureCEFInitialized() }
        #endif
        try await alone {
            let webKit = CookieJar.webKit(KelpieWebsiteData.store.httpCookieStore)
            try await webKit.deleteAll()
            #if !KELPIE_WEBKIT_ONLY
            guard CEFGlobalCookies.isAvailable else { return }
            try await CookieJar.chromium.deleteAll()
            await exchange.reset(webKit: webKit, chromium: .chromium)
            #endif
        }
    }

    /// Keep Chromium lazy until a tab actually needs it. Both tabs can keep
    /// changing cookies after that, even while the default engine stays put.
    func prepareForTab(_ target: RendererState.Engine) async {
        #if !KELPIE_WEBKIT_ONLY
        if target == .chromium || (!isReadyForChromium && needsChromiumCatchUp) {
            CEFRenderer.ensureCEFInitialized()
        }
        #endif
        await synchronize()
    }

    func switchEngine(to target: Engine) async {
        await alone {
            await reconcileEngines()
            engine = target
        }
    }

    private func alone<T>(_ body: () async throws -> T) async rethrows -> T {
        while busy {
            await withCheckedContinuation { waiters.append($0) }
        }
        busy = true
        defer {
            busy = false
            if !waiters.isEmpty { waiters.removeFirst().resume() }
        }
        return try await body()
    }

    // MARK: - Keeping the engines in step

    private func reconcileEngines() async {
        #if !KELPIE_WEBKIT_ONLY
        guard CEFGlobalCookies.isAvailable else { return }
        do {
            try await exchange.reconcile(
                webKit: .webKit(KelpieWebsiteData.store.httpCookieStore),
                chromium: .chromium,
                primary: engine
            )
        } catch {
            NSLog("[DefaultCookieStore] Could not reconcile engine cookie stores")
        }
        isReadyForChromium = true
        #endif
    }

    #if !KELPIE_WEBKIT_ONLY
    /// How well the two engines agree, as counts.
    var engineStatus: [String: Any] {
        let summary = exchange.summary
        return [
            "shared": summary.shared, "webkitOnly": summary.webKitOnly,
            "chromiumOnly": summary.chromiumOnly, "partitioned": summary.partitioned
        ]
    }

    private var hasSavedChromiumCookies: Bool {
        guard let root = CEFBridge.storageDirectory(forPartition: nil) else { return false }
        return FileManager.default.fileExists(atPath: root + "/Default")
    }

    private var needsChromiumCatchUp: Bool {
        guard hasSavedChromiumCookies else { return false }
        if !exchange.remembersEarlierRun { return true }
        guard let root = CEFBridge.storageDirectory(forPartition: nil) else { return false }
        let files = FileManager.default
        let ledgerDate = (try? files.attributesOfItem(atPath: root + "/" + EngineCookieLedger.fileName)[.modificationDate]) as? Date
        guard let ledgerDate else { return true }
        let cookieFiles = [root + "/Default/Cookies", root + "/Default/Network/Cookies"]
        return cookieFiles.contains { path in
            guard let modified = (try? files.attributesOfItem(atPath: path)[.modificationDate]) as? Date else { return false }
            return modified > ledgerDate
        }
    }

    func synchronizeSoon() {
        guard pendingSync == nil, CEFGlobalCookies.isAvailable else { return }
        pendingSync = Task { [weak self] in
            try? await Task.sleep(for: Self.settleDelay)
            guard !Task.isCancelled, let self else { return }
            self.pendingSync = nil
            await self.synchronize()
        }
    }

    private func readChromiumChanges() async {
        guard CEFRenderer.liveRendererCount > 0, !busy else { return }
        await alone {
            guard CEFRenderer.liveRendererCount > 0,
                  let cookies = try? await CEFGlobalCookies.all() else { return }
            let now = Set(cookies).hashValue
            guard now != lastChromiumRead else { return }
            lastChromiumRead = now
            await reconcileEngines()
        }
    }
    #endif
}

#if !KELPIE_WEBKIT_ONLY
/// Reports changes to a WebKit cookie store for as long as it lives.
@MainActor
private final class WebKitCookieChanges: NSObject, WKHTTPCookieStoreObserver {
    private let store: WKHTTPCookieStore
    private let handler: @MainActor () -> Void

    init(store: WKHTTPCookieStore, handler: @escaping @MainActor () -> Void) {
        self.store = store
        self.handler = handler
        super.init()
        store.add(self)
    }

    func stop() { store.remove(self) }

    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) { handler() }
}
#endif
