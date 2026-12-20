#if !KELPIE_WEBKIT_ONLY
import Foundation

extension CEFRenderer {
    func handleCertificateError(_ info: [AnyHashable: Any]) -> Bool {
        let urlString = info["url"] as? String ?? ""
        guard let url = URL(string: urlString), let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        let port = url.port ?? 443
        let fingerprint = (info["fingerprint"] as? String ?? "").uppercased()
        if !fingerprint.isEmpty,
           CertificateTrustStore.shared.isAllowed(partition: partition, host: host, port: port, fingerprint: fingerprint) {
            return true
        }
        let status = (info["certStatus"] as? NSNumber)?.intValue ?? 0
        let certError = (info["certError"] as? NSNumber)?.intValue ?? 0
        let (primary, reasons, message) = Self.classifyCEFStatus(status, certError: certError, host: host)
        let warning = CertificateWarning(
            url: urlString,
            host: host,
            port: port,
            reason: primary,
            reasons: reasons,
            message: message,
            subject: info["subject"] as? String ?? "",
            issuer: info["issuer"] as? String ?? "",
            fingerprint: fingerprint
        )
        if warning.matchesNavigation(pendingURL: lastRequestedURL ?? pendingURL, currentURL: currentURL) {
            certificateWarning = warning
            pendingURL = nil
            documentLoading = false
            onStateChange?()
        }
        return false
    }

    private static func classifyCEFStatus(
        _ status: Int,
        certError: Int,
        host: String
    ) -> (String, [String], String) {
        var reasons: [String] = []
        var phrases: [String] = []
        func appendReason(_ code: String, _ phrase: String) {
            if !reasons.contains(code) {
                reasons.append(code)
                phrases.append(phrase)
            }
        }
        if (status & (1 << 2)) != 0 || certError == -202 {
            appendReason("untrusted_root", "certificate authority is not trusted (self-signed or unknown CA)")
        }
        if (status & (1 << 0)) != 0 || certError == -200 {
            appendReason("hostname_mismatch", "certificate name does not match \(host)")
        }
        if (status & (1 << 1)) != 0 || certError == -201 {
            appendReason("date_invalid", "certificate is expired or not yet valid")
        }
        if (status & (1 << 6)) != 0 || certError == -206 {
            appendReason("revoked", "certificate has been revoked")
        }
        if reasons.isEmpty {
            appendReason("invalid", "certificate failed TLS verification")
        }
        return (reasons[0], reasons, "The server presented an untrusted certificate: \(phrases.joined(separator: "; ")).")
    }
}
#endif
