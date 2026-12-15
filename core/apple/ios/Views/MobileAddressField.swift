import SwiftUI
import UIKit

struct MobileAddressField: View {
    let currentURL: String
    let placeholder: String
    let fontSize: CGFloat
    var displaysDomain = false
    @Binding var isFocused: Bool
    let onNavigate: (String) -> Void

    @ObservedObject private var history = HistoryStore.shared
    @ObservedObject private var addressSync = AddressSync.shared
    @State private var text = ""
    @State private var canComplete = false

    private func completion(for input: String, eligible: Bool) -> AddressCompletion? {
        guard eligible, input != currentURL else { return nil }
        return AddressCompletion(input: input, url: history.bestURLCompletion(for: input))
            ?? addressSync.suggestions.completion(for: input)
    }

    var body: some View {
        let suggestion = completion(for: text, eligible: isFocused && canComplete)
        ZStack(alignment: .leading) {
            if let suggestion {
                let prefix = Text(verbatim: text).foregroundColor(.clear)
                let suffix = Text(verbatim: suggestion.suffix).foregroundColor(.secondary)
                Text("\(prefix)\(suffix)")
                .font(.system(size: fontSize))
                .lineLimit(1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            AddressEditor(
                text: $text,
                isFocused: $isFocused,
                canComplete: $canComplete,
                placeholder: placeholder,
                fontSize: fontSize,
                displaysDomain: displaysDomain,
                onSubmit: { input, eligible in
                    let accepted = completion(for: input, eligible: eligible)
                    guard let url = accepted?.url ?? AddressInput.resolve(input) else { return }
                    addressSync.record(input: input.trimmingCharacters(in: .whitespacesAndNewlines), resolved: url)
                    isFocused = false
                    onNavigate(url)
                }
            )
            if displaysDomain && !isFocused && !currentURL.isEmpty {
                Text(browserDomain(currentURL))
                    .font(.system(size: fontSize))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 28)
        .clipped()
        .onAppear { text = currentURL }
        .onChange(of: currentURL) { url in
            if !isFocused { text = url }
        }
        .onChange(of: isFocused) { focused in
            if focused {
                addressSync.requestSync()
            } else {
                text = currentURL
            }
        }
    }
}

private struct AddressEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    @Binding var canComplete: Bool
    let placeholder: String
    let fontSize: CGFloat
    let displaysDomain: Bool
    let onSubmit: (String, Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.delegate = context.coordinator
        field.placeholder = placeholder
        field.accessibilityIdentifier = "browser.url.field"
        field.font = .systemFont(ofSize: fontSize)
        field.keyboardType = .URL
        field.returnKeyType = .go
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.addTarget(context.coordinator, action: #selector(Coordinator.editingChanged(_:)), for: .editingChanged)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        if field.text != text { field.text = text }
        field.textColor = displaysDomain && !isFocused ? .clear : .label
        field.textAlignment = displaysDomain && !isFocused ? .center : .left
        if isFocused && !field.isFirstResponder {
            let coordinator = context.coordinator
            DispatchQueue.main.async { [weak field, weak coordinator] in
                guard coordinator?.parent.isFocused == true, let field, field.window != nil else { return }
                field.becomeFirstResponder()
            }
        } else if !isFocused && field.isFirstResponder {
            field.resignFirstResponder()
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: AddressEditor

        init(_ parent: AddressEditor) { self.parent = parent }

        func textFieldDidBeginEditing(_ field: UITextField) {
            parent.isFocused = true
            parent.canComplete = false
            guard let original = field.text, !original.isEmpty else { return }
            field.selectAll(nil)
            // UIKit's initial tap can move the caret after the delegate callback.
            DispatchQueue.main.async { [weak field] in
                guard let field, field.isFirstResponder, field.text == original else { return }
                field.selectAll(nil)
            }
        }

        func textFieldDidEndEditing(_ field: UITextField) {
            if parent.isFocused { parent.isFocused = false }
        }

        func textFieldDidChangeSelection(_ field: UITextField) {
            guard field.isFirstResponder, parent.isFocused else { return }
            parent.canComplete = canComplete(field)
        }

        @objc func editingChanged(_ field: UITextField) {
            parent.text = field.text ?? ""
            parent.canComplete = canComplete(field)
        }

        private func canComplete(_ field: UITextField) -> Bool {
            guard field.markedTextRange == nil, let selection = field.selectedTextRange else { return false }
            return selection.isEmpty && field.compare(selection.end, to: field.endOfDocument) == .orderedSame
        }

        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            // Return can arrive before SwiftUI has rendered the latest edit.
            parent.onSubmit(field.text ?? "", canComplete(field))
            return false
        }
    }
}
