import SwiftUI

struct CompatibilitySettings: View {
    let router: Router
    let tabId: String
    @ObservedObject var mode: TabCompatibility
    @State private var pending = false
    @State private var failure: String?

    var body: some View {
        Section {
            #if os(macOS)
            CompatibilityButton(title: "Compatibility mode", checked: mode.enabled, active: !pending) {
                change(!mode.enabled)
            }
            if mode.enabled {
                CompatibilityButton(title: "Refresh browser identity", checked: nil, active: !pending) { change(nil) }
            }
            #else
            Toggle("Compatibility mode", isOn: Binding(get: { mode.enabled }, set: { change($0) }))
                .disabled(pending)
                .accessibilityIdentifier("settings.compatibility")
            if mode.enabled {
                Button("Refresh browser identity") { change(nil) }
                    .disabled(pending)
                    .accessibilityIdentifier("settings.compatibility.refresh")
            }
            #endif
            if let failure { Text(failure).foregroundStyle(.red) }
        } header: {
            Text("This tab")
        } footer: {
            Text(explanation)
        }
    }

    private var explanation: String {
        if pending { return "Waiting for browser details…" }
        if mode.enabled { return "Using the saved browser identity. Reload the page or navigate to test it." }
        return "Use the default browser’s user agent for this tab. First use opens that browser for local capture."
    }

    private func change(_ enabled: Bool?) {
        guard !pending else { return }
        pending = true
        failure = nil
        Task { @MainActor in
            defer { pending = false }
            var body: [String: Any] = ["tabId": tabId]
            if let enabled { body["enabled"] = enabled }
            let method = enabled == nil ? "refresh-compatibility-mode" : "set-compatibility-mode"
            let result = await router.handle(method: method, body: body)
            if result.json["success"] as? Bool != true {
                failure = (result.json["error"] as? [String: Any])?["message"] as? String ?? "Could not change compatibility mode."
            }
        }
    }
}

#if os(macOS)
private struct CompatibilityButton: NSViewRepresentable {
    let title: String
    let checked: Bool?
    let active: Bool
    let action: () -> Void

    final class Control: NSButton {
        var invoke: () -> Void = {}
        @objc func clicked() { invoke() }
    }

    func makeNSView(context: Context) -> Control {
        let button = Control()
        if checked != nil {
            button.setButtonType(.switch)
        } else {
            button.bezelStyle = .rounded
        }
        button.target = button
        button.action = #selector(Control.clicked)
        button.setAccessibilityIdentifier(checked == nil ? "settings.compatibility.refresh" : "settings.compatibility")
        return button
    }

    func updateNSView(_ button: Control, context: Context) {
        button.title = title
        button.isEnabled = active
        button.state = checked == true ? .on : .off
        button.invoke = action
    }
}
#endif
