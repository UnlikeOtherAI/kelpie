import Foundation

/// The control API reports the platform in lowercase; people read the product name.
enum PlatformName {
    static func display(_ platform: String) -> String {
        switch platform.lowercased() {
        case "ios": return "iOS"
        case "ipados": return "iPadOS"
        case "macos": return "macOS"
        case "android": return "Android"
        case "windows": return "Windows"
        case "linux": return "Linux"
        default: return platform
        }
    }
}
