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

    private var completion: AddressCompletion? {
        guard isFocused, canComplete, text != currentURL else { return nil }
        return AddressCompletion(input: text, url: history.bestURLCompletion(for: text))
            ?? addressSync.suggestions.completion(for: text)
    }

    var body: some View {
        let suggestion = completion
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
                onSubmit: {
                    guard let url = suggestion?.url ?? AddressInput.resolve(text) else { return }
                    addressSync.record(input: text.trimmingCharacters(in: .whitespacesAndNewlines), resolved: url)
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
    let onSubmit: () -> Void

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
            updateCompletionEligibility(field)
        }

        @objc func editingChanged(_ field: UITextField) {
            parent.text = field.text ?? ""
            updateCompletionEligibility(field)
        }

        private func updateCompletionEligibility(_ field: UITextField) {
            let selection = field.selectedTextRange
            let atEnd = selection.map { field.compare($0.end, to: field.endOfDocument) == .orderedSame } ?? false
            parent.canComplete = field.markedTextRange == nil && selection?.isEmpty == true && atEnd
        }

        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            parent.onSubmit()
            return false
        }
    }
}
