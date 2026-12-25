import AppKit
import Foundation
import WebKit

extension TabStore {
    private static let maintenanceInterval: TimeInterval = 5
    private static let backgroundPurgeDelay: TimeInterval = 4
    private static let excessBackgroundDiscardDelay: TimeInterval = 12
    private static let deepIdleDiscardDelay: TimeInterval = 25
    /// Agent-targeted tabs remain hot and unthrottled for this idle window after
    /// their last automation request, then rejoin normal MRU hibernation.
    static var agentActivityProtectionInterval: TimeInterval = 300
    /// Active tab plus 2 MRU background tabs stay hot for instant switching,
    /// tightening to active + 1 MRU on deep idle, app hide, or memory pressure.
    private static let warmBackgroundTabLimit = 2
    private static let deepIdleWarmTabLimit = 1

    func startMemoryManagement() {
        guard memoryMaintenanceTimer == nil else { return }
        let timer = Timer(timeInterval: Self.maintenanceInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.runMemoryMaintenance(underPressure: false)
            }
        }
        timer.tolerance = 1.0
        RunLoop.main.add(timer, forMode: .common)
        memoryMaintenanceTimer = timer

        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.runMemoryMaintenance(underPressure: true)
            }
        }
        source.resume()
        memoryPressureSource = source

        appHideObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWindowHiddenMemoryTrim()
            }
        }
        windowMiniaturizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMiniaturizeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWindowHiddenMemoryTrim()
            }
        }
    }

    func stopMemoryManagement() {
        memoryMaintenanceTimer?.invalidate()
        memoryMaintenanceTimer = nil
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        if let observer = appHideObserver {
            NotificationCenter.default.removeObserver(observer)
            appHideObserver = nil
        }
        if let observer = windowMiniaturizeObserver {
            NotificationCenter.default.removeObserver(observer)
            windowMiniaturizeObserver = nil
        }
        endAgentActivityAssertion()
        mediaProbeTabIDs.removeAll()
    }

    func hasActiveAgentLease(_ tab: Tab, at now: Date = Date()) -> Bool {
        guard let touched = tab.lastAgentActivityAt else { return false }
        return now.timeIntervalSince(touched) < Self.agentActivityProtectionInterval
    }

    func markAgentActivity(for tab: Tab, at now: Date = Date()) {
        guard !isClosed else { return }
        tab.markAgentActivity(at: now)
        syncAgentBackgroundHosting(at: now)
    }

    func chromiumNavigationError(for renderer: any RendererEngine) -> String? {
        #if !KELPIE_WEBKIT_ONLY
        return (renderer as? CEFRenderer)?.lastNavigationError
        #else
        return nil
        #endif
    }

    /// Keeps actively agent-targeted background tabs responsive without stealing
    /// focus or disabling memory reclamation for idle tabs.
    func syncAgentBackgroundHosting(at now: Date = Date()) {
        let hasAnyActiveLease = !isClosed && tabs.contains { hasActiveAgentLease($0, at: now) }
        if hasAnyActiveLease {
            if agentActivityAssertion == nil {
                agentActivityAssertion = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiatedAllowingIdleSystemSleep],
                    reason: "Kelpie active agent-targeted browser tab"
                )
            }
        } else {
            endAgentActivityAssertion()
        }

        let container = rendererContainer
        let hostWindow = container?.window
        let previousResponder = hostWindow?.firstResponder

        var hostedWebViews: [WKWebView] = []
        for tab in tabs {
            let isBackground = tab.id != activeTabID
            let activeLease = !isClosed && hasActiveAgentLease(tab, at: now)
            if let wk = tab.webkitRenderer {
                wk.keepHTTPNavigationsInBrowser = activeLease
                let shouldBackgroundHost = isBackground && activeLease && container != nil
                if shouldBackgroundHost {
                    wk.isBackgroundHosted = true
                    hostedWebViews.append(wk.webView)
                } else if wk.isBackgroundHosted {
                    wk.isBackgroundHosted = false
                    if isBackground {
                        wk.webView.isHidden = true
                        if wk.webView.superview is BackgroundWebKitHostView {
                            wk.webView.removeFromSuperview()
                        }
                    }
                }
                wk.applyAgentActivityPolicy(backgroundHosted: wk.isBackgroundHosted, agentLeased: activeLease)
            }
            #if !KELPIE_WEBKIT_ONLY
            if let chromium = tab.chromiumRenderer {
                chromium.setBackgroundAgentActive(isBackground && activeLease)
            }
            #endif
        }

        if let container {
            reconcileBackgroundWebKitHost(in: container, hostedWebViews: hostedWebViews)
        }

        if let hostWindow, hostWindow.firstResponder !== previousResponder {
            hostWindow.makeFirstResponder(previousResponder)
        }
    }

    private func reconcileBackgroundWebKitHost(in container: NSView, hostedWebViews: [WKWebView]) {
        let existingHost = container.subviews.first { $0 is BackgroundWebKitHostView } as? BackgroundWebKitHostView
        let existingCover = container.subviews.first { $0 is BackgroundCoverView } as? BackgroundCoverView

        guard !hostedWebViews.isEmpty else {
            if let existingHost {
                for subview in existingHost.subviews {
                    subview.isHidden = true
                    subview.removeFromSuperview()
                }
                existingHost.isHidden = true
            }
            existingCover?.isHidden = true
            return
        }

        let frame = container.bounds.isEmpty ? NSRect(x: 0, y: 0, width: 1280, height: 800) : container.bounds
        let host: BackgroundWebKitHostView
        if let existingHost {
            host = existingHost
            host.frame = frame
        } else {
            host = BackgroundWebKitHostView(frame: frame)
            container.addSubview(host, positioned: .below, relativeTo: container.subviews.first)
        }

        let cover: BackgroundCoverView
        if let existingCover {
            cover = existingCover
            cover.frame = frame
        } else {
            cover = BackgroundCoverView(frame: frame)
            container.addSubview(cover, positioned: .above, relativeTo: host)
        }

        let desiredIDs = Set(hostedWebViews.map { ObjectIdentifier($0) })
        for subview in host.subviews where !desiredIDs.contains(ObjectIdentifier(subview)) {
            subview.isHidden = true
            subview.removeFromSuperview()
        }

        host.isHidden = false
        cover.isHidden = false
        for webView in hostedWebViews {
            webView.frame = host.bounds
            webView.autoresizingMask = [.width, .height]
            if webView.superview !== host {
                host.addSubview(webView)
            }
            webView.isHidden = false
        }
    }

    private func endAgentActivityAssertion() {
        guard let token = agentActivityAssertion else { return }
        ProcessInfo.processInfo.endActivity(token)
        agentActivityAssertion = nil
    }

    private func handleWindowHiddenMemoryTrim() {
        runMemoryMaintenance(underPressure: true)
        SitePreviewCache.shared.trimMemory()
        FaviconCache.shared.trimMemory()
        URLCache.shared.removeAllCachedResponses()
    }

    func runMemoryMaintenance(underPressure: Bool) {
        guard !isClosed else { return }
        let now = Date()
        syncAgentBackgroundHosting(at: now)
        let background = tabs
            .filter { $0.id != activeTabID && $0.hasLiveRenderer }
            .sorted { $0.lastActiveAt > $1.lastActiveAt }
        guard !background.isEmpty else { return }

        for (index, tab) in background.enumerated() {
            if hasActiveAgentLease(tab, at: now) { continue }
            let idle = now.timeIntervalSince(tab.lastActiveAt)
            let overWarmBudget = index >= Self.warmBackgroundTabLimit && (underPressure || idle >= Self.excessBackgroundDiscardDelay)
            let deepIdleExcess = index >= Self.deepIdleWarmTabLimit && (underPressure || idle >= Self.deepIdleDiscardDelay)
            if overWarmBudget || deepIdleExcess {
                discardIfEligible(tab, at: now)
                continue
            }
            #if !KELPIE_WEBKIT_ONLY
            if !tab.backgroundMemoryPurged, idle >= Self.backgroundPurgeDelay,
               !tab.isLoading, tab.certificateWarning == nil,
               let chromium = tab.chromiumRenderer {
                chromium.purgeBackgroundMemory()
                tab.backgroundMemoryPurged = true
            }
            #endif
        }
    }

    private func canDiscardBase(_ tab: Tab, at now: Date = Date()) -> Bool {
        guard !isClosed, tab.id != activeTabID, !tab.isLoading, tab.certificateWarning == nil else { return false }
        guard !hasActiveAgentLease(tab, at: now) else { return false }
        guard popups[tab.id]?.isEmpty != false else { return false }
        guard !NessieConnection.shared.isTabPinned(tab.id.uuidString) else { return false }
        if tab.webkitRenderer?.dialogState.current != nil { return false }
        #if !KELPIE_WEBKIT_ONLY
        if tab.chromiumRenderer?.dialogState.current != nil { return false }
        if tab.chromiumRenderer?.hasActiveMediaAccess == true { return false }
        #endif
        return true
    }

    private func discardIfEligible(_ tab: Tab, at now: Date = Date()) {
        guard canDiscardBase(tab, at: now) else { return }
        // Never discard a background tab that is actively playing audio or video.
        if let webView = tab.webkitRenderer?.webView {
            webView.requestMediaPlaybackState { [weak self, weak tab] state in
                Task { @MainActor in
                    guard let self, let tab else { return }
                    if state == .playing {
                        tab.lastActiveAt = Date()
                        return
                    }
                    guard self.canDiscardBase(tab) else { return }
                    tab.discardRenderers()
                    self.syncAgentBackgroundHosting()
                }
            }
            return
        }
        #if !KELPIE_WEBKIT_ONLY
        if let chromium = tab.chromiumRenderer {
            guard !mediaProbeTabIDs.contains(tab.id) else { return }
            mediaProbeTabIDs.insert(tab.id)
            let tabID = tab.id
            Task { @MainActor [weak self, weak tab, weak chromium] in
                guard let self else { return }
                defer { self.mediaProbeTabIDs.remove(tabID) }
                guard let tab, let chromium, tab.chromiumRenderer === chromium else { return }
                let playing = await chromium.isMediaPlaying()
                if playing {
                    tab.lastActiveAt = Date()
                    return
                }
                guard self.canDiscardBase(tab), tab.chromiumRenderer === chromium else { return }
                tab.discardRenderers()
                self.syncAgentBackgroundHosting()
            }
            return
        }
        #endif
        tab.discardRenderers()
        syncAgentBackgroundHosting()
    }
}
