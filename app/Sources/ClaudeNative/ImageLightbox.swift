import AppKit
import ImageIO
import SwiftUI

/// The image viewer, as Claude.app's (`shared-31`, the gallery popup and its slides):
///
/// - the window behind is dimmed (`bg-black/80`; the web blur has no in-window equivalent here);
/// - the picture is centred at its own size, never enlarged past it, at most the slide width
///   (`min(90vw, 100vw - 5rem)`) and the window height less 7rem (10rem with the pager);
/// - a close X at the top right over a dark gradient (`p-4`);
/// - at the bottom over a gradient (`max(128px, 10vh)`): the file name on the left and, with more
///   than one image, the pager "{current} of {total}" with caret buttons in the middle
///   (`bottom-6 h-14 px-6`);
/// - the picture grows out of the thumbnail that was clicked and goes back into it on close;
///   a click anywhere but the picture closes, Esc closes, the arrow keys page.
///
/// The picture is decoded off the main thread at the size it is shown (ImageIO thumbnail), so a
/// large screenshot opens without a stall; the small feed thumbnail stands in until it is ready.
struct ImageLightbox: View {
    @Environment(AppState.self) private var state
    let start: LightboxState

    @State private var index = 0
    @State private var shown = false
    @State private var closing = false
    @State private var image: CGImage?
    @State private var natural: CGSize?
    @Environment(\.displayScale) private var scale

    private var items: [LightboxImageItem] { start.items }
    private var item: LightboxImageItem { items[min(max(0, index), items.count - 1)] }
    private var paged: Bool { items.count > 1 }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let target = targetRect(in: size)
            ZStack(alignment: .topLeading) {
                // The backdrop: the window dimmed to 20%, still readable under it (`bg-black/80`).
                // No SwiftUI material: on macOS it does not blur the window's own content but
                // covers it, so the chat behind disappeared. Any click on it closes (a button, so
                // the click count never matters) with no pressed look, so holding the mouse down
                // does not lighten it before the close.
                Button(action: close) {
                    Color.black.opacity(0.80).contentShape(Rectangle())
                }
                .buttonStyle(StillButtonStyle())
                .opacity(shown ? 1 : 0)

                picture
                    .frame(width: (shown ? target : startRect(target)).width,
                           height: (shown ? target : startRect(target)).height)
                    .clipShape(RoundedRectangle(cornerRadius: (shown ? 12 : 8).z, style: .continuous))
                    .contentShape(Rectangle())
                    .onTapGesture {}
                    .position(x: (shown ? target : startRect(target)).midX,
                              y: (shown ? target : startRect(target)).midY)
                    .opacity(shown || item.origin != nil && index == start.index ? 1 : 0)

                bars(size)
                    .opacity(shown ? 1 : 0)
            }
            .frame(width: size.width, height: size.height)
        }
        .ignoresSafeArea()
        .onAppear {
            index = start.index
            load(open: true)
        }
        .onChange(of: index) { _, _ in load(open: false) }
    }

    // MARK: picture

    @ViewBuilder private var picture: some View {
        if let image {
            Image(decorative: image, scale: 1).resizable().interpolation(.high)
        } else if let thumb = ThumbnailStore.shared.cached(item.source, pixels: thumbPixels) {
            Image(decorative: thumb, scale: 1).resizable()
        } else {
            Color.white.opacity(0.06)
        }
    }

    /// The feed thumbnail's decode size (ThumbnailImage: the longer side, at 2x the screen scale).
    private var thumbPixels: Int {
        let side = item.origin.map { max($0.width, $0.height) } ?? 96.z
        return Int((side * scale * 2).rounded(.up))
    }

    /// The picture's place: its own size in CSS px (one image pixel each, as the web viewer shows
    /// it), fitted into the slide, centred in the window.
    private func targetRect(in size: CGSize) -> CGRect {
        let maxW = min(size.width * 0.9, size.width - 80.z)
        let maxH = size.height - (paged ? 160 : 112).z
        // Until the picture's own size is known it fills the slide in the thumbnail's proportions.
        let own: CGSize
        if let natural {
            own = CGSize(width: natural.width.z, height: natural.height.z)
        } else {
            let o = item.origin ?? CGRect(x: 0, y: 0, width: 4, height: 3)  // a proportion, not a length // zoom:raw
            own = CGSize(width: maxW * 4, height: maxW * 4 * o.height / max(1, o.width))
        }
        let k = min(1, maxW / max(1, own.width), maxH / max(1, own.height))
        let w = own.width * k, h = own.height * k
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    /// Where the picture starts and ends: the thumbnail it opened from, else a slightly smaller
    /// copy of its place (Claude.app's `scale-in` .95).
    private func startRect(_ target: CGRect) -> CGRect {
        if index == start.index, let o = item.origin { return o }
        return target.insetBy(dx: target.width * 0.025, dy: target.height * 0.025)
    }

    private func load(open: Bool) {
        let source = item.source
        let px = Int((max(NSScreen.main?.frame.width ?? 1600, NSScreen.main?.frame.height ?? 1000) * scale).rounded(.up))
        image = nil
        natural = nil
        var started = false
        let begin = {
            guard open, !started else { return }
            started = true
            withAnimation(.spring(duration: 0.32, bounce: 0)) { shown = true }
        }
        LightboxLoader.load(source, maxPixels: px) { loaded in
            if let loaded, source == item.source {
                natural = loaded.natural
                image = loaded.image
            }
            begin()
        }
        // A slow decode does not hold the opening: the thumbnail stands in.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { begin() }
    }

    private func close() {
        guard !closing else { return }
        closing = true
        withAnimation(.spring(duration: 0.26, bounce: 0)) { shown = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) {
            if state.lightbox?.items == start.items { state.lightbox = nil }
        }
    }

    private func page(_ d: Int) {
        let n = index + d
        guard n >= 0, n < items.count else { return }
        index = n
    }

    // MARK: bars

    private func bars(_ size: CGSize) -> some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                LightboxIconButton(glyph: .x, fallback: "xmark", label: "Close", action: close)
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(16.z)
            .background(LinearGradient(stops: [
                .init(color: Color.black.opacity(0.8), location: 0),
                .init(color: Color.black.opacity(0.8), location: 0.75),
                .init(color: Color.black.opacity(0), location: 1),
            ], startPoint: .top, endPoint: .bottom).allowsHitTesting(false))

            Spacer(minLength: 0)

            ZStack {
                HStack {
                    Text(item.title)
                        .font(.claude(.body))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: size.width / 3, alignment: .leading)
                    Spacer()
                }
                if paged {
                    HStack(spacing: 4.z) {
                        LightboxIconButton(glyph: .caretLeft, fallback: "chevron.left", label: "Previous image", disabled: index == 0) { page(-1) }
                            .keyboardShortcut(.leftArrow, modifiers: [])
                        Text("\(index + 1) of \(items.count)")
                            .font(.claude(.body))
                            .monospacedDigit()
                            .foregroundStyle(Color.white.opacity(0.8))
                            .padding(.horizontal, 8.z)
                        LightboxIconButton(glyph: .caretRight, fallback: "chevron.right", label: "Next image", disabled: index == items.count - 1) { page(1) }
                            .keyboardShortcut(.rightArrow, modifiers: [])
                    }
                }
            }
            .frame(height: 56.z)
            .padding(.horizontal, 24.z)
            .padding(.bottom, 24.z)
            .background(alignment: .bottom) {
                LinearGradient(stops: [
                    .init(color: Color.black.opacity(0), location: 0),
                    .init(color: Color.black.opacity(0.8), location: 0.6641),
                ], startPoint: .top, endPoint: .bottom)
                .frame(height: max(128.z, size.height * 0.1))
                .allowsHitTesting(false)
            }
        }
    }
}

/// A button that does not change while pressed.
private struct StillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

/// Claude.app's ghost icon button on the dark viewer (`mode: dark`, size lg): white glyph, a soft
/// white fill on hover, dimmed when disabled.
private struct LightboxIconButton: View {
    let glyph: CI
    let fallback: String
    let label: String
    var disabled = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            ClaudeIcon(glyph: glyph, px: 20, fallback: fallback)
                .foregroundStyle(Color.white.opacity(disabled ? 0.3 : 0.9))
                .frame(width: 36.z, height: 36.z)
                .background(Circle().fill(Color.white.opacity(hover && !disabled ? 0.12 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hover = $0 }
        .accessibilityLabel(label)
    }
}

/// Every image the conversation shows, in feed order, with the same ids the thumbnails use.
enum LightboxGallery {
    static func userImageId(_ idx: Int, _ b64: String) -> String { "user-img-\(idx)-\(b64.prefix(12))" }

    /// The viewer opened on `item`, paging through every image of the conversation.
    static func state(_ rows: [FeedRowItem], opening item: LightboxImageItem) -> LightboxState {
        var all = items(rows)
        if let i = all.firstIndex(where: { $0.id == item.id }) {
            all[i] = item
            return LightboxState(items: all, index: i)
        }
        return LightboxState(items: [item], index: 0)
    }

    static func items(_ rows: [FeedRowItem]) -> [LightboxImageItem] {
        var out: [LightboxImageItem] = []
        var seen = Set<String>()
        for row in rows {
            switch row {
            case .userMessage(_, _, let images):
                for (i, b64) in images.prefix(4).enumerated() {
                    let id = userImageId(i, b64)
                    if seen.insert(id).inserted {
                        out.append(LightboxImageItem(id: id, title: "Attached image \(i + 1)", source: .base64(b64)))
                    }
                }
            case .activityGroup(_, _, _, let paths, _):
                for p in paths where seen.insert(p).inserted {
                    out.append(LightboxImageItem(id: p, title: URL(fileURLWithPath: p).lastPathComponent, source: .file(p)))
                }
            default: break
            }
        }
        return out
    }
}

/// Decodes a picture off the main thread at most `maxPixels` on its longer side, with its own size.
enum LightboxLoader {
    struct Loaded { let image: CGImage; let natural: CGSize }
    private static let queue = DispatchQueue(label: "clust.lightbox", qos: .userInitiated)

    static func load(_ source: ThumbnailSource, maxPixels: Int, done: @escaping @MainActor (Loaded?) -> Void) {
        queue.async {
            let out = decode(source, maxPixels: maxPixels)
            DispatchQueue.main.async { MainActor.assumeIsolated { done(out) } }
        }
    }

    private static func decode(_ source: ThumbnailSource, maxPixels: Int) -> Loaded? {
        let src: CGImageSource?
        switch source {
        case .file(let p): src = CGImageSourceCreateWithURL(URL(fileURLWithPath: p) as CFURL, nil)
        case .base64(let b):
            if let f = OriginalImages.original(sent: b) {
                src = CGImageSourceCreateWithURL(f as CFURL, nil)
            } else {
                guard let d = Data(base64Encoded: b, options: .ignoreUnknownCharacters) else { return nil }
                src = CGImageSourceCreateWithData(d as CFData, nil)
            }
        }
        guard let src,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(max(w, h), maxPixels),
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        // EXIF rotation swaps the sides; the decoded image has the shown orientation.
        let rotated = (img.width > img.height) != (w > h) && w != h
        return Loaded(image: img, natural: rotated ? CGSize(width: h, height: w) : CGSize(width: w, height: h))
    }
}

/// A thumbnail that opens the viewer, telling it where the thumbnail is so the picture grows from it.
struct LightboxThumb<Label: View>: View {
    let open: (CGRect?) -> Void
    @ViewBuilder let label: () -> Label
    @State private var box = ThumbFrameBox()

    var body: some View {
        Button(action: { open(box.windowRect) }) {
            label().background(ThumbFrameProbe(box: box))
        }
    }
}

/// Remembers where a thumbnail is, read only when it is clicked (no work while scrolling).
final class ThumbFrameBox {
    weak var view: NSView?
    /// The view's frame in its window's content, in points from the top left.
    var windowRect: CGRect? {
        guard let v = view, let content = v.window?.contentView else { return nil }
        let r = v.convert(v.bounds, to: content)
        return content.isFlipped ? r : CGRect(x: r.minX, y: content.bounds.height - r.maxY, width: r.width, height: r.height)
    }
}

struct ThumbFrameProbe: NSViewRepresentable {
    let box: ThumbFrameBox
    /// Fills what it is offered; without this SwiftUI asks AppKit's constraint engine for a fitting
    /// size on every layout pass (5 percent of a resize frame across the window's representables).
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
    func makeNSView(context: Context) -> NSView { let v = NSView(); box.view = v; return v }
    func updateNSView(_ v: NSView, context: Context) { box.view = v }
}
