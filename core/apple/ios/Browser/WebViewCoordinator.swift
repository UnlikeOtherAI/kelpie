import SwiftUI
import WebKit

/// Wraps WKWebView in a UIViewRepresentable for SwiftUI.
struct WebViewContainer: UIViewRepresentable {
    @ObservedObject var browserState: BrowserState
    let handlerContext: HandlerContext?
    let onWebView: (WKWebView) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(browserState: browserState, handlerContext: handlerContext)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.websiteDataStore = WebViewDefaults.sharedWebsiteDataStore

        // Inject bridge scripts — network bridge FIRST (saves postMessage ref before console bridge masks messageHandlers)
        if let handlerContext {
            let ucc = config.userContentController
            let proxy = WeakScriptMessageHandler(handlerContext)
            ucc.addUserScript(NetworkBridge.bridgeScript)
            ucc.add(proxy, name: "kelpieNetwork")
            ucc.addUserScript(WebSocketBridge.bridgeScript)
            ucc.addUserScript(ConsoleHandler.bridgeScript)
            ucc.add(proxy, name: "kelpieConsole")
            ucc.add(proxy, name: "kelpie3DSnapshot")
        }

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.customUserAgent = BrowserUserAgent.activeOverride

        context.coordinator.webView = webView
        context.coordinator.observe(webView)
        onWebView(webView)

        if !browserState.isStartPage, let url = URL(string: browserState.currentURL) {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        // Navigation is handled via coordinator methods, not updateUIView
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.clearObservations()
        webView.stopLoading()
        webView.setAllMediaPlaybackSuspended(true)
        webView.closeAllMediaPresentations()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        let ucc = webView.configuration.userContentController
        ucc.removeScriptMessageHandler(forName: "kelpieNetwork")
        ucc.removeScriptMessageHandler(forName: "kelpieConsole")
        ucc.removeScriptMessageHandler(forName: "kelpie3DSnapshot")
        ucc.removeAllUserScripts()
        BrowserDiagnostics.clear(forTarget: webView)
        coordinator.handlerContext?.dialogState.dismissPending(for: webView)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let browserState: BrowserState
        weak var handlerContext: HandlerContext?
        weak var webView: WKWebView?
        private var progressObservation: NSKeyValueObservation?
        private var titleObservation: NSKeyValueObservation?
        private var urlObservation: NSKeyValueObservation?
        private var loadingObservation: NSKeyValueObservation?
        private var backObservation: NSKeyValueObservation?
        private var forwardObservation: NSKeyValueObservation?
        private var documentNavigationStart: Date?
        private var capturedDocumentResponseURL: String?

        init(browserState: BrowserState, handlerContext: HandlerContext?) {
            self.browserState = browserState
            self.handlerContext = handlerContext
            super.init()
        }

        func clearObservations() {
            progressObservation?.invalidate()
            titleObservation?.invalidate()
            urlObservation?.invalidate()
            loadingObservation?.invalidate()
            backObservation?.invalidate()
            forwardObservation?.invalidate()
            progressObservation = nil
            titleObservation = nil
            urlObservation = nil
            loadingObservation = nil
            backObservation = nil
            forwardObservation = nil
        }

        func observe(_ webView: WKWebView) {
            guard progressObservation == nil else {
                syncBrowserState(from: webView)
                return
            }

            progressObservation = webView.observe(\.estimatedProgress) { [weak self] wv, _ in
                Task { @MainActor in self?.browserState.progress = wv.estimatedProgress }
            }
            titleObservation = webView.observe(\.title) { [weak self] wv, _ in
                Task { @MainActor in self?.browserState.pageTitle = wv.title ?? "" }
            }
            urlObservation = webView.observe(\.url) { [weak self] wv, _ in
                Task { @MainActor in self?.browserState.currentURL = wv.url?.absoluteString ?? "" }
            }
            loadingObservation = webView.observe(\.isLoading) { [weak self] wv, _ in
                Task { @MainActor in self?.browserState.isLoading = wv.isLoading }
            }
            backObservation = webView.observe(\.canGoBack) { [weak self] wv, _ in
                Task { @MainActor in self?.browserState.canGoBack = wv.canGoBack }
            }
            forwardObservation = webView.observe(\.canGoForward) { [weak self] wv, _ in
                Task { @MainActor in self?.browserState.canGoForward = wv.canGoForward }
            }

            syncBrowserState(from: webView)
        }

        private func syncBrowserState(from webView: WKWebView) {
            Task { @MainActor in
                browserState.currentURL = webView.url?.absoluteString ?? browserState.currentURL
                browserState.pageTitle = webView.title ?? ""
                browserState.isLoading = webView.isLoading
                browserState.canGoBack = webView.canGoBack
                browserState.canGoForward = webView.canGoForward
                browserState.progress = webView.estimatedProgress
            }
        }

        // MARK: - WKNavigationDelegate

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            ConnectDocument.navigated(webView, navigation: navigation)
            NotificationCenter.default.post(name: .kelpieBrowserDocumentChanged, object: nil)
            observe(webView)
            // Each new provisional navigation starts clean — clear any error captured
            // by a superseded load so a cancelled-then-successful sequence is not fatal.
            let diagnostics = BrowserDiagnostics.forTarget(webView)
            diagnostics.navigationError = nil
            handlerContext?.mark3DInspectorInactive(notify: false)
            documentNavigationStart = Date()
            capturedDocumentResponseURL = nil
            diagnostics.documentResponse = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            syncBrowserState(from: webView)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            syncBrowserState(from: webView)
        }

        func webView(
            _ webView: WKWebView,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            switch CertificateTrustEvaluator.evaluate(
                challenge: challenge,
                partition: nil,
                requestedURL: webView.url
            ) {
            case .notServerTrust, .trusted:
                completionHandler(.performDefaultHandling, nil)
            case .allowedOverride(let credential):
                completionHandler(.useCredential, credential)
            case .untrusted:
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            recordNavigationError(error, in: webView)
            syncBrowserState(from: webView)
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            recordNavigationError(error, in: webView)
            syncBrowserState(from: webView)
        }

        /// Records a navigation error, ignoring benign cancellations. WKWebView reports
        /// `NSURLErrorCancelled` (-999) on superseded or duplicate loads, http→https
        /// upgrades, and interrupting redirects — none of which are real load failures.
        private func recordNavigationError(_ error: Error, in webView: WKWebView) {
            let ns = error as NSError
            if ns.code == NSURLErrorCancelled {
                return
            }
            BrowserDiagnostics.forTarget(webView).navigationError = NavigationFailure.message(for: ns)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationResponse: WKNavigationResponse,
            decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
        ) {
            recordMainDocumentResponse(navigationResponse, in: webView)
            let disposition = (navigationResponse.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
            decisionHandler(DownloadPolicy.shouldDownload(
                canShowMIMEType: navigationResponse.canShowMIMEType,
                contentDisposition: disposition
            ) ? .download : .allow)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            decisionHandler(navigationAction.shouldPerformDownload ? .download : .allow)
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            DownloadStore.shared.track(download, tabId: nil, origin: .page)
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            DownloadStore.shared.track(download, tabId: nil, origin: .page)
        }

        // MARK: - WKUIDelegate

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            // The external display has a single surface and no tabs, so a
            // tab-like window replaces its page, as before pop-ups existed.
            guard WebKitWindowPolicy.placement(for: windowFeatures) == .popup else {
                webView.load(navigationAction.request)
                return nil
            }
            return WKPopupViewController.present(
                from: webView,
                configuration: configuration,
                handlerContext: handlerContext
            ) { _ in nil }
        }

        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
            guard let dialogState = handlerContext?.dialogState else {
                completionHandler()
                return
            }
            let dialog = DialogState.PendingDialog(owner: ObjectIdentifier(webView), type: .alert, message: message, defaultText: nil) { _ in
                completionHandler()
            }
            dialogState.enqueue(dialog)
        }

        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            guard let dialogState = handlerContext?.dialogState else {
                completionHandler(false)
                return
            }
            let dialog = DialogState.PendingDialog(owner: ObjectIdentifier(webView), type: .confirm, message: message, defaultText: nil) { result in
                completionHandler(result != nil)
            }
            dialogState.enqueue(dialog)
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptTextInputPanelWithPrompt prompt: String,
            defaultText: String?,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping (String?) -> Void
        ) {
            guard let dialogState = handlerContext?.dialogState else {
                completionHandler(nil)
                return
            }
            let dialog = DialogState.PendingDialog(owner: ObjectIdentifier(webView), type: .prompt, message: prompt, defaultText: defaultText) { result in
                completionHandler(result)
            }
            dialogState.enqueue(dialog)
        }

        private func recordMainDocumentResponse(_ navigationResponse: WKNavigationResponse, in webView: WKWebView) {
            guard navigationResponse.isForMainFrame,
                  let response = navigationResponse.response as? HTTPURLResponse,
                  let url = response.url?.absoluteString,
                  capturedDocumentResponseURL != url else {
                return
            }

            let contentType = response.mimeType
                ?? response.value(forHTTPHeaderField: "Content-Type")
                ?? "text/html"
            let size = Int(response.expectedContentLength)
            let responseHeaders = response.allHeaderFields.reduce(into: [String: String]()) { headers, item in
                headers[String(describing: item.key)] = String(describing: item.value)
            }

            NetworkTrafficStore.shared.appendDocumentNavigation(
                url: url,
                statusCode: response.statusCode,
                contentType: contentType,
                responseHeaders: responseHeaders,
                size: size > 0 ? size : 0,
                startedAt: documentNavigationStart ?? Date()
            )

            BrowserDiagnostics.forTarget(webView).documentResponse = (url, response.statusCode, contentType)
            capturedDocumentResponseURL = url
        }
    }
}
