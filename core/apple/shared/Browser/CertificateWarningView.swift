import SwiftUI

/// Full-tab TLS certificate warning overlay shared by macOS and iOS.
struct CertificateWarningView: View {
    let warning: CertificateWarning
    let onContinue: () -> Void
    let onCancel: () -> Void

    private var surfaceBackground: Color {
        #if os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color(uiColor: .systemBackground)
        #endif
    }

    private var cardBackground: Color {
        #if os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color(uiColor: .secondarySystemBackground)
        #endif
    }

    var body: some View {
        ZStack {
            surfaceBackground.ignoresSafeArea()

            ScrollView {
                VStack(spacing: 20) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.system(size: 48))
                        .foregroundStyle(.orange)

                    VStack(spacing: 6) {
                        Text("Your connection is not private")
                            .font(.title2.bold())
                            .multilineTextAlignment(.center)

                        Text(warning.url)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .textSelection(.enabled)
                    }

                    Text(warning.message)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    VStack(alignment: .leading, spacing: 8) {
                        detailRow(label: "Host", value: warning.displayHost)
                        detailRow(label: "Reason", value: warning.reason)
                        detailRow(label: "Subject", value: warning.subject.isEmpty ? "Unknown" : warning.subject)
                        detailRow(label: "Issuer", value: warning.issuer.isEmpty ? "Unknown" : warning.issuer)
                        detailRow(
                            label: "SHA-256",
                            value: warning.fingerprint.isEmpty ? "Unavailable" : warning.fingerprint
                        )
                    }
                    .padding(14)
                    .background(cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                    )

                    HStack(spacing: 12) {
                        Button("Go Back", action: onCancel)
                            .buttonStyle(.bordered)
                            .frame(maxWidth: .infinity)
                            .accessibilityIdentifier("certificate.warning.cancel")

                        Button("Continue Anyway (Unsafe)", action: onContinue)
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .frame(maxWidth: .infinity)
                            .accessibilityIdentifier("certificate.warning.proceed")
                    }
                }
                .padding(28)
                .frame(maxWidth: 480)
                .frame(maxWidth: .infinity)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("certificate.warning.view")
    }

    private func detailRow(label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}
