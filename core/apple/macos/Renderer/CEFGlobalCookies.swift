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
        let (complete, dicts) = await withCheckedContinuation { continuation in
            CEFBridge.visitCookies(forPartition: partition) { complete, cookies in
                continuation.resume(returning: (complete, cookies))
            }
        }
        let cookies = dicts.compactMap { BrowserCookie(bridge: $0) }
        guard complete else { throw Incomplete(seen: cookies) }
        return cookies
    }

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
