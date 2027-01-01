@_implementationOnly import KelpieNative
import Foundation
#if os(iOS)
import UIKit
#else
import AppKit
#endif

enum BrowserIdentityCapture {
    @MainActor
    static func capture(refresh: Bool) async -> [String: Any] {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let path = KelpieStorage.isolated(support).appendingPathComponent("Kelpie/compatibility.json").path
        #if os(iOS)
        // Opening the system browser backgrounds Kelpie. Keep the listener alive
        // for the bounded handshake even if the user stays in that browser.
        let task = UIApplication.shared.beginBackgroundTask(withName: "Kelpie compatibility")
        defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
        #endif
        let data = await read(path: path, refresh: refresh) { pointer in
            guard let pointer, let url = URL(string: String(cString: pointer)) else { return 0 }
            return Self.open(url) ? 1 : 0
        }
        guard let data, let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return errorResponse(code: "WEBVIEW_ERROR", message: "Could not capture the browser identity")
        }
        return response
    }

    static func read(path: String, refresh: Bool, launch: @escaping KelpieBrowserLauncher) async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = kelpie_compatibility_capture(path, refresh ? 1 : 0, launch)
                guard let result else { return continuation.resume(returning: nil) }
                defer { kelpie_compatibility_free(result) }
                continuation.resume(returning: Data(bytes: result, count: strlen(result)))
            }
        }
    }

    /// Only the native listener calls this, always on its worker thread.
    private static func open(_ url: URL) -> Bool {
        #if os(iOS)
        let opened = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            UIApplication.shared.open(url, options: [:]) { success in
                if success { opened.signal() }
                finished.signal()
            }
        }
        return finished.wait(timeout: .now() + 4) == .success && opened.wait(timeout: .now()) == .success
        #else
        return DispatchQueue.main.sync {
            guard let application = NSWorkspace.shared.urlForApplication(toOpen: url),
                  application.standardizedFileURL != Bundle.main.bundleURL.standardizedFileURL,
                  let bundle = Bundle(url: application)?.bundleIdentifier,
                  bundle != Bundle.main.bundleIdentifier,
                  bundle != "com.kelpie.browser.macos", bundle != "com.unlikeotherai.kelpie" else { return false }
            return NSWorkspace.shared.open(url)
        }
        #endif
    }
}
