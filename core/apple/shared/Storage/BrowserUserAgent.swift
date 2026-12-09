import Foundation

enum BrowserUserAgent {
    private static let key = "browserUserAgentOverride"
    private static let active = KelpieProfileValue<String?>()

    #if os(macOS)
    /// WKWebView supplies the WebKit prefix. Sites that identify Safari also
    /// need the browser name and version, which come from the system Safari.
    static let webKitApplicationName: String? = {
        guard let version = Bundle(path: "/Applications/Safari.app")?
            .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            !version.isEmpty else { return nil }
        return "Version/\(version) Safari/605.1.15"
    }()
    #endif

    static var savedOverride: String {
        let value = KelpieStorage.defaults.string(forKey: key) ?? ""
        return isValid(value) ? value : ""
    }

    static var activeOverride: String? {
        active.get {
            let value = savedOverride
            return value.isEmpty ? nil : value
        }
    }

    static func save(_ value: String) {
        guard isValid(value) else { return }
        // Keep existing pages, new windows, and engine switches on one value until restart.
        _ = activeOverride
        KelpieStorage.defaults.set(value, forKey: key)
    }

    static func isValid(_ value: String) -> Bool {
        value.first != " " && value.last != " " && value.utf8.allSatisfy { (32...126).contains($0) }
    }
}
