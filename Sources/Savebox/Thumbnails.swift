import AppKit
import AVFoundation
import ImageIO

/// Small previews of backed-up files, made off the main thread and kept in memory.
final class ThumbnailCache: @unchecked Sendable {
    static let shared = ThumbnailCache()
    private let cache = NSCache<NSURL, NSImage>()

    private init() {
        cache.countLimit = 1500
    }

    func thumbnail(for url: URL, maxPixel: Int) async -> NSImage? {
        if let cached = cache.object(forKey: url as NSURL) { return cached }
        let image: NSImage?
        if ["mp4", "mov", "m4v", "webm"].contains(url.pathExtension.lowercased()) {
            image = await Self.videoFrame(url, maxPixel: maxPixel)
        } else {
            image = await Task.detached(priority: .utility) { Self.imageThumbnail(url, maxPixel: maxPixel) }.value
        }
        if let image { cache.setObject(image, forKey: url as NSURL) }
        return image
    }

    private static func imageThumbnail(_ url: URL, maxPixel: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    private static func videoFrame(_ url: URL, maxPixel: Int) async -> NSImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        guard let frame = try? await generator.image(at: CMTime(seconds: 0.1, preferredTimescale: 600)).image else { return nil }
        return NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
    }
}
