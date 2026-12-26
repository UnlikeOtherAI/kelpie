import CryptoKit
import Foundation

/// What WebKit and Chromium each held for every shared cookie when the two last agreed.
///
/// The two engines normalise attributes differently, so each keeps its own digest. Names,
/// domains and values are stored only as keyed hashes. The file lives inside Chromium's own
/// storage folder: when that store goes away, so does the memory of what was in it.
struct EngineCookieLedger: Codable, Sendable {
    struct Entry: Codable, Equatable {
        /// nil: that engine does not hold the cookie, because it refused or evicted it.
        var webKit: Data?
        var chromium: Data?
        /// The earlier of the engines' expiries; nil for a session cookie.
        var expires: Date?

        subscript(engine: DefaultCookieStore.Engine) -> Data? {
            get { engine == .webkit ? webKit : chromium }
            set { if engine == .webkit { webKit = newValue } else { chromium = newValue } }
        }

        var isSession: Bool { expires == nil }

        func hasExpired(at now: Date) -> Bool { expires.map { $0 <= now } ?? false }

        /// A cookie one engine refused is worth offering again; agreed cookies — including
        /// session cookies, which Chromium can still hold in SQLite after a crash or fast quit —
        /// are remembered so a sign-out is never brought back at the next launch.
        fileprivate var survivesRestart: Bool { webKit != nil && chromium != nil }
    }

    static let fileName = "kelpie-engine-cookies.plist"

    private let salt: Data
    var entries: [Data: Entry] = [:]

    init() {
        salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    /// The saved ledger, or nil when there is none or it cannot be read.
    init?(contentsOf url: URL) {
        guard let data = try? Data(contentsOf: url),
              let saved = try? PropertyListDecoder().decode(Self.self, from: data) else { return nil }
        self = saved
    }

    func write(to url: URL) throws {
        var saved = self
        saved.entries = entries.filter(\.value.survivesRestart)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(saved).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func id(_ key: BrowserCookie.Key) -> Data {
        hash([key.domain, key.path, key.name])
    }

    func digest(_ cookie: BrowserCookie) -> Data {
        hash([
            cookie.value, cookie.expires.map { String(Int64($0.timeIntervalSince1970)) } ?? "",
            cookie.secure ? "1" : "0", cookie.httpOnly ? "1" : "0", cookie.sameSite?.rawValue ?? ""
        ])
    }

    func entry(webKit: BrowserCookie?, chromium: BrowserCookie?) -> Entry {
        Entry(
            webKit: webKit.map(digest),
            chromium: chromium.map(digest),
            expires: [webKit?.expires, chromium?.expires].compactMap { $0 }.min()
        )
    }

    private func hash(_ parts: [String]) -> Data {
        let code = HMAC<SHA256>.authenticationCode(for: Data(parts.joined(separator: "\u{1F}").utf8), using: SymmetricKey(data: salt))
        return Data(code.prefix(16))
    }
}
