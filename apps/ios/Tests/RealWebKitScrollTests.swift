import UIKit
import WebKit
import XCTest
@testable import KelpieBrowser

@MainActor
final class RealWebKitScrollTests: XCTestCase {
    func testBounceBackgroundUsesHeaderColourWhileThePageIsPulledDown() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 600), configuration: configuration)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        controller.view.addSubview(webView)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousKeyWindow?.makeKey()
        }

        webView.loadHTMLString("""
            <!doctype html><meta name='viewport' content='width=device-width'>
            <body style='margin:0;background:white;min-height:2000px'>
                <header style='background:#10183c;height:80px'></header>
            </body>
            """, baseURL: nil)
        let sampler = BrowserChromeSampler()
        let initial = expectation(description: "Sampled dark header and applied the same colour behind the page")
        let navy = ChromeRGB(red: 16 / 255, green: 24 / 255, blue: 60 / 255)
        sampler.update(webView: webView) { sample in
            guard let sample, sample.distance(to: navy) < 0.02 else { return }
            initial.fulfill()
        }
        await fulfillment(of: [initial], timeout: 5)
        assertBounceBackground(webView, matches: navy)

        _ = try await webView.evaluateJavaScript("window.scrollTo(0, 200)")
        let scrolled = expectation(description: "Sampled the white body while scrolled past the header")
        sampler.update(webView: webView) { sample in
            guard let sample, sample.distance(to: .white) < 0.02 else { return }
            scrolled.fulfill()
        }
        sampler.requestSample()
        await fulfillment(of: [scrolled], timeout: 5)
        assertBounceBackground(webView, matches: .white)

        // Returning to the top must restore the header colour without a manual sample.
        let refreshed = expectation(description: "Restored the header colour beyond the exposed gap")
        sampler.update(webView: webView) { sample in
            guard let sample, sample.distance(to: navy) < 0.02 else { return }
            refreshed.fulfill()
        }
        webView.scrollView.contentInset.top = 80
        webView.scrollView.contentOffset.y = -80
        await fulfillment(of: [refreshed], timeout: 5)
        assertBounceBackground(webView, matches: navy)

        sampler.update(webView: nil) { _ in }
        assertBounceBackground(webView, matches: .white)
    }

    func testCanonicalDeltaAndNativePageEdgesMoveTheRenderer() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 600), configuration: configuration)
        let context = HandlerContext()
        context.webView = webView
        let router = Router()
        router.handlerContext = context
        ScrollHandler(context: context).register(on: router)
        let tabId = "external"
        router.register("get-tabs") { _ in
            successResponse(["tabs": [["id": tabId, "active": true, "url": "https://fixture.test"]]])
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        controller.view.addSubview(webView)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        webView.loadHTMLString(
            "<!doctype html><meta name='viewport' content='width=device-width'><body style='min-height:20000px'>Scroll</body>",
            baseURL: URL(string: "https://fixture.test")
        )
        for _ in 0..<100 {
            let height = try? await webView.evaluateJavaScript("document.documentElement.scrollHeight")
            if !webView.isLoading, (height as? Double ?? 0) >= 20_000 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        try await assertScroll(12_000, landsAt: 12_000, router: router, webView: webView, tabId: tabId)
        try await assertScroll(-200, landsAt: 11_800, router: router, webView: webView, tabId: tabId)
        let invalid = await router.browserControl([
            "version": 1, "method": "page.scroll", "tabId": tabId, "params": ["deltaY": 100_001]
        ])
        XCTAssertEqual((invalid["error"] as? [String: Any])?["code"] as? String, "INVALID_ARGUMENTS")

        let (_, top) = await router.handle(method: "scroll-to-top", body: [:])
        XCTAssertEqual(top["scrollY"] as? Double, 0)
        let (_, bottom) = await router.handle(method: "scroll-to-bottom", body: [:])
        XCTAssertGreaterThan(try XCTUnwrap(bottom["scrollY"] as? Double), 12_000)
    }

    private func assertScroll(
        _ delta: Int, landsAt expected: Double, router: Router, webView: WKWebView, tabId: String
    ) async throws {
        let response = await router.browserControl([
            "version": 1, "method": "page.scroll", "tabId": tabId, "params": ["deltaY": delta]
        ])
        XCTAssertEqual(response["ok"] as? Bool, true)
        let offset = try await webView.evaluateJavaScript("window.scrollY")
        XCTAssertEqual(try XCTUnwrap(offset as? Double), expected, accuracy: 1)
    }

    private func assertBounceBackground(
        _ webView: WKWebView, matches expected: ChromeRGB, file: StaticString = #filePath, line: UInt = #line
    ) {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        XCTAssertTrue(
            webView.underPageBackgroundColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha),
            file: file, line: line
        )
        let actual = ChromeRGB(red: red, green: green, blue: blue)
        XCTAssertLessThan(actual.distance(to: expected), 0.01, "Got \(actual), expected \(expected)", file: file, line: line)
        XCTAssertEqual(alpha, 1, accuracy: 0.01, file: file, line: line)
    }
}
