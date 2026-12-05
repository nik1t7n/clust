import AppKit
import Foundation

/// Structured prose renderer: Foundation parses the markdown (CommonMark + GFM inline), this file
/// maps the block structure to paragraph styles with the spacing of Claude.app's `.prose` CSS
/// (flow gap 0.75em, list item gap 0.333 flow, heading scale and top spacing, hr margin 2 flow).
/// All lengths derive from the font size, so they follow the layout zoom with it.
extension MarkdownRenderer {
    private struct Block {
        enum Kind: Equatable { case paragraph, heading(Int), code, rule }
        var kind: Kind = .paragraph
        var listDepth = 0
        var marker: String?          // bullet or "N." on the first block of a list item
        var quoteDepth = 0
        var quoteIDs: [Int] = []      // enclosing block quotes, outermost first
        var isListItem = false
        var text = NSMutableAttributedString()
    }

    nonisolated static func renderProse(_ text: String, isDark: Bool, fontSize: CGFloat = ClaudeType.prose.size, color: NSColor? = nil) -> NSAttributedString {
        let source = HTMLComments.strip(text)
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .full
        options.failurePolicy = .returnPartiallyParsedIfPossible
        guard let parsed = try? AttributedString(markdown: source, options: options) else {
            return NSAttributedString(string: source, attributes: [.font: ClaudeFonts.nsFont(size: fontSize, cssWeight: 400),
                                                                   .foregroundColor: color ?? ClaudeTheme.textPrimaryNS])
        }

        let body = color ?? ClaudeTheme.textPrimaryNS
        let secondary = ClaudeTheme.textSecondaryNS
        let em = fontSize
        let flow = 0.75 * em
        let bodyLine = fontSize * ClaudeType.prose.lineHeight / ClaudeType.prose.size
        let headScale: [CGFloat] = [1.75, 1.375, 1.125, 1]
        let headLeading: [CGFloat] = [1.25, 1.25, 1.3, 1.3]
        let headTop: [CGFloat] = [3, 2.5, 2, 1.667]

        func baseFont(_ scale: CGFloat, weight: CGFloat, bold: Bool, italic: Bool, mono: Bool) -> NSFont {
            var f = ClaudeFonts.nsFont(size: em * scale, cssWeight: bold ? max(weight, 600) : weight, mono: mono)
            if italic { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
            return f
        }

        var blocks: [Block] = []
        var currentID: Int?
        var current = Block()
        var started = false
        var seenItems = Set<Int>()
        func flush() { if started { blocks.append(current) }; started = false }

        for run in parsed.runs {
            // Innermost block first; its identity names the block, the rest give the context.
            let comps = run.presentationIntent?.components ?? []
            let id = comps.first?.identity ?? 0
            if !started || id != currentID {
                flush()
                current = Block()
                currentID = id
                started = true
                var orderedAt: [Int: Bool] = [:]
                var depth = 0
                for c in comps.reversed() {
                    switch c.kind {
                    case .orderedList: orderedAt[depth] = true; depth += 1
                    case .unorderedList: orderedAt[depth] = false; depth += 1
                    case .blockQuote: current.quoteDepth += 1; current.quoteIDs.append(c.identity)
                    case .listItem(let ordinal):
                        current.isListItem = true
                        let ordered = orderedAt[max(0, depth - 1)] ?? false
                        current.marker = ordered ? "\(ordinal)." : "\u{2022}"
                    case .header(let level): current.kind = .heading(min(max(level, 1), 4))
                    case .codeBlock: current.kind = .code
                    case .thematicBreak: current.kind = .rule
                    default: break
                    }
                }
                current.listDepth = depth
                // Only the first block inside a list item carries the marker.
                if let item = comps.first(where: { if case .listItem = $0.kind { return true }; return false }),
                   !seenItems.insert(item.identity).inserted {
                    current.marker = nil
                }
            }
            let inline = run.inlinePresentationIntent ?? []
            let piece = String(parsed[run.range].characters)
            if inline.contains(.softBreak) || inline.contains(.lineBreak) {
                // The reference renders markdown with breaks:true: a newline is a line break.
                current.text.append(NSAttributedString(string: "\u{2028}", attributes: [.font: baseFont(1, weight: 400, bold: false, italic: false, mono: false)]))
                continue
            }
            var scale: CGFloat = 1
            var weight: CGFloat = 400 // zoom:raw
            if case .heading(let l) = current.kind { scale = headScale[l - 1]; weight = 600 }
            let isCode = inline.contains(.code) || current.kind == .code
            if isCode && current.kind != .code { scale *= 0.9 }
            let font = baseFont(scale, weight: weight, bold: inline.contains(.stronglyEmphasized), italic: inline.contains(.emphasized), mono: isCode)
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: current.quoteDepth > 0 ? secondary : body]
            if inline.contains(.strikethrough) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if inline.contains(.code) && current.kind != .code {
                // `padding: 1px 4px` of the reference: narrow no-break spaces carry the horizontal padding
                // (no-break, so a line never wraps between the pad and the code and leaves an empty chip)
                // (kerned up to 4px), ProseLayoutManager paints the rounded box behind the run.
                attrs[.proseCode] = true
                var padAttrs = attrs
                let thin = ("\u{202F}" as NSString).size(withAttributes: [.font: font]).width
                padAttrs[.kern] = max(0, 4.z - thin)
                current.text.append(NSAttributedString(string: "\u{202F}", attributes: padAttrs))
                current.text.append(NSAttributedString(string: piece, attributes: attrs))
                current.text.append(NSAttributedString(string: "\u{202F}", attributes: padAttrs))
                continue
            }
            if let url = run.link {
                attrs[.link] = url
                attrs[.foregroundColor] = DT.C.cdsTextAccentNS
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                // Claude.app `a,.prose-link`: line colour = color-mix(currentColor 40%, link colour at 41.67%)
                // = the link colour at 0.4 + 0.6 * 0.4167 = 65% alpha; thickness auto. (The CSS 3px
                // underline-offset has no NSAttributedString equivalent.)
                attrs[.underlineColor] = DT.C.cdsTextAccentNS.withAlphaComponent(0.65)
            }
            current.text.append(NSAttributedString(string: piece, attributes: attrs))
        }
        flush()

        // Gaps collapse like CSS margins: the larger of the previous bottom and the next top.
        func gap(_ prev: Block, _ next: Block) -> CGFloat {
            var top = flow
            var bottom = flow
            if case .heading(let l) = next.kind { top = headTop[l - 1] * flow }
            if case .heading = prev.kind { bottom = 0.667 * flow }
            if prev.isListItem && next.isListItem || (prev.listDepth > 0 && next.listDepth > prev.listDepth) { top = 0.333 * flow; bottom = 0.333 * flow }
            if prev.kind == .rule || next.kind == .rule { top = 2 * flow; bottom = 2 * flow }
            return max(top, bottom)
        }

        let out = NSMutableAttributedString()
        let col = 1.5 * em
        for (i, b) in blocks.enumerated() {
            let p = NSMutableParagraphStyle()
            var lead: CGFloat = 0
            switch b.kind {
            case .heading(let l):
                let h = em * headScale[l - 1] * headLeading[l - 1]
                p.minimumLineHeight = h; p.maximumLineHeight = h
            default:
                p.minimumLineHeight = bodyLine; p.maximumLineHeight = bodyLine
            }
            // blockquote: margin-inline-start .5em, 4px bar, padding-inline-start 1em per level.
            if b.quoteDepth > 0 { lead += CGFloat(b.quoteDepth) * ProseLayoutManager.quoteStep(em: em) }
            if b.listDepth > 0 {
                let base = lead + CGFloat(b.listDepth - 1) * col
                p.firstLineHeadIndent = b.marker != nil ? base : base + col
                p.headIndent = base + col
                p.tabStops = [NSTextTab(textAlignment: .left, location: base + col)]
            } else {
                p.firstLineHeadIndent = lead; p.headIndent = lead
            }
            p.paragraphSpacing = i + 1 < blocks.count ? gap(b, blocks[i + 1]) : 0
            let line = NSMutableAttributedString()
            if b.kind == .rule {
                // hr is a 1px border with the break gap on both sides: a 1px-high line that
                // ProseLayoutManager strokes, so the gap is the margins alone.
                p.minimumLineHeight = 1; p.maximumLineHeight = 1
                line.append(NSAttributedString(string: "\u{00A0}", attributes: [
                    .font: ClaudeFonts.nsFont(size: 1, cssWeight: 400), .proseRule: em]))
            } else {
                if let m = b.marker {
                    line.append(NSAttributedString(string: m + "\t", attributes: [
                        .font: ClaudeFonts.nsFont(size: em, cssWeight: 400), .foregroundColor: secondary]))
                }
                line.append(b.text)
            }
            if i + 1 < blocks.count { line.append(NSAttributedString(string: "\n", attributes: [.font: ClaudeFonts.nsFont(size: em, cssWeight: 400)])) }
            line.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: line.length))
            if !b.quoteIDs.isEmpty {
                line.addAttribute(.proseQuote, value: ProseQuote(ids: b.quoteIDs, em: em), range: NSRange(location: 0, length: line.length))
            }
            out.append(line)
        }
        return out
    }
}

extension NSAttributedString.Key {
    /// Inline code run (Bool): drawn with a rounded fill behind it.
    static let proseCode = NSAttributedString.Key("clust.proseCode")
    /// Paragraph inside block quotes (ProseQuote): a bar per level in the indent.
    static let proseQuote = NSAttributedString.Key("clust.proseQuote")
    /// Thematic break (CGFloat em): a hairline across the column.
    static let proseRule = NSAttributedString.Key("clust.proseRule")
}

final class ProseQuote: NSObject {
    let ids: [Int]
    let em: CGFloat
    init(ids: [Int], em: CGFloat) { self.ids = ids; self.em = em }
    override func isEqual(_ object: Any?) -> Bool { (object as? ProseQuote).map { $0.ids == ids && $0.em == em } ?? false }
    override var hash: Int { ids.hashValue }
}

/// Draws the box decorations of Claude.app's `.prose` CSS that text attributes cannot express:
/// the inline code box (fill-ghost-hover, radius 4px, 1px vertical padding around the font's
/// content area), the block quote bar (4px, border-line-muted, at .5em per level, continuous
/// across the paragraphs of one quote) and the hr hairline (1px, inset .375em).
final class ProseLayoutManager: NSLayoutManager {
    static func quoteStep(em: CGFloat) -> CGFloat { 0.5 * em + 4.z + em }

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, let container = textContainers.first, storage.length > 0 else { return }
        let shown = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)

        DT.C.cdsFillGhostHoverNS.setFill()
        storage.enumerateAttribute(.proseCode, in: shown) { v, r, _ in
            guard v != nil else { return }
            let g = glyphRange(forCharacterRange: r, actualCharacterRange: nil)
            enumerateLineFragments(forGlyphRange: g) { rect, _, _, lineGlyphs, _ in
                let sub = NSIntersectionRange(g, lineGlyphs)
                guard sub.length > 0 else { return }
                var box = self.boundingRect(forGlyphRange: sub, in: container)
                if let f = storage.attribute(.font, at: self.characterIndexForGlyph(at: sub.location), effectiveRange: nil) as? NSFont {
                    let baseline = rect.minY + self.location(forGlyphAt: sub.location).y
                    box.origin.y = baseline - f.ascender - 1.z
                    box.size.height = f.ascender - f.descender + 2.z
                }
                NSBezierPath(roundedRect: box.offsetBy(dx: origin.x, dy: origin.y), xRadius: 4.z, yRadius: 4.z).fill()
            }
        }

        // Quote bars span whole quotes, so they are gathered over the full text (a message is
        // small) and clipped by the view to what is being drawn.
        var spans: [String: (level: Int, em: CGFloat, range: NSRange)] = [:]
        storage.enumerateAttribute(.proseQuote, in: NSRange(location: 0, length: storage.length)) { v, r, _ in
            guard let q = v as? ProseQuote else { return }
            for (level, id) in q.ids.enumerated() {
                let key = "\(level):\(id)"
                if let old = spans[key] { spans[key] = (level, q.em, NSUnionRange(old.range, r)) }
                else { spans[key] = (level, q.em, r) }
            }
        }
        if !spans.isEmpty {
            DT.C.cdsBorderLineMutedNS.setFill()
            for s in spans.values {
                let g = glyphRange(forCharacterRange: s.range, actualCharacterRange: nil)
                var top = CGFloat.greatestFiniteMagnitude, bottom: CGFloat = 0
                enumerateLineFragments(forGlyphRange: g) { _, used, _, _, _ in
                    top = min(top, used.minY); bottom = max(bottom, used.maxY)
                }
                guard bottom > top else { continue }
                let x = origin.x + CGFloat(s.level) * Self.quoteStep(em: s.em) + 0.5 * s.em
                NSRect(x: x, y: origin.y + top, width: 4.z, height: bottom - top).fill()
            }
        }

        storage.enumerateAttribute(.proseRule, in: shown) { v, r, _ in
            guard let em = v as? CGFloat else { return }
            let g = glyphRange(forCharacterRange: r, actualCharacterRange: nil)
            let line = lineFragmentRect(forGlyphAt: g.location, effectiveRange: nil)
            let inset = 0.375 * em
            DT.C.cdsBorderLineMutedNS.setFill()
            NSRect(x: origin.x + inset, y: origin.y + line.minY, width: container.size.width - 2 * inset, height: 1).fill()
        }
    }
}
