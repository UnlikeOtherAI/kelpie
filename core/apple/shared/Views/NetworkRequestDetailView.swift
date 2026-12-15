import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Everything recorded about one request, in the order a person debugging reads it.
struct NetworkRequestDetailView: View {
    let entry: NetworkTrafficStore.TrafficEntry

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Text(entry.method)
                            .foregroundColor(NetworkRequestPalette.method(entry.method))
                        Text(NetworkRequestFormat.status(entry.statusCode))
                            .foregroundColor(NetworkRequestPalette.status(entry.statusCode))
                    }
                    .font(.headline)
                    NetworkCopyableBlock(title: "Address", text: entry.url, isSection: false)
                }
                NetworkDetailSection(title: "General") {
                    NetworkDetailRow(label: "Type", value: entry.contentType.isEmpty ? NetworkRequestFormat.missing : entry.contentType)
                    NetworkDetailRow(label: "Size", value: entry.size > 0 ? NetworkRequestFormat.bytes(entry.size) : NetworkRequestFormat.missing)
                    NetworkDetailRow(
                        label: "Time",
                        value: entry.duration > 0 ? NetworkRequestFormat.duration(entry.duration) : NetworkRequestFormat.missing
                    )
                    NetworkDetailRow(label: "Started", value: NetworkRequestFormat.startedAt(entry.startTime))
                    NetworkDetailRow(label: "Source", value: entry.initiator == "js" ? "Script (fetch or XHR)" : "Page")
                }
                query
                headers("Request headers", entry.requestHeaders)
                if let body = entry.requestBody, !body.isEmpty {
                    NetworkCopyableBlock(title: "Request body", text: NetworkRequestFormat.body(body), isSection: true)
                }
                headers("Response headers", entry.responseHeaders)
                if let body = entry.responseBody, !body.isEmpty {
                    NetworkCopyableBlock(title: "Response body", text: NetworkRequestFormat.body(body), isSection: true)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("browser.network.detail")
    }

    @ViewBuilder private var query: some View {
        let parameters = NetworkRequestFormat.queryParameters(entry.url)
        if !parameters.isEmpty {
            NetworkDetailSection(title: "Query parameters") {
                ForEach(Array(parameters.enumerated()), id: \.offset) { _, parameter in
                    NetworkNamedValue(name: parameter.name, value: parameter.value)
                }
            }
        }
    }

    private func headers(_ title: String, _ headers: [String: String]) -> some View {
        NetworkDetailSection(title: headers.isEmpty ? title : "\(title) (\(headers.count))") {
            if headers.isEmpty {
                Text("None recorded.")
                    .foregroundColor(.secondary)
            } else {
                ForEach(headers.sorted { $0.key.lowercased() < $1.key.lowercased() }, id: \.key) { name, value in
                    NetworkNamedValue(name: name, value: value)
                }
            }
        }
    }
}

private struct NetworkDetailSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            NetworkSectionTitle(title: title)
            content
        }
    }
}

private struct NetworkSectionTitle: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundColor(.secondary)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A name on the left and its value, selectable and wrapping, on the right.
private struct NetworkDetailRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .foregroundColor(.secondary)
                .frame(width: 128, alignment: .leading)
            Text(value)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
    }
}

/// A header or query parameter: the name above its value. Names such as
/// `access-control-allow-credentials` do not fit a column beside the value on a phone.
private struct NetworkNamedValue: View {
    let name: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name)
                .font(.caption.weight(.medium))
                .foregroundColor(.secondary)
            Text(value.isEmpty ? NetworkRequestFormat.missing : value)
                .font(.callout)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A long value (address or body) in a monospaced block with a Copy control.
private struct NetworkCopyableBlock: View {
    /// Bodies longer than this are cut for display; Copy still takes the whole body.
    private static let previewLimit = 20_000

    let title: String
    let text: String
    /// Bodies get a section title and scroll sideways; the address wraps.
    let isSection: Bool
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if isSection {
                    NetworkSectionTitle(title: title)
                } else {
                    Text(title)
                        .font(.callout)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button(action: copy) {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.callout)
                        .frame(minHeight: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Copy \(title.lowercased())")
                .accessibilityIdentifier("browser.network.copy.\(title.lowercased().replacingOccurrences(of: " ", with: "-"))")
            }
            if isSection {
                ScrollView(.horizontal) { block.fixedSize(horizontal: true, vertical: false) }
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            } else {
                block
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private var block: some View {
        Text(shown)
            .font(.system(.footnote, design: .monospaced))
            .textSelection(.enabled)
            .padding(12)
    }

    private var shown: String {
        guard text.count > Self.previewLimit else { return text }
        return String(text.prefix(Self.previewLimit)) + "\n… (\(text.count - Self.previewLimit) more characters; Copy takes all of it)"
    }

    private func copy() {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
        copied = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            copied = false
        }
    }
}
