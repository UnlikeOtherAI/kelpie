#if !KELPIE_WEBKIT_ONLY
@_implementationOnly import KelpieChromium
#endif
import Foundation
import WebKit

extension Tab {
    /// Rebinds a tab's WebKit renderer to `dataStore` when a partitioned tab created
    /// on Chromium switches to WebKit, so it never falls back to the shared default store.
    func replaceWebKitRenderer(with dataStore: WKWebsiteDataStore) {
        guard renderer.websiteDataStore !== dataStore else { return }
        let oldOpenWindow = renderer.onOpenWindow
        let oldStateChange = renderer.onStateChange
        let oldClose = renderer.onClose
        renderer.onOpenWindow = nil
        renderer.onStateChange = nil
        renderer.onClose = nil
        renderer.makeView().removeFromSuperview()
        renderer.invalidate()
        let replacement = WKWebViewRenderer(dataStore: dataStore)
        replacement.downloadTabId = id.uuidString
        replacement.partition = partition
        replacement.onOpenWindow = oldOpenWindow
        replacement.onStateChange = oldStateChange
        replacement.onClose = oldClose
        renderer = replacement
    }
}

extension ServerState {
    private func startEngine(_ engine: RendererState.Engine) -> Bool {
        #if !KELPIE_WEBKIT_ONLY
        if engine == .chromium {
            CEFRenderer.ensureCEFInitialized()
            return CEFGlobalCookies.isAvailable
        }
        #endif
        return engine == .webkit
    }

    /// Switches a single tab's engine without touching other tabs in the window.
    func switchTabEngine(_ tab: Tab, in tabStore: TabStore, to engine: RendererState.Engine) async {
        guard RendererState.Engine.allCases.contains(engine) else { return }
        guard let rendererState else { return }
        guard tab.engine != engine, !rendererState.isSwitching else { return }

        guard startEngine(engine) else { return }
        rendererState.isSwitching = true
        defer { rendererState.isSwitching = false }

        let isActiveTab = tab === tabStore.activeTab
        if isActiveTab {
            tabStore.activeRenderer?.willDeactivate()
        }

        if tab.partition != nil {
            await migratePartitionCookiesIfNeeded(for: tab, to: engine)
        } else if isActiveTab && engine != rendererState.activeEngine {
            await handlerContext.cookieSync?.rendererWillSwitch()
            await handlerContext.defaultCookies.switchEngine(to: engine == .chromium ? .chromium : .webkit)
            handlerContext.activeEngineIsChromium = (engine == .chromium)
            await handlerContext.cookieSync?.rendererDidSwitch()
            rendererState.activeEngine = engine
            tabStore.setDefaultEngine(engine)
            startMDNS()
        } else {
            await handlerContext.defaultCookies.prepareForTab(engine)
        }

        tabStore.setEngine(engine, for: tab)
        if isActiveTab, !tab.isStartPage, let target = tabStore.renderer(for: tab) {
            await waitForRendererAttachment(target)
            if engine == .chromium {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    _ = self?.viewportState.reapplyCurrentConfiguration()
                }
            }
        } else if !isActiveTab, engine == .chromium {
            _ = tabStore.renderer(for: tab)
        }
    }

    /// Switches the default engine and open tabs, carrying cookies across.
    func switchRenderer(to engine: RendererState.Engine) async {
        guard RendererState.Engine.allCases.contains(engine) else { return }
        guard let rendererState else { return }
        guard !rendererState.isSwitching else { return }

        guard startEngine(engine) else { return }
        rendererState.isSwitching = true
        defer { rendererState.isSwitching = false }

        // Stop any background activity on the outgoing renderer before async work
        // so its tasks don't interleave with CEF's main-thread RunLoop source.
        handlerContext.renderer?.willDeactivate()

        let entries = WindowRegistry.shared.allEntriesIncludingDetached()
        for entry in entries {
            for tab in entry.tabStore.tabs where tab.engine != engine && tab.partition != nil {
                await migratePartitionCookiesIfNeeded(for: tab, to: engine)
            }
        }

        if engine != rendererState.activeEngine {
            // The incoming engine's store takes over the outgoing one's cookies, then
            // becomes the live default store; sync rebases onto it without stamping.
            await handlerContext.cookieSync?.rendererWillSwitch()
            await handlerContext.defaultCookies.switchEngine(to: engine == .chromium ? .chromium : .webkit)
        } else {
            await handlerContext.defaultCookies.prepareForTab(engine)
        }
        for entry in entries { entry.tabStore.selectEngine(engine) }
        handlerContext.renderer = renderer(for: engine)
        handlerContext.activeEngineIsChromium = (engine == .chromium)
        if engine != rendererState.activeEngine {
            await handlerContext.cookieSync?.rendererDidSwitch()
            rendererState.activeEngine = engine
        }
        if let tab = WindowRegistry.shared.defaultEntry()?.tabStore.activeTab, !tab.isStartPage,
           let target = handlerContext.renderer {
            await waitForRendererAttachment(target)
        }

        if engine == .chromium {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 120_000_000)
                _ = self?.viewportState.reapplyCurrentConfiguration()
            }
        }

        // Update the advertised TXT record with the active engine.
        startMDNS()
    }

    private func migratePartitionCookiesIfNeeded(
        for tab: Tab,
        to targetEngine: RendererState.Engine
    ) async {
        #if !KELPIE_WEBKIT_ONLY
        guard let partition = tab.partition, tab.engine != targetEngine else { return }
        if targetEngine == .chromium {
            guard (try? await PartitionRegistry.shared.resolveChromium(id: partition, persistent: tab.persistent)) != nil else { return }
            if let wk = PartitionRegistry.shared.rebind(id: partition) {
                _ = await CookieCopier.copyAll(from: .webKit(wk.dataStore.httpCookieStore), to: .chromiumPartition(partition))
            }
        } else {
            guard let wk = try? PartitionRegistry.shared.resolve(id: partition, persistent: tab.persistent) else { return }
            tab.replaceWebKitRenderer(with: wk.dataStore)
            if await PartitionRegistry.shared.ensureChromiumCookieStore(id: partition) {
                _ = await CookieCopier.copyAll(from: .chromiumPartition(partition), to: .webKit(wk.dataStore.httpCookieStore))
            }
        }
        #endif
    }

    func renderer(for engine: RendererState.Engine) -> any RendererEngine {
        switch engine {
        case .webkit:
            if let wkRenderer {
                return wkRenderer
            }
            let renderer = WKWebViewRenderer()
            renderer.onScriptMessage = { [weak self] name, body in
                self?.handlerContext.handleScriptMessage(name: name, body: body)
            }
            wkRenderer = renderer
            return renderer
        case .chromium:
            #if KELPIE_WEBKIT_ONLY
            preconditionFailure("Chromium is unavailable in this build")
            #else
            let renderer = CEFRenderer()
            renderer.onScriptMessage = { [weak self] name, body in
                self?.handlerContext.handleScriptMessage(name: name, body: body)
            }
            return renderer
            #endif
        }
    }

    func waitForRendererAttachment(_ renderer: any RendererEngine) async {
        let view = renderer.makeView()
        for _ in 0..<20 {
            if view.window != nil {
                return
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}
