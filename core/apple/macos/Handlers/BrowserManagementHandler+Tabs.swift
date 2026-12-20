import Foundation

/// Tab lifecycle endpoints for `BrowserManagementHandler`.
///
extension BrowserManagementHandler {
    // MARK: - Tabs

    @MainActor
    func getTabs(_ body: [String: Any]) async -> [String: Any] {
        let requestedWindowId = HandlerContext.windowId(from: body)

        // Multi-window listing: when no windowId is supplied, return every
        // window's tabs so LLMs can discover which `windowId` to target.
        if requestedWindowId == nil {
            let entries = WindowRegistry.shared.allEntries()
            if entries.count > 1 {
                let windows = entries.map { entry -> [String: Any] in
                    let tabs = listedTabs(in: entry)
                    return [
                        "windowId": entry.id,
                        "tabs": tabs,
                        "count": tabs.count,
                        "activeTab": entry.tabStore.activeTabID?.uuidString ?? ""
                    ]
                }
                return successResponse(["windows": windows])
            }
        }

        guard let entry = WindowRegistry.shared.resolveEntry(windowId: requestedWindowId, tabId: nil) else {
            return errorResponse(
                code: "WINDOW_NOT_FOUND",
                message: "No window with id \"\(requestedWindowId ?? "")\""
            )
        }
        let tabs = listedTabs(in: entry)
        return successResponse([
            "windowId": entry.id,
            "tabs": tabs,
            "count": tabs.count,
            "activeTab": entry.tabStore.activeTabID?.uuidString ?? ""
        ])
    }

    @MainActor
    private func listedTabs(in entry: WindowRegistry.Entry) -> [[String: Any]] {
        let store = entry.tabStore
        let activeID = store.activeTabID
        let activeSurfaceVisible = store.isActiveSurfaceVisible
        return store.tabs.map { tab in
            var payload = tabInfoPayload(for: tab, activeID: activeID, windowId: entry.id)
            payload["rendererVisibility"] = tab.id == activeID && activeSurfaceVisible ? "visible" : "hidden"
            return payload
        }
    }

    @MainActor
    func tabInfoPayload(for tab: Tab, activeID: UUID?, windowId: String) -> [String: Any] {
        var payload: [String: Any] = [
            "id": tab.id.uuidString,
            "windowId": windowId,
            "url": tab.currentURL,
            "title": tab.title,
            "engine": tab.engine.rawValue,
            "active": tab.id == activeID,
            "isLoading": tab.isLoading
        ]
        // Omitted rather than sent as null when unset, so existing consumers see
        // a byte-identical payload for an unnamed, unpartitioned tab.
        if let name = tab.name, !name.isEmpty {
            payload["name"] = name
        }
        if let partition = tab.partition {
            payload["partition"] = partition
            payload["persistent"] = tab.persistent
        }
        if tab.isPopup {
            payload["isPopup"] = true
            if let openerTabID = tab.openerTabID {
                payload["openerTabId"] = openerTabID.uuidString
            }
        }
        return payload
    }

    /// A resolved tab spec, or the wire error that stopped it being built.
    ///
    /// Not `Result`: the failure case carries a ready-made JSON response
    /// dictionary, and `Result` requires its failure type to conform to
    /// `Error`, which `[String: Any]` does not.
    enum TabSpecOutcome {
        case resolved(TabSpec)
        case failed([String: Any])
    }

    /// Reads `name`, `partition`, and `persistent` off the request and resolves
    /// the partition to a data store for `targetEngine`, or returns the wire
    /// error for the first problem found. Resolution happens before the tab is
    /// created so a bad partition never leaves a half-built tab behind.
    @MainActor
    func tabSpec(from body: [String: Any], targetEngine: RendererState.Engine) async -> TabSpecOutcome {
        let name = body["name"] as? String
        if let name, name.count > PartitionValidator.maxNameLength {
            return .failed(errorResponse(
                code: "INVALID_PARAMS",
                message: "name must be at most \(PartitionValidator.maxNameLength) characters"
            ))
        }

        var spec = TabSpec(engine: targetEngine, name: name)
        if let flag = body["persistent"], CFGetTypeID(flag as CFTypeRef) != CFBooleanGetTypeID() {
            return .failed(errorResponse(code: "INVALID_PARAMS", message: "persistent must be a boolean"))
        }
        let requestedPersistent = body["persistent"] as? Bool
        guard let partition = body["partition"] as? String else {
            if body["partition"] != nil {
                return .failed(errorResponse(code: "INVALID_PARTITION", message: "partition must be a string"))
            }
            guard requestedPersistent != false else {
                return .failed(errorResponse(
                    code: "INVALID_PARAMS",
                    message: "persistent: false is only meaningful alongside a partition"
                ))
            }
            return .resolved(spec)
        }

        do {
            if targetEngine == .chromium {
                #if !KELPIE_WEBKIT_ONLY
                let resolved = try await PartitionRegistry.shared.resolveChromium(id: partition, persistent: requestedPersistent)
                spec.partition = resolved.id
                spec.persistent = resolved.persistent
                return .resolved(spec)
                #else
                return .failed(errorResponse(code: "ENGINE_UNAVAILABLE", message: "This build does not include the chromium engine"))
                #endif
            }
            let resolved = try PartitionRegistry.shared.resolve(id: partition, persistent: requestedPersistent)
            spec.partition = resolved.id
            spec.persistent = resolved.persistent
            spec.dataStore = resolved.dataStore
            return .resolved(spec)
        } catch let failure as PartitionRegistry.ResolveFailure {
            return .failed(Self.partitionResolveError(failure, id: partition))
        } catch {
            return .failed(errorResponse(code: "INVALID_PARTITION", message: error.localizedDescription))
        }
    }

    @MainActor
    private func resolveHostEntry(for requestedWindowId: String?) -> WindowRegistry.Entry? {
        guard let requestedWindowId else { return WindowRegistry.shared.defaultHostEntry() }
        guard let explicit = WindowRegistry.shared.entry(for: requestedWindowId) else { return nil }
        return explicit.isPopupWindow ? (WindowRegistry.shared.hostEntry(for: explicit) ?? explicit) : explicit
    }

    @MainActor
    func newTab(_ body: [String: Any]) async -> [String: Any] {
        if let switching = tabMutationBlocked() { return switching }
        let requestedWindowId = HandlerContext.windowId(from: body)
        guard let entry = resolveHostEntry(for: requestedWindowId),
              let callbacks = entry.callbacks else {
            return errorResponse(
                code: requestedWindowId == nil ? "NO_TAB_STORE" : "WINDOW_NOT_FOUND",
                message: requestedWindowId == nil
                    ? "Tab store not initialised"
                    : "No window with id \"\(requestedWindowId ?? "")\""
            )
        }
        let targetEngine: RendererState.Engine
        if let rawEngine = body["engine"] {
            guard let engineStr = rawEngine as? String,
                  let parsed = RendererState.Engine(rawValue: engineStr) else {
                return errorResponse(code: "INVALID_PARAM", message: "engine must be webkit or chromium")
            }
            guard RendererState.Engine.allCases.contains(parsed) else {
                return errorResponse(code: "ENGINE_UNAVAILABLE", message: "This build does not include the requested engine")
            }
            targetEngine = parsed
        } else {
            targetEngine = entry.tabStore.engine
        }
        var spec: TabSpec
        switch await tabSpec(from: body, targetEngine: targetEngine) {
        case .resolved(let value): spec = value
        case .failed(let error): return error
        }
        if spec.partition == nil { await context.defaultCookies.prepareForTab(targetEngine) }
        spec.selectOnCreate = ConnectBrowser.selectNewTab
        guard !entry.tabStore.isClosed, WindowRegistry.shared.entry(for: entry.id) === entry else {
            if let id = spec.partition { PartitionRegistry.shared.releaseIfUnused(id: id) }
            return errorResponse(code: "WINDOW_NOT_FOUND", message: "Window closed while preparing the tab.")
        }
        let tab = callbacks.onNewTab(spec)
        let ownerStore = entry.tabStore.tabs.contains(where: { $0 === tab })
            ? entry.tabStore
            : (entry.tabStore.tabHost ?? entry.tabStore)
        #if !KELPIE_WEBKIT_ONLY
        if let id = spec.partition {
            do {
                try await PartitionRegistry.shared.sharePartitionCookies(id: id, opening: targetEngine)
            } catch {
                if ownerStore === entry.tabStore {
                    callbacks.onCloseTab(tab.id)
                } else {
                    ownerStore.closeTab(id: tab.id)
                }
                return errorResponse(code: "PARTITION_IN_USE", message: "Could not read the isolated session.")
            }
        }
        #endif
        guard ownerStore.tabs.contains(where: { $0 === tab }) else {
            return errorResponse(code: "TAB_NOT_FOUND", message: "Tab closed while preparing its session.")
        }
        loadNewTab(tab, urlString: body["url"] as? String, in: ownerStore)
        return successResponse([
            "tabId": tab.id.uuidString,
            "tab": tabInfoPayload(for: tab, activeID: ownerStore.activeTabID, windowId: entry.id),
            "tabCount": ownerStore.tabs.count,
            "windowId": entry.id
        ])
    }

    @MainActor
    private func loadNewTab(_ tab: Tab, urlString: String?, in store: TabStore) {
        if let urlString,
           let url = URL(string: urlString) {
            // Clear the Start Page overlay so the loaded page is visible —
            // without this the renderer stays hidden behind the blank Start
            // Page even though the navigation succeeds (matches `onWillLoad`).
            tab.isStartPage = false
            let target = store.renderer(for: tab)
            tab.currentURL = url.absoluteString
            target?.load(url: url)
        } else if tab.engine == .chromium {
            // Eagerly attach a background Chromium tab so subsequent tabId
            // commands (navigate, evaluate, snapshot) run immediately without
            // needing to select the tab.
            _ = store.renderer(for: tab)
        }
    }

    @MainActor
    func switchTab(_ body: [String: Any]) async -> [String: Any] {
        if let switching = tabMutationBlocked() { return switching }
        guard let tabIdStr = body["tabId"] as? String,
              let tabId = UUID(uuidString: tabIdStr) else {
            return errorResponse(code: "MISSING_PARAM", message: "tabId (UUID string) required")
        }
        let requestedWindowId = HandlerContext.windowId(from: body)
        guard let entry = WindowRegistry.shared.resolveEntry(windowId: requestedWindowId, tabId: tabIdStr),
              let callbacks = entry.callbacks else {
            return errorResponse(
                code: requestedWindowId == nil ? "TAB_NOT_FOUND" : "WINDOW_NOT_FOUND",
                message: requestedWindowId == nil
                    ? "No tab with id \(tabIdStr)"
                    : "No window with id \"\(requestedWindowId ?? "")\""
            )
        }
        guard entry.tabStore.tabs.contains(where: { $0.id == tabId }) else {
            return errorResponse(code: "TAB_NOT_FOUND", message: "No tab with id \(tabIdStr)")
        }
        callbacks.onSwitchTab(tabId)
        guard let tab = entry.tabStore.activeTab else {
            return errorResponse(code: "SWITCH_FAILED", message: "Tab switch failed")
        }
        return successResponse([
            "tab": tabInfoPayload(for: tab, activeID: entry.tabStore.activeTabID, windowId: entry.id),
            "windowId": entry.id
        ])
    }

    @MainActor
    func closeTab(_ body: [String: Any]) async -> [String: Any] {
        if let switching = tabMutationBlocked() { return switching }
        guard let tabIdStr = body["tabId"] as? String,
              let tabId = UUID(uuidString: tabIdStr) else {
            return errorResponse(code: "MISSING_PARAM", message: "tabId (UUID string) required")
        }
        let requestedWindowId = HandlerContext.windowId(from: body)
        guard let entry = WindowRegistry.shared.resolveEntry(windowId: requestedWindowId, tabId: tabIdStr),
              let callbacks = entry.callbacks else {
            return errorResponse(
                code: requestedWindowId == nil ? "TAB_NOT_FOUND" : "WINDOW_NOT_FOUND",
                message: requestedWindowId == nil
                    ? "No tab with id \(tabIdStr)"
                    : "No window with id \"\(requestedWindowId ?? "")\""
            )
        }
        guard entry.tabStore.tabs.contains(where: { $0.id == tabId }) else {
            return errorResponse(code: "TAB_NOT_FOUND", message: "No tab with id \(tabIdStr)")
        }
        callbacks.onCloseTab(tabId)
        return successResponse([
            "closed": tabIdStr,
            "tabCount": entry.tabStore.tabs.count,
            "windowId": entry.id
        ])
    }

    @MainActor
    private func tabMutationBlocked() -> [String: Any]? {
        guard context.rendererSwitchInProgress?() == true else { return nil }
        return errorResponse(code: "ENGINE_SWITCH_IN_PROGRESS", message: "Wait for the engine switch to complete.")
    }
}
