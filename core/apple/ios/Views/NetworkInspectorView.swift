import SwiftUI

/// Network traffic inspector: the recorded requests, then one request in full.
struct NetworkInspectorView: View {
    @ObservedObject var store = NetworkTrafficStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var filter = NetworkRequestFilter()

    var body: some View {
        let filtered = filteredEntries
        NavigationStack {
            VStack(spacing: 0) {
                filterBar(filtered: filtered)
                Divider()
                if filtered.isEmpty {
                    NetworkRequestEmptyState(hasRequests: !store.entries.isEmpty)
                } else {
                    List(filtered, id: \.element.id) { item in
                        NavigationLink {
                            NetworkRequestDetailView(entry: item.element)
                                .navigationTitle(NetworkRequestFormat.name(item.element.url))
                                .navigationBarTitleDisplayMode(.inline)
                                .toolbar { doneItem }
                                .onAppear { store.selectedIndex = item.offset }
                        } label: {
                            NetworkRequestRow(entry: item.element)
                        }
                    }
                    .listStyle(.plain)
                    .accessibilityIdentifier("browser.network.list")
                }
            }
            .navigationTitle("Network")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Clear", role: .destructive) { store.clear() }
                        .disabled(store.entries.isEmpty)
                        .accessibilityIdentifier("browser.network.clear")
                }
                doneItem
            }
            .searchable(text: $filter.text, prompt: "Filter by address")
        }
    }

    private var doneItem: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button("Done") { dismiss() }
                .accessibilityIdentifier("browser.network.done")
        }
    }

    private var filteredEntries: [EnumeratedSequence<[NetworkTrafficStore.TrafficEntry]>.Element] {
        store.entries.enumerated().filter { filter.matches($0.element) }
    }

    private func filterBar(filtered: [EnumeratedSequence<[NetworkTrafficStore.TrafficEntry]>.Element]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                NetworkRequestFilterMenus(filter: $filter)
                    .padding(.horizontal, 16)
            }
            Text(NetworkRequestFilter.summary(shown: filtered.map(\.element), total: store.entries.count))
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.horizontal, 20)
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
