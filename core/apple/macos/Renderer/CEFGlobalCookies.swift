#if !KELPIE_WEBKIT_ONLY
@_implementationOnly import KelpieChromium
import Foundation

/// Chromium's one cookie store: CEF's global cookie manager. Needs no browser view and
/// reads and writes HttpOnly cookies with their real attributes.
@MainActor
enum CEFGlobalCookies {
    struct Unavailable: Error {}
    struct Incomplete: Error { let seen: [BrowserCookie] }

    static var isAvailable: Bool { isAvailable(partition: nil) }

    static func isAvailable(partition: String?) -> Bool {
        CEFBridge.isCookieStoreAvailable(forPartition: partition)
    }

    /// Every cookie, from a visit CEF finished. Throws instead of returning a partial store.
    static func all(partition: String? = nil) async throws -> [BrowserCookie] {
        guard isAvailable(partition: partition) else { throw Unavailable() }
        let cookies = try await visit { CEFBridge.visitCookies(forPartition: partition, completion: $0) }
        return try await markPartitioned(cookies, in: partition)
    }

    private static func visit(_ start: (@escaping @Sendable (Bool, [[String: Any]]) -> Void) -> Void) async throws -> [BrowserCookie] {
        let (complete, dicts) = await withCheckedContinuation { continuation in
            start { continuation.resume(returning: ($0, $1)) }
        }
        let cookies = dicts.compactMap { BrowserCookie(bridge: $0) }
        guard complete else { throw Incomplete(seen: cookies) }
        return cookies
    }

    // MARK: - Partitioned cookies

    /// Whether each Secure cookie seen in a store's last read is partitioned.
    private static var verdicts: [String: [BrowserCookie: Bool]] = [:]

    /// Maximum concurrent `visit_url_cookies` calls so a large store does not saturate CEF.
    private static let maxPartitionLookups = 16

    /// CEF lists partitioned (CHIPS) cookies without saying which they are. A visit to a
    /// cookie's own address returns every cookie but those, and only live Secure cookies can be
    /// partitioned, so each new live Secure cookie is looked up there once.
    private static func markPartitioned(_ cookies: [BrowserCookie], in partition: String?) async throws -> [BrowserCookie] {
        let now = Date()
        let known = verdicts[partition ?? ""] ?? [:]
        let unknown = Set(cookies.filter { $0.secure && ($0.expires ?? .distantFuture) > now && known[$0] == nil }.map(\.key))
        let addresses = Array(Set(unknown.compactMap(lookupURL(for:))))
        var ordinary: [BrowserCookie.Key: BrowserCookie] = [:]
        try await withThrowingTaskGroup(of: [BrowserCookie].self) { group in
            var nextIndex = 0
            for _ in 0..<min(maxPartitionLookups, addresses.count) {
                let url = addresses[nextIndex]
                nextIndex += 1
                group.addTask { @MainActor in
                    try await visit { CEFBridge.visitCookies(forURL: url, partition: partition, completion: $0) }
                }
            }
            for try await found in group {
                for cookie in found { ordinary[cookie.key] = cookie }
                if nextIndex < addresses.count {
                    let url = addresses[nextIndex]
                    nextIndex += 1
                    group.addTask { @MainActor in
                        try await visit { CEFBridge.visitCookies(forURL: url, partition: partition, completion: $0) }
                    }
                }
            }
        }
        var next: [BrowserCookie: Bool] = [:]
        let copies = Dictionary(grouping: cookies, by: \.key)
        let marked = cookies.map { cookie -> BrowserCookie in
            guard cookie.secure, (cookie.expires ?? .distantFuture) > now else { return cookie }
            // A lone cookie that changed between the two visits is still the ordinary one.
            let isPartitioned = known[cookie] ?? (ordinary[cookie.key].map { $0 != cookie && copies[cookie.key]?.count != 1 } ?? true)
            next[cookie] = isPartitioned
            var result = cookie
            result.partitioned = isPartitioned
            return result
        }
        verdicts[partition ?? ""] = next
        return marked
    }

    private static let allowedPathCharacters = CharacterSet.urlPathAllowed.union(CharacterSet(charactersIn: "%"))

    private static func lookupURL(for key: BrowserCookie.Key) -> String? {
        let host = BrowserCookie.bare(key.domain)
        guard !host.isEmpty else { return nil }
        let bracketed = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let rawPath = key.path.hasPrefix("/") ? key.path : "/" + key.path
        let encodedPath = rawPath.addingPercentEncoding(withAllowedCharacters: allowedPathCharacters) ?? rawPath
        let address = "https://\(bracketed)\(encodedPath)"
        return URL(string: address) != nil ? address : nil
    }

    /// Writes the store to disk now instead of within Chromium's usual 30 seconds.
    static func flush(partition: String? = nil) async -> Bool {
        guard isAvailable(partition: partition) else { return false }
        return await withCheckedContinuation { continuation in
            CEFBridge.flushCookies(forPartition: partition) { continuation.resume(returning: $0) }
        }
    }

    // MARK: - Writing

    /// Whether CEF accepted and stored the cookie.
    static func set(_ cookie: BrowserCookie, partition: String? = nil) async -> Bool {
        guard isAvailable(partition: partition), let dict = cookie.bridgeDictionary else { return false }
        return await withCheckedContinuation { continuation in
            CEFBridge.setCookie(dict, partition: partition) { continuation.resume(returning: $0) }
        }
    }

    /// Sets many cookies concurrently and returns one result per cookie, in order.
    static func set(_ cookies: [BrowserCookie], partition: String? = nil) async -> [Bool] {
        await withTaskGroup(of: (Int, Bool).self) { group in
            for (index, cookie) in cookies.enumerated() {
                group.addTask { @MainActor in (index, await set(cookie, partition: partition)) }
            }
            var results = [Bool](repeating: false, count: cookies.count)
            for await (index, ok) in group { results[index] = ok }
            return results
        }
    }

    /// Deletes exactly these keys in one visit and returns how many cookies went.
    @discardableResult
    static func delete(_ keys: [BrowserCookie.Key], partition: String? = nil) async throws -> Int {
        guard isAvailable(partition: partition) else { throw Unavailable() }
        guard !keys.isEmpty else { return 0 }
        let payload = keys.map { ["domain": $0.domain, "path": $0.path, "name": $0.name] }
        let (complete, deleted) = await withCheckedContinuation { continuation in
            CEFBridge.deleteCookies(matching: payload, partition: partition) { complete, deleted in
                continuation.resume(returning: (complete, deleted))
            }
        }
        guard complete else { throw Incomplete(seen: []) }
        return deleted
    }

    static func deleteAll(partition: String? = nil) async throws {
        guard isAvailable(partition: partition) else { throw Unavailable() }
        let success = await withCheckedContinuation { continuation in
            CEFBridge.deleteAllCookies(forPartition: partition) { success, _ in continuation.resume(returning: success) }
        }
        guard success else { throw Incomplete(seen: []) }
    }
}
#endif
