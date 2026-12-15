import SwiftUI
import UniformTypeIdentifiers

struct AddressSyncControls: View {
    @ObservedObject private var sync = AddressSync.shared
    @State private var choosingFolder = false

    var body: some View {
        HStack {
            #if os(macOS)
            AppKitToolbarButton(
                systemName: sync.connected ? "icloud" : "icloud.and.arrow.up",
                accessibilityID: "browser.history.address-sync",
                accessibilityLabel: sync.connected ? "Disconnect address sync" : "Choose iCloud Drive folder",
                action: toggle
            )
            Text(sync.connected ? "Address sync on" : "Sync addresses in iCloud Drive")
                .font(.caption)
            #else
            Button(sync.connected ? "Disconnect address sync" : "Sync addresses", action: toggle)
                .accessibilityIdentifier("browser.history.address-sync")
            #endif
            if sync.failed {
                Text("Use a writable folder in iCloud Drive.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let folder) = result { sync.connect(folder) }
        }
        .onAppear { sync.requestSync() }
    }

    private func toggle() {
        if sync.connected {
            sync.disconnect()
        } else {
            choosingFolder = true
        }
    }
}
