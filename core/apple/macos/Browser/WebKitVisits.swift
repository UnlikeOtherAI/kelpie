#if !KELPIE_WEBKIT_ONLY
import Foundation
import WebKit

extension WKWebsiteDataStore {
    /// Counts a page opened in Chromium as use of its site in WebKit too.
    ///
    /// WebKit's tracking prevention deletes the cookies of sites it classes as trackers,
    /// google.com and youtube.com among them, once nobody has used them in WebKit for 30 days.
    /// The engines share their cookies, so somebody who only opens such a site in Chromium
    /// would be signed out of it there as well.
    func recordVisit(to url: URL) {
        guard isPersistent, let scheme = url.scheme, ["http", "https"].contains(scheme) else { return }
        let selector = NSSelectorFromString("_logUserInteraction:completionHandler:")
        guard responds(to: selector) else { return }
        let done: @convention(block) () -> Void = {}
        perform(selector, with: url as NSURL, with: done)
    }
}
#endif
