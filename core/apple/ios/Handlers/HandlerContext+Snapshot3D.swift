import UIKit
import WebKit

extension HandlerContext {
    func enter3DInspector() async throws {
        guard let webView else { throw HandlerError.noWebView }
        let displayScale = max(webView.window?.screen.scale ?? UIScreen.main.scale, 1.0)
        let config = WKSnapshotConfiguration()
        config.rect = webView.bounds
        config.snapshotWidth = NSNumber(value: Double(320.0 / displayScale))
        let snapshot = try? await webView.takeSnapshot(configuration: config)
        _ = try await evaluateJS(Snapshot3DBridge.enterScript)
        let previewBase64: String? = autoreleasepool {
            snapshot?.pngData()?.base64EncodedString()
        }
        if let image = previewBase64 {
            _ = try? await evaluateJS(Snapshot3DBridge.previewScript(image))
        }
    }
}
