import Foundation
import Combine
import WebKit

/// Default home page — Kelpie GitHub Pages site.
let defaultHomeURL = "https://unlikeotherai.github.io/kelpie"

enum WebViewDefaults {
    @MainActor static var sharedWebsiteDataStore: WKWebsiteDataStore { KelpieWebsiteData.store }
}

/// Observable state shared between the browser UI and WebView coordinator.
final class BrowserState: ObservableObject {
    @Published var currentURL: String = KelpieStorage.defaults.string(forKey: "homeURL") ?? defaultHomeURL
    @Published var isStartPage: Bool = !KelpieStorage.defaults.bool(forKey: "hideWelcomeCard")
    @Published var pageTitle: String = ""
    @Published var isLoading: Bool = false
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var progress: Double = 0.0
    @Published var consoleMessages: [ConsoleMessage] = []
    @Published var webView: WKWebView?

    struct ConsoleMessage: Identifiable {
        let id = UUID()
        let level: String
        let text: String
        let timestamp: Date
    }
}
