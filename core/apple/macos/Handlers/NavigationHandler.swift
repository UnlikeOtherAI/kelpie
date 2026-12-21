import Foundation

/// Handles navigate, back, forward, reload, getCurrentUrl.
struct NavigationHandler {
    let context: HandlerContext

    func register(on router: Router) {
        router.register("navigate") { body in await navigate(body) }
        router.register("back") { body in await back(body) }
        router.register("forward") { body in await forward(body) }
        router.register("reload") { body in await reload(body) }
        router.register("get-current-url") { body in await getCurrentUrl(body) }
        router.register("set-home") { body in setHome(body) }
        router.register("get-home") { _ in getHome() }
    }

    @MainActor
    private func navigate(_ body: [String: Any]) async -> [String: Any] {
        let tabId = HandlerContext.tabId(from: body)
        let windowId = HandlerContext.windowId(from: body)
        guard let urlString = body["url"] as? String,
              let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return errorResponse(code: "INVALID_URL", message: "Missing or invalid URL")
        }
        do {
            let renderer = try context.resolveRenderer(windowId: windowId, tabId: tabId, restoreIfDormant: false)
            let start = CFAbsoluteTimeGetCurrent()
            // Drive the SAME renderer reads resolve to, so navigate works even
            // when no window has rendered to wire context.renderer to the active
            // tab — i.e. headless / background, the MCP-controlled mode (#78).
            // Start from a clean slate so a prior failure can't be misread as
            // this navigation's result (`load(url:)` also clears it, but reset
            // here too for an explicit, race-free start — mirrors iOS/Android).
            (renderer as? WKWebViewRenderer)?.clearNavigationError()
            #if !KELPIE_WEBKIT_ONLY
            (renderer as? CEFRenderer)?.clearNavigationError()
            #endif
            context.prepareForNavigation(windowId: windowId, tabId: tabId)
            renderer.load(url: url)

            // Wait for the load to finish, bailing early on a captured failure.
            // Real load-failure capture (WebKit path): the WKNavigationDelegate
            // records DNS failures / connection-refused / interrupted loads onto
            // the renderer. Unlike the async-KVO URL read, the didFail event is
            // reliable and has no false-positive problem (benign cancelled /
            // frame-interrupted codes are filtered at capture), so report it
            // directly the moment it appears — this avoids a false success that
            // would otherwise fall through reading the previous page's URL.
            let timeout = (body["timeout"] as? Int) ?? 10000
            let iterations = max(timeout / 100, 1)
            var didFinish = false
            for _ in 0..<iterations {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if let warning = renderer.certificateWarning {
                    return CertificateTrustEvaluator.warningErrorResponse(warning)
                }
                if let navError = context.navigationError(windowId: windowId, tabId: tabId) {
                    return errorResponse(code: "NAVIGATION_ERROR", message: navError)
                }
                if !renderer.isLoading {
                    didFinish = true
                    break
                }
            }
            if let warning = renderer.certificateWarning {
                return CertificateTrustEvaluator.warningErrorResponse(warning)
            }

            let loadTime = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
            let snapshot = try await navigationSnapshot(renderer, fallbackURL: urlString)
            let finalURL = snapshot.url
            // Honest failure (Chromium only): after a real load CEF reports the
            // live document URL, so a renderer still on about:blank / no URL here
            // means the page never loaded — report it instead of a false success
            // that leaves callers reading a blank document (#78/#79). WebKit
            // updates currentURL asynchronously (KVO), so a blank check there
            // would false-positive on fast or redirecting loads; keep WebKit's
            // lenient fallback to the requested URL.
            if renderer.engineName == "chromium", finalURL.isEmpty || finalURL == "about:blank" {
                return errorResponse(
                    code: "NAVIGATION_ERROR",
                    message: "Navigation to \(urlString) did not load — the active renderer is still blank."
                )
            }
            if !didFinish {
                return errorResponse(
                    code: "TIMEOUT",
                    message: "Navigation did not complete within \(timeout)ms"
                )
            }
            return successResponse([
                "url": finalURL.isEmpty ? urlString : finalURL,
                "title": snapshot.title,
                "loadTime": loadTime
            ])
        } catch {
            if let tabError = tabErrorResponse(from: error) { return tabError }
            return errorResponse(code: "NO_WEBVIEW", message: error.localizedDescription)
        }
    }

    @MainActor
    private func back(_ body: [String: Any]) async -> [String: Any] {
        let tabId = HandlerContext.tabId(from: body)
        do {
            let renderer = try context.resolveRenderer(tabId: tabId)
            if tabId == nil {
                context.goBack()
            } else {
                renderer.goBack()
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            let snapshot = try await navigationSnapshot(renderer)
            return successResponse(["url": snapshot.url, "title": snapshot.title])
        } catch {
            if let tabError = tabErrorResponse(from: error) { return tabError }
            return errorResponse(code: "NO_WEBVIEW", message: error.localizedDescription)
        }
    }

    @MainActor
    private func forward(_ body: [String: Any]) async -> [String: Any] {
        let tabId = HandlerContext.tabId(from: body)
        do {
            let renderer = try context.resolveRenderer(tabId: tabId)
            if tabId == nil {
                context.goForward()
            } else {
                renderer.goForward()
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            let snapshot = try await navigationSnapshot(renderer)
            return successResponse(["url": snapshot.url, "title": snapshot.title])
        } catch {
            if let tabError = tabErrorResponse(from: error) { return tabError }
            return errorResponse(code: "NO_WEBVIEW", message: error.localizedDescription)
        }
    }

    @MainActor
    private func reload(_ body: [String: Any]) async -> [String: Any] {
        let tabId = HandlerContext.tabId(from: body)
        do {
            let renderer = try context.resolveRenderer(tabId: tabId)
            let start = CFAbsoluteTimeGetCurrent()
            if tabId == nil {
                context.reloadPage()
            } else {
                renderer.reload()
            }
            for _ in 0..<100 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if !renderer.isLoading { break }
            }
            let loadTime = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
            let snapshot = try await navigationSnapshot(renderer)
            return successResponse([
                "url": snapshot.url,
                "title": snapshot.title,
                "loadTime": loadTime
            ])
        } catch {
            if let tabError = tabErrorResponse(from: error) { return tabError }
            return errorResponse(code: "NO_WEBVIEW", message: error.localizedDescription)
        }
    }

    @MainActor
    private func navigationSnapshot(_ renderer: any RendererEngine, fallbackURL: String? = nil) async throws -> NavigationPageSnapshot {
        try await context.waitForNavigationRead()
        let result = await NavigationPageSnapshot.read(from: renderer, fallbackURL: fallbackURL)
        try await context.waitForNavigationRead()
        return result
    }

    @MainActor
    private func getCurrentUrl(_ body: [String: Any]) async -> [String: Any] {
        let tabId = HandlerContext.tabId(from: body)
        let windowId = HandlerContext.windowId(from: body)
        // Prefer the active tab's own stored state — context.renderer may lag
        // behind tab switches, returning a stale inactive tab's URL (issue #17).
        // This tab-store shortcut is WebKit-only: in Chromium (CEF) mode the
        // tab store holds a hidden about:blank WKWebViewRenderer, so reading it
        // would report "Start Page" while CEF is on a real page (#78). CEF falls
        // through to the live renderer via resolveRenderer below.
        if tabId == nil,
           let store = context.tabStore(windowId: windowId, tabId: nil),
           store.tabs.count == 1,
           let tab = store.activeTab,
           tab.engine == .webkit || (!tab.isStartPage && !tab.currentURL.isEmpty) {
            return ["url": tab.currentURL, "title": tab.title]
        }
        do {
            let renderer = try await context.resolveReadyRenderer(windowId: windowId, tabId: tabId)
            return ["url": renderer.currentURL?.absoluteString ?? "", "title": renderer.currentTitle]
        } catch {
            if let tabError = tabErrorResponse(from: error) { return tabError }
            return errorResponse(code: "NO_WEBVIEW", message: error.localizedDescription)
        }
    }

    private func setHome(_ body: [String: Any]) -> [String: Any] {
        guard let url = body["url"] as? String, !url.isEmpty else {
            return errorResponse(code: "MISSING_PARAM", message: "url is required")
        }
        KelpieStorage.defaults.set(url, forKey: "homeURL")
        return successResponse(["url": url])
    }

    private func getHome() -> [String: Any] {
        let url = KelpieStorage.defaults.string(forKey: "homeURL") ?? defaultHomeURL
        return successResponse(["url": url])
    }
}
