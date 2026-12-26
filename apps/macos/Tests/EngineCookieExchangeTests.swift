import WebKit
import XCTest
@testable import KelpieBrowser

/// The merge that keeps WebKit's and Chromium's default stores the same. Two private WebKit
/// stores stand in for the engines; every cookie is synthetic.
@MainActor
final class EngineCookieExchangeTests: XCTestCase {
    private typealias Engine = DefaultCookieStore.Engine

    private var stores: [WKWebsiteDataStore] = []
    private var webKit: CookieJar!
    private var chromium: CookieJar!
    private var exchange: EngineCookieExchange!
    private var folder: URL!

    override func setUp() async throws {
        stores = [.nonPersistent(), .nonPersistent()]
        webKit = .webKit(stores[0].httpCookieStore)
        chromium = .webKit(stores[1].httpCookieStore)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("kelpie-exchange-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        exchange = EngineCookieExchange(folder: folder.path)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - Helpers

    private func jar(_ engine: Engine) -> CookieJar { engine == .webkit ? webKit : chromium }

    private func login(_ value: String, name: String = "login", domain: String = ".example.test",
                       expires: Date? = Date(timeIntervalSinceNow: 86_400)) -> BrowserCookie {
        BrowserCookie(name: name, value: value, domain: domain, path: "/", expires: expires,
                      secure: true, httpOnly: true, sameSite: .lax)
    }

    private func reconcile(primary: Engine = .webkit) async throws {
        try await exchange.reconcile(webKit: webKit, chromium: chromium, primary: primary)
    }

    /// Quits and starts the app again: only the ledger file and the two stores survive.
    private func relaunch() async {
        await exchange.saveNow(webKit: webKit, chromium: chromium)
        exchange = EngineCookieExchange(folder: folder.path)
    }

    private func set(_ cookies: BrowserCookie..., in engine: Engine) async {
        let stored = await jar(engine).set(cookies)
        XCTAssertFalse(stored.contains(false), "The fixture cookie was not stored")
    }

    private func expect(_ expected: [String: String], _ message: String, line: UInt = #line) async throws {
        for engine in [Engine.webkit, .chromium] {
            let held = Dictionary(uniqueKeysWithValues: try await jar(engine).all().map { ($0.name, $0.value) })
            XCTAssertEqual(held, expected, "\(message) (\(engine))", line: line)
        }
    }

    // MARK: - Launch

    func testALoginOnlyOneEngineHoldsAtLaunchReachesTheOther() async throws {
        for (holder, primary) in [(Engine.webkit, Engine.chromium), (.chromium, .webkit), (.webkit, .webkit), (.chromium, .chromium)] {
            try await setUp()
            await set(login("signed-in"), in: holder)
            try await reconcile(primary: primary)
            try await expect(["login": "signed-in"], "held by \(holder), default \(primary)")
        }
    }

    func testTheSignedInEngineWinsTheFirstMergeOfASite() async throws {
        await set(login("w1", name: "sid"), login("w2", name: "hsid"), login("w3", name: "visitor"), in: .webkit)
        await set(login("anonymous", name: "visitor"), in: .chromium)
        try await reconcile(primary: .chromium)
        try await expect(["sid": "w1", "hsid": "w2", "visitor": "w3"], "A login is never mixed with an anonymous visit")
    }

    // MARK: - Signing out

    func testASignOutInEitherEngineReachesTheOtherAndStaysAfterARestart() async throws {
        for engine in [Engine.webkit, .chromium] {
            try await setUp()
            await set(login("signed-in"), login("kept", name: "other", domain: "other.test"), in: engine.other)
            try await reconcile()
            try await jar(engine).delete([login("").key])
            try await reconcile(primary: engine.other)
            try await expect(["other": "kept"], "signed out in \(engine)")
            await relaunch()
            try await reconcile(primary: engine.other)
            try await expect(["other": "kept"], "after a restart, signed out in \(engine)")
        }
    }

    func testASignOutTheOtherEngineNeverSawDoesNotComeBackAtTheNextLaunch() async throws {
        for engine in [Engine.webkit, .chromium] {
            try await setUp()
            await set(login("signed-in"), in: .webkit)
            try await reconcile()
            await relaunch()
            try await jar(engine).delete([login("").key])
            // The engine that still holds the login is the default one: its copy is the old one.
            try await reconcile(primary: engine.other)
            try await expect([:], "signed out in \(engine)")
        }
    }

    func testASignedOutSessionCookieStillOnDiskInOneEngineDoesNotComeBackAfterRestart() async throws {
        await set(login("signed-in", name: "session", expires: nil), in: .chromium)
        try await reconcile(primary: .chromium)
        await relaunch()
        // WebKit flushed the sign-out before a fast quit or crash; Chromium still loaded the old session cookie.
        try await webKit.delete([login("", name: "session", expires: nil).key])
        try await reconcile(primary: .chromium)
        try await expect([:], "A signed-out session cookie must not come back from an unflushed engine")
    }

    func testASignOutBeatsARefreshOfTheSameLogin() async throws {
        await set(login("signed-in"), in: .webkit)
        try await reconcile()
        try await webKit.delete([login("").key])
        await set(login("refreshed"), in: .chromium)
        try await reconcile(primary: .chromium)
        try await expect([:], "The refresh came from the login that was signed out")
    }

    func testARenewedCookieOutlivesTheExpiryOfTheOldOne() async throws {
        await set(login("short", expires: Date(timeIntervalSinceNow: 2)), in: .webkit)
        try await reconcile()
        try await expect(["login": "short"], "before it runs out")
        try await Task.sleep(for: .seconds(2.5))
        await set(login("renewed"), in: .chromium)
        try await reconcile()
        try await expect(["login": "renewed"], "Running out is not signing out")
    }

    // MARK: - Changes

    func testTabsInBothEnginesKeepSharingChanges() async throws {
        await set(login("0"), in: .webkit)
        try await reconcile()
        for round in 1...8 {
            let engine: Engine = round.isMultiple(of: 2) ? .webkit : .chromium
            await set(login("\(round)"), login("\(round)", name: "extra\(round)"), in: engine)
            try await reconcile(primary: round.isMultiple(of: 3) ? .webkit : .chromium)
            if round == 5 { await relaunch() }
        }
        var expected = ["login": "8"]
        for round in 1...8 { expected["extra\(round)"] = "\(round)" }
        try await expect(expected, "after eight switches")
    }

    func testChangesMadeInBothEnginesAtOnceAllArrive() async throws {
        await set(login("old"), in: .webkit)
        try await reconcile()
        await set(login("w", name: "from-webkit"), login("webkit"), in: .webkit)
        await set(login("c", name: "from-chromium"), login("chromium"), in: .chromium)
        try await reconcile(primary: .chromium)
        try await expect(["login": "chromium", "from-webkit": "w", "from-chromium": "c"], "The default engine settles a tie")
    }

    func testEveryKindOfCookieIsCarriedWithItsAttributes() async throws {
        let expiry = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 + 86_400).rounded())
        for engine in [Engine.webkit, .chromium] {
            try await setUp()
            await set(
                BrowserCookie(name: "plain", value: "1", domain: "app.example.test", path: "/", expires: nil,
                              secure: false, httpOnly: false, sameSite: .unspecified),
                BrowserCookie(name: "session", value: "2", domain: ".example.test", path: "/account", expires: nil,
                              secure: true, httpOnly: true, sameSite: .strict),
                BrowserCookie(name: "lasting", value: "3", domain: ".example.test", path: "/", expires: expiry,
                              secure: true, httpOnly: false, sameSite: .noRestriction),
                in: engine
            )
            try await reconcile()
            let source = Set(try await jar(engine).all())
            let copy = Set(try await jar(engine.other).all())
            XCTAssertEqual(source.count, 3)
            XCTAssertEqual(copy, source, "from \(engine)")
            XCTAssertEqual(exchange.summary, EngineCookieExchange.Summary(shared: 3))
        }
    }

    // MARK: - A store that lost its contents

    func testAWipedStoreIsFilledAgainInsteadOfEmptyingTheOther() async throws {
        var expected: [String: String] = [:]
        for site in 1...4 {
            await set(login("in", name: "s\(site)", domain: ".site\(site).test"), in: .webkit)
            expected["s\(site)"] = "in"
        }
        try await reconcile()
        await relaunch()
        try await chromium.deleteAll()
        await set(login("anonymous", name: "s1", domain: ".site1.test"), in: .chromium)
        try await reconcile(primary: .webkit)
        try await expect(expected, "Chromium's storage was wiped")
    }

    func testAWipedStoreWithOneRecreatedStaticCookieIsStillFilledAgain() async throws {
        var expected: [String: String] = ["theme": "dark"]
        await set(login("dark", name: "theme", domain: ".site1.test"), in: .webkit)
        for site in 1...4 {
            await set(login("in", name: "s\(site)", domain: ".site\(site).test"), in: .webkit)
            expected["s\(site)"] = "in"
        }
        try await reconcile()
        await relaunch()
        try await chromium.deleteAll()
        // One static cookie came back with the same value before reconciliation ran.
        await set(login("dark", name: "theme", domain: ".site1.test"), in: .chromium)
        try await reconcile(primary: .webkit)
        try await expect(expected, "One recreated static cookie must not turn a wiped store into mass sign-out")
    }

    func testARefusedCookieDoesNotLoopOrClobberTheSource() async throws {
        // An unnamed SameSite cannot be written to WebKit's HTTPCookie store, so WebKit refuses it.
        let unwriteable = BrowserCookie(name: "opaque", value: "v1", domain: ".example.test", path: "/",
                                        expires: Date(timeIntervalSinceNow: 86_400), secure: true, httpOnly: false, sameSite: nil)
        await set(login("ok", name: "normal"), in: .webkit)
        await set(login("ok", name: "normal"), in: .chromium)
        let refused = await webKit.set([unwriteable])
        XCTAssertEqual(refused, [false])
        try await reconcile()
        try await expect(["normal": "ok"], "Unrefused cookies still stay in sync")
    }

    func testSigningOutOfTheOnlySiteIsNotAWipedStore() async throws {
        await set(login("1", name: "a"), login("2", name: "b"), login("3", name: "c"), in: .webkit)
        try await reconcile()
        try await webKit.deleteAll()
        try await reconcile(primary: .chromium)
        try await expect([:], "One site signed out completely")
    }

    func testAnIntentionalDeleteOfEverythingIsForgotten() async throws {
        for site in 1...4 { await set(login("in", name: "s\(site)", domain: ".site\(site).test"), in: .webkit) }
        try await reconcile()
        try await webKit.deleteAll()
        try await chromium.deleteAll()
        await exchange.reset(webKit: webKit, chromium: chromium)
        exchange = EngineCookieExchange(folder: folder.path)
        try await reconcile()
        try await expect([:], "Nothing returns")
    }

    // MARK: - The ledger

    func testTheLedgerHoldsNoCookieInReadableForm() async throws {
        await set(login("secret-value-123", name: "secret-name-123", domain: ".secret-domain.test"), in: .webkit)
        try await reconcile()
        await relaunch()
        XCTAssertTrue(exchange.remembersEarlierRun)
        let file = folder.appendingPathComponent(EngineCookieLedger.fileName)
        let data = try Data(contentsOf: file)
        for text in ["secret-value-123", "secret-name-123", "secret-domain"] {
            XCTAssertNil(data.range(of: Data(text.utf8)))
            XCTAssertNil(data.range(of: try XCTUnwrap(text.data(using: .utf16BigEndian))))
        }
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testADamagedLedgerMergesAgainInsteadOfDeleting() async throws {
        await set(login("signed-in"), in: .webkit)
        try await reconcile()
        await relaunch()
        try Data("damaged".utf8).write(to: folder.appendingPathComponent(EngineCookieLedger.fileName))
        try await chromium.deleteAll()
        exchange = EngineCookieExchange(folder: folder.path)
        XCTAssertFalse(exchange.remembersEarlierRun)
        try await reconcile()
        try await expect(["login": "signed-in"], "Without a ledger nothing is dropped")
    }

    func testSitesGroupCookiesTheWayDeviceSyncDoes() {
        let sites = [".accounts.google.com": "google.com", "www.shop.co.uk": "shop.co.uk", "127.0.0.1": "127.0.0.1",
                     "localhost": "localhost", "a.b.example.io": "example.io"]
        for (domain, site) in sites { XCTAssertEqual(login("", domain: domain).site, site) }
    }
}
