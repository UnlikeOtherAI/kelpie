import Combine
import Foundation

@MainActor
final class AddressSync: ObservableObject {
    private static let instance = KelpieProfileValue<AddressSync>()
    static var shared: AddressSync { instance.get { AddressSync() } }

    private let defaults = KelpieStorage.defaults
    private var bookmark: Data?
    private var local = TypedAddresses()
    private var sharedAddresses = TypedAddresses()
    private var pending = false
    private var busy = false
    private var lastRefresh = Date.distantPast
    @Published private(set) var connected = false
    @Published private(set) var failed = false
    @Published private(set) var suggestions = TypedAddresses()

    private init() {
        bookmark = defaults.data(forKey: "addressSyncFolder")
        if let data = defaults.data(forKey: "typedAddresses"),
           let saved = try? JSONDecoder().decode(TypedAddresses.self, from: data) {
            local = saved
            suggestions = saved
        }
        connected = bookmark != nil
    }

    func connect(_ folder: URL) {
        do {
            let access = folder.startAccessingSecurityScopedResource()
            defer { if access { folder.stopAccessingSecurityScopedResource() } }
            guard try folder.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem == true else {
                throw CocoaError(.fileReadNoPermission)
            }
            #if os(macOS)
            let options: URL.BookmarkCreationOptions = .withSecurityScope
            #else
            let options: URL.BookmarkCreationOptions = []
            #endif
            bookmark = try folder.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
            defaults.set(bookmark, forKey: "addressSyncFolder")
            connected = true
            sharedAddresses = TypedAddresses()
            publishSuggestions()
            requestSync(force: true)
        } catch {
            failed = true
        }
    }

    func disconnect() {
        bookmark = nil
        defaults.removeObject(forKey: "addressSyncFolder")
        connected = false
        failed = false
        sharedAddresses = TypedAddresses()
        publishSuggestions()
    }

    func record(input: String, resolved: String) {
        // Resolution maps bare search words to Google URLs. Store only inputs
        // that actually resolve to an address the person entered.
        guard let address = TypedAddresses.webAddress(resolved),
              !input.isEmpty,
              resolved == input || resolved == "https://" + input else { return }
        local.record(address)
        didChangeLocal()
    }

    func clear() {
        local.clear()
        sharedAddresses = TypedAddresses()
        didChangeLocal()
    }

    func requestSync(force: Bool = false) {
        guard let bookmark, force || Date().timeIntervalSince(lastRefresh) >= 5 else { return }
        if busy {
            pending = pending || force
            return
        }
        busy = true
        lastRefresh = Date()
        let snapshot = local
        Task {
            let result = await Task.detached(priority: .utility) {
                Result { try TypedAddresses.synchronize(snapshot, in: bookmark) }
            }.value
            busy = false
            if bookmark == self.bookmark {
                switch result {
                case .success(let addresses):
                    sharedAddresses = addresses
                    publishSuggestions()
                    failed = false
                case .failure:
                    failed = true
                }
            }
            if pending {
                pending = false
                requestSync(force: true)
            }
        }
    }

    private func didChangeLocal() {
        if let data = try? JSONEncoder().encode(local) { defaults.set(data, forKey: "typedAddresses") }
        publishSuggestions()
        requestSync(force: true)
    }

    private func publishSuggestions() {
        var updated = sharedAddresses
        updated.merge(local)
        if suggestions != updated { suggestions = updated }
    }
}
