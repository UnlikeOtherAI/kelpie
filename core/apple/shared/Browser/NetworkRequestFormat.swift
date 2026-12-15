import Foundation

/// How a recorded request is worded in the network inspector. The rules match the
/// other platforms so the same request reads the same everywhere.
enum NetworkRequestFormat {
    /// Shown where a value was never recorded, such as the status of a page load.
    static let missing = "—"

    private static let posix = Locale(identifier: "en_US_POSIX")
    private static let reasons: [Int: String] = [
        200: "OK",
        201: "Created",
        202: "Accepted",
        204: "No Content",
        206: "Partial Content",
        301: "Moved Permanently",
        302: "Found",
        303: "See Other",
        304: "Not Modified",
        307: "Temporary Redirect",
        308: "Permanent Redirect",
        400: "Bad Request",
        401: "Unauthorized",
        403: "Forbidden",
        404: "Not Found",
        405: "Method Not Allowed",
        408: "Request Timeout",
        409: "Conflict",
        410: "Gone",
        422: "Unprocessable Content",
        429: "Too Many Requests",
        500: "Internal Server Error",
        501: "Not Implemented",
        502: "Bad Gateway",
        503: "Service Unavailable",
        504: "Gateway Timeout"
    ]

    /// The last path segment with its query, or the host when the path is empty.
    static func name(_ url: String) -> String {
        guard let rest = afterScheme(url) else { return url }
        guard let pathStart = rest.firstIndex(where: { "/?#".contains($0) }) else { return String(rest) }
        let host = rest[..<pathStart]
        let path = rest[pathStart...].prefix { $0 != "#" }
        let query = path.firstIndex(of: "?").map { String(path[$0...]) } ?? ""
        var segments = path.prefix { $0 != "?" }
        while segments.last == "/" { segments.removeLast() }
        let last = segments.lastIndex(of: "/").map { segments[segments.index(after: $0)...] } ?? segments
        return (last.isEmpty ? String(host) : String(last)) + query
    }

    /// The host, with its port when the address names one.
    static func host(_ url: String) -> String {
        guard let rest = afterScheme(url) else { return "" }
        let authority = rest.prefix { !"/?#".contains($0) }
        return authority.lastIndex(of: "@").map { String(authority[authority.index(after: $0)...]) } ?? String(authority)
    }

    /// Decimal units: "512 B", "1.6 kB", "2.4 MB".
    static func bytes(_ bytes: Int) -> String {
        if bytes < 1000 { return "\(max(0, bytes)) B" }
        return bytes < 1_000_000 ? decimal(Double(bytes) / 1000, "kB") : decimal(Double(bytes) / 1_000_000, "MB")
    }

    /// "57 ms" below a second, "1.24 s" from there.
    static func duration(_ milliseconds: Int) -> String {
        if milliseconds < 1000 { return "\(max(0, milliseconds)) ms" }
        return String(format: "%.2f s", locale: posix, Double(milliseconds) / 1000)
    }

    /// "200 OK"; a status the page never reported is `missing`.
    static func status(_ code: Int) -> String {
        guard code > 0 else { return missing }
        return reasons[code].map { "\(code) \($0)" } ?? String(code)
    }

    /// Decoded query pairs in the order the address lists them.
    static func queryParameters(_ url: String) -> [(name: String, value: String)] {
        let beforeFragment = url.prefix { $0 != "#" }
        guard let mark = beforeFragment.firstIndex(of: "?") else { return [] }
        return beforeFragment[beforeFragment.index(after: mark)...]
            .split(separator: "&", omittingEmptySubsequences: true)
            .map { pair in
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                return (name: decode(parts.first.map(String.init) ?? ""), value: decode(parts.count > 1 ? String(parts[1]) : ""))
            }
    }

    /// The local clock time a request started at.
    static func startedAt(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = posix
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }

    /// JSON is indented for reading; anything else is returned as recorded.
    static func body(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("["),
              let object = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)),
              let pretty = try? JSONSerialization.data(
                  withJSONObject: object,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ),
              let formatted = String(bytes: pretty, encoding: .utf8) else {
            return text
        }
        return formatted
    }

    private static func afterScheme(_ url: String) -> Substring? {
        url.range(of: "://").map { url[$0.upperBound...] }
    }

    private static func decimal(_ value: Double, _ unit: String) -> String {
        String(format: value < 10 ? "%.1f %@" : "%.0f %@", locale: posix, value, unit)
    }

    private static func decode(_ value: String) -> String {
        let spaced = value.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }
}
