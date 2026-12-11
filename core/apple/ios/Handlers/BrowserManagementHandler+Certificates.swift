import WebKit

extension BrowserManagementHandler {
    @MainActor
    private func resolveCertificateTab(_ body: [String: Any]) -> (tab: BrowserTab?, error: [String: Any]?) {
        let tabId = body["tabId"] as? String
        guard let store = context.tabStore else {
            return (nil, errorResponse(code: "NO_WEBVIEW", message: "No browser tab store available"))
        }
        if let tabId {
            guard let uuid = UUID(uuidString: tabId),
                  let found = store.tabs.first(where: { $0.id == uuid }) else {
                return (nil, errorResponse(code: "TAB_NOT_FOUND", message: "No tab matched id \(tabId)"))
            }
            return (found, nil)
        }
        guard let active = store.activeBrowserTab else {
            return (nil, errorResponse(code: "NO_WEBVIEW", message: "No active browser tab"))
        }
        return (active, nil)
    }

    @MainActor
    func getCertificateWarning(_ body: [String: Any]) async -> [String: Any] {
        let resolved = resolveCertificateTab(body)
        if let error = resolved.error { return error }
        guard let warning = resolved.tab?.certificateWarning else {
            return successResponse(["showing": false, "warning": NSNull()])
        }
        return successResponse(["showing": true, "warning": warning.apiDictionary])
    }

    @MainActor
    func handleCertificateWarning(_ body: [String: Any]) async -> [String: Any] {
        let rawAction = (body["action"] as? String ?? "").lowercased()
        let action: String
        switch rawAction {
        case "proceed", "accept": action = "proceed"
        case "cancel", "dismiss": action = "cancel"
        default:
            return errorResponse(code: "INVALID_PARAMS", message: "action must be proceed or cancel")
        }

        let resolved = resolveCertificateTab(body)
        if let error = resolved.error { return error }
        guard let tab = resolved.tab else {
            return errorResponse(code: "NO_WEBVIEW", message: "No active browser tab")
        }
        guard tab.certificateWarning != nil else {
            return errorResponse(
                code: "NO_CERTIFICATE_WARNING",
                message: "No TLS/SSL certificate warning is currently showing"
            )
        }
        if action == "cancel" {
            tab.cancelCertificateWarning()
            return successResponse([
                "action": "cancel",
                "url": tab.webView.url?.absoluteString ?? ""
            ])
        }

        let start = CFAbsoluteTimeGetCurrent()
        let diagnostics = BrowserDiagnostics.forTarget(tab.webView)
        diagnostics.navigationError = nil
        guard let targetURL = tab.proceedPastCertificateWarning() else {
            return errorResponse(code: "NO_CERTIFICATE_WARNING", message: "Certificate warning URL is unavailable")
        }
        let timeout = (body["timeout"] as? Int) ?? 10000
        let iterations = max(timeout / 100, 1)
        var didFinish = false
        for _ in 0..<iterations {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if let nextWarning = tab.certificateWarning {
                return CertificateTrustEvaluator.warningErrorResponse(nextWarning)
            }
            if !tab.webView.isLoading {
                didFinish = true
                break
            }
        }
        if let nextWarning = tab.certificateWarning {
            return CertificateTrustEvaluator.warningErrorResponse(nextWarning)
        }
        if let navError = diagnostics.navigationError {
            return errorResponse(code: "NAVIGATION_ERROR", message: navError)
        }
        if !didFinish {
            return errorResponse(code: "TIMEOUT", message: "Navigation did not complete within \(timeout)ms")
        }
        let loadTime = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        return successResponse([
            "action": "proceed",
            "url": tab.webView.url?.absoluteString ?? targetURL.absoluteString,
            "title": tab.webView.title ?? "",
            "loadTime": loadTime
        ])
    }
}
