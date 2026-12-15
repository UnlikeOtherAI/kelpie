import SwiftUI

/// URL bar with text input and navigation buttons. Pill-shaped URL field.
struct URLBarView: View {
    @ObservedObject var browserState: BrowserState
    let onNavigate: (String) -> Void
    let onBack: () -> Void
    let onForward: () -> Void
    let showAI: Bool
    let onAI: () -> Void
    let onSnapshot3D: () -> Void

    @State private var isURLFieldFocused = false
    private let navigationButtonSize: CGFloat = 44

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: navigationButtonSize, height: navigationButtonSize)
                    .background(Color(.systemGray6))
                    .clipShape(Circle())
            }
            .accessibilityIdentifier("browser.nav.back")
            .disabled(!browserState.canGoBack)

            Button(action: onForward) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: navigationButtonSize, height: navigationButtonSize)
                    .background(Color(.systemGray6))
                    .clipShape(Circle())
            }
            .accessibilityIdentifier("browser.nav.forward")
            .disabled(!browserState.canGoForward)

            addressField

            if showAI {
                Button(action: onAI) {
                    Image(systemName: "brain")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: navigationButtonSize, height: navigationButtonSize)
                        .background(Color(.systemGray6))
                        .clipShape(Circle())
                }
                .accessibilityIdentifier("browser.ai.button")
            }

            Button(action: onSnapshot3D) {
                Image(systemName: "cube.transparent")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: navigationButtonSize, height: navigationButtonSize)
                    .background(Color(.systemGray6))
                    .clipShape(Circle())
            }
            .accessibilityIdentifier("browser.snapshot-3d.button")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var addressField: some View {
        MobileAddressField(
            currentURL: browserState.currentURL,
            placeholder: "URL",
            fontSize: 17,
            isFocused: $isURLFieldFocused,
            onNavigate: onNavigate
        )
        .padding(.horizontal, 12)
        .background(Color(.systemGray6))
        .clipShape(Capsule())
    }
}
