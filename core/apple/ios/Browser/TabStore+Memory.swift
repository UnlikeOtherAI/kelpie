import Foundation
import UIKit
import WebKit

/// Background tab hibernation and OS memory-pressure trimming for iOS.
/// Mirrors `core/apple/macos/Browser/TabStore+Memory.swift` and Android `TabMemoryManager.kt`
/// while respecting iOS Jetsam limits.
extension TabStore {
    /// Foreground warm background budget scales with physical RAM (1 on < 6 GB devices, 2 on >= 6 GB).
    static var foregroundWarmBackgroundLimit: Int {
        ProcessInfo.processInfo.physicalMemory < 6 * 1024 * 1024 * 1024 ? 1 : 2
    }
    static let excessBackgroundDiscardDelay: TimeInterval = 12
    static let deepIdleDiscardDelay: TimeInterval = 25
    /// Agent-targeted tabs remain hot for this idle window after their last
    /// automation request, then rejoin normal MRU hibernation.
    static var agentActivityProtectionInterval: TimeInterval = 300

    func hasActiveAgentLease(_ tab: BrowserTab, at now: Date = Date()) -> Bool {
        guard let touched = tab.lastAgentActivityAt else { return false }
        return now.timeIntervalSince(touched) < Self.agentActivityProtectionInterval
    }

    func markAgentActivity(for tab: BrowserTab, at now: Date = Date()) {
        tab.markAgentActivity(at: now)
    }

    func setupMemoryManagement() {
        teardownMemoryManagement()
        memoryMaintenanceTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.performMemoryMaintenance()
            }
        }
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.handleMemoryPressure(critical: false)
            }
        }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            let event = source.data
            Task { @MainActor in
                await self?.handleMemoryPressure(critical: event.contains(.critical))
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    func teardownMemoryManagement() {
        memoryMaintenanceTimer?.invalidate()
        memoryMaintenanceTimer = nil
        if let observer = memoryWarningObserver {
            NotificationCenter.default.removeObserver(observer)
            memoryWarningObserver = nil
        }
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
    }

    func performMemoryMaintenance(now: Date = Date()) async {
        let warmLimit = Self.foregroundWarmBackgroundLimit
        let backgroundLive = backgroundLiveTabsSortedByRecency()
        guard !backgroundLive.isEmpty else { return }

        for (index, tab) in backgroundLive.enumerated() {
            if hasActiveAgentLease(tab, at: now) { continue }
            let idle = now.timeIntervalSince(tab.lastActiveAt)
            let exceedsWarm = index >= warmLimit && idle >= Self.excessBackgroundDiscardDelay
            let exceedsDeepIdle = index >= 1 && idle >= Self.deepIdleDiscardDelay
            guard exceedsWarm || exceedsDeepIdle else { continue }
            await hibernateTabIfSafe(tab)
        }
    }

    /// Reclaim memory when the scene enters the background.
    func handleAppBackgrounded() async {
        discardAllPreviews()
        activeBrowserTab?.suspendForBackground()
        for tab in backgroundLiveTabsSortedByRecency() {
            await hibernateTabIfSafe(tab)
        }
        NetworkTrafficStore.shared.trimMemory()
        if KelpieStorage.standalone {
            URLCache.shared.removeAllCachedResponses()
        }
    }

    /// Aggressive trim under iOS memory warnings or Jetsam pressure.
    func handleMemoryPressure(critical: Bool) async {
        discardAllPreviews()
        for tab in backgroundLiveTabsSortedByRecency() {
            await hibernateTabIfSafe(tab)
        }
        NetworkTrafficStore.shared.trimMemory()
        await LocalInference.shared.handleMemoryPressure(critical: critical)
        if KelpieStorage.standalone {
            URLCache.shared.removeAllCachedResponses()
        }
    }

    private func backgroundLiveTabsSortedByRecency() -> [BrowserTab] {
        tabs
            .filter { $0.id != activeBrowserTabID && $0.hasLiveWebView }
            .sorted { $0.lastActiveAt > $1.lastActiveAt }
    }

    func canHibernateTab(_ tab: BrowserTab) async -> Bool {
        guard tab.id != activeBrowserTabID, let wv = tab.liveWebView else { return false }
        guard !hasActiveAgentLease(tab) else { return false }
        guard !tab.isLoading, tab.certificateWarning == nil else { return false }
        guard !NessieConnection.shared.isTabPinned(tab.id.uuidString) else { return false }
        if handlerContext?.dialogState.current?.owner == ObjectIdentifier(wv) { return false }
        if popups.contains(where: { $0.openerTabID == tab.id }) || WKPopupViewController.hasActivePopup(openedBy: wv) {
            return false
        }
        if DownloadStore.shared.hasActiveDownload(tabId: tab.id.uuidString) { return false }
        if wv.cameraCaptureState != .none || wv.microphoneCaptureState != .none { return false }

        let playbackState = await withCheckedContinuation { continuation in
            wv.requestMediaPlaybackState { state in
                continuation.resume(returning: state)
            }
        }
        if playbackState == .playing { return false }
        // Re-verify tab was not re-activated while awaiting media playback state.
        return tab.id != activeBrowserTabID && tab.liveWebView === wv
    }

    @discardableResult
    func hibernateTabIfSafe(_ tab: BrowserTab) async -> Bool {
        guard await canHibernateTab(tab) else { return false }
        tab.discardWebView(preserveState: true)
        MobilePartitionRegistry.shared.releaseIfUnused(partition: tab.partition, remainingTabs: allControllableTabs)
        return true
    }
}
