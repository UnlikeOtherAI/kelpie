import AppKit
import Foundation
import WebKit

extension TabStore {
    private static let maintenanceInterval: TimeInterval = 5
    private static let backgroundPurgeDelay: TimeInterval = 4
    private static let excessBackgroundDiscardDelay: TimeInterval = 12
    private static let deepIdleDiscardDelay: TimeInterval = 25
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
        mediaProbeTabIDs.removeAll()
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
        let background = tabs
            .filter { $0.id != activeTabID && $0.hasLiveRenderer }
            .sorted { $0.lastActiveAt > $1.lastActiveAt }
        guard !background.isEmpty else { return }

        for (index, tab) in background.enumerated() {
            let idle = now.timeIntervalSince(tab.lastActiveAt)
            let overWarmBudget = index >= Self.warmBackgroundTabLimit && (underPressure || idle >= Self.excessBackgroundDiscardDelay)
            let deepIdleExcess = index >= Self.deepIdleWarmTabLimit && (underPressure || idle >= Self.deepIdleDiscardDelay)
            if overWarmBudget || deepIdleExcess {
                discardIfEligible(tab)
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

    private func canDiscardBase(_ tab: Tab) -> Bool {
        guard !isClosed, tab.id != activeTabID, !tab.isLoading, tab.certificateWarning == nil else { return false }
        guard popups[tab.id]?.isEmpty != false else { return false }
        guard !NessieConnection.shared.isTabPinned(tab.id.uuidString) else { return false }
        if tab.webkitRenderer?.dialogState.current != nil { return false }
        #if !KELPIE_WEBKIT_ONLY
        if tab.chromiumRenderer?.dialogState.current != nil { return false }
        if tab.chromiumRenderer?.hasActiveMediaAccess == true { return false }
        #endif
        return true
    }

    private func discardIfEligible(_ tab: Tab) {
        guard canDiscardBase(tab) else { return }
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
            }
            return
        }
        #endif
        tab.discardRenderers()
    }
}
