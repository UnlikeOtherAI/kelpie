@_implementationOnly import KelpieNative
import Foundation

/// In-memory navigation history with persistence to UserDefaults.
@MainActor
final class HistoryStore: ObservableObject {
    private static let instance = KelpieProfileValue<HistoryStore>()
    static var shared: HistoryStore { instance.get { HistoryStore() } }

    struct HistoryEntry: Identifiable, Codable {
        let id: UUID
        let url: String
        var title: String
        let timestamp: Date

        init(url: String, title: String) {
            self.id = UUID()
            self.url = url
            self.title = title
            self.timestamp = Date()
        }

        private enum EncodingKeys: String, CodingKey {
            case id
            case url
            case title
            case timestamp
        }

        private enum DecodingKeys: String, CodingKey {
            case id
            case url
            case title
            case timestamp
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: DecodingKeys.self)

            let identifier = try container.decodeIfPresent(String.self, forKey: .id) ?? ""
            id = UUID(uuidString: identifier) ?? UUID()
            url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
            title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
            timestamp = Self.decodeDate(from: container) ?? Date()
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: EncodingKeys.self)
            try container.encode(id.uuidString, forKey: .id)
            try container.encode(url, forKey: .url)
            try container.encode(title, forKey: .title)
            try container.encode(timestamp, forKey: .timestamp)
        }

        private static func decodeDate(from container: KeyedDecodingContainer<DecodingKeys>) -> Date? {
            if let date = try? container.decode(Date.self, forKey: .timestamp) {
                return date
            }
            if let string = try? container.decode(String.self, forKey: .timestamp),
               let date = HistoryStore.iso8601Formatter.date(from: string) {
                return date
            }
            return nil
        }
    }

    @Published private(set) var entries: [HistoryEntry] = []
    private(set) var clearGeneration = 0

    private static let maxEntries = 500
    private let key = "kelpie_history"
    private let storeHandle = kelpie_history_store_create()

    nonisolated(unsafe) fileprivate static let iso8601Formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    private let defaults = KelpieStorage.defaults

    private init() {
        load()
    }

    deinit {
        kelpie_history_store_destroy(storeHandle)
    }

    func record(url: String, title: String) {
        guard let storeHandle else { return }
        url.withCString { urlPointer in
            title.withCString { titlePointer in
                kelpie_history_store_record(storeHandle, urlPointer, titlePointer)
            }
        }
        refreshFromCore()
        persist()
    }

    func clear() {
        AddressSync.shared.clear()
        guard let storeHandle else { return }
        kelpie_history_store_clear(storeHandle)
        clearGeneration += 1
        entries = []
        persist()
        // Screenshots of visited sites are history too; favourites keep theirs.
        SitePreviewCapturer.shared.historyCleared()
        SitePreviewCache.shared.retainOnly(Set(BookmarkStore.shared.bookmarks.compactMap {
            URL(string: $0.url)?.host?.lowercased()
        }))
    }

    func remove(id: UUID) {
        guard let storeHandle else { return }
        let removed = id.uuidString.withCString { idPointer in
            kelpie_history_store_remove_by_id(storeHandle, idPointer)
        }
        guard removed != 0 else { return }
        entries.removeAll { $0.id == id }
        persist()
    }

    func updateLatestTitle(for url: String, title: String) {
        guard let storeHandle else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let first = entries.first, first.url == url, first.title != trimmed else { return }
        url.withCString { urlPointer in
            trimmed.withCString { titlePointer in
                kelpie_history_store_update_latest_title(storeHandle, urlPointer, titlePointer)
            }
        }
        entries[0].title = trimmed
        persist()
    }

    func bestURLCompletion(for query: String) -> String? {
        guard let storeHandle else { return nil }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        return trimmed.withCString { queryPointer in
            guard let pointer = kelpie_history_store_best_url_completion(storeHandle, queryPointer) else {
                return nil
            }
            defer { kelpie_free_string(pointer) }
            let result = String(cString: pointer)
            return result.isEmpty ? nil : result
        }
    }

    func toJSON() -> [[String: Any]] {
        entries.reversed().map { entry in
            [
                "id": entry.id.uuidString,
                "url": entry.url,
                "title": entry.title,
                "timestamp": Self.iso8601Formatter.string(from: entry.timestamp)
            ]
        }
    }

    private func load() {
        guard let storeHandle else { return }

        autoreleasepool {
            let persistedJSON = loadPersistedJSON() ?? "[]"
            persistedJSON.withCString { jsonPointer in
                kelpie_history_store_load_json(storeHandle, jsonPointer)
            }
            refreshFromCore()
        }
    }

    private func refreshFromCore() {
        guard let json = exportedJSON() else {
            entries = []
            return
        }

        var decoded = Self.decodeEntries(from: json.data(using: .utf8) ?? Data()) ?? []
        if decoded.count > Self.maxEntries {
            decoded = Array(decoded.suffix(Self.maxEntries))
        }
        entries = Array(decoded.reversed())
    }

    private func persist() {
        let payload = Self.jsonData(from: entries.map(Self.persistedJSONObject)) ?? Data("[]".utf8)
        defaults.set(payload, forKey: key)
    }

    private func exportedJSON() -> String? {
        guard let storeHandle else { return nil }
        guard let rawPointer = kelpie_history_store_to_json(storeHandle) else { return nil }
        defer { kelpie_free_string(rawPointer) }
        return String(cString: rawPointer)
    }

    private func loadPersistedJSON() -> String? {
        if let data = defaults.data(forKey: key) {
            return normalizedPersistedJSON(from: data)
        }

        if let string = defaults.string(forKey: key) {
            return normalizedPersistedJSON(from: Data(string.utf8))
        }

        return nil
    }

    private func normalizedPersistedJSON(from data: Data) -> String? {
        guard let decoded = Self.decodeEntries(from: data) else { return nil }
        return Self.makeJSONString(from: decoded.map(Self.persistedJSONObject))
    }

    private static func decodeEntries(from data: Data) -> [HistoryEntry]? {
        let decoder = JSONDecoder()
        return try? decoder.decode([HistoryEntry].self, from: data)
    }

    private static func persistedJSONObject(for entry: HistoryEntry) -> [String: Any] {
        [
            "id": entry.id.uuidString,
            "url": entry.url,
            "title": entry.title,
            "timestamp": iso8601Formatter.string(from: entry.timestamp)
        ]
    }

    private static func makeJSONString(from object: Any) -> String? {
        guard let data = jsonData(from: object) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func jsonData(from object: Any) -> Data? {
        guard JSONSerialization.isValidJSONObject(object) else { return nil }
        return try? JSONSerialization.data(withJSONObject: object)
    }
}
