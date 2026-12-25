@_implementationOnly import KelpieNative
import Foundation

/// Captures HTTP request/response traffic via JS injection for the network inspector.
final class NetworkTrafficStore: ObservableObject {
    private static let instance = KelpieProfileValue<NetworkTrafficStore>()
    static var shared: NetworkTrafficStore { instance.get { NetworkTrafficStore() } }

    struct TrafficEntry: Identifiable, Codable, Sendable {
        let id: UUID
        let method: String
        let url: String
        let statusCode: Int
        let contentType: String
        let requestHeaders: [String: String]
        let responseHeaders: [String: String]
        let requestBody: String?
        let responseBody: String?
        let startTime: Date
        let duration: Int // ms
        let size: Int // bytes
        let initiator: String  // "browser" or "js"

        /// Simplified content type category for filtering.
        var category: String {
            if contentType.contains("json") { return "JSON" }
            if contentType.contains("html") { return "HTML" }
            if contentType.contains("css") { return "CSS" }
            if contentType.contains("javascript") || contentType.contains("ecmascript") { return "JS" }
            if contentType.contains("image") { return "Image" }
            if contentType.contains("font") { return "Font" }
            if contentType.contains("xml") { return "XML" }
            return "Other"
        }
    }

    @Published private(set) var entries: [TrafficEntry] = []
    /// Index of the entry currently being inspected in the UI (LLM can read this).
    @Published var selectedIndex: Int? {
        didSet {
            syncSelectionToCore()
        }
    }

    var selectedEntry: TrafficEntry? {
        guard let idx = selectedIndex, entries.indices.contains(idx) else { return nil }
        return entries[idx]
    }

    private let persistence: NetworkTrafficPersistence
    private let storeHandle = kelpie_network_traffic_store_create()
    private var isSynchronizingSelection = false
    private static let maxBodyBytes = 16 * 1024
    private static let memoryTrimKeepRecentBodies = 100

    fileprivate static let iso8601Formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    init(persistence: NetworkTrafficPersistence = NetworkTrafficPersistence()) {
        self.persistence = persistence
        let directory = persistence.fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileProtection.setComplete(at: directory)
            if FileManager.default.fileExists(atPath: persistence.fileURL.path) {
                try FileProtection.setComplete(at: persistence.fileURL)
            }
        } catch { NSLog("[NetworkTrafficStore] File protection failed: %@", error.localizedDescription) }
        load()
    }

    deinit {
        kelpie_network_traffic_store_destroy(storeHandle)
    }

    func append(_ entry: TrafficEntry) {
        guard let storeHandle else { return }
        guard let entryJSON = Self.makeJSONString(from: entryPayload(for: entry)) else { return }

        let appended = entryJSON.withCString { jsonPointer in
            kelpie_network_traffic_store_append_json(storeHandle, jsonPointer)
        }
        guard appended == 1 else { return }

        let normalized = Self.normalizeEntry(entry)
        entries.append(normalized)
        let removed = entries.count - Int(kelpie_network_traffic_store_count(storeHandle))
        if removed > 0 { entries.removeFirst(removed) }
        synchronizeSelectionFromCore()
        persistence.save(entries)
    }

    /// Release retained request/response bodies on older non-selected entries under memory pressure.
    func trimMemory() {
        if let storeHandle {
            kelpie_network_traffic_store_trim_old_bodies(storeHandle, Int32(Self.memoryTrimKeepRecentBodies))
        }
        let keepFrom = max(0, entries.count - Self.memoryTrimKeepRecentBodies)
        guard keepFrom > 0 else { return }
        var changed = false
        for idx in 0..<keepFrom where idx != selectedIndex {
            let item = entries[idx]
            if item.requestBody != nil || item.responseBody != nil {
                entries[idx] = TrafficEntry(
                    id: item.id,
                    method: item.method,
                    url: item.url,
                    statusCode: item.statusCode,
                    contentType: item.contentType,
                    requestHeaders: item.requestHeaders,
                    responseHeaders: item.responseHeaders,
                    requestBody: nil,
                    responseBody: nil,
                    startTime: item.startTime,
                    duration: item.duration,
                    size: item.size,
                    initiator: item.initiator
                )
                changed = true
            }
        }
        if changed { persistence.flush() }
    }

    func appendDocumentNavigation(
        url: String,
        statusCode: Int,
        contentType: String,
        responseHeaders: [String: String] = [:],
        size: Int = 0,
        startedAt: Date
    ) {
        append(TrafficEntry(
            id: UUID(),
            method: "GET",
            url: url,
            statusCode: statusCode,
            contentType: contentType,
            requestHeaders: [:],
            responseHeaders: responseHeaders,
            requestBody: nil,
            responseBody: nil,
            startTime: startedAt,
            duration: max(0, Int(Date().timeIntervalSince(startedAt) * 1000)),
            size: max(0, size),
            initiator: "browser"
        ))
    }

    func clear() {
        guard let storeHandle else { return }
        kelpie_network_traffic_store_clear(storeHandle)
        entries = []
        updateSelectedIndex(nil)
        persistence.save(entries)
        persistence.flush()
    }

    /// Finish the last coalesced write before normal application termination.
    func flush() { persistence.flush() }

    /// Real HTTP status codes captured from `WKNavigationResponse` for main-frame
    /// document navigations, keyed by absolute URL (most recent navigation wins).
    /// The Performance API does not expose `responseStatus` for document
    /// navigations, so the network log must source document status from here.
    func documentNavigationStatuses() -> [String: Int] {
        var statuses: [String: Int] = [:]
        for entry in entries where entry.initiator == "browser" && entry.statusCode > 0 {
            statuses[entry.url] = entry.statusCode
        }
        return statuses
    }

    func entryToJSON(_ entry: TrafficEntry) -> [String: Any] {
        [
            "id": entry.id.uuidString,
            "method": entry.method,
            "url": entry.url,
            "statusCode": entry.statusCode,
            "contentType": entry.contentType,
            "category": entry.category,
            "initiator": entry.initiator,
            "requestHeaders": entry.requestHeaders,
            "responseHeaders": entry.responseHeaders,
            "requestBody": entry.requestBody ?? "",
            "responseBody": entry.responseBody ?? "",
            "startTime": Self.iso8601Formatter.string(from: entry.startTime),
            "duration": entry.duration,
            "size": entry.size
        ]
    }

    func toSummaryJSON(
        method: String? = nil,
        category: String? = nil,
        statusRange: String? = nil,
        urlPattern: String? = nil
    ) -> [[String: Any]] {
        guard let storeHandle else { return [] }

        var summaryJSON: String?
        Self.withOptionalCString(method) { methodPointer in
            Self.withOptionalCString(category) { categoryPointer in
                Self.withOptionalCString(statusRange) { statusRangePointer in
                    Self.withOptionalCString(urlPattern) { urlPatternPointer in
                        guard let rawPointer = kelpie_network_traffic_store_to_summary_json(
                            storeHandle,
                            methodPointer,
                            categoryPointer,
                            statusRangePointer,
                            urlPatternPointer
                        ) else {
                            return
                        }
                        defer { kelpie_free_string(rawPointer) }
                        summaryJSON = String(cString: rawPointer)
                    }
                }
            }
        }

        return Self.decodeSummary(from: summaryJSON)
    }

    private func load() {
        guard let storeHandle else { return }
        autoreleasepool {
            guard let decoded = loadPersistedEntries() else { return }
            var normalized: [TrafficEntry] = []
            normalized.reserveCapacity(decoded.count)
            for entry in decoded {
                autoreleasepool {
                    let bounded = Self.normalizeEntry(entry)
                    guard let entryJSON = Self.makeJSONString(from: entryPayload(for: bounded)) else { return }
                    let appended = entryJSON.withCString { kelpie_network_traffic_store_append_json(storeHandle, $0) }
                    if appended == 1 { normalized.append(bounded) }
                }
            }
            let count = Int(kelpie_network_traffic_store_count(storeHandle))
            if normalized.count > count {
                normalized.removeFirst(normalized.count - count)
            }
            entries = normalized
            synchronizeSelectionFromCore()
        }
        if persistence.hasLegacyData { persistence.save(entries) }
    }

    private func syncSelectionToCore() {
        guard !isSynchronizingSelection else { return }
        guard let storeHandle else { return }
        guard let index = selectedIndex else {
            kelpie_network_traffic_store_clear_selection(storeHandle)
            return
        }
        guard entries.indices.contains(index) else { return }

        let selected = kelpie_network_traffic_store_select(storeHandle, Int32(index))
        if selected == 1 {
            synchronizeSelectionFromCore()
        }
    }

    private func synchronizeSelectionFromCore() {
        guard let storeHandle else {
            updateSelectedIndex(nil)
            return
        }

        let index = kelpie_network_traffic_store_selected_index(storeHandle)
        updateSelectedIndex(index >= 0 ? Int(index) : nil)
    }

    private func updateSelectedIndex(_ index: Int?) {
        isSynchronizingSelection = true
        selectedIndex = index
        isSynchronizingSelection = false
    }

    private func loadPersistedEntries() -> [TrafficEntry]? {
        if let data = persistence.load() {
            if let decoded = Self.decodeEntries(from: data) { return decoded }
            persistence.preserveUnreadableFile()
        }
        if let legacy = persistence.legacyData { return Self.decodeEntries(from: legacy) }
        return nil
    }

    private static func normalizeEntry(_ entry: TrafficEntry) -> TrafficEntry {
        TrafficEntry(
            id: entry.id,
            method: String(bytes: entry.method.utf8.map { (97...122).contains($0) ? $0 - 32 : $0 }, encoding: .utf8) ?? entry.method,
            url: entry.url,
            statusCode: Int(Int32(truncatingIfNeeded: entry.statusCode)),
            contentType: entry.contentType,
            requestHeaders: entry.requestHeaders,
            responseHeaders: entry.responseHeaders,
            requestBody: boundedBody(entry.requestBody),
            responseBody: boundedBody(entry.responseBody),
            startTime: iso8601Formatter.date(from: iso8601Formatter.string(from: entry.startTime)) ?? entry.startTime,
            duration: max(0, Int(Int32(truncatingIfNeeded: entry.duration))),
            size: max(0, entry.size),
            initiator: entry.initiator
        )
    }

    private static func boundedBody(_ body: String?) -> String? {
        guard let body, !body.isEmpty else { return nil }
        let utf8 = body.utf8
        guard utf8.count > maxBodyBytes else { return body }
        var end = utf8.index(utf8.startIndex, offsetBy: maxBodyBytes)
        while end > utf8.startIndex && end.samePosition(in: body) == nil {
            end = utf8.index(before: end)
        }
        return String(body[..<end])
    }

    private func entryPayload(for entry: TrafficEntry) -> [String: Any] {
        var payload = entryToJSON(entry)
        if entry.requestBody == nil {
            payload["requestBody"] = NSNull()
        }
        if entry.responseBody == nil {
            payload["responseBody"] = NSNull()
        }
        return payload
    }

    private static func decodeEntries(from json: String?) -> [TrafficEntry]? {
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return decodeEntries(from: data)
    }

    private static func decodeEntries(from data: Data) -> [TrafficEntry]? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let array = object as? [[String: Any]] else {
            return nil
        }

        return array.compactMap(Self.decodeEntry)
    }

    private static func decodeEntry(from object: [String: Any]) -> TrafficEntry? {
        let method = stringValue(in: object, keys: ["method"])
        let url = stringValue(in: object, keys: ["url"])
        guard let method, !method.isEmpty, let url, !url.isEmpty else { return nil }

        let identifier = stringValue(in: object, keys: ["id"]).flatMap(UUID.init(uuidString:)) ?? UUID()
        let startTime = dateValue(in: object, keys: ["start_time", "startTime"]) ?? Date()

        return TrafficEntry(
            id: identifier,
            method: method,
            url: url,
            statusCode: intValue(in: object, keys: ["status_code", "statusCode"]),
            contentType: stringValue(in: object, keys: ["content_type", "contentType"]) ?? "",
            requestHeaders: dictionaryValue(in: object, keys: ["request_headers", "requestHeaders"]),
            responseHeaders: dictionaryValue(in: object, keys: ["response_headers", "responseHeaders"]),
            requestBody: optionalStringValue(in: object, keys: ["request_body", "requestBody"]),
            responseBody: optionalStringValue(in: object, keys: ["response_body", "responseBody"]),
            startTime: startTime,
            duration: max(0, intValue(in: object, keys: ["duration"])),
            size: max(0, intValue(in: object, keys: ["size"])),
            initiator: stringValue(in: object, keys: ["initiator"]) ?? "browser"
        )
    }

    private static func decodeSummary(from json: String?) -> [[String: Any]] {
        guard let json, let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let array = object as? [[String: Any]] else {
            return []
        }

        return array.map { item in
            [
                "index": intValue(in: item, keys: ["index"]),
                "method": stringValue(in: item, keys: ["method"]) ?? "",
                "url": stringValue(in: item, keys: ["url"]) ?? "",
                "statusCode": intValue(in: item, keys: ["status_code", "statusCode"]),
                "contentType": stringValue(in: item, keys: ["content_type", "contentType"]) ?? "",
                "category": stringValue(in: item, keys: ["category"]) ?? "",
                "duration": intValue(in: item, keys: ["duration"]),
                "size": intValue(in: item, keys: ["size"])
            ]
        }
    }

    private static func persistedJSONObject(for entry: TrafficEntry) -> [String: Any] {
        [
            "id": entry.id.uuidString,
            "method": entry.method,
            "url": entry.url,
            "statusCode": entry.statusCode,
            "contentType": entry.contentType,
            "initiator": entry.initiator,
            "requestHeaders": entry.requestHeaders,
            "responseHeaders": entry.responseHeaders,
            "requestBody": entry.requestBody ?? NSNull(),
            "responseBody": entry.responseBody ?? NSNull(),
            "startTime": iso8601Formatter.string(from: entry.startTime),
            "duration": entry.duration,
            "size": entry.size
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

    private static func withOptionalCString<Result>(
        _ value: String?,
        _ body: (UnsafePointer<CChar>?) -> Result
    ) -> Result {
        guard let value else { return body(nil) }
        return value.withCString(body)
    }

    private static func stringValue(in object: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = object[key] as? String {
                return value
            }
        }
        return nil
    }

    private static func optionalStringValue(in object: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if object[key] is NSNull {
                return nil
            }
            if let value = object[key] as? String {
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    private static func intValue(in object: [String: Any], keys: [String]) -> Int {
        for key in keys {
            if let value = object[key] as? Int {
                return value
            }
            if let value = object[key] as? NSNumber {
                return value.intValue
            }
        }
        return 0
    }

    private static func dictionaryValue(in object: [String: Any], keys: [String]) -> [String: String] {
        for key in keys {
            guard let raw = object[key] as? [String: Any] else { continue }
            return raw.reduce(into: [:]) { result, element in
                if let value = element.value as? String {
                    result[element.key] = value
                }
            }
        }
        return [:]
    }

    private static func dateValue(in object: [String: Any], keys: [String]) -> Date? {
        for key in keys {
            if let value = object[key] as? String,
               let date = iso8601Formatter.date(from: value) {
                return date
            }
            if let value = object[key] as? NSNumber {
                return Date(timeIntervalSinceReferenceDate: value.doubleValue)
            }
        }
        return nil
    }
}
