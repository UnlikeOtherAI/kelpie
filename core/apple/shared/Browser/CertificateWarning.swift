import CryptoKit
import Foundation
import Security

/// Metadata for a TLS/SSL certificate warning active on a browser tab.
struct CertificateWarning: Equatable, Sendable {
    let url: String
    let host: String
    let port: Int
    let reason: String
    let reasons: [String]
    let message: String
    let subject: String
    let issuer: String
    let fingerprint: String

    var displayHost: String {
        port == 443 ? host : "\(host):\(port)"
    }

    var apiDictionary: [String: Any] {
        [
            "url": url,
            "host": host,
            "port": port,
            "reason": reason,
            "reasons": reasons,
            "message": message,
            "subject": subject,
            "issuer": issuer,
            "fingerprint": fingerprint
        ]
    }

    var navigationErrorMessage: String {
        var summary = message.isEmpty ? "The server certificate is not trusted." : message
        if !subject.isEmpty || !issuer.isEmpty {
            let subjectLabel = subject.isEmpty ? "unknown" : subject
            let issuerLabel = issuer.isEmpty ? "unknown" : issuer
            summary += " [subject: \(subjectLabel), issuer: \(issuerLabel)]"
        }
        return "Certificate warning for \(url): \(summary) " +
            "Call kelpie_handle_certificate_warning with action=\"proceed\" to trust this " +
            "certificate for this session and continue, or action=\"cancel\" to dismiss."
    }

    func matchesNavigation(pendingURL: URL?, currentURL: URL?) -> Bool {
        let candidates = [pendingURL, currentURL].compactMap { $0 }
        for candidate in candidates {
            guard let candidateHost = candidate.host?.lowercased() else { continue }
            let candidatePort = candidate.port ?? 443
            if candidateHost == host.lowercased(), candidatePort == port {
                return true
            }
        }
        return candidates.isEmpty
    }
}

/// Thread-safe in-memory session allowlist of approved untrusted certificates,
/// scoped by storage partition, host, port, and leaf SHA-256 fingerprint.
final class CertificateTrustStore: @unchecked Sendable {
    static let shared = CertificateTrustStore()

    private struct Key: Hashable {
        let partition: String
        let host: String
        let port: Int
        let fingerprint: String
    }

    private let lock = NSLock()
    private var allowed: Set<Key> = []

    func allow(partition: String?, host: String, port: Int, fingerprint: String) {
        guard !host.isEmpty, !fingerprint.isEmpty else { return }
        let key = makeKey(partition: partition, host: host, port: port, fingerprint: fingerprint)
        lock.lock()
        allowed.insert(key)
        lock.unlock()
    }

    func isAllowed(partition: String?, host: String, port: Int, fingerprint: String) -> Bool {
        guard !host.isEmpty, !fingerprint.isEmpty else { return false }
        let key = makeKey(partition: partition, host: host, port: port, fingerprint: fingerprint)
        lock.lock()
        let result = allowed.contains(key)
        lock.unlock()
        return result
    }

    func clearPartition(_ partition: String) {
        lock.lock()
        allowed = allowed.filter { $0.partition != partition }
        lock.unlock()
    }

    func clearAll() {
        lock.lock()
        allowed.removeAll()
        lock.unlock()
    }

    private func makeKey(partition: String?, host: String, port: Int, fingerprint: String) -> Key {
        Key(
            partition: partition ?? "default",
            host: host.lowercased(),
            port: port > 0 ? port : 443,
            fingerprint: fingerprint.uppercased()
        )
    }
}

enum CertificateEvaluationOutcome {
    case notServerTrust
    case trusted
    case allowedOverride(URLCredential)
    case untrusted(CertificateWarning)
}

enum CertificateTrustEvaluator {
    static func evaluate(
        challenge: URLAuthenticationChallenge,
        partition: String?,
        requestedURL: URL?,
        trustStore: CertificateTrustStore = .shared
    ) -> CertificateEvaluationOutcome {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            return .notServerTrust
        }

        var trustError: CFError?
        if SecTrustEvaluateWithError(serverTrust, &trustError) {
            return .trusted
        }

        let host = challenge.protectionSpace.host.lowercased()
        let port = challenge.protectionSpace.port > 0 ? challenge.protectionSpace.port : 443
        let leaf = leafCertificate(from: serverTrust)
        let fingerprint = leaf.map(sha256Hex) ?? ""

        if !fingerprint.isEmpty,
           trustStore.isAllowed(partition: partition, host: host, port: port, fingerprint: fingerprint) {
            return .allowedOverride(URLCredential(trust: serverTrust))
        }

        let subject = leaf.map(subjectName) ?? ""
        let issuer = leaf.map { issuerName(from: serverTrust, leaf: $0) } ?? ""
        let (primary, reasons, message) = classifyReasons(trustError: trustError, serverTrust: serverTrust, host: host)
        let resolvedURL = resolvedWarningURL(requestedURL: requestedURL, host: host, port: port)

        let warning = CertificateWarning(
            url: resolvedURL,
            host: host,
            port: port,
            reason: primary,
            reasons: reasons,
            message: message,
            subject: subject,
            issuer: issuer,
            fingerprint: fingerprint
        )
        return .untrusted(warning)
    }

    static func warningErrorResponse(_ warning: CertificateWarning) -> [String: Any] {
        [
            "success": false,
            "error": [
                "code": "CERTIFICATE_WARNING",
                "message": warning.navigationErrorMessage,
                "certificate": warning.apiDictionary
            ]
        ]
    }

    private static func leafCertificate(from serverTrust: SecTrust) -> SecCertificate? {
        guard let chain = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate] else {
            return nil
        }
        return chain.first
    }

    private static func sha256Hex(_ certificate: SecCertificate) -> String {
        let data = SecCertificateCopyData(certificate) as Data
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02X", $0) }.joined()
    }

    private static func subjectName(_ certificate: SecCertificate) -> String {
        var commonName: CFString?
        if SecCertificateCopyCommonName(certificate, &commonName) == errSecSuccess,
           let value = commonName as String?,
           !value.isEmpty {
            return "CN=\(value)"
        }
        if let summary = SecCertificateCopySubjectSummary(certificate) as String?, !summary.isEmpty {
            return summary
        }
        return ""
    }

    private static func issuerName(from serverTrust: SecTrust, leaf: SecCertificate) -> String {
        if let chain = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate], chain.count > 1 {
            return subjectName(chain[1])
        }
        // Single-certificate chain: typically self-signed, so leaf is its own issuer.
        return subjectName(leaf)
    }

    private static func resolvedWarningURL(requestedURL: URL?, host: String, port: Int) -> String {
        if let requestedURL,
           let requestedHost = requestedURL.host?.lowercased(),
           requestedHost == host,
           (requestedURL.port ?? 443) == port {
            return requestedURL.absoluteString
        }
        return port == 443 ? "https://\(host)/" : "https://\(host):\(port)/"
    }

    private static func classifyReasons(
        trustError: CFError?,
        serverTrust: SecTrust,
        host: String
    ) -> (primary: String, reasons: [String], message: String) {
        var reasons: [String] = []
        var phrases: [String] = []
        func appendReason(_ code: String, _ phrase: String) {
            if !reasons.contains(code) {
                reasons.append(code)
                phrases.append(phrase)
            }
        }

        let description = (trustError as Error?)?.localizedDescription.lowercased() ?? ""
        let errorCode = (trustError as NSError?)?.code ?? 0

        if description.contains("hostname") || description.contains("host name") || description.contains("mismatch") {
            appendReason("hostname_mismatch", "certificate name does not match \(host)")
        }
        if description.contains("expired") || description.contains("not yet valid") || description.contains("time") ||
            errorCode == NSURLErrorServerCertificateHasBadDate ||
            errorCode == NSURLErrorServerCertificateNotYetValid {
            appendReason("date_invalid", "certificate is expired or not yet valid")
        }
        if description.contains("revoked") {
            appendReason("revoked", "certificate has been revoked")
        }
        if description.contains("root") || description.contains("trusted") || description.contains("self-signed") ||
            description.contains("not standards compliant") ||
            errorCode == NSURLErrorServerCertificateUntrusted ||
            errorCode == NSURLErrorServerCertificateHasUnknownRoot {
            appendReason("untrusted_root", "certificate authority is not trusted (self-signed or unknown CA)")
        }
        if let details = SecTrustCopyResult(serverTrust) as? [String: Any],
           let trustResult = details["TrustResultValue"] as? Int,
           trustResult == Int(SecTrustResultType.recoverableTrustFailure.rawValue),
           reasons.isEmpty {
            appendReason("untrusted_root", "certificate is not trusted by the system")
        }
        if reasons.isEmpty {
            appendReason("invalid", "certificate failed TLS verification")
        }
        let message = "The server presented an untrusted certificate: \(phrases.joined(separator: "; "))."
        return (reasons[0], reasons, message)
    }
}
