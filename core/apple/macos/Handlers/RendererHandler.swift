import Foundation

/// Handles set-renderer and get-renderer endpoints.
/// Triggers cookie migration and engine swap (per-tab when `tabId` is supplied,
/// or window-wide when omitted).
struct RendererHandler {
    let context: HandlerContext
    let rendererState: RendererState
    let onSwitch: (RendererState.Engine) async -> Void
    var onSwitchTab: ((Tab, TabStore, RendererState.Engine) async -> Void)?

    func register(on router: Router) {
        router.register("set-renderer") { body in await setRenderer(body) }
        router.register("get-renderer") { _ in await getRenderer() }
    }

    @MainActor
    private func setRenderer(_ body: [String: Any]) async -> [String: Any] {
        guard let engineStr = body["engine"] as? String else {
            return errorResponse(code: "MISSING_PARAM", message: "engine is required (webkit|chromium)")
        }
        guard let engine = RendererState.Engine(rawValue: engineStr) else {
            return errorResponse(code: "INVALID_PARAM", message: "engine must be webkit or chromium")
        }
        guard RendererState.Engine.allCases.contains(engine) else {
            return errorResponse(code: "ENGINE_UNAVAILABLE", message: "This build does not include the requested engine")
        }
        guard !rendererState.isSwitching else {
            return errorResponse(code: "ENGINE_SWITCH_IN_PROGRESS", message: "Wait for the engine switch to complete.")
        }

        if let tabIdStr = HandlerContext.tabId(from: body) {
            let requestedWindowId = HandlerContext.windowId(from: body)
            guard let uuid = UUID(uuidString: tabIdStr),
                  let entry = WindowRegistry.shared.resolveEntry(windowId: requestedWindowId, tabId: tabIdStr),
                  let tab = entry.tabStore.tabs.first(where: { $0.id == uuid }) else {
                return errorResponse(code: "TAB_NOT_FOUND", message: "No tab with id \"\(tabIdStr)\"")
            }
            if tab.isPopup {
                return errorResponse(code: "UNSUPPORTED", message: "Cannot switch renderer engine on a pop-up window.")
            }
            if tab.engine == engine {
                return successResponse(["engine": engine.rawValue, "tabId": tab.id.uuidString, "changed": false])
            }
            if let onSwitchTab {
                await onSwitchTab(tab, entry.tabStore, engine)
            } else {
                entry.tabStore.setEngine(engine, for: tab)
            }
            guard tab.engine == engine else {
                return errorResponse(code: "ENGINE_UNAVAILABLE", message: "The requested engine could not start.")
            }
            return successResponse(["engine": engine.rawValue, "tabId": tab.id.uuidString, "changed": true])
        }

        let hasTabsOnOtherEngine = WindowRegistry.shared.allEntriesIncludingDetached()
            .contains { entry in !entry.isPopupWindow && entry.tabStore.tabs.contains { $0.engine != engine } }
        if engine == rendererState.activeEngine && !hasTabsOnOtherEngine {
            return successResponse(["engine": engine.rawValue, "changed": false])
        }

        await onSwitch(engine)
        guard rendererState.activeEngine == engine,
              !WindowRegistry.shared.allEntriesIncludingDetached()
                  .contains(where: { !$0.isPopupWindow && $0.tabStore.tabs.contains { $0.engine != engine } }) else {
            return errorResponse(code: "ENGINE_UNAVAILABLE", message: "The requested engine could not start.")
        }

        return successResponse(["engine": engine.rawValue, "changed": true])
    }

    @MainActor
    private func getRenderer() async -> [String: Any] {
        successResponse([
            "engine": rendererState.activeEngine.rawValue,
            "available": RendererState.Engine.allCases.map(\.rawValue)
        ])
    }
}
