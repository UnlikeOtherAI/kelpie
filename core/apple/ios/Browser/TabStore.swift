import Foundation
import Combine
import UIKit
import WebKit

/// Manages the set of open browser tabs. Lazily materializes WKWebViews for
/// restored and start-page tabs and coordinates background hibernation.
@MainActor
final class TabStore: ObservableObject {
    struct PopupEntry {
        let tab: BrowserTab
        let openerTabID: UUID?
        let windowId: String
        weak var controller: WKPopupViewController?
    }

    @Published private(set) var tabs: [BrowserTab] = []
    @Published var activeBrowserTabID: UUID?
    private(set) var popups: [PopupEntry] = []

    var activeBrowserTab: BrowserTab? { tabs.first { $0.id == activeBrowserTabID } }

    weak var handlerContext: HandlerContext?
    private var persistsSession = true
    private var previewTabs: [UUID] = []
    private var tabSinks: [UUID: AnyCancellable] = [:]
    private var sessionSaveWorkItem: DispatchWorkItem?
    var memoryMaintenanceTimer: Timer?
    var memoryPressureSource: DispatchSourceMemoryPressure?
    var memoryWarningObserver: NSObjectProtocol?

    init(handlerContext: HandlerContext?) {
        self.handlerContext = handlerContext
        let session = SessionStore.load()
        if let session {
            let restoredTabs = restoredBrowserTabs(from: session.tabs)
            if !restoredTabs.isEmpty {
                tabs = restoredTabs
                let activeRecord = session.tabs.indices.contains(session.activeIndex) ? session.tabs[session.activeIndex] : nil
                activeBrowserTabID = restoredTabs.first { $0.currentURL == activeRecord?.url && $0.partition == activeRecord?.partition }?.id
                    ?? restoredTabs.first?.id
                if let active = activeBrowserTab {
                    active.lastActiveAt = Date()
                    _ = active.materializeWebView()
                }
                setupMemoryManagement()
                return
            }
        }
        let showStartPage = !KelpieStorage.defaults.bool(forKey: "hideWelcomeCard")
        let tab = createBrowserTab(isStartPage: showStartPage)
        bind(tab)
        tabs = [tab]
        activeBrowserTabID = tab.id
        if !showStartPage {
            let homeURL = KelpieStorage.defaults.string(forKey: "homeURL") ?? defaultHomeURL
            if let url = URL(string: homeURL) {
                tab.currentURL = homeURL
                tab.webView.load(URLRequest(url: url))
            }
        }
        setupMemoryManagement()
    }

    /// Creates an isolated in-memory tab store for WebKit control tests.
    init(isolatedTab: BrowserTab, handlerContext: HandlerContext? = nil) {
        persistsSession = false
        self.handlerContext = handlerContext
        tabs = [isolatedTab]
        activeBrowserTabID = isolatedTab.id
    }

    @discardableResult
    func addBrowserTab(url: String? = nil) -> BrowserTab {
        addBrowserTab(url: url, dataStore: WebViewDefaults.sharedWebsiteDataStore)
    }

    @discardableResult
    func addBrowserTab(
        url: String?,
        dataStore: WKWebsiteDataStore,
        partition: String? = nil,
        name: String? = nil,
        select: Bool = true
    ) -> BrowserTab {
        if select {
            NessieConnection.shared.personChangedTab()
            captureActivePreview()
            activeBrowserTab?.lastActiveAt = Date()
            activeBrowserTab?.suspendForBackground()
        }
        let tab = createBrowserTab(isStartPage: url == nil, dataStore: dataStore, partition: partition, name: name)
        bind(tab)
        tabs.append(tab)
        if select {
            activeBrowserTabID = tab.id
            tab.lastActiveAt = Date()
        }
        if let url, let parsed = URL(string: url) {
            tab.isStartPage = false
            tab.currentURL = url
            tab.webView.load(URLRequest(url: parsed))
            if !select { tab.suspendForBackground() }
        }
        schedulePersistSession()
        return tab
    }

    func closeBrowserTab(id: UUID) {
        if id == activeBrowserTabID { NessieConnection.shared.personChangedTab() }
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }

        if tabs.count == 1 {
            let previous = tabs[0]
            let replacement = createBrowserTab()
            unbind(previous)
            previous.invalidate()
            tabs = [replacement]
            activeBrowserTabID = replacement.id
            bind(replacement)
            MobilePartitionRegistry.shared.releaseIfUnused(partition: previous.partition, remainingTabs: allControllableTabs)
            schedulePersistSession()
            return
        }

        let tab = tabs.remove(at: index)
        unbind(tab)
        tab.invalidate()
        MobilePartitionRegistry.shared.releaseIfUnused(partition: tab.partition, remainingTabs: allControllableTabs)
        if activeBrowserTabID == id {
            let next = tabs[min(index, tabs.count - 1)]
            activeBrowserTabID = next.id
            next.lastActiveAt = Date()
            next.resumeForForeground()
        }
        schedulePersistSession()
    }

    func selectBrowserTab(id: UUID) {
        if id != activeBrowserTabID { NessieConnection.shared.personChangedTab() }
        guard let next = tabs.first(where: { $0.id == id }) else { return }
        if id != activeBrowserTabID {
            captureActivePreview()
            activeBrowserTab?.lastActiveAt = Date()
            activeBrowserTab?.suspendForBackground()
        }
        activeBrowserTabID = id
        next.lastActiveAt = Date()
        next.resumeForForeground()
        schedulePersistSession()
    }

    func captureActivePreview() {
        guard let tab = activeBrowserTab, !tab.isStartPage, tab.hasLiveWebView else { return }
        previewTabs.removeAll { $0 == tab.id }
        previewTabs.append(tab.id)
        while previewTabs.count > 12 {
            let oldest = previewTabs.removeFirst()
            tabs.first { $0.id == oldest }?.discardPreview()
        }
        tab.capturePreview()
    }

    func discardAllPreviews() {
        previewTabs.removeAll()
        for tab in tabs { tab.discardPreview() }
    }

    /// Hosts a page's new-window context as a selected tab. WebKit loads the
    /// request into the returned view and keeps the opener relationship it
    /// chose (none for `noopener`). `configuration` carries the opener's data
    /// store; `partition` is the opener's label for it.
    func openPageTab(configuration: WKWebViewConfiguration, partition: String?) -> WKWebView {
        NessieConnection.shared.personChangedTab()
        captureActivePreview()
        activeBrowserTab?.lastActiveAt = Date()
        activeBrowserTab?.suspendForBackground()
        let tab = makeEagerBrowserTab(configuration: configuration, isStartPage: false, partition: partition, name: nil)
        bind(tab)
        tabs.append(tab)
        activeBrowserTabID = tab.id
        tab.lastActiveAt = Date()
        schedulePersistSession()
        return tab.webView
    }

    /// The page called `window.close()` on a context it may close.
    func closeBrowserTab(hosting webView: WKWebView) {
        guard let tab = tabs.first(where: { $0.liveWebView === webView }) else { return }
        closeBrowserTab(id: tab.id)
    }

    // MARK: - Pop-ups

    var allControllableTabs: [BrowserTab] {
        tabs + popups.map(\.tab)
    }

    func controllableTab(id: UUID) -> BrowserTab? {
        tabs.first { $0.id == id } ?? popups.first { $0.tab.id == id }?.tab
    }

    func controllableTab(hosting webView: WKWebView) -> BrowserTab? {
        tabs.first { $0.liveWebView === webView } ?? popups.first { $0.tab.liveWebView === webView }?.tab
    }

    func popupEntry(id: UUID) -> PopupEntry? {
        popups.first { $0.tab.id == id }
    }

    func createPopupTab(
        configuration: WKWebViewConfiguration,
        partition: String?,
        handlerContext overrideContext: HandlerContext? = nil
    ) -> BrowserTab {
        installBridges(on: configuration, handlerContext: overrideContext)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent = BrowserUserAgent.activeOverride
        return BrowserTab(webView: webView, isStartPage: false, recordsHistory: false, partition: partition, name: nil)
    }

    func registerPopup(tab: BrowserTab, openerTabID: UUID?, controller: WKPopupViewController) {
        guard !popups.contains(where: { $0.tab.id == tab.id }) else { return }
        popups.append(PopupEntry(
            tab: tab,
            openerTabID: openerTabID,
            windowId: "popup-\(tab.id.uuidString)",
            controller: controller
        ))
    }

    func unregisterPopup(id: UUID) {
        popups.removeAll { $0.tab.id == id }
    }

    @discardableResult
    func closePopup(id: UUID) -> Bool {
        closePopup(id: id, skippingUIDismissUnder: nil)
    }

    @discardableResult
    func closePopup(id: UUID, skippingUIDismissUnder ancestor: UIViewController?) -> Bool {
        guard let entry = popupEntry(id: id) else { return false }
        if let controller = entry.controller {
            controller.dismissFromStore(skippingUIDismissUnder: ancestor)
        } else {
            unregisterPopup(id: id)
            closePopups(openedBy: id, skippingUIDismissUnder: ancestor)
            handlerContext?.dialogState.dismissPending(for: entry.tab.liveWebView ?? entry.tab.webView)
            entry.tab.invalidate()
            NotificationCenter.default.post(name: .kelpieBrowserDocumentChanged, object: id.uuidString)
        }
        return true
    }

    func closePopups(openedBy openerID: UUID) {
        closePopups(openedBy: openerID, skippingUIDismissUnder: nil)
    }

    func closePopups(openedBy openerID: UUID, skippingUIDismissUnder ancestor: UIViewController?) {
        let childIDs = popups.filter { $0.openerTabID == openerID }.map(\.tab.id)
        for childID in childIDs {
            _ = closePopup(id: childID, skippingUIDismissUnder: ancestor)
        }
    }

    @discardableResult
    func selectPopup(id: UUID) -> Bool {
        guard let entry = popupEntry(id: id) else { return false }
        guard let controller = entry.controller else {
            unregisterPopup(id: id)
            return false
        }
        if controller.navigationController?.presentingViewController == nil,
           controller.presentingViewController == nil,
           let openerID = entry.openerTabID,
           let opener = controllableTab(id: openerID),
           let root = opener.liveWebView?.window?.rootViewController {
            let presenter = WKPopupViewController.topPresenter(from: root)
            if !presenter.isBeingDismissed, !presenter.isBeingPresented {
                let navigation = controller.navigationController ?? UINavigationController(rootViewController: controller)
                navigation.modalPresentationStyle = .pageSheet
                navigation.presentationController?.delegate = controller
                presenter.present(navigation, animated: true)
            }
        }
        return true
    }

    func installBridges(on config: WKWebViewConfiguration, handlerContext overrideContext: HandlerContext? = nil) {
        config.userContentController = WKUserContentController()
        if let context = overrideContext ?? handlerContext {
            let ucc = config.userContentController
            let proxy = WeakScriptMessageHandler(context)
            ucc.addUserScript(NetworkBridge.bridgeScript)
            ucc.add(proxy, name: "kelpieNetwork")
            ucc.addUserScript(WebSocketBridge.bridgeScript)
            ucc.addUserScript(ConsoleHandler.bridgeScript)
            ucc.add(proxy, name: "kelpieConsole")
            ucc.add(proxy, name: "kelpie3DSnapshot")
        }
    }

    private func createBrowserTab(
        isStartPage: Bool = true,
        dataStore: WKWebsiteDataStore? = nil,
        partition: String? = nil,
        name: String? = nil,
        initialURL: String = ""
    ) -> BrowserTab {
        let resolvedStore = dataStore ?? WebViewDefaults.sharedWebsiteDataStore
        return BrowserTab(
            dataStore: resolvedStore,
            isStartPage: isStartPage,
            partition: partition,
            name: name,
            initialURL: initialURL
        ) { [weak self] in
            let config = WKWebViewConfiguration()
            config.allowsInlineMediaPlayback = true
            config.preferences.javaScriptCanOpenWindowsAutomatically = true
            config.websiteDataStore = resolvedStore
            return self?.buildConfiguredWebView(configuration: config) ?? WKWebView(frame: .zero, configuration: config)
        }
    }

    /// A WebKit-supplied configuration still holds the opener's controller, so
    /// every tab gets a fresh one with its own bridges.
    private func makeEagerBrowserTab(
        configuration config: WKWebViewConfiguration,
        isStartPage: Bool,
        partition: String?,
        name: String?
    ) -> BrowserTab {
        let webView = buildConfiguredWebView(configuration: config)
        return BrowserTab(webView: webView, isStartPage: isStartPage, partition: partition, name: name)
    }

    private func buildConfiguredWebView(configuration config: WKWebViewConfiguration) -> WKWebView {
        installBridges(on: config)

        let viewport = activeBrowserTab?.liveWebView?.bounds ?? .zero
        let webView = WKWebView(frame: viewport, configuration: config)
        webView.allowsBackForwardNavigationGestures = true
        webView.customUserAgent = BrowserUserAgent.activeOverride
        return webView
    }

    /// Restores session records lazily as dormant tabs; only the active tab
    /// materializes its WKWebView on launch.
    private func restoredBrowserTabs(from records: [SessionStore.TabRecord]) -> [BrowserTab] {
        records.compactMap { record in
            guard URL(string: record.url) != nil else { return nil }
            let dataStore: WKWebsiteDataStore
            do {
                dataStore = try record.partition.map { try MobilePartitionRegistry.shared.resolve($0, restoring: true) }
                    ?? WebViewDefaults.sharedWebsiteDataStore
            } catch {
                NSLog("[TabStore] Skipped unavailable isolated tab: %@", error.localizedDescription)
                return nil
            }
            let tab = createBrowserTab(
                isStartPage: false,
                dataStore: dataStore,
                partition: record.partition,
                name: record.name,
                initialURL: record.url
            )
            bind(tab)
            return tab
        }
    }

    private func bind(_ tab: BrowserTab) {
        tabSinks[tab.id] = Publishers.Merge3(
            tab.$currentURL.dropFirst().map { _ in () },
            tab.$isStartPage.dropFirst().map { _ in () },
            tab.$pageTitle.dropFirst().map { _ in () }
        )
        .sink { [weak self] _ in
            self?.schedulePersistSession()
        }
    }

    private func unbind(_ tab: BrowserTab) {
        closePopups(openedBy: tab.id)
        if let wv = tab.liveWebView {
            handlerContext?.dialogState.dismissPending(for: wv)
            WKPopupViewController.dismiss(openedBy: wv)
        }
        previewTabs.removeAll { $0 == tab.id }
        tabSinks.removeValue(forKey: tab.id)
    }

    func closeAll() {
        teardownMemoryManagement()
        sessionSaveWorkItem?.cancel()
        sessionSaveWorkItem = nil
        persistSessionNow()
        persistsSession = false
        for tab in tabs {
            unbind(tab)
            tab.invalidate()
        }
        let remainingPopupIDs = popups.map(\.tab.id)
        for popupID in remainingPopupIDs { _ = closePopup(id: popupID) }
        tabs = []
        activeBrowserTabID = nil
    }

    private func schedulePersistSession() {
        guard persistsSession else { return }
        sessionSaveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.persistSessionNow()
        }
        sessionSaveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func persistSessionNow() {
        guard persistsSession else { return }
        SessionStore.save(tabs: tabs, activeID: activeBrowserTabID)
    }
}
