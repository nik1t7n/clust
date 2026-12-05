import AppKit
import CryptoKit
import ImageIO
import SwiftUI

/// Small images in the transcript (attached images in user bubbles, screenshot thumbnails next to
/// tool rows), decoded off the main thread at the size they are shown.
///
/// Why (2026-12-03, sample profile of scrolling the owner's 240 MB session): the biggest scroll
/// stalls (40-290 ms) were PNG decoding inside Core Animation's commit on the main thread. The
/// rows built `NSImage(data:)` from base64 and `NSImage(contentsOfFile:)` from disk inside their
/// view bodies, on every body evaluation, and the full-size screenshot (often 3000 px wide) was
/// decoded the first time a 96x72 or 34x22 thumbnail was drawn. Now ImageIO makes a thumbnail of
/// the shown pixel size (`CGImageSourceCreateThumbnailAtIndex`, decoded immediately) on a
/// background queue; the row shows a neutral fill until it is ready, a frame or two later. Memory
/// is bounded: an NSCache with a byte cost limit keeps only the small thumbnails, never the files.
enum ThumbnailSource: Hashable {
    case file(String)
    /// Base64 image data, identified by its length and a hash of its ends so the key is cheap.
    case base64(String)

    var key: String {
        switch self {
        case .file(let p): return "f:" + p
        case .base64(let s):
            var h = Hasher()
            h.combine(s.utf8.count)
            h.combine(s.prefix(256))
            h.combine(s.suffix(256))
            return "b:\(h.finalize())"
        }
    }
}

final class ThumbnailStore: @unchecked Sendable {
    static let shared = ThumbnailStore()
    private let cache: NSCache<NSString, CGImage> = {
        let c = NSCache<NSString, CGImage>()
        c.totalCostLimit = 48 * 1024 * 1024
        return c
    }()
    private let queue = DispatchQueue(label: "clust.thumbnails", qos: .userInitiated, attributes: .concurrent)
    private let lock = NSLock()
    private var waiting: [String: [(CGImage?) -> Void]] = [:]

    func cached(_ source: ThumbnailSource, pixels: Int) -> CGImage? {
        cache.object(forKey: "\(source.key)@\(pixels)" as NSString)
    }

    /// Calls `done` on the main queue with the thumbnail (nil when the image cannot be read).
    func load(_ source: ThumbnailSource, pixels: Int, done: @escaping @MainActor (CGImage?) -> Void) {
        let key = "\(source.key)@\(pixels)"
        if let img = cache.object(forKey: key as NSString) {
            MainActor.assumeIsolated { done(img) }
            return
        }
        lock.lock()
        let first = waiting[key] == nil
        waiting[key, default: []].append { img in DispatchQueue.main.async { done(img) } }
        lock.unlock()
        guard first else { return }
        queue.async { [self] in
            let img = Self.decode(source, pixels: pixels)
            if let img { cache.setObject(img, forKey: key as NSString, cost: img.bytesPerRow * img.height) }
            lock.lock()
            let calls = waiting.removeValue(forKey: key) ?? []
            lock.unlock()
            calls.forEach { $0(img) }
        }
    }

    private static func decode(_ source: ThumbnailSource, pixels: Int) -> CGImage? {
        let src: CGImageSource?
        switch source {
        case .file(let path):
            src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        case .base64(let b64):
            guard let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else { return nil }
            src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        }
        guard let src else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, pixels),
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
}

/// A thumbnail filling `width` x `height` points (aspect fill), decoded off the main thread.
struct ThumbnailImage: View {
    let source: ThumbnailSource
    let width: CGFloat
    let height: CGFloat
    @State private var image: CGImage?
    @Environment(\.displayScale) private var scale

    /// Longest side in pixels for aspect fill: the image's shorter side must cover the frame.
    private var pixels: Int { Int((max(width, height) * scale * 2).rounded(.up)) }

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else {
                ClaudeTheme.bgHover
            }
        }
        .frame(width: width, height: height)
        .clipped()
        .task(id: "\(source.key)@\(pixels)") {
            if let hit = ThumbnailStore.shared.cached(source, pixels: pixels) { image = hit; return }
            ThumbnailStore.shared.load(source, pixels: pixels) { image = $0 }
        }
    }
}

/// An image the user attaches (paste, drop, file picker), made fit for the model off the main
/// thread: at most 2000 px a side and 3.75 MB of bytes (5 MB once base64), the limits Claude Code
/// applies to images it sends, so the request is never refused for size and a 3000 px Retina
/// screenshot does not cost a multi-megabyte base64 string in every copy of the draft. An image
/// already inside the limits is sent as it is.
///
/// Why (2026-12-04): a pasted screenshot was converted TIFF -> PNG on the main thread (hundreds of
/// ms for a Retina capture) and kept at full size, so the composer stalled and large captures could
/// exceed the 5 MB image limit.
enum ImagePrep {
    static let maxSide = 2000
    static let maxBytes = 3_932_160

    /// Calls `done` on the main queue; nil when the data is not an image ImageIO can read.
    static func prepare(_ data: Data, filename: String? = nil, done: @escaping @MainActor (ImageAttachmentPayload?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let out = fit(data, filename: filename)
            DispatchQueue.main.async { done(out) }
        }
    }

    static func fit(_ data: Data, filename: String?) -> ImageAttachmentPayload? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(src) as String?,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let sendable: [String: String] = ["public.png": "image/png", "public.jpeg": "image/jpeg",
                                          "com.compuserve.gif": "image/gif", "org.webmproject.webp": "image/webp"]
        if let media = sendable[type], max(w, h) <= maxSide, data.count <= maxBytes {
            return ImageAttachmentPayload(mediaType: media, data: data.base64EncodedString(), filename: filename)
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maxSide, max(w, h)),
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        // PNG keeps text in screenshots sharp; JPEG only when PNG does not fit.
        var out: ImageAttachmentPayload?
        if let png = encode(img, "public.png", nil), png.count <= maxBytes {
            out = ImageAttachmentPayload(mediaType: "image/png", data: png.base64EncodedString(), filename: filename)
        } else {
            for q in [0.9, 0.8, 0.65, 0.5] {
                if let jpg = encode(img, "public.jpeg", q), jpg.count <= maxBytes {
                    out = ImageAttachmentPayload(mediaType: "image/jpeg", data: jpg.base64EncodedString(), filename: filename)
                    break
                }
            }
        }
        if let out { OriginalImages.keep(data, sent: out.data) }
        return out
    }

    private static func encode(_ img: CGImage, _ type: String, _ quality: Double?) -> Data? {
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, type as CFString, 1, nil) else { return nil }
        var p: [CFString: Any] = [:]
        if let quality { p[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(dst, img, p as CFDictionary)
        return CGImageDestinationFinalize(dst) ? out as Data : nil
    }
}

/// The full-size original of an image that was made smaller to be sent, kept on this Mac so the
/// image viewer shows it sharp. The transcript holds only the sent copy (at most 2000 px, often
/// JPEG), and a Retina screenshot cut from 2600 px to 2000 and stretched back over the window read
/// as blurry (owner, 2026-12-04). Files are named by the SHA-256 of the sent base64, which is what
/// the transcript carries, so the viewer finds the original from the message alone, also after a
/// restart. Originals older than 60 days are removed.
enum OriginalImages {
    static let dir: URL = TestHooks.enabled
        ? URL(fileURLWithPath: "/private/tmp/claude-native-test/originals", isDirectory: true)
        : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude-native/originals", isDirectory: true)

    static func file(sent base64: String) -> URL {
        let digest = SHA256.hash(data: Data(base64.utf8)).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent(digest)
    }

    /// Called off the main thread (ImagePrep).
    static func keep(_ original: Data, sent base64: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? original.write(to: file(sent: base64), options: .atomic)
        let old = Date().addingTimeInterval(-60 * 86_400)
        for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            if let d = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, d < old {
                try? fm.removeItem(at: f)
            }
        }
    }

    /// The kept original of a sent image, if this Mac has it.
    static func original(sent base64: String) -> URL? {
        let f = file(sent: base64)
        return FileManager.default.fileExists(atPath: f.path) ? f : nil
    }
}
