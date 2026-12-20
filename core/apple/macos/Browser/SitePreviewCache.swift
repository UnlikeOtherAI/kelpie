import AppKit
import Foundation
import ImageIO

/// Per-host screenshots for the start page, kept across launches.
///
/// Mirrors `SitePreviewStore` in the shared desktop engine: each host owns one
/// `<hex key>.jpg` file holding a 640-by-400-pixel, 16:10 crop of the top of
/// the page, the store is bounded to the most recently captured hosts, and
/// clearing history removes every screenshot that is not a favourite's.
/// Decoded bitmaps live in a bounded `NSCache` and load lazily on demand so
/// startup does not inflate memory with up to 96 decoded textures.
@MainActor
final class SitePreviewCache: ObservableObject {
    private static let instance = KelpieProfileValue<SitePreviewCache>()
    static var shared: SitePreviewCache { instance.get { SitePreviewCache() } }

    static let previewSize = CGSize(width: 640, height: 400)
    private static let capacity = 96
    private static let memoryCountLimit = 24
    private static let memoryByteLimit = 24 * 1024 * 1024

    @Published private(set) var revision = 0

    private let directory: URL
    private let cache = NSCache<NSString, NSImage>()
    /// Capture order per host on disk; the lowest is evicted first.
    private var order: [String: Int] = [:]
    private var loading: Set<String> = []
    private var nextOrder = 1
    nonisolated(unsafe) private var memoryPressureSource: DispatchSourceMemoryPressure?

    private init() {
        let fm = FileManager.default
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        directory = KelpieStorage.isolated(base).appendingPathComponent("SitePreviews", isDirectory: true)
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        cache.countLimit = Self.memoryCountLimit
        cache.totalCostLimit = Self.memoryByteLimit
        loadIndex()
        installMemoryPressureHandler()
    }

    deinit {
        memoryPressureSource?.cancel()
    }

    func hasPreview(forHost host: String) -> Bool {
        order[host.lowercased()] != nil
    }

    func image(forHost host: String) -> NSImage? {
        let key = host.lowercased()
        if let cached = cache.object(forKey: key as NSString) {
            return cached
        }
        guard order[key] != nil, !loading.contains(key) else { return nil }
        loading.insert(key)
        let url = fileURL(forHost: key)
        Task.detached(priority: .utility) {
            let decoded = Self.decodeDiskPreview(at: url)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.loading.remove(key)
                guard self.order[key] != nil, let decoded else { return }
                self.cache.setObject(decoded.image, forKey: key as NSString, cost: decoded.cost)
                self.revision &+= 1
            }
        }
        return nil
    }

    /// Crops, scales and stores a viewport snapshot. Snapshots that show
    /// nothing yet, such as an unpainted page, are discarded.
    func store(_ snapshot: NSImage, forHost host: String) {
        let key = host.lowercased()
        guard !key.isEmpty, let preview = Self.preview(from: snapshot),
              let jpeg = NSBitmapImageRep(cgImage: preview)
                .representation(using: .jpeg, properties: [.compressionFactor: 0.82]) else { return }
        let image = NSImage(cgImage: preview, size: Self.previewSize)
        let cost = preview.bytesPerRow * preview.height
        cache.setObject(image, forKey: key as NSString, cost: cost)
        order[key] = nextOrder
        nextOrder += 1
        revision &+= 1
        let file = fileURL(forHost: key)
        Task.detached(priority: .utility) { try? jpeg.write(to: file, options: .atomic) }
        evictIfNeeded()
    }

    /// Removes every screenshot except those of `hosts`.
    func retainOnly(_ hosts: Set<String>) {
        var removedAny = false
        for key in Array(order.keys) where !hosts.contains(key) {
            remove(key)
            removedAny = true
        }
        if removedAny { revision &+= 1 }
    }

    /// Drops decoded bitmaps from memory while keeping files intact on disk.
    func trimMemory() {
        cache.removeAllObjects()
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

    private func loadIndex() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let dated = files.compactMap { url -> (String, Date)? in
            guard url.pathExtension == "jpg",
                  let host = Self.host(forKey: url.deletingPathExtension().lastPathComponent) else { return nil }
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            return (host, date ?? .distantPast)
        }
        for (host, _) in dated.sorted(by: { $0.1 < $1.1 }) {
            order[host] = nextOrder
            nextOrder += 1
        }
        evictIfNeeded()
    }

    nonisolated private static func decodeDiskPreview(at url: URL) -> (image: NSImage, cost: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(max(previewSize.width, previewSize.height))
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let image = NSImage(cgImage: cgImage, size: previewSize)
        return (image, cgImage.bytesPerRow * cgImage.height)
    }

    private func evictIfNeeded() {
        while order.count > Self.capacity, let oldest = order.min(by: { $0.value < $1.value })?.key {
            remove(oldest)
        }
    }

    private func remove(_ key: String) {
        cache.removeObject(forKey: key as NSString)
        order[key] = nil
        try? FileManager.default.removeItem(at: fileURL(forHost: key))
    }

    private func fileURL(forHost host: String) -> URL {
        directory.appendingPathComponent(Self.key(forHost: host)).appendingPathExtension("jpg")
    }

    /// Lower-case hex of the host, as the desktop engine names its files.
    static func key(forHost host: String) -> String {
        host.lowercased().utf8.map { String(format: "%02x", $0) }.joined()
    }

    static func host(forKey key: String) -> String? {
        guard !key.isEmpty, key.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        var index = key.startIndex
        while index < key.endIndex {
            let next = key.index(index, offsetBy: 2)
            guard let byte = UInt8(key[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    /// The top-left of the page at the card's 16:10 shape, scaled down to at most
    /// `previewSize`, or nil when the snapshot is effectively one flat colour.
    static func preview(from snapshot: NSImage) -> CGImage? {
        guard let source = snapshot.cgImage(forProposedRect: nil, context: nil, hints: nil),
              source.width > 0, source.height > 0 else { return nil }
        let width = CGFloat(source.width)
        let height = CGFloat(source.height)
        let crop: CGRect
        if width / height > 1.6 {
            let cropWidth = (height * 1.6).rounded(.down)
            crop = CGRect(x: 0, y: 0, width: cropWidth, height: height)
        } else {
            crop = CGRect(x: 0, y: 0, width: width, height: (width / 1.6).rounded(.down))
        }
        guard let cropped = source.cropping(to: crop) else { return nil }
        let scale = min(1, previewSize.width / crop.width)
        let target = CGSize(width: (crop.width * scale).rounded(), height: (crop.height * scale).rounded())
        guard let context = CGContext(
            data: nil,
            width: Int(target.width),
            height: Int(target.height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(cropped, in: CGRect(origin: .zero, size: target))
        guard let scaled = context.makeImage(), !looksBlank(context) else { return nil }
        return scaled
    }

    /// Mirrors `site_preview::LooksBlank`: a luminance spread of 12 or less.
    private static func looksBlank(_ context: CGContext) -> Bool {
        guard let data = context.data else { return true }
        let pixels = data.bindMemory(to: UInt8.self, capacity: context.bytesPerRow * context.height)
        var lowest = 255
        var highest = 0
        for row in 0..<context.height {
            let start = row * context.bytesPerRow
            for column in stride(from: 0, to: context.width * 4, by: 4) {
                let red = Int(pixels[start + column])
                let green = Int(pixels[start + column + 1])
                let blue = Int(pixels[start + column + 2])
                let luma = (red * 299 + green * 587 + blue * 114) / 1000
                lowest = min(lowest, luma)
                highest = max(highest, luma)
                if highest - lowest > 12 { return false }
            }
        }
        return true
    }
}
