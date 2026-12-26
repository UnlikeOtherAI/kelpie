#if !KELPIE_WEBKIT_ONLY
@_implementationOnly import KelpieChromium
#endif
import AppKit
import Foundation
import WebKit

/// Owns the live storage partitions: partition string to `WKWebsiteDataStore`,
/// the persisted string-to-UUID map, and the teardown state machine.
///
/// Everything here runs on the main actor, like the rest of the app, so
/// `new-tab` and `delete-partition` serialise against each other. They still
/// interleave at `await` points, which is exactly what `deletingIds` guards:
/// once a teardown starts, `resolve` refuses that id until the engine has
/// finished removing the store.
///
/// `tabCount` is never stored. It is counted from the live tab list on demand,
/// so a crash, a session restore, or a window closing can never leave a stale
/// refcount pinning a partition that has no tabs.
@MainActor
final class PartitionRegistry {
    private static let instance = KelpieProfileValue<PartitionRegistry>()
    static var shared: PartitionRegistry { instance.get { PartitionRegistry() } }

    /// A resolved partition, ready to be handed to a new tab's renderer.
    struct Resolution {
        let id: String
        let dataStore: WKWebsiteDataStore
        let persistent: Bool
    }

    /// Why a partition could not be resolved for a new tab.
    enum ResolveFailure: Error {
        /// The string failed the shared validator.
        case invalid(PartitionValidator.Failure)
        /// A `delete-partition` for this id is mid-flight. The caller retries.
        case deleting
        case lifetimeMismatch
    }

    /// The engine refused to remove the store even after every tab was closed.
    struct PartitionInUseError: Error {
        let id: String
        let underlying: Error
    }

    private struct Entry {
        /// `nil` for non-persistent partitions — they have no on-disk store and
        /// so no engine identifier to persist or remove.
        let identifier: UUID?
        let dataStore: WKWebsiteDataStore
        let persistent: Bool
    }

    private static let mapDefaultsKey = "com.kelpie.partition-map"

    private var entries: [String: Entry] = [:]
    #if !KELPIE_WEBKIT_ONLY
    /// Live Chromium partitions created during this session (`id -> persistent`).
    private var chromiumEntries: [String: Bool] = [:]
    private var exchanges: [String: EngineCookieExchange] = [:]
    #endif
    private var map: PartitionMap
    /// Engine stores with no map entry, surfaced by `get-partitions` under
    /// `orphan:<uuid>` so an operator can clean them up.
    private var orphanIdentifiers: Set<UUID> = []
    /// Partitions with a teardown in flight.
    ///
    /// Kept as a set of ids rather than a flag on `Entry` because a partition
    /// can be deleted while it has no entry at all — one carried over from a
    /// previous launch that nothing has resolved yet — and because the entry is
    /// dropped mid-teardown to release the data store. The id is what stays
    /// constant across the whole sequence, so the id is what the guard keys on.
    private var deletingIds: Set<String> = []

    private let defaults = KelpieStorage.defaults

    private init() {
        let raw = defaults.dictionary(forKey: Self.mapDefaultsKey) as? [String: String] ?? [:]
        let decoded = PartitionMap.decode(raw)
        map = decoded.map
        for warning in decoded.warnings {
            print("[PartitionRegistry] \(warning)")
        }
        if decoded.map.encoded() != raw {
            persistMap()
        }
    }

    // MARK: - Resolution

    /// Both engines must agree on a name's lifetime, even before a saved
    /// partition's first tab is opened following a restart.
    private func lifetime(id: String, requested: Bool?) throws -> Bool {
        if let failure = PartitionValidator.validate(id) { throw ResolveFailure.invalid(failure) }
        guard !deletingIds.contains(id) else { throw ResolveFailure.deleting }
        var existing = entries[id]?.persistent ?? map.identifier(for: id).map { _ in true }
        #if !KELPIE_WEBKIT_ONLY
        if existing == nil {
            existing = chromiumEntries[id] ?? (CEFBridge.diskPartitionIdentifiers().contains(id) ? true : nil)
        }
        #endif
        if let existing, let requested, existing != requested { throw ResolveFailure.lifetimeMismatch }
        return existing ?? requested ?? false
    }

    func resolve(id: String, persistent: Bool?) throws -> Resolution {
        let saved = try lifetime(id: id, requested: persistent)
        if let existing = rebind(id: id) { return existing }
        let entry: Entry
        if saved {
            let identifier = map.makeIdentifier(for: id)
            persistMap()
            entry = Entry(
                identifier: identifier,
                dataStore: WKWebsiteDataStore(forIdentifier: identifier),
                persistent: true
            )
        } else {
            // Non-persistent partitions never touch the map: an in-memory store
            // has no identifier to reuse on the next launch, and persisting one
            // would resurrect a partition the caller asked to keep transient.
            entry = Entry(
                identifier: nil,
                dataStore: WKWebsiteDataStore.nonPersistent(),
                persistent: false
            )
        }
        entries[id] = entry
        return Resolution(id: id, dataStore: entry.dataStore, persistent: entry.persistent)
    }

    /// Re-bind a partition restored from the session store.
    ///
    /// Returns `nil` when the partition is absent from the persisted map or is
    /// being torn down. The tab is then dropped rather than re-created under a
    /// fresh UUID, which would silently fork the user's identity under a
    /// familiar name.
    func rebind(id: String) -> Resolution? {
        guard !deletingIds.contains(id) else { return nil }
        if let existing = entries[id] {
            return Resolution(id: id, dataStore: existing.dataStore, persistent: existing.persistent)
        }
        guard let identifier = map.identifier(for: id) else { return nil }
        let entry = Entry(
            identifier: identifier,
            dataStore: WKWebsiteDataStore(forIdentifier: identifier),
            persistent: true
        )
        entries[id] = entry
        return Resolution(id: id, dataStore: entry.dataStore, persistent: true)
    }

    #if !KELPIE_WEBKIT_ONLY
    /// Resolves a storage partition for a macOS Chromium (CEF) tab, initializing
    /// its isolated `CefRequestContext` before the browser is created.
    func resolveChromium(id: String, persistent: Bool?) async throws -> (id: String, persistent: Bool) {
        let desiredPersistent = try lifetime(id: id, requested: persistent)
        CEFRenderer.ensureCEFInitialized()
        let (ready, actualPersistent) = await withCheckedContinuation { continuation in
            CEFBridge.preparePartition(id, persistent: desiredPersistent) { ready, actual in
                continuation.resume(returning: (ready, actual))
            }
        }
        guard ready else {
            throw PartitionInUseError(
                id: id,
                underlying: NSError(
                    domain: "com.kelpie.browser.cef",
                    code: 10,
                    userInfo: [NSLocalizedDescriptionKey: "Chromium could not initialize storage partition \"\(id)\""]
                )
            )
        }
        guard !deletingIds.contains(id) else { throw ResolveFailure.deleting }
        guard actualPersistent == desiredPersistent else { throw ResolveFailure.lifetimeMismatch }
        chromiumEntries[id] = actualPersistent
        return (id, actualPersistent)
    }

    /// Only link the two stores bound to this exact name. Neither side may
    /// fall back to the ordinary session if a store disappeared during setup.
    func sharePartitionCookies(id: String, opening engine: RendererState.Engine) async throws {
        guard let webKit = entries[id], chromiumEntries[id] != nil else { return }
        try await exchange(for: id, persistent: webKit.persistent).reconcile(
            webKit: .webKit(webKit.dataStore.httpCookieStore),
            chromium: .chromiumPartition(id),
            primary: engine == .chromium ? .webkit : .chromium
        )
    }

    /// Empties the partition in both engines, so neither gives a cookie back to the other.
    func deleteAllCookies(id: String) async throws {
        let webKit = rebind(id: id).map { CookieJar.webKit($0.dataStore.httpCookieStore) }
        try await webKit?.deleteAll()
        guard await ensureChromiumCookieStore(id: id) else { return }
        try await CookieJar.chromiumPartition(id).deleteAll()
        if let webKit {
            await exchange(for: id, persistent: entries[id]?.persistent == true).reset(webKit: webKit, chromium: .chromiumPartition(id))
        }
    }

    private func exchange(for id: String, persistent: Bool) -> EngineCookieExchange {
        if let existing = exchanges[id] { return existing }
        let folder = persistent ? CEFBridge.storageDirectory(forPartition: id) : nil
        let created = EngineCookieExchange(folder: folder)
        exchanges[id] = created
        return created
    }

    func hasChromiumPartition(id: String) -> Bool {
        guard !deletingIds.contains(id) else { return false }
        return chromiumEntries[id] != nil || CEFBridge.diskPartitionIdentifiers().contains(id)
    }

    func ensureChromiumCookieStore(id: String) async -> Bool {
        guard hasChromiumPartition(id: id) else { return false }
        if chromiumEntries[id] != nil, CEFGlobalCookies.isAvailable(partition: id) { return true }
        return (try? await resolveChromium(id: id, persistent: nil)) != nil
    }
    #endif

    // MARK: - Listing

    /// Every live partition plus any orphaned engine store, ordered by id.
    ///
    /// `sizeBytes` is omitted throughout: `WKWebsiteDataStore` has no cheap
    /// size API, and the contract says to omit rather than guess.
    func listing() -> [[String: Any]] {
        // Union of live entries and persisted map entries across WebKit and Chromium.
        var knownIds = Set(entries.keys).union(map.identifiers.keys)
        #if !KELPIE_WEBKIT_ONLY
        knownIds.formUnion(chromiumEntries.keys)
        knownIds.formUnion(CEFBridge.diskPartitionIdentifiers())
        #endif
        var rows: [[String: Any]] = knownIds.sorted().map { id -> [String: Any] in
            let persistent: Bool
            if let entry = entries[id] {
                persistent = entry.persistent
            } else {
                #if !KELPIE_WEBKIT_ONLY
                persistent = chromiumEntries[id] ?? true
                #else
                persistent = true
                #endif
            }
            return [
                "id": id,
                "tabCount": tabCount(for: id),
                "persistent": persistent
            ]
        }
        rows.append(contentsOf: sortedOrphans().map { identifier -> [String: Any] in
            [
                "id": PartitionMap.orphanId(for: identifier),
                "tabCount": 0,
                "persistent": true
            ]
        })
        return rows
    }

    /// Open tabs bound to `id`, counted across every window.
    func tabCount(for id: String) -> Int {
        WindowRegistry.shared.allEntriesIncludingDetached()
            .reduce(0) { total, entry in
                total + entry.tabStore.tabs.filter { $0.partition == id }.count
            }
    }

    /// Run after the closing tab leaves its store. Popups and other windows
    /// can still own the same session. Explicit deletion owns its own cleanup.
    func releaseIfUnused(id: String) {
        guard !deletingIds.contains(id), tabCount(for: id) == 0 else { return }
        var temporary = entries[id]?.persistent == false
        #if !KELPIE_WEBKIT_ONLY
        if chromiumEntries[id] == false {
            chromiumEntries.removeValue(forKey: id)
            exchanges.removeValue(forKey: id)
            CEFBridge.releasePartition(id)
            temporary = true
        }
        #endif
        guard temporary else { return }
        entries.removeValue(forKey: id)
        CertificateTrustStore.shared.clearPartition(id)
    }

    // MARK: - Deletion

    /// Mark a partition as being torn down so no new tab binds to its store.
    ///
    /// Returns `false` when the id names nothing deletable, which is not an
    /// error — `delete-partition` is idempotent. Three things are deletable: a
    /// live partition, a dormant one carried over from a previous launch that
    /// nothing has resolved yet (otherwise its storage would be stranded
    /// forever), and a recorded orphan store.
    func beginDeleting(id: String) -> Bool {
        guard isDeletable(id: id) else { return false }
        deletingIds.insert(id)
        return true
    }

    private func isDeletable(id: String) -> Bool {
        if entries[id] != nil || map.identifier(for: id) != nil { return true }
        #if !KELPIE_WEBKIT_ONLY
        if chromiumEntries[id] != nil || CEFBridge.diskPartitionIdentifiers().contains(id) { return true }
        #endif
        guard let identifier = PartitionMap.orphanIdentifier(from: id) else { return false }
        return orphanIdentifiers.contains(identifier)
    }

    /// Remove the engine store and drop the registry entry. Call only after
    /// every tab bound to the partition has been closed.
    ///
    /// The registry entry is dropped *before* the engine call: WebKit refuses
    /// to remove a data store while a live `WKWebsiteDataStore` for that
    /// identifier still exists in the process, and this registry's own entry is
    /// one of those. Removing it first is what makes the deletion possible at
    /// all.
    ///
    /// If the engine still refuses, the abandoned store is recorded as an
    /// orphan so `get-partitions` surfaces it as `orphan:<uuid>` and it stays
    /// deletable. The partition id itself is free again either way, so a fresh
    /// `new-tab` mints a clean store rather than binding to a half-deleted one.
    func finishDeleting(id: String) async throws {
        defer { deletingIds.remove(id) }

        if let identifier = PartitionMap.orphanIdentifier(from: id) {
            try await removeStore(identifier: identifier, id: id)
            orphanIdentifiers.remove(identifier)
            return
        }

        let identifier: UUID?
        if let entry = entries[id] {
            // A non-persistent partition has no on-disk store; dropping the
            // entry releases the in-memory one and there is nothing to remove.
            identifier = entry.identifier
        } else {
            identifier = map.identifier(for: id)
        }
        entries.removeValue(forKey: id)
        map.remove(id)
        persistMap()
        CertificateTrustStore.shared.clearPartition(id)

        #if !KELPIE_WEBKIT_ONLY
        exchanges.removeValue(forKey: id)
        let hadChromium = chromiumEntries.removeValue(forKey: id) != nil || CEFBridge.diskPartitionIdentifiers().contains(id)
        if hadChromium {
            CEFBridge.releasePartition(id)
            try? await Task.sleep(nanoseconds: 150_000_000)
            _ = CEFBridge.removePartitionStorage(id)
        }
        #endif

        guard let identifier else { return }
        do {
            try await removeStore(identifier: identifier, id: id)
        } catch {
            orphanIdentifiers.insert(identifier)
            throw error
        }
    }

    /// - Important: the two `WKWebsiteDataStore` type methods used here and in
    ///   `reconcile()` were matched to Apple's documented macOS 14 Swift names
    ///   but never compiled — this branch was written without a Swift toolchain.
    ///   If the build rejects them, the ObjC selectors are
    ///   `+removeDataStoreForIdentifier:completionHandler:` and
    ///   `+fetchAllDataStoreIdentifiers:`; the alternative Swift spellings to
    ///   try are `removeDataStore(forIdentifier:)` and
    ///   `allDataStoreIdentifiers()`. These four call sites are the only place
    ///   the app touches those APIs.
    private func removeStore(identifier: UUID, id: String) async throws {
        do {
            try await WKWebsiteDataStore.remove(forIdentifier: identifier)
        } catch {
            // WebKit refuses while a web view still references the store. Tab
            // teardown is not instantaneous, so give the run loop a turn to
            // release it before reporting the partition as stuck.
            try? await Task.sleep(nanoseconds: 300_000_000)
            do {
                try await WKWebsiteDataStore.remove(forIdentifier: identifier)
            } catch {
                throw PartitionInUseError(id: id, underlying: error)
            }
        }
    }

    // MARK: - Reconciliation

    /// One-shot startup pass: drop map entries whose engine store has vanished
    /// and record engine stores the map does not know about.
    ///
    /// Purely corrective. `resolve` and `rebind` already work from the map
    /// loaded synchronously in `init`, so a request landing mid-pass sees at
    /// worst a stale entry that this pass was about to prune.
    func reconcile() async {
        // Initialize WebKit's main RunLoop before calling the class-level
        // fetchAllDataStoreIdentifiers API; without an earlier WKWebView or
        // WKWebsiteDataStore instance (e.g. lazy Start Page launch), WebKit
        // dispatches its completion onto a null WTF::RunLoop::main() and crashes.
        _ = WKWebsiteDataStore.default()
        // Use the completion-handler API: its async importer name varies across SDKs.
        var engineIdentifiers: Set<UUID> = await withCheckedContinuation { continuation in
            WKWebsiteDataStore.fetchAllDataStoreIdentifiers { identifiers in
                continuation.resume(returning: Set(identifiers))
            }
        }
        if !KelpieStorage.standalone { engineIdentifiers.formIntersection(map.identifiers.values) }
        let liveIds = livePartitionIds()

        for id in map.danglingIds(engineIdentifiers: engineIdentifiers, liveIds: liveIds) {
            print("[PartitionRegistry] partition \"\(id)\" has no engine store — dropped")
            map.remove(id)
            entries.removeValue(forKey: id)
        }
        orphanIdentifiers = Set(map.orphans(engineIdentifiers: engineIdentifiers))
        if !orphanIdentifiers.isEmpty {
            print("[PartitionRegistry] \(orphanIdentifiers.count) orphaned data store(s) listed as \(PartitionMap.orphanPrefix)<uuid>")
        }
        persistMap()
    }

    // MARK: - Private

    private func livePartitionIds() -> Set<String> {
        Set(
            WindowRegistry.shared.allEntriesIncludingDetached()
                .flatMap { $0.tabStore.tabs.compactMap(\.partition) }
        )
    }

    private func sortedOrphans() -> [UUID] {
        orphanIdentifiers.sorted { $0.uuidString < $1.uuidString }
    }

    private func persistMap() {
        defaults.set(map.encoded(), forKey: Self.mapDefaultsKey)
    }
}
