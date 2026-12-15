import SwiftUI

/// Which recorded requests the network inspector lists.
struct NetworkRequestFilter: Equatable {
    static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE"]
    static let categories = ["HTML", "JSON", "JS", "CSS", "Image", "Font", "XML", "Other"]

    var text = ""
    var method: String?
    var category: String?
    var initiator: String?

    func matches(_ entry: NetworkTrafficStore.TrafficEntry) -> Bool {
        let needle = text.trimmingCharacters(in: .whitespaces)
        return (method == nil || entry.method == method)
            && (category == nil || entry.category == category)
            && (initiator == nil || entry.initiator == initiator)
            && (needle.isEmpty || entry.url.localizedCaseInsensitiveContains(needle))
    }

    /// "12 requests · 1.6 kB transferred", or "3 of 12 requests · …" while filtering.
    static func summary(shown: [NetworkTrafficStore.TrafficEntry], total: Int) -> String {
        let count = shown.count == total ? "\(total)" : "\(shown.count) of \(total)"
        let noun = total == 1 ? "request" : "requests"
        return "\(count) \(noun) · \(NetworkRequestFormat.bytes(shown.reduce(0) { $0 + $1.size })) transferred"
    }
}

enum NetworkRequestPalette {
    static func method(_ method: String) -> Color {
        switch method {
        case "GET": return .blue
        case "POST": return .green
        case "PUT", "PATCH": return .orange
        case "DELETE": return .red
        case "OPTIONS": return .purple
        default: return .secondary
        }
    }

    static func status(_ code: Int) -> Color {
        switch code {
        case 200..<300: return .green
        case 300..<400: return .orange
        case 400..<600: return .red
        default: return .secondary
        }
    }
}

/// Method, type and source menus. Each names its filter until a value is chosen.
struct NetworkRequestFilterMenus: View {
    @Binding var filter: NetworkRequestFilter

    var body: some View {
        HStack(spacing: 12) {
            menu("Method", "All Methods", NetworkRequestFilter.methods.map { ($0, $0) }, \.method)
            menu("Type", "All Types", NetworkRequestFilter.categories.map { ($0, $0) }, \.category)
            menu("Source", "All Sources", [("browser", "Page"), ("js", "Script")], \.initiator)
        }
    }

    private func menu(
        _ title: String,
        _ all: String,
        _ options: [(value: String, label: String)],
        _ path: WritableKeyPath<NetworkRequestFilter, String?>
    ) -> some View {
        Picker(title, selection: Binding(
            get: { filter[keyPath: path] ?? "" },
            set: { filter[keyPath: path] = $0.isEmpty ? nil : $0 }
        )) {
            Text(all).tag("")
            ForEach(options, id: \.value) { option in
                Text(option.label).tag(option.value)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
        .accessibilityIdentifier("browser.network.filter.\(title.lowercased())")
    }
}

/// One request in the list: what was asked for, where, and what came back.
struct NetworkRequestRow: View {
    let entry: NetworkTrafficStore.TrafficEntry
    #if os(macOS)
    /// A selected Mac row is filled with the accent colour, where the method and status colours
    /// would not read; they give way to the row's own text colour there.
    @Environment(\.backgroundProminence) private var prominence
    private var onAccent: Bool { prominence == .increased }
    #else
    private let onAccent = false
    #endif

    var body: some View {
        HStack(spacing: 12) {
            Text(entry.method)
                .font(.caption.weight(.bold))
                .foregroundColor(onAccent ? .primary : NetworkRequestPalette.method(entry.method))
                .lineLimit(1)
                .frame(width: 52, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(NetworkRequestFormat.name(entry.url))
                    .font(.body)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(origin)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text(entry.statusCode > 0 ? String(entry.statusCode) : NetworkRequestFormat.missing)
                    .font(.subheadline.weight(.bold))
                    .foregroundColor(onAccent ? .primary : NetworkRequestPalette.status(entry.statusCode))
                Text(cost)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private var origin: String {
        [NetworkRequestFormat.host(entry.url), entry.category].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Time and size; a value the page never reported is left out.
    private var cost: String {
        [
            entry.duration > 0 ? NetworkRequestFormat.duration(entry.duration) : nil,
            entry.size > 0 ? NetworkRequestFormat.bytes(entry.size) : nil
        ].compactMap { $0 }.joined(separator: " · ")
    }
}

/// Shown in place of the list when nothing was recorded or nothing matches.
struct NetworkRequestEmptyState: View {
    let hasRequests: Bool

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 36))
                .foregroundColor(.secondary)
            Text(hasRequests ? "No Matching Requests" : "No Requests")
                .font(.headline)
            Text(hasRequests
                ? "No requests match these filters."
                : "Load a page and its requests appear here.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
