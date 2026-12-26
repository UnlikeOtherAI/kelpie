import AppKit
import Foundation
import WebKit

// MARK: - Cookie stores

extension HandlerContext {
    /// A cookie store a request reads or writes: the shared default store, through the engine
    /// the request names, or one partition.
    struct CookieTarget {
        let jar: CookieJar
        /// nil for the default store.
        let partition: String?
        /// Equal for two targets that name the same store.
        let identity: String

        var isDefault: Bool { identity == Self.defaultIdentity }
        static let defaultIdentity = "default"
    }

    /// True when the active renderer belongs to a partitioned tab. Such a tab has its own
    /// store, so the UOA login hand-over and the default-store paths never touch it.
    var activeRendererIsPartitioned: Bool {
        guard let renderer else { return false }
        return WindowRegistry.shared.allEntriesIncludingDetached().contains { entry in
            entry.tabStore.tabs.contains { tab in
                guard tab.partition != nil else { return false }
                if tab.webkitRenderer === renderer { return true }
                #if !KELPIE_WEBKIT_ONLY
                if tab.chromiumRenderer === renderer { return true }
                #endif
                return false
            }
        }
    }

    var defaultCookieTarget: CookieTarget {
        CookieTarget(jar: defaultCookies.jar, partition: nil, identity: CookieTarget.defaultIdentity)
    }

    /// The store a resolved renderer uses: WebKit default/partition or Chromium default/partition.
    func cookieTarget(for renderer: any RendererEngine) -> CookieTarget {
        #if !KELPIE_WEBKIT_ONLY
        if let chromium = renderer as? CEFRenderer {
            if let partition = chromium.partition {
                return CookieTarget(
                    jar: .chromiumPartition(partition),
                    partition: partition,
                    identity: "partition:chromium:\(partition)"
                )
            }
            return CookieTarget(jar: .chromium, partition: nil, identity: CookieTarget.defaultIdentity)
        }
        #endif
        guard let webKit = renderer as? WKWebViewRenderer else { return defaultCookieTarget }
        if webKit.websiteDataStore === KelpieWebsiteData.store {
            return CookieTarget(
                jar: .webKit(KelpieWebsiteData.store.httpCookieStore), partition: nil, identity: CookieTarget.defaultIdentity
            )
        }
        let partition = WindowRegistry.shared.allEntriesIncludingDetached()
            .lazy.flatMap(\.tabStore.tabs).first { $0.webkitRenderer === webKit }?.partition
        let identity = partition.map { "partition:\($0)" } ?? "store:\(ObjectIdentifier(webKit.websiteDataStore).hashValue)"
        return CookieTarget(jar: .webKit(webKit.websiteDataStore.httpCookieStore), partition: partition, identity: identity)
    }

    /// Runs `body` on the target store. The default store is brought in step across both
    /// engines before and after, so either engine answers for it.
    func withCookies<T>(_ target: CookieTarget, _ body: (CookieJar) async throws -> T) async throws -> T {
        guard profileID == KelpieStorage.profileID else { throw CancellationError() }
        if target.isDefault { return try await defaultCookies.synchronized(target.jar, body) }
        return try await body(target.jar)
    }

    /// Empties the target store, in both engines where it has two, and returns how many
    /// cookies it held.
    func deleteAllCookies(_ target: CookieTarget) async throws -> Int {
        let count = try await withCookies(target) { try await $0.all() }.count
        if target.isDefault {
            try await defaultCookies.deleteAll()
            return count
        }
        try await target.jar.deleteAll()
        #if !KELPIE_WEBKIT_ONLY
        if let partition = target.partition { try await PartitionRegistry.shared.deleteAllCookies(id: partition) }
        #endif
        return count
    }
}
