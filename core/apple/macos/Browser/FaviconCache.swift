import Foundation
import AppKit
import ImageIO

/// Centralised, per-hostname favicon cache.
///
/// Uses the site's own `/favicon.ico` as primary source so private hosts never leak.
/// Falls back to Google Favicon API only for public internet hosts. Results are
/// persisted to the Caches directory and loaded lazily into a bounded `NSCache`
/// at up to 64x64 pixels so startup does not decode every icon into RAM.
@MainActor
final class FaviconCache: ObservableObject {
    private static let instance = KelpieProfileValue<FaviconCache>()
    static var shared: FaviconCache { instance.get { FaviconCache() } }

    static let maxPixelSize = 64
    private static let memoryCountLimit = 128
    private static let memoryByteLimit = 4 * 1024 * 1024

    @Published private(set) var revision = 0

    private let cacheDir: URL
    private let cache = NSCache<NSString, NSImage>()
    private var pending: [String: Task<Void, Never>] = [:]
    nonisolated(unsafe) private var memoryPressureSource: DispatchSourceMemoryPressure?
    private static let localHostSuffixes = [
        ".localhost", ".local", ".lan", ".home", ".internal", ".test", ".invalid", ".example"
    ]

    private init() {
        let fm = FileManager.default
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        cacheDir = KelpieStorage.isolated(base).appendingPathComponent("Favicons", isDirectory: true)
        try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        cache.countLimit = Self.memoryCountLimit
        cache.totalCostLimit = Self.memoryByteLimit
        installMemoryPressureHandler()
    }

    deinit {
        memoryPressureSource?.cancel()
    }

    /// Kicks off a lazy disk load or network fetch if not already cached or in-flight.
    /// Safe to call repeatedly — duplicate calls are no-ops.
    func image(forHost host: String) {
        let key = normalizedKey(host)
        guard cache.object(forKey: key as NSString) == nil, pending[key] == nil else { return }
        let task = Task {
            await loadOrFetch(forHost: key)
        }
        pending[key] = task
    }

    /// Synchronously reads the in-memory cached image. Must be called from the main actor.
    func cachedImage(forHost host: String) -> NSImage? {
        cache.object(forKey: normalizedKey(host) as NSString)
    }

    /// Force-refresh: cancels any in-flight fetch, evicts the cache entry, and
    /// re-fetches from the network.
    func refresh(forHost host: String) {
        let key = normalizedKey(host)
        cache.removeObject(forKey: key as NSString)
        pending[key]?.cancel()
        pending[key] = nil
        let file = cacheDir.appendingPathComponent("\(key).png")
        try? FileManager.default.removeItem(at: file)
        image(forHost: host)
    }

    /// Evicts and deletes all cached entries.
    func clearAll() {
        cache.removeAllObjects()
        pending.values.forEach { $0.cancel() }
        pending.removeAll()
        revision &+= 1
        try? FileManager.default.removeItem(at: cacheDir)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    /// Drops decoded favicons from RAM while keeping files intact on disk.
    func trimMemory() {
        cache.removeAllObjects()
    }

    // MARK: - Shared Downscaling Helper

    /// Decodes image bytes into a bounded-size `NSImage` (at most `maxPixelSize` on
    /// either side) without retaining oversized original bitmaps.
    nonisolated static func decodeDownscaled(
        data: Data,
        url: URL,
        response: URLResponse? = nil,
        maxPixelSize: Int = FaviconCache.maxPixelSize
    ) -> NSImage? {
        let isSVG = (response as? HTTPURLResponse)?.mimeType?.contains("svg") == true
            || url.pathExtension.lowercased() == "svg"
        if isSVG {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + ".svg")
            defer { try? FileManager.default.removeItem(at: tmp) }
            guard (try? data.write(to: tmp)) != nil,
                  let svgImage = NSImage(contentsOf: tmp) else { return nil }
            return rasterizeDownscaled(svgImage, maxPixelSize: maxPixelSize)
        }
        if let source = CGImageSourceCreateWithData(data as CFData, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return NSImage(
                    cgImage: cgImage,
                    size: NSSize(width: cgImage.width, height: cgImage.height)
                )
            }
        }
        guard let fallback = NSImage(data: data) else { return nil }
        return rasterizeDownscaled(fallback, maxPixelSize: maxPixelSize)
    }

    nonisolated private static func rasterizeDownscaled(_ image: NSImage, maxPixelSize: Int) -> NSImage? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        let limit = CGFloat(maxPixelSize)
        let scale = min(1, limit / max(size.width, size.height))
        let width = max(1, Int((size.width * scale).rounded()))
        let height = max(1, Int((size.height * scale).rounded()))
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }
        context.interpolationQuality = .high
        let graphicsContext = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext
        image.draw(
            in: NSRect(x: 0, y: 0, width: width, height: height),
            from: .zero,
            operation: .copy,
            fraction: 1
        )
        NSGraphicsContext.restoreGraphicsState()
        guard let cgImage = context.makeImage() else { return image }
        return NSImage(cgImage: cgImage, size: NSSize(width: width, height: height))
    }

    // MARK: - Private

    private func installMemoryPressureHandler() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.trimMemory()
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    /// Checks disk cache first, then fetches from site or Google.
    private func loadOrFetch(forHost host: String) async {
        defer { pending[host] = nil }

        let file = cacheDir.appendingPathComponent("\(host).png")
        let diskImage: NSImage? = await Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: file) else { return nil }
            return Self.decodeDownscaled(data: data, url: file)
        }.value

        if let diskImage {
            storeInMemory(diskImage, forKey: host)
            return
        }

        // Site origin is always tried first — avoids leaking private hosts.
        if let img = await fetchFromSite(host: host) {
            cacheImage(img, forKey: host)
            return
        }
        // Only send public hosts to Google.
        if !isPrivateHost(host), let img = await fetchFromGoogle(host: host) {
            cacheImage(img, forKey: host)
        }
    }

    private func storeInMemory(_ img: NSImage, forKey key: String) {
        let cost = max(1, Int(img.size.width * img.size.height * 4))
        cache.setObject(img, forKey: key as NSString, cost: cost)
        revision &+= 1
    }

    private func cacheImage(_ img: NSImage, forKey key: String) {
        storeInMemory(img, forKey: key)
        var rect = NSRect(origin: .zero, size: img.size)
        guard let cgImage = img.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
            return
        }
        let file = cacheDir.appendingPathComponent("\(key).png")
        Task.detached(priority: .utility) {
            try? png.write(to: file)
        }
    }

    private func fetchFromSite(host: String) async -> NSImage? {
        guard let url = siteFaviconURL(forHost: host) else { return nil }
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            return Self.decodeDownscaled(data: data, url: url, response: response)
        } catch {
            return nil
        }
    }

    private func fetchFromGoogle(host: String) async -> NSImage? {
        guard let url = googleFaviconURL(forHost: host) else {
            return nil
        }
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            return Self.decodeDownscaled(data: data, url: url, response: response)
        } catch {
            return nil
        }
    }

    /// True for localhost, bare local names, and RFC-1918 private addresses.
    private func isPrivateHost(_ host: String) -> Bool {
        let h = host.lowercased()
        if h == "localhost" || !h.contains(".") || Self.localHostSuffixes.contains(where: h.hasSuffix) {
            return true
        }
        if h.contains(":") {
            return true
        }
        let octets = h.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4,
              let first = Int(octets[0]),
              let second = Int(octets[1]),
              octets.allSatisfy({ Int($0).map { 0...255 ~= $0 } ?? false }) else {
            return false
        }
        return first == 0 ||
            first == 10 ||
            first == 127 ||
            (first == 169 && second == 254) ||
            (first == 172 && (16...31).contains(second)) ||
            (first == 192 && second == 168)
    }

    private func normalizedKey(_ host: String) -> String {
        host.lowercased()
    }

    private func siteFaviconURL(forHost host: String) -> URL? {
        let value = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return URL(string: "https://\(value)/favicon.ico")
    }

    private func googleFaviconURL(forHost host: String) -> URL? {
        var components = URLComponents(string: "https://www.google.com/s2/favicons")
        components?.queryItems = [
            URLQueryItem(name: "domain", value: host),
            URLQueryItem(name: "sz", value: "64")
        ]
        return components?.url
    }
}
