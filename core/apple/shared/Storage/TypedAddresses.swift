import Foundation

/// The file is separate from browsing history. Only submitted web addresses
/// are added. A clear timestamp prevents older devices from restoring entries.
struct TypedAddresses: Codable, Equatable, Sendable {
    static let filename = "Kelpie Apple Addresses.json"
    private(set) var format = "kelpie-apple-addresses-1"
    private(set) var clearedAt: TimeInterval = 0
    private(set) var urls: [String: TimeInterval] = [:]

    static func webAddress(_ value: String) -> String? {
        guard value.utf8.count <= 2048,
              var parts = URLComponents(string: value),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil else { return nil }
        parts.query = nil
        parts.fragment = nil
        return parts.string
    }

    mutating func record(_ value: String, at date: TimeInterval = Date().timeIntervalSince1970) {
        guard let url = Self.webAddress(value) else { return }
        urls[url] = date
        merge(Self())
    }

    mutating func clear(at date: TimeInterval = Date().timeIntervalSince1970) {
        clearedAt = max(clearedAt, date)
        urls.removeAll()
    }

    mutating func merge(_ other: Self) {
        clearedAt = max(clearedAt, other.clearedAt)
        urls.merge(other.urls, uniquingKeysWith: max)
        urls = Dictionary(uniqueKeysWithValues: urls
            .filter { $0.value > clearedAt && Self.webAddress($0.key) == $0.key }
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .prefix(200)
            .map { ($0.key, $0.value) })
    }

    func completion(for input: String) -> AddressCompletion? {
        urls.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .lazy.compactMap { entry -> AddressCompletion? in
                if !input.contains("://"), let scheme = entry.key.range(of: "://") {
                    let address = String(entry.key[scheme.upperBound...])
                    guard AddressInput.resolve(address) == "https://" + address else { return nil }
                }
                return AddressCompletion(input: input, url: entry.key)
            }.first
    }

    static func synchronize(_ local: Self, in bookmark: Data) throws -> Self {
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        #else
        let options: URL.BookmarkResolutionOptions = [.withoutUI]
        #endif
        let folder = try URL(
            resolvingBookmarkData: bookmark,
            options: options,
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        )
        guard folder.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
        defer { folder.stopAccessingSecurityScopedResource() }
        let file = folder.appendingPathComponent(filename)
        var coordinationError: NSError?
        var result: Result<Self, Error> = .failure(CocoaError(.fileReadUnknown))
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forMerging, error: &coordinationError) { url in
            result = Result {
                let saved: Self
                do {
                    let metadata = try url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey])
                    guard metadata.isSymbolicLink != true, (metadata.fileSize ?? 0) <= 1_048_576 else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    saved = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                    saved = Self()
                }
                guard saved.format == local.format else { throw CocoaError(.fileReadCorruptFile) }
                var merged = saved
                merged.merge(local)
                if merged != saved || !FileManager.default.fileExists(atPath: url.path) {
                    try JSONEncoder().encode(merged).write(to: url, options: .atomic)
                }
                return merged
            }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }
}
