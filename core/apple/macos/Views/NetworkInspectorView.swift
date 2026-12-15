import SwiftUI

/// macOS network traffic inspector: the recorded requests beside the selected one.
struct NetworkInspectorView: View {
    @ObservedObject var store = NetworkTrafficStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var filter = NetworkRequestFilter()

    var body: some View {
        AppKitFirstMouseSheetContainer {
            VStack(spacing: 0) {
                header
                Divider()
                HStack(spacing: 0) {
                    requestList
                        .frame(width: 400)
                    Divider()
                    detail
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        // The size sits outside the AppKit container: a frame inside it never
        // reaches the sheet, which then stays smaller than its own content.
        .frame(width: 1000, height: 640)
    }

    private var filteredEntries: [EnumeratedSequence<[NetworkTrafficStore.TrafficEntry]>.Element] {
        store.entries.enumerated().filter { filter.matches($0.element) }
    }

    private var header: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Text("Network")
                    .font(.title2.weight(.semibold))
                Spacer()
                AppKitPairingButton(
                    title: "Clear",
                    style: .normal,
                    accessibilityID: "browser.network.clear",
                    action: { store.clear() }
                )
                .frame(width: 80, height: 34)
                AppKitPairingButton(
                    title: "Done",
                    style: .destructiveDefault,
                    accessibilityID: "browser.network.done",
                    action: { dismiss() }
                )
                .frame(width: 92, height: 34)
            }
            HStack(spacing: 12) {
                TextField("Filter by address", text: $filter.text)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 260)
                    .accessibilityIdentifier("browser.network.filter")
                NetworkRequestFilterMenus(filter: $filter)
                Spacer()
                Text(NetworkRequestFilter.summary(shown: filteredEntries.map(\.element), total: store.entries.count))
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    @ViewBuilder private var requestList: some View {
        if filteredEntries.isEmpty {
            NetworkRequestEmptyState(hasRequests: !store.entries.isEmpty)
        } else {
            List(filteredEntries, id: \.element.id) { item in
                Button {
                    store.selectedIndex = item.offset
                } label: {
                    NetworkRequestRow(entry: item.element)
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4))
                .listRowBackground(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(item.offset == store.selectedIndex ? Color.accentColor.opacity(0.18) : Color.clear)
                )
            }
            .listStyle(.inset)
            .accessibilityIdentifier("browser.network.list")
        }
    }

    @ViewBuilder private var detail: some View {
        if let entry = store.selectedEntry {
            VStack(alignment: .leading, spacing: 0) {
                Text(NetworkRequestFormat.name(entry.url))
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                NetworkRequestDetailView(entry: entry)
                    .id(entry.id)
            }
        } else {
            ContentUnavailableView(
                "No Request Selected",
                systemImage: "antenna.radiowaves.left.and.right",
                description: Text("Select a request to see its address, headers and body.")
            )
        }
    }
}
