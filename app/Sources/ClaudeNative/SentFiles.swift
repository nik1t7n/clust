import SwiftUI
import ImageIO

/// Files the model put in the chat with SendUserFile (Claude.app's send_to_user card): the caption,
/// then each picture drawn at its own proportions (click opens the lightbox) and every other file
/// (a page, a video, a document) as a card that opens it.
///
/// Why (2026-12-05, docs/perf/host-mcp.md): Clust sessions had SendUserFile switched off, so the
/// model answered "sending pictures is off in this session" and published pages instead. clauded now
/// starts the CLI with attachments by path; the files stay where the model wrote them and are read
/// from there.
struct SentFilesView: View {
    let caption: String
    let paths: [String]
    let onOpenImage: (String, CGRect?) -> Void
    let onOpenFile: (String) -> Void

    private static let imageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tif", "tiff", "bmp"]

    private var images: [String] { paths.filter { Self.imageExts.contains(URL(fileURLWithPath: $0).pathExtension.lowercased()) } }
    private var others: [String] { paths.filter { !Self.imageExts.contains(URL(fileURLWithPath: $0).pathExtension.lowercased()) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8.z) {
            if !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(caption)
                    .font(.claude(.prose))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(images, id: \.self) { path in
                let size = Self.fit(Self.pixelSize(path))
                LightboxThumb(open: { onOpenImage(path, $0) }) {
                    ThumbnailImage(source: .file(path), width: size.width, height: size.height)
                        .clipShape(RoundedRectangle(cornerRadius: 8.z))
                        .overlay(RoundedRectangle(cornerRadius: 8.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .claudeTooltip(URL(fileURLWithPath: path).lastPathComponent)
            }
            ForEach(others, id: \.self) { path in
                InlineArtifactCardView(
                    title: URL(fileURLWithPath: path).lastPathComponent,
                    subtitle: Self.kind(path),
                    filePath: path,
                    icon: Self.icon(path),
                    onOpen: { onOpenFile(path) }
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Pixel size from the file header (no decode); nil when unreadable.
    static func pixelSize(_ path: String) -> CGSize? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? CGFloat, let h = p[kCGImagePropertyPixelHeight] as? CGFloat,
              w > 0, h > 0 else { return nil }
        let swap = ((p[kCGImagePropertyOrientation] as? Int) ?? 1) >= 5
        return swap ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }

    /// The picture at half its pixel size (Retina screenshots read 1:1), inside 520x400 CSS px.
    static func fit(_ px: CGSize?) -> CGSize {
        guard let px else { return CGSize(width: 320.z, height: 200.z) }
        let maxW: CGFloat = 520.z, maxH: CGFloat = 400.z
        var w = px.width / 2, h = px.height / 2
        let k = min(1, maxW / w, maxH / h)
        w *= k; h *= k
        return CGSize(width: max(w, 24.z), height: max(h, 24.z))
    }

    static func kind(_ path: String) -> String {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "html", "htm": return "Page"
        case "svg": return "Drawing"
        case "mp4", "mov", "m4v", "webm": return "Video"
        case "mp3", "wav", "m4a", "aac": return "Audio"
        case "pdf": return "PDF"
        case "md", "txt": return "Document"
        case "csv", "xlsx", "xls": return "Table"
        default: return URL(fileURLWithPath: path).deletingLastPathComponent().path
        }
    }

    static func icon(_ path: String) -> String {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "html", "htm", "js", "ts", "swift", "py": return "code"
        case "csv", "xlsx", "xls": return "table"
        default: return "doc"
        }
    }
}
