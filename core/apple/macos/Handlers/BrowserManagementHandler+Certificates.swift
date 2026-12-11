import Foundation

extension BrowserManagementHandler {
    @MainActor
    func getCertificateWarning(_ body: [String: Any]) async -> [String: Any] {
        let tabId = HandlerContext.tabId(from: body)
        let windowId = HandlerContext.windowId(from: body)
        do {
            let renderer = try context.resolveRenderer(windowId: windowId, tabId: tabId)
            guard let warning = renderer.certificateWarning else {
                return successResponse(["showing": false, "warning": NSNull()])
            }
            return successResponse(["showing": true, "warning": warning.apiDictionary])
        } catch {
            if let tabError = tabErrorResponse(from: error) { return tabError }
            return errorResponse(code: "NO_WEBVIEW", message: error.localizedDescription)
        }
    }

    @MainActor
    func handleCertificateWarning(_ body: [String: Any]) async -> [String: Any] {
        let tabId = HandlerContext.tabId(from: body)
        let windowId = HandlerContext.windowId(from: body)
        let rawAction = (body["action"] as? String ?? "").lowercased()
        let action: String
        switch rawAction {
        case "proceed", "accept": action = "proceed"
        case "cancel", "dismiss": action = "cancel"
        default:
            return errorResponse(code: "INVALID_PARAMS", message: "action must be proceed or cancel")
        }

        do {
            let renderer = try context.resolveRenderer(windowId: windowId, tabId: tabId)
            guard renderer.certificateWarning != nil else {
                return errorResponse(
                    code: "NO_CERTIFICATE_WARNING",
                    message: "No TLS/SSL certificate warning is currently showing"
                )
            }
            if action == "cancel" {
                renderer.cancelCertificateWarning()
                return successResponse([
                    "action": "cancel",
                    "url": renderer.currentURL?.absoluteString ?? ""
                ])
            }

            let start = CFAbsoluteTimeGetCurrent()
            guard let targetURL = renderer.proceedPastCertificateWarning() else {
                return errorResponse(code: "NO_CERTIFICATE_WARNING", message: "Certificate warning URL is unavailable")
            }
            let timeout = (body["timeout"] as? Int) ?? 10000
            let iterations = max(timeout / 100, 1)
            var didFinish = false
            for _ in 0..<iterations {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if let nextWarning = renderer.certificateWarning {
                    return CertificateTrustEvaluator.warningErrorResponse(nextWarning)
                }
                if let navError = context.navigationError(windowId: windowId, tabId: tabId) {
                    return errorResponse(code: "NAVIGATION_ERROR", message: navError)
                }
                if !renderer.isLoading {
                    didFinish = true
                    break
                }
            }
            if !didFinish {
                return errorResponse(code: "TIMEOUT", message: "Navigation did not complete within \(timeout)ms")
            }
            let loadTime = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
            let snapshot = await NavigationPageSnapshot.read(from: renderer, fallbackURL: targetURL.absoluteString)
            return successResponse([
                "action": "proceed",
                "url": snapshot.url.isEmpty ? targetURL.absoluteString : snapshot.url,
                "title": snapshot.title,
                "loadTime": loadTime
            ])
        } catch {
            if let tabError = tabErrorResponse(from: error) { return tabError }
            return errorResponse(code: "NO_WEBVIEW", message: error.localizedDescription)
        }
    }
}
