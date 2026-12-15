import Foundation

extension Notification.Name {
    /// Posted when the Chromium renderer finishes loading a document. Chromium has no
    /// cookie observer, so this is the signal that its store may have changed.
    static let kelpieChromiumDocumentLoaded = Notification.Name("kelpie.chromiumDocumentLoaded")
}

/// The live default cookie store: WebKit's default store while WebKit renders and
/// Chromium's global store while Chromium renders. Partitioned tabs never resolve here.
///
/// Every programmatic access goes through `exclusive`, one operation at a time, so a sync
/// write and its read-back, an agent's import and a renderer switch never interleave.
@MainActor
final class DefaultCookieStore {
    enum Engine: Equatable {
        case webkit
        case chromium
    }

    private(set) var engine: Engine
    private let exchange = EngineCookieExchange()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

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

    /// Records the engine the session starts with, before any cookie access.
    func adoptInitialEngine(_ initial: Engine) {
        engine = initial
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

    /// Runs `body` with sole access to the live store.
    func exclusive<T>(_ body: (CookieJar) async throws -> T) async rethrows -> T {
        while busy {
            await withCheckedContinuation { waiters.append($0) }
        }
        busy = true
        defer {
            busy = false
            if !waiters.isEmpty { waiters.removeFirst().resume() }
        }
        return try await body(jar)
    }

    /// Keep Chromium lazy until a tab actually needs it. Both tabs can keep
    /// changing cookies after that, even while the default engine stays put.
    func prepareForTab(_ target: RendererState.Engine) async {
        #if !KELPIE_WEBKIT_ONLY
        if target == .chromium { CEFRenderer.ensureCEFInitialized() }
        guard CEFGlobalCookies.isAvailable else { return }
        await exclusive { _ in await reconcileEngines() }
        #endif
    }

    func switchEngine(to target: Engine) async {
        await exclusive { _ in
            await reconcileEngines()
            engine = target
        }
    }

    private func reconcileEngines() async {
        #if !KELPIE_WEBKIT_ONLY
        do {
            try await exchange.reconcile(
                webKit: .webKit(KelpieWebsiteData.store.httpCookieStore),
                chromium: .chromium,
                primary: engine
            )
        } catch {
            NSLog("[DefaultCookieStore] Could not reconcile engine cookie stores")
        }
        #endif
    }
}

/// Compare each engine against its own last read, since they can normalise
/// attributes differently. Keep only process-local hashes between operations.
@MainActor
final class EngineCookieExchange {
    private typealias Index = [BrowserCookie.Key: BrowserCookie]
    private typealias Snapshot = [BrowserCookie.Key: Int]
    private var lastWebKit = Snapshot()
    private var lastChromium = Snapshot()
    private var initialized = false

    private func index(_ jar: CookieJar) async throws -> Index {
        let cookies = try await jar.all().filter { !$0.partitioned && $0.sameSite != nil }
        return Dictionary(cookies.map { ($0.key, $0) }, uniquingKeysWith: { _, last in last })
    }

    func reconcile(webKit: CookieJar, chromium: CookieJar, primary: DefaultCookieStore.Engine) async throws {
        let wk = try await index(webKit)
        let cef = try await index(chromium)
        let keys = Set(wk.keys).union(cef.keys)
        var toWebKit = Set<BrowserCookie.Key>()
        var toChromium = Set<BrowserCookie.Key>()
        for key in keys where wk[key] != cef[key] {
            // On first use, only import from the live default engine. An old
            // secondary store must never restore an earlier signed-out login.
            let wkChanged = wk[key]?.hashValue != lastWebKit[key] && (initialized || primary == .webkit)
            let cefChanged = cef[key]?.hashValue != lastChromium[key] && (initialized || primary == .chromium)
            if wkChanged && (!cefChanged || primary == .webkit) {
                toChromium.insert(key)
            } else if cefChanged {
                toWebKit.insert(key)
            }
        }

        try await apply(toWebKit, from: cef, into: webKit)
        try await apply(toChromium, from: wk, into: chromium)
        let afterWK = toWebKit.isEmpty ? wk : try await index(webKit)
        let afterCEF = toChromium.isEmpty ? cef : try await index(chromium)
        lastWebKit = afterWK.mapValues(\.hashValue)
        lastChromium = afterCEF.mapValues(\.hashValue)
        initialized = true
    }

    private func apply(_ keys: Set<BrowserCookie.Key>, from source: Index, into jar: CookieJar) async throws {
        guard !keys.isEmpty else { return }
        try await jar.delete(Array(keys.filter { source[$0] == nil }))
        let results = await jar.set(keys.compactMap { source[$0] })
        if results.contains(false) { NSLog("[DefaultCookieStore] Engine refused one or more cookie updates") }
    }
}
