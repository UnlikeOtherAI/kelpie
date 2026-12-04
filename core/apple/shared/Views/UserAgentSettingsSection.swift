import SwiftUI

struct UserAgentSettingsSection: View {
    private enum Choice: String, CaseIterable {
        case engine = "Engine default"
        case test = "Kelpie test"
        case automation = "Kelpie automation"
        case custom = "Custom"

        var value: String {
            switch self {
            case .engine, .custom: return ""
            case .test: return "Kelpie-Test/1.0"
            case .automation: return "Kelpie-Automation/1.0"
            }
        }
    }

    @State private var saved: String
    @State private var choice: Choice
    @State private var custom: String

    init() {
        let value = BrowserUserAgent.savedOverride
        let selected = Choice.allCases.first { $0.value == value } ?? .custom
        _saved = State(initialValue: value)
        _choice = State(initialValue: selected)
        _custom = State(initialValue: selected == .custom ? value : "")
    }

    private var value: String { choice == .custom ? custom : choice.value }
    private var valid: Bool { BrowserUserAgent.isValid(value) && (choice != .custom || !value.isEmpty) }

    var body: some View {
        Section {
            Picker("User agent", selection: $choice) {
                ForEach(Choice.allCases, id: \.self) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            .accessibilityIdentifier("settings.user-agent.choice")

            if choice == .custom {
                TextField("Custom user agent", text: $custom)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .accessibilityIdentifier("settings.user-agent.custom")

                if !custom.isEmpty && !valid {
                    Text("Use printable ASCII without leading or trailing spaces.")
                        .foregroundStyle(.secondary)
                }
            }

            Button("Save user agent") {
                BrowserUserAgent.save(value)
                saved = value
            }
            .disabled(!valid || value == saved)
            .accessibilityIdentifier("settings.user-agent.save")
        } header: {
            Text("Browser identity")
        } footer: {
            Text("Applies to this browser profile after restarting Kelpie.")
        }
    }
}
