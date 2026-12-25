import WebKit

/// Geometry of the scrollable page, measured in CSS pixels, used to plan a
/// full-page scroll-and-stitch capture.
private struct FullPageGeometry {
    let pageWidth: Double
    let pageHeight: Double
    let viewportWidth: Double
    let viewportHeight: Double
    let originalScrollX: Double
    let originalScrollY: Double
}

/// Result of a full-page capture: the stitched image plus the CSS-pixel height
/// it vertically spans, used to make the response metadata's `imageScaleY`
/// internally consistent for full-page coordinate mapping.
struct FullPageCapture {
    let image: UIImage
    let contentHeightCss: Int
    let truncated: Bool
}

/// Rewrites a viewport-based screenshot payload so its `imageScaleY`,
/// `contentHeight`, and `truncated` describe the full captured document.
func applyFullPageMetadata(to payload: inout [String: Any], contentHeightCss: Int, truncated: Bool = false) {
    guard contentHeightCss > 0, let imageHeight = payload["height"] as? Int else { return }
    payload["contentHeight"] = contentHeightCss
    payload["imageScaleY"] = Double(imageHeight) / Double(contentHeightCss)
    payload["truncated"] = truncated
}

/// Handles screenshot (viewport and full-page).
struct ScreenshotHandler {
    static let maxFullPageCssHeight: Double = 16_384
    /// Cap full-page backing canvas to 24 MP (~96 MB RGBA) so tall Retina pages
    /// never trigger iOS Jetsam termination.
    static let maxFullPagePixels: Double = 24_000_000

    let context: HandlerContext

    func register(on router: Router) {
        router.register("screenshot") { body in await screenshot(body) }
    }

    @MainActor
    private func screenshot(_ body: [String: Any]) async -> [String: Any] {
        guard let webView = context.webView else {
            return errorResponse(code: "NO_WEBVIEW", message: "No WebView")
        }

        let fullPage = body["fullPage"] as? Bool ?? false
        let format = body["format"] as? String ?? "png"
        guard let resolution = ScreenshotResolution.parse(body["resolution"]) else {
            return errorResponse(code: "INVALID_PARAMS", message: "resolution must be 'native' or 'viewport'")
        }

        do {
            let image: UIImage
            var fullPageCapture: FullPageCapture?
            let directViewportScale = resolution == .viewport && webView.bounds.width > 0
            if fullPage {
                let capture = try await captureFullPage(webView: webView, resolution: resolution)
                image = capture.image
                fullPageCapture = capture
            } else {
                image = try await captureViewport(webView: webView, resolution: resolution)
            }
            let quality = ((body["quality"] as? NSNumber)?.doubleValue ?? 80) / 100.0
            var payload = try await context.screenshotPayload(
                from: image,
                format: format,
                quality: quality,
                resolution: resolution,
                alreadyAtTargetResolution: directViewportScale
            )
            // For a full-page capture the image spans the whole document, so the
            // shared viewport-based `imageScaleY`/`contentHeight` are meaningless.
            // Rewrite them against the full captured CSS content height so a
            // consumer can map full-page image pixels back to CSS coordinates.
            if let capture = fullPageCapture {
                applyFullPageMetadata(to: &payload, contentHeightCss: capture.contentHeightCss, truncated: capture.truncated)
            }
            return successResponse(payload)
        } catch {
            return errorResponse(code: "SCREENSHOT_FAILED", message: error.localizedDescription)
        }
    }

    /// Captures the visible viewport via WebKit's clip-to-bounds snapshot.
    /// When `resolution == .viewport`, requests 1x CSS pixel dimensions directly
    /// from WebKit to avoid 4x-9x Retina allocation before downscaling.
    @MainActor
    func captureViewport(webView: WKWebView, resolution: ScreenshotResolution = .native) async throws -> UIImage {
        let config = WKSnapshotConfiguration()
        config.rect = webView.bounds
        if resolution == .viewport, webView.bounds.width > 0 {
            let displayScale = max(webView.window?.screen.scale ?? UIScreen.main.scale, 1.0)
            config.snapshotWidth = NSNumber(value: Double(webView.bounds.width) / Double(displayScale))
        }
        return try await webView.takeSnapshot(configuration: config)
    }

    // MARK: - Full-page capture

    /// Captures the entire scrollable page by scrolling viewport-by-viewport and
    /// stitching each snapshot into one bounded image.
    @MainActor
    func captureFullPage(webView: WKWebView, resolution: ScreenshotResolution = .native) async throws -> FullPageCapture {
        let rawGeometry = try await measureGeometry()
        defer {
            Task { @MainActor in
                _ = try? await context.evaluateJS(
                    "window.scrollTo(\(rawGeometry.originalScrollX), \(rawGeometry.originalScrollY))"
                )
            }
        }

        // A single viewport already covers the page — no stitching needed.
        if rawGeometry.pageHeight <= rawGeometry.viewportHeight + 1,
           rawGeometry.pageWidth <= rawGeometry.viewportWidth + 1 {
            let image = try await captureViewport(webView: webView, resolution: resolution)
            return FullPageCapture(
                image: image,
                contentHeightCss: Int(rawGeometry.viewportHeight.rounded()),
                truncated: false
            )
        }

        let displayScale = resolution == .viewport ? 1.0 : max(Double(webView.window?.screen.scale ?? UIScreen.main.scale), 1.0)
        let pixelWidth = max(rawGeometry.pageWidth * displayScale, 1.0)
        let pixelCappedCssHeight = max(rawGeometry.viewportHeight, floor(Self.maxFullPagePixels / (pixelWidth * displayScale)))
        let maxHeight = min(Self.maxFullPageCssHeight, pixelCappedCssHeight)
        let truncated = rawGeometry.pageHeight > maxHeight + 1
        let geometry = FullPageGeometry(
            pageWidth: rawGeometry.pageWidth,
            pageHeight: min(rawGeometry.pageHeight, maxHeight),
            viewportWidth: rawGeometry.viewportWidth,
            viewportHeight: rawGeometry.viewportHeight,
            originalScrollX: rawGeometry.originalScrollX,
            originalScrollY: rawGeometry.originalScrollY
        )

        let tiles = planTiles(for: geometry)
        let image = try await stitch(tiles: tiles, geometry: geometry, webView: webView, resolution: resolution)
        return FullPageCapture(image: image, contentHeightCss: Int(geometry.pageHeight.rounded()), truncated: truncated)
    }

    @MainActor
    private func measureGeometry() async throws -> FullPageGeometry {
        let result = try await context.evaluateJSReturningJSON("""
        (function() {
            var d = document.documentElement;
            var b = document.body;
            return {
                pageWidth: Math.max(d.scrollWidth, b ? b.scrollWidth : 0, window.innerWidth || 0),
                pageHeight: Math.max(d.scrollHeight, b ? b.scrollHeight : 0, window.innerHeight || 0),
                viewportWidth: Math.max(window.innerWidth || 0, 1),
                viewportHeight: Math.max(window.innerHeight || 0, 1),
                scrollX: window.scrollX || 0,
                scrollY: window.scrollY || 0
            };
        })()
        """)
        func double(_ key: String, _ fallback: Double) -> Double {
            (result[key] as? NSNumber)?.doubleValue ?? fallback
        }
        return FullPageGeometry(
            pageWidth: double("pageWidth", 1),
            pageHeight: double("pageHeight", 1),
            viewportWidth: double("viewportWidth", 1),
            viewportHeight: double("viewportHeight", 1),
            originalScrollX: double("scrollX", 0),
            originalScrollY: double("scrollY", 0)
        )
    }

    /// Top-left CSS-pixel origins of each viewport-sized tile covering the page.
    /// The last row/column is clamped so it ends flush with the page edge,
    /// keeping captures aligned even when the page is not an exact multiple of
    /// the viewport.
    private func planTiles(for geometry: FullPageGeometry) -> [CGPoint] {
        let maxX = max(geometry.pageWidth - geometry.viewportWidth, 0)
        let maxY = max(geometry.pageHeight - geometry.viewportHeight, 0)
        var origins: [CGPoint] = []
        var y = 0.0
        while true {
            let clampedY = min(y, maxY)
            var x = 0.0
            while true {
                let clampedX = min(x, maxX)
                origins.append(CGPoint(x: clampedX, y: clampedY))
                if clampedX >= maxX { break }
                x += geometry.viewportWidth
            }
            if clampedY >= maxY { break }
            y += geometry.viewportHeight
        }
        return origins
    }

    @MainActor
    private func stitch(
        tiles: [CGPoint],
        geometry: FullPageGeometry,
        webView: WKWebView,
        resolution: ScreenshotResolution
    ) async throws -> UIImage {
        // Determine the device-pixel scale from the first capture so the stitched
        // canvas matches the renderer's backing resolution.
        try await scroll(to: tiles[0])
        let firstSnapshot = try await captureViewport(webView: webView, resolution: resolution)
        let repWidth = Double(firstSnapshot.cgImage?.width ?? 0)
        let repHeight = Double(firstSnapshot.cgImage?.height ?? 0)
        let scaleX = repWidth > 0 && geometry.viewportWidth > 0 ? repWidth / geometry.viewportWidth : 1
        let scaleY = repHeight > 0 && geometry.viewportHeight > 0 ? repHeight / geometry.viewportHeight : 1
        let canvasWidth = max(Int((geometry.pageWidth * scaleX).rounded()), 1)
        let canvasHeight = max(Int((geometry.pageHeight * scaleY).rounded()), 1)

        guard let ctx = CGContext(
            data: nil,
            width: canvasWidth,
            height: canvasHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw HandlerError.screenshotFailed
        }

        for (index, origin) in tiles.enumerated() {
            let snapshot: UIImage
            if index == 0 {
                snapshot = firstSnapshot
            } else {
                try await scroll(to: origin)
                snapshot = try await captureViewport(webView: webView, resolution: resolution)
            }
            autoreleasepool {
                draw(snapshot, at: origin, scaleX: scaleX, scaleY: scaleY, canvasHeight: canvasHeight, into: ctx)
            }
        }

        guard let composited = ctx.makeImage() else {
            throw HandlerError.screenshotFailed
        }
        return UIImage(cgImage: composited)
    }

    /// Draws one viewport snapshot into the stitched canvas in pixel coordinates.
    /// The snapshot's `CGImage` carries its true backing-pixel extent, so source
    /// and destination are both in pixels — no point/pixel mismatch on Retina.
    /// `CGContext` is bottom-left origin, so the top-down `origin.y` (scaled to
    /// pixels) is flipped against the canvas height.
    @MainActor
    private func draw(
        _ snapshot: UIImage,
        at origin: CGPoint,
        scaleX: Double,
        scaleY: Double,
        canvasHeight: Int,
        into ctx: CGContext
    ) {
        guard let cgImage = snapshot.cgImage else {
            return
        }
        let pixelWidth = Double(cgImage.width)
        let pixelHeight = Double(cgImage.height)
        let destX = origin.x * scaleX
        let destTop = origin.y * scaleY
        let destY = Double(canvasHeight) - destTop - pixelHeight
        ctx.draw(cgImage, in: CGRect(x: destX, y: destY, width: pixelWidth, height: pixelHeight))
    }

    @MainActor
    private func scroll(to origin: CGPoint) async throws {
        _ = try await context.evaluateJS("window.scrollTo(\(origin.x), \(origin.y))")
        // Let the renderer paint the freshly scrolled region before snapshotting.
        try? await Task.sleep(nanoseconds: 120_000_000)
    }
}
