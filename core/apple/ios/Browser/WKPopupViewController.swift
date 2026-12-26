import UIKit
import WebKit

/// Hosts the browsing context created by WebKit for window.open. WebKit
/// supplies its opener relationship and website data store in the configuration.
@MainActor
final class WKPopupViewController: UIViewController, WKNavigationDelegate, WKUIDelegate, UIAdaptivePresentationControllerDelegate {
    let webView: WKWebView
    let browserTab: BrowserTab?
    private weak var opener: WKWebView?
    private weak var tabStore: TabStore?
    private weak var handlerContext: HandlerContext?
    private let partition: String?
    /// Opens tab-like windows this pop-up's pages ask for in the root browser.
    private let openTab: (WKWebViewConfiguration) -> WKWebView?
    private var documentNavigationStart: Date?
    private var capturedDocumentResponseURL: String?
    private var didFinalizeDismissal = false

    @discardableResult
    static func present(
        from opener: WKWebView,
        configuration: WKWebViewConfiguration,
        tabStore: TabStore? = nil,
        handlerContext: HandlerContext? = nil,
        openerTabID: UUID? = nil,
        partition: String? = nil,
        openTab: @escaping (WKWebViewConfiguration) -> WKWebView?
    ) -> WKWebView? {
        guard let root = opener.window?.rootViewController else { return nil }
        let presenter = topPresenter(from: root)
        guard !presenter.isBeingDismissed, !presenter.isBeingPresented else { return nil }
        let tab = tabStore?.createPopupTab(
            configuration: configuration,
            partition: partition,
            handlerContext: handlerContext
        )
        let popup = Self(
            opener: opener,
            configuration: configuration,
            tab: tab,
            tabStore: tabStore,
            handlerContext: handlerContext,
            partition: partition,
            openTab: openTab
        )
        let navigation = UINavigationController(rootViewController: popup)
        navigation.modalPresentationStyle = .pageSheet
        navigation.presentationController?.delegate = popup
        if let tab, let tabStore {
            tabStore.registerPopup(tab: tab, openerTabID: openerTabID, controller: popup)
        }
        presenter.present(navigation, animated: true)
        return popup.webView
    }

    static func hasActivePopup(openedBy opener: WKWebView) -> Bool {
        var presenter = opener.window?.rootViewController
        while let presented = presenter?.presentedViewController {
            if let navigation = presented as? UINavigationController,
               let popup = navigation.viewControllers.first as? WKPopupViewController,
               popup.opener === opener {
                return true
            }
            presenter = presented
        }
        return false
    }

    static func dismiss(openedBy opener: WKWebView) {
        var matches: [WKPopupViewController] = []
        var presenter = opener.window?.rootViewController
        while let presented = presenter?.presentedViewController {
            if let navigation = presented as? UINavigationController,
               let popup = navigation.viewControllers.first as? WKPopupViewController,
               popup.opener === opener {
                matches.append(popup)
            }
            presenter = presented
        }
        guard let lowest = matches.first else { return }
        let ancestor: UIViewController = lowest.navigationController ?? lowest
        for popup in matches.dropFirst() {
            popup.finalizeDismissal(skippingUIDismissUnder: ancestor)
        }
        lowest.dismissFromStore()
    }

    static func topPresenter(from root: UIViewController) -> UIViewController {
        var presenter = root
        while let presented = presenter.presentedViewController { presenter = presented }
        return presenter
    }

    init(
        opener: WKWebView,
        configuration: WKWebViewConfiguration,
        tab: BrowserTab? = nil,
        tabStore: TabStore? = nil,
        handlerContext: HandlerContext? = nil,
        partition: String? = nil,
        openTab: @escaping (WKWebViewConfiguration) -> WKWebView?
    ) {
        self.opener = opener
        self.browserTab = tab
        self.tabStore = tabStore
        self.handlerContext = handlerContext
        self.partition = partition
        self.openTab = openTab
        if let tab {
            webView = tab.webView
        } else {
            // The opener's automation bridge belongs to the opener's document.
            configuration.userContentController = WKUserContentController()
            webView = WKWebView(frame: .zero, configuration: configuration)
        }
        super.init(nibName: nil, bundle: nil)
        webView.customUserAgent = opener.customUserAgent ?? BrowserUserAgent.activeOverride
        webView.navigationDelegate = self
        webView.uiDelegate = self
        ExternalAppPrompt.trackUserInput(on: webView)
        title = "Pop-up"
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(close))
        navigationItem.rightBarButtonItem?.accessibilityLabel = "Close pop-up"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() { view = webView }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true {
            finalizeDismissal()
        }
    }

    // MARK: - Dismissal

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finalizeDismissal()
    }

    func dismissFromStore(skippingUIDismissUnder ancestor: UIViewController? = nil) {
        let rootContainer: UIViewController = navigationController ?? self
        let shouldSkipUI = ancestor.map { isPresented(above: $0) } ?? false
        let presenter = rootContainer.presentingViewController
        finalizeDismissal(skippingUIDismissUnder: ancestor ?? rootContainer)
        guard !shouldSkipUI, let presenter, !presenter.isBeingDismissed, !rootContainer.isBeingDismissed else { return }
        presenter.dismiss(animated: true)
    }

    func finalizeDismissal(skippingUIDismissUnder ancestor: UIViewController? = nil) {
        guard !didFinalizeDismissal else { return }
        didFinalizeDismissal = true
        teardownWebView()
        if let browserTab {
            tabStore?.unregisterPopup(id: browserTab.id)
            tabStore?.closePopups(openedBy: browserTab.id, skippingUIDismissUnder: ancestor)
            handlerContext?.dialogState.dismissPending(for: webView)
            browserTab.invalidate()
            NotificationCenter.default.post(name: .kelpieBrowserDocumentChanged, object: browserTab.id.uuidString)
        } else {
            handlerContext?.dialogState.dismissPending(for: webView)
            NotificationCenter.default.post(name: .kelpieBrowserDocumentChanged, object: nil)
        }
    }

    private func isPresented(above ancestor: UIViewController) -> Bool {
        var current = (navigationController ?? self).presentingViewController
        while let presenter = current {
            if presenter === ancestor { return true }
            current = presenter.presentingViewController
        }
        return false
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        ConnectDocument.navigated(webView, navigation: navigation)
        browserTab?.certificateWarning = nil
        let diagnostics = BrowserDiagnostics.forTarget(webView)
        diagnostics.navigationError = nil
        diagnostics.documentResponse = nil
        documentNavigationStart = Date()
        capturedDocumentResponseURL = nil
        NotificationCenter.default.post(name: .kelpieBrowserDocumentChanged, object: browserTab?.id.uuidString)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        ExternalAppAllowance.of(webView).documentCommitted()
        NotificationCenter.default.post(name: .kelpieBrowserDocumentChanged, object: browserTab?.id.uuidString)
        guard let url = webView.url, let host = url.host, let scheme = url.scheme,
              scheme == "https" || scheme == "http" else { title = "Pop-up"; return }
        title = "\(scheme)://\(host)\(url.port.map { ":\($0)" } ?? "")"
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        recordNavigationError(error, in: webView)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        recordNavigationError(error, in: webView)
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
        if navigationAction.targetFrame?.isMainFrame == true, let url = navigationAction.request.url {
            browserTab?.pendingNavigationURL = url
        }
        ExternalAppPrompt.decide(
            navigationAction,
            in: webView,
            keepHTTPInBrowser: hasActiveAgentLease,
            decisionHandler: decisionHandler
        )
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        DownloadStore.shared.track(download, tabId: browserTab?.id.uuidString, origin: .page)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        DownloadStore.shared.track(download, tabId: browserTab?.id.uuidString, origin: .page)
    }

    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        switch CertificateTrustEvaluator.evaluate(
            challenge: challenge,
            partition: partition,
            requestedURL: browserTab?.pendingNavigationURL ?? webView.url
        ) {
        case .notServerTrust, .trusted:
            completionHandler(.performDefaultHandling, nil)
        case .allowedOverride(let credential):
            completionHandler(.useCredential, credential)
        case .untrusted(let warning):
            if warning.matchesNavigation(pendingURL: browserTab?.pendingNavigationURL, currentURL: webView.url) {
                browserTab?.certificateWarning = warning
                browserTab?.isLoading = false
                BrowserDiagnostics.forTarget(webView).navigationError = nil
            }
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    // MARK: - WKUIDelegate

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        switch WebKitWindowPolicy.placement(for: windowFeatures) {
        case .popup:
            Self.present(
                from: webView,
                configuration: configuration,
                tabStore: tabStore,
                handlerContext: handlerContext,
                openerTabID: browserTab?.id,
                partition: partition,
                openTab: openTab
            )
        case .tab:
            openTab(configuration)
        }
    }

    func webViewDidClose(_ webView: WKWebView) { close() }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        guard shouldQueueDialogsForAgent, let dialogState = handlerContext?.dialogState else {
            completionHandler()
            return
        }
        dialogState.enqueue(
            DialogState.PendingDialog(owner: ObjectIdentifier(webView), type: .alert, message: message, defaultText: nil) { _ in
                completionHandler()
            }
        )
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        guard shouldQueueDialogsForAgent, let dialogState = handlerContext?.dialogState else {
            completionHandler(false)
            return
        }
        dialogState.enqueue(
            DialogState.PendingDialog(owner: ObjectIdentifier(webView), type: .confirm, message: message, defaultText: nil) { result in
                completionHandler(result != nil)
            }
        )
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        guard shouldQueueDialogsForAgent, let dialogState = handlerContext?.dialogState else {
            completionHandler(nil)
            return
        }
        dialogState.enqueue(
            DialogState.PendingDialog(owner: ObjectIdentifier(webView), type: .prompt, message: prompt, defaultText: defaultText) { result in
                completionHandler(result)
            }
        )
    }

    // MARK: - Private Helpers

    private var hasActiveAgentLease: Bool {
        let openerLeased = opener
            .flatMap { tabStore?.controllableTab(hosting: $0) }
            .map { tabStore?.hasActiveAgentLease($0) == true } ?? false
        return (browserTab.map { tabStore?.hasActiveAgentLease($0) == true } ?? false) || openerLeased
    }

    private var shouldQueueDialogsForAgent: Bool {
        hasActiveAgentLease || handlerContext?.dialogState.autoHandler != nil
    }

    private func recordNavigationError(_ error: Error, in webView: WKWebView) {
        if browserTab?.certificateWarning != nil { return }
        let nsError = error as NSError
        if nsError.code == NSURLErrorCancelled { return }
        BrowserDiagnostics.forTarget(webView).navigationError = NavigationFailure.message(for: nsError)
    }

    private func recordMainDocumentResponse(_ response: WKNavigationResponse, in webView: WKWebView) {
        guard response.isForMainFrame,
              let http = response.response as? HTTPURLResponse,
              let url = http.url?.absoluteString,
              capturedDocumentResponseURL != url else {
            return
        }
        let contentType = http.mimeType
            ?? http.value(forHTTPHeaderField: "Content-Type")
            ?? "text/html"
        let size = Int(http.expectedContentLength)
        let headers = http.allHeaderFields.reduce(into: [String: String]()) { dict, item in
            dict[String(describing: item.key)] = String(describing: item.value)
        }
        NetworkTrafficStore.shared.appendDocumentNavigation(
            url: url,
            statusCode: http.statusCode,
            contentType: contentType,
            responseHeaders: headers,
            size: size > 0 ? size : 0,
            startedAt: documentNavigationStart ?? Date()
        )
        BrowserDiagnostics.forTarget(webView).documentResponse = (url, http.statusCode, contentType)
        capturedDocumentResponseURL = url
    }

    @objc private func close() { dismissFromStore() }

    private func teardownWebView() {
        webView.stopLoading()
        webView.setAllMediaPlaybackSuspended(true)
        webView.closeAllMediaPresentations()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }
}
