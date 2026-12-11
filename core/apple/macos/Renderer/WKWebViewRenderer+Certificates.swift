import Foundation
import WebKit

extension WKWebViewRenderer {
    @discardableResult
    func proceedPastCertificateWarning() -> URL? {
        guard let warning = certificateWarning, let url = URL(string: warning.url) else { return nil }
        CertificateTrustStore.shared.allow(
            partition: partition,
            host: warning.host,
            port: warning.port,
            fingerprint: warning.fingerprint
        )
        certificateWarning = nil
        load(url: url)
        return url
    }

    func cancelCertificateWarning() {
        guard certificateWarning != nil else { return }
        certificateWarning = nil
        onStateChange?()
    }

    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        switch CertificateTrustEvaluator.evaluate(
            challenge: challenge,
            partition: partition,
            requestedURL: pendingNavigationURL ?? webView.url
        ) {
        case .notServerTrust, .trusted:
            completionHandler(.performDefaultHandling, nil)
        case .allowedOverride(let credential):
            completionHandler(.useCredential, credential)
        case .untrusted(let warning):
            if warning.matchesNavigation(pendingURL: pendingNavigationURL, currentURL: webView.url) {
                markCertificateWarning(warning)
            }
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
