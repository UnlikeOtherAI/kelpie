import SwiftUI

/// Reference-style navigation row with page and developer controls.
struct URLBarView: View {
    @ObservedObject var appearance: BrowserChromeAppearance
    @ObservedObject var browserState: BrowserState
    let progressTabID: UUID?
    let activeTabEngine: RendererState.Engine
    @ObservedObject var rendererState: RendererState
    @ObservedObject var viewportState: ViewportState
    @ObservedObject var aiState: AIState
    let isAIPanelOpen: Bool
    let onNavigate: (String) -> Void
    let onBack: () -> Void
    let onForward: () -> Void
    let onReload: () -> Void
    let onHome: () -> Void
    let isStartPage: Bool
    let onAIToggle: () -> Void
    let onSnapshot3D: () -> Void
    let is3DActive: Bool
    let inspectorMode: String
    let onSetInspectorMode: (String) -> Void
    let onInspectorZoomIn: () -> Void
    let onInspectorZoomOut: () -> Void
    let onInspectorReset: () -> Void
    let onSwitchRenderer: (RendererState.Engine) -> Void
    let onBookmarks: () -> Void
    let onAddBookmark: () -> Void
    let onNetworkInspector: () -> Void
    let onSettings: () -> Void
    @Binding var addressFocusRequested: Bool

    @ObservedObject var bookmarkStore = BookmarkStore.shared
    @AppStorage("enable3DInspector", store: KelpieStorage.defaults)
    private var is3DInspectorEnabled = FeatureFlags.is3DInspectorEnabled
    @State var showTools = false
    @State private var showHistory = false
    @ObservedObject private var downloads = DownloadStore.shared
    @State private var showDownloads = false
    @State private var urlText = ""
    @State private var isAddressFieldFocused = false

    var pageURL: URL? {
        guard !isStartPage, let url = URL(string: browserState.currentURL),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    private var isSecurePage: Bool { pageURL?.scheme?.lowercased() == "https" }
    private var isBookmarked: Bool { bookmarkStore.bookmarks.contains { $0.url == pageURL?.absoluteString } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                AppKitToolbarButton(
                    systemName: "arrow.left",
                    accessibilityID: "browser.nav.back",
                    accessibilityLabel: "Back",
                    isEnabled: browserState.canGoBack,
                    tintColor: appearance.palette.foreground.color,
                    action: onBack
                )
                AppKitToolbarButton(
                    systemName: "arrow.right",
                    accessibilityID: "browser.nav.forward",
                    accessibilityLabel: "Forward",
                    isEnabled: browserState.canGoForward,
                    tintColor: appearance.palette.foreground.color,
                    action: onForward
                )
                AppKitToolbarButton(
                    systemName: "arrow.clockwise",
                    accessibilityID: "browser.nav.reload",
                    accessibilityLabel: "Reload",
                    tintColor: appearance.palette.foreground.color,
                    action: onReload
                )
                AppKitToolbarButton(
                    systemName: "house",
                    accessibilityID: "browser.nav.home",
                    accessibilityLabel: "Home",
                    tintColor: appearance.palette.foreground.color,
                    action: onHome
                )
                addressField.layoutPriority(1)
                if downloads.hasDownloads {
                    AppKitToolbarButton(
                        systemName: "arrow.down.circle",
                        accessibilityID: "browser.action.downloads",
                        accessibilityLabel: "Downloads",
                        isSelected: showDownloads,
                        tintColor: appearance.palette.foreground.color,
                        action: { showDownloads.toggle() }
                    )
                    .popover(isPresented: $showDownloads) {
                        DownloadsPopup().frame(width: 330, height: 240)
                    }
                }
                AppKitToolbarButton(
                    systemName: "clock",
                    accessibilityID: "browser.action.history",
                    accessibilityLabel: "History",
                    isSelected: showHistory,
                    tintColor: appearance.palette.foreground.color,
                    action: { showTools = false; showHistory.toggle() }
                )
                .popover(isPresented: $showHistory, arrowEdge: .bottom) {
                    HistoryView(onNavigate: onNavigate)
                }
                AccountButton(tintColor: appearance.palette.foreground.color)
                if is3DInspectorEnabled || is3DActive {
                    AppKitToolbarButton(
                        systemName: is3DActive ? "cube.fill" : "cube.transparent",
                        accessibilityID: "browser.action.snapshot3d",
                        accessibilityLabel: "3D inspector",
                        isEnabled: activeTabEngine == .webkit && !rendererState.isSwitching,
                        isSelected: is3DActive,
                        accessibilityValue: is3DActive ? "On" : "Off",
                        tintColor: appearance.palette.foreground.color,
                        action: onSnapshot3D
                    )
                }
                if RendererState.Engine.allCases.count > 1 {
                    rendererSwitch
                }
                AppKitToolbarButton(
                    systemName: "ellipsis.vertical",
                    accessibilityID: "browser.action.more",
                    accessibilityLabel: "More browser controls",
                    isSelected: showTools,
                    tintColor: appearance.palette.foreground.color
                ) {
                    showHistory = false
                    showTools.toggle()
                }
                .popover(isPresented: $showTools, arrowEdge: .bottom) { toolsPopup }
            }
            .padding(.horizontal, 12)
            .frame(height: BrowserChromeLayout.navigationHeight)
            if !bookmarkStore.nodes.isEmpty {
                FavouritesBarView(appearance: appearance, onNavigate: onNavigate, onEdit: onBookmarks)
                    .frame(height: BrowserChromeLayout.favouritesHeight)
            }
        }
        .background(BrowserGlassBackground(appearance: appearance))
        .overlay(alignment: .bottom) { Color(nsColor: appearance.palette.foreground.color).opacity(0.1).frame(height: 1) }
        .onAppear { syncAddress() }
        .onChange(of: browserState.currentURL) { _, _ in if !isAddressFieldFocused || urlText.isEmpty { syncAddress() } }
        .onChange(of: isStartPage) { _, _ in syncAddress() }
        .onChange(of: addressFocusRequested) { _, requested in if requested { syncAddress() } }
    }

    private func syncAddress() { urlText = isStartPage ? "" : browserState.currentURL }

    private var toolsPopup: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Browser controls").font(.headline)
                if let site = MacMicrophonePermission.origin(for: pageURL) {
                    let allowed = MacMicrophonePermission.isAllowed(site)
                    popupAction(
                        allowed ? "Remove microphone permission" : "Allow microphone on this site",
                        icon: "mic",
                        id: "microphone"
                    ) {
                        MacMicrophonePermission.setAllowed(!allowed, for: site)
                        if allowed { onReload() }
                    }
                }
                popupAction("Add bookmark", icon: "star", id: "add-bookmark", enabled: pageURL != nil && !isBookmarked, action: onAddBookmark)
                popupAction("Bookmarks", icon: "bookmark", id: "bookmarks", action: onBookmarks)
                popupAction("Network inspector", icon: "antenna.radiowaves.left.and.right", id: "network", action: onNetworkInspector)
                popupAction("Settings", icon: "gearshape", id: "settings", action: onSettings)
                if aiState.isAvailable {
                    popupAction(isAIPanelOpen ? "Hide AI assistant" : "AI assistant", icon: "sparkles", id: "ai", action: onAIToggle)
                }
                Divider()
                Text("Viewport · \(viewportState.resolutionLabel)").font(.subheadline).foregroundStyle(.secondary)
                selectorsRow
            }
            .padding(18)
        }
        .frame(width: 320, height: 420)
    }

    private func popupAction(_ title: String, icon: String, id: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).frame(width: 20)
            Text(title)
            Spacer()
        }
        .frame(height: 28)
        .contentShape(Rectangle())
        .overlay(AppKitInvisibleButton(
                    accessibilityID: "browser.action.\(id)",
                    accessibilityLabel: title,
                    isEnabled: enabled) {
            showTools = false
            action(
                )
        })
        .opacity(enabled ? 1 : 0.4)
    }

    @ViewBuilder
    private var addressField: some View {
        HStack(spacing: 6) {
            Image(systemName: isSecurePage ? "lock.fill" : "globe")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(isSecurePage ? Color.green : Color(nsColor: appearance.palette.foreground.color.withAlphaComponent(0.7)))

            ZStack(alignment: .leading) {
                if let suffix = inlineCompletionSuffix {
                    HStack(spacing: 0) {
                        Text(verbatim: urlText)
                            .hidden()
                        Text(verbatim: suffix)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 14))
                    .lineLimit(1)
                    .allowsHitTesting(false)
                }

                AddressField(
                    text: $urlText,
                    isFocused: $isAddressFieldFocused,
                    focusRequested: $addressFocusRequested,
                    color: appearance.palette.foreground.color,
                    onSubmit: navigate
                )
                .frame(height: 18)
            }
            AppKitToolbarButton(
                    systemName: isBookmarked ? "star.fill" : "star",
                    accessibilityID: "browser.action.bookmark-current",
                    accessibilityLabel: isBookmarked ? "Page bookmarked" : "Bookmark this page",
                    isEnabled: pageURL != nil && !isBookmarked,
                    tintColor: appearance.palette.foreground.color,
                    action: onAddBookmark
                )
            PageShareButton(url: pageURL, tintColor: appearance.palette.foreground.color)
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: appearance.palette.field.color))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(BrowserChromeStyle.separator, lineWidth: 0.5)
        )
        .overlay {
            AddressLoadIndicator(isLoading: browserState.isLoading, progress: browserState.progress)
                .id(progressTabID)
        }
    }

    private func navigate() {
        guard let url = AddressInput.resolve(resolvedNavigationText()) else { return }
        isAddressFieldFocused = false
        onNavigate(url)
    }

    private var inlineCompletionSuffix: String? {
        let trimmedInput = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isAddressFieldFocused,
              let display = inlineCompletionDisplay(for: trimmedInput),
              display.count > trimmedInput.count
        else {
            return nil
        }
        return String(display.dropFirst(trimmedInput.count))
    }

    private func resolvedNavigationText() -> String {
        let trimmedInput = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else { return trimmedInput }
        return HistoryStore.shared.bestURLCompletion(for: trimmedInput) ?? trimmedInput
    }

    private func inlineCompletionDisplay(for input: String) -> String? {
        guard !input.isEmpty,
              let fullCompletion = HistoryStore.shared.bestURLCompletion(for: input)
        else {
            return nil
        }

        return completionDisplayCandidates(for: fullCompletion, input: input)
            .first { candidate in
                candidate.count > input.count &&
                    candidate.lowercased().hasPrefix(input.lowercased())
            }
    }

    private func completionDisplayCandidates(for fullCompletion: String, input: String) -> [String] {
        if startsWithScheme(input) {
            return [fullCompletion]
        }

        let withoutScheme = stripScheme(from: fullCompletion)
        let withoutWww = stripLeadingWww(from: withoutScheme)
        return [withoutWww, withoutScheme, fullCompletion].reduce(into: [String]()) { result, candidate in
            guard !result.contains(candidate) else { return }
            result.append(candidate)
        }
    }

    private func startsWithScheme(_ value: String) -> Bool {
        let lowered = value.lowercased()
        return lowered.hasPrefix("http://") || lowered.hasPrefix("https://")
    }

    private func stripScheme(from value: String) -> String {
        guard let range = value.range(of: "://") else { return value }
        return String(value[range.upperBound...])
    }

    private func stripLeadingWww(from value: String) -> String {
        value.lowercased().hasPrefix("www.") ? String(value.dropFirst(4)) : value
    }
}
