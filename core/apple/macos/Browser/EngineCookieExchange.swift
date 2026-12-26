import Foundation

/// Keeps WebKit's and Chromium's copies of one cookie store the same.
///
/// Each run compares both engines with what they held after the previous run. A cookie one
/// engine changed is copied to the other; a cookie one engine lost is deleted in the other.
/// `EngineCookieLedger` carries that memory across restarts, so a login signed out in one
/// engine is never brought back by the other's older copy. Cookies the ledger does not know
/// are merged: whichever engine has one gives it to the other.
@MainActor
final class EngineCookieExchange {
    typealias Engine = DefaultCookieStore.Engine
    private typealias Key = BrowserCookie.Key
    private typealias Index = [BrowserCookie.Key: BrowserCookie]

    /// How well the engines agreed after the last run.
    struct Summary: Equatable {
        var shared = 0
        /// Cookies only one engine holds because the other would not keep them.
        var webKitOnly = 0
        var chromiumOnly = 0
        /// Partitioned (CHIPS) cookies either engine holds; these are never copied.
        var partitioned = 0
    }

    /// Chromium drops a site's least used cookies above 180 and any site's above 3,300, down
    /// to 150 and 3,000. A cookie it lost at those sizes was not a sign-out.
    private static let chromiumSiteLimit = 150
    private static let chromiumTotalLimit = 3_000
    private static let saveDelay: Duration = .milliseconds(1500)

    private let url: URL?
    private var ledger: EngineCookieLedger
    private var saveTask: Task<Void, Never>?
    /// Whether an earlier run of the app left its ledger; without one the first run merges.
    let remembersEarlierRun: Bool
    private(set) var summary = Summary()

    /// - Parameter folder: the Chromium store's folder, where the ledger is kept; nil for stores
    ///   that end with the process.
    init(folder: String? = nil) {
        let url = folder.map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(EngineCookieLedger.fileName) }
        self.url = url
        let saved = url.flatMap(EngineCookieLedger.init(contentsOf:))
        ledger = saved ?? EngineCookieLedger()
        remembersEarlierRun = saved != nil
    }

    // MARK: - Reconciling

    /// - Parameter primary: the engine whose value stands when both changed the same cookie.
    func reconcile(webKit: CookieJar, chromium: CookieJar, primary: Engine) async throws {
        let held = (webKit: try await webKit.all(), chromium: try await chromium.all())
        let wk = index(held.webKit)
        let cef = index(held.chromium)
        let plan = targets(webKit: wk, chromium: cef, primary: primary)
        let toWebKit = plan.filter { $0.value == .webkit }.map(\.key)
        let toChromium = plan.filter { $0.value == .chromium }.map(\.key)
        let wroteWebKit = try await write(toWebKit, from: cef, over: wk, into: webKit)
        let wroteChromium = try await write(toChromium, from: wk, over: cef, into: chromium)

        var entries: [Data: EngineCookieLedger.Entry] = [:]
        for key in Set(wk.keys).union(cef.keys) {
            let id = ledger.id(key)
            switch plan[key] {
            case nil: entries[id] = ledger.entry(webKit: wk[key], chromium: cef[key])
            case .webkit: entries[id] = outcome(key, in: .webkit, source: cef[key], before: wk[key], wrote: wroteWebKit)
            case .chromium: entries[id] = outcome(key, in: .chromium, source: wk[key], before: cef[key], wrote: wroteChromium)
            }
        }
        let webKitOnly = entries.values.filter { $0.chromium == nil }.count
        let chromiumOnly = entries.values.filter { $0.webKit == nil }.count
        summary = Summary(
            shared: entries.count - webKitOnly - chromiumOnly,
            webKitOnly: webKitOnly,
            chromiumOnly: chromiumOnly,
            partitioned: (held.webKit + held.chromium).filter(\.partitioned).count
        )
        guard entries != ledger.entries else { return }
        ledger.entries = entries
        scheduleSave(webKit: webKit, chromium: chromium)
    }

    /// The live cookies an engine can share, by key.
    private func index(_ cookies: [BrowserCookie]) -> Index {
        let now = Date()
        let live = cookies.filter { !$0.partitioned && ($0.expires ?? .distantFuture) > now }
        return Dictionary(live.map { ($0.key, $0) }, uniquingKeysWith: { _, last in last })
    }

    // MARK: - Deciding

    /// The engine each cookie has to be written to; cookies already in step are left out.
    private func targets(webKit wk: Index, chromium cef: Index, primary: Engine) -> [Key: Engine] {
        let wipedWebKit = wipedKinds(.webkit, now: wk, other: cef)
        let wipedChromium = wipedKinds(.chromium, now: cef, other: wk)
        let wkSites = Dictionary(grouping: wk.values, by: \.site).mapValues(\.count)
        let cefSites = Dictionary(grouping: cef.values, by: \.site).mapValues(\.count)
        let now = Date()
        var plan: [Key: Engine] = [:]
        for key in Set(wk.keys).union(cef.keys) {
            guard let site = (wk[key] ?? cef[key])?.site, wk[key] != cef[key] else { continue }
            var known = ledger.entries[ledger.id(key)]
            if let kind = known?.isSession, wipedWebKit.contains(kind) || wipedChromium.contains(kind) { known = nil }
            guard let known else {
                // A login is many cookies. Where both engines have some, the one with more of
                // the site's cookies is the signed-in one, and mixing the two would break it.
                let more = (wkSites[site] ?? 0) - (cefSites[site] ?? 0)
                let winner: Engine = more == 0 ? primary : (more > 0 ? .webkit : .chromium)
                plan[key] = wk[key] == nil ? .webkit : (cef[key] == nil ? .chromium : winner.other)
                continue
            }
            let wkChanged = wk[key].map(ledger.digest) != known.webKit
            let cefChanged = cef[key].map(ledger.digest) != known.chromium
            switch (wkChanged, cefChanged) {
            case (false, false): continue
            case (true, false): plan[key] = .chromium
            case (false, true):
                let full = (cefSites[site] ?? 0) >= Self.chromiumSiteLimit || cef.count >= Self.chromiumTotalLimit
                if cef[key] == nil && full { continue }
                plan[key] = .webkit
            case (true, true):
                // Signed out in one engine while the other refreshed the login: the sign-out
                // stands, unless the missing cookie had simply run out.
                let missing: Engine? = wk[key] == nil ? .webkit : (cef[key] == nil ? .chromium : nil)
                let winner = missing.map { known.hasExpired(at: now) ? $0.other : $0 } ?? primary
                plan[key] = winner.other
            }
        }
        return plan
    }

    /// The kinds of cookie (true: session, false: lasting) of which `engine` lost nearly
    /// everything it held across several sites. No sign-out does that: its storage was wiped,
    /// and it is filled again instead of emptying the other engine too.
    private func wipedKinds(_ engine: Engine, now index: Index, other: Index) -> Set<Bool> {
        let now = Date()
        var intactCount: [Bool: Int] = [:]
        var lostCount: [Bool: Int] = [:]
        var lostSites: [Bool: Set<String>] = [:]
        for (key, cookie) in other {
            guard let known = ledger.entries[ledger.id(key)], let held = known[engine], !known.hasExpired(at: now) else { continue }
            guard let current = index[key] else {
                lostSites[known.isSession, default: []].insert(cookie.site)
                lostCount[known.isSession, default: 0] += 1
                continue
            }
            if ledger.digest(current) == held { intactCount[known.isSession, default: 0] += 1 }
        }
        return Set(lostSites.compactMap { kind, sites in
            let intact = intactCount[kind] ?? 0
            let lost = lostCount[kind] ?? 0
            return sites.count >= 3 && (intact == 0 || lost > intact * 3) ? kind : nil
        })
    }

    // MARK: - Writing

    private struct Written {
        var index: Index = [:]
        var accepted = Set<BrowserCookie.Key>()
    }

    /// Makes `jar` hold what `source` holds for these keys and reads the store back.
    private func write(_ keys: [Key], from source: Index, over target: Index, into jar: CookieJar) async throws -> Written {
        guard !keys.isEmpty else { return Written() }
        // Chromium never lets a cookie without Secure replace one that has it.
        try await jar.delete(keys.filter { source[$0] == nil || (target[$0]?.secure == true && source[$0]?.secure == false) })
        let updates = keys.compactMap { source[$0] }
        let results = await jar.set(updates)
        let accepted = Set(zip(updates, results).filter(\.1).map(\.0.key))
        // An engine that refuses the new value must not keep running on the old one.
        let stale = updates.map(\.key).filter { !accepted.contains($0) && target[$0] != nil }
        try await jar.delete(stale)
        return Written(index: index(try await jar.all()), accepted: accepted)
    }

    /// What to remember about a cookie after writing it to `engine`; nil forgets it.
    private func outcome(
        _ key: Key,
        in engine: Engine,
        source: BrowserCookie?,
        before: BrowserCookie?,
        wrote: Written
    ) -> EngineCookieLedger.Entry? {
        let stored = wrote.index[key]
        guard let source else {
            // Still there unchanged: the delete did not take, so the next run tries again.
            return stored != nil && stored == before ? ledger.entries[ledger.id(key)] : nil
        }
        // If the engine accepted the write and a page already changed the cookie afterwards,
        // remembering the written value makes the next run pick up that page's change. If the
        // engine refused the write, keep what it actually holds so a stale copy cannot clobber `source`.
        let held = wrote.accepted.contains(key) ? stored.map { $0.value == source.value ? $0 : source } : stored
        return engine == .webkit
            ? ledger.entry(webKit: held, chromium: source)
            : ledger.entry(webKit: source, chromium: held)
    }

    // MARK: - Saving

    /// Forgets every cookie, after both stores were emptied on purpose.
    func reset(webKit: CookieJar, chromium: CookieJar) async {
        saveTask?.cancel()
        await saveTask?.value
        saveTask = nil
        ledger.entries = [:]
        summary = Summary()
        await save(ledger, webKit: webKit, chromium: chromium)
    }

    private func scheduleSave(webKit: CookieJar, chromium: CookieJar) {
        guard url != nil, saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: Self.saveDelay)
            guard !Task.isCancelled, let self else { return }
            let pending = self.ledger
            await self.save(pending, webKit: webKit, chromium: chromium)
            guard !Task.isCancelled else { return }
            self.saveTask = nil
            if self.ledger.entries != pending.entries { self.scheduleSave(webKit: webKit, chromium: chromium) }
        }
    }

    /// Both engines put their cookies on disk first. A ledger ahead of a store would, after a
    /// crash, read the cookies that store had not saved yet as sign-outs.
    private func save(_ ledger: EngineCookieLedger, webKit: CookieJar, chromium: CookieJar) async {
        guard let url, await webKit.flush(), await chromium.flush() else { return }
        await Task.detached(priority: .utility) {
            do { try ledger.write(to: url) } catch { NSLog("[EngineCookieExchange] Could not save the engine cookie ledger") }
        }.value
    }

    /// Saves now instead of after the usual delay.
    func saveNow(webKit: CookieJar, chromium: CookieJar) async {
        await save(ledger, webKit: webKit, chromium: chromium)
    }
}
