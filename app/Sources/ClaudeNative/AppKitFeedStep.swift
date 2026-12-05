import AppKit
import SwiftUI

/// The body of a step opened inside a native run (`ToolRunCell` open): what `ToolStepBody` and
/// `ThinkingBody` show, drawn by the run row itself. Pieces are laid out once per width on main with
/// TextKit at SwiftUI's line pitch (`FeedTextMetrics`), so the opened cell is as tall as the hosted one.
struct FeedStepBody: Equatable {
    enum Tone: Equatable { case secondary, muted, danger }
    enum Text: Equatable {
        /// Command, input or output: the code type with its line spacing, wrapped.
        case code(String, Tone)
        /// An edit: `MarkdownRenderer.renderEditDiff`.
        case diff(old: String, new: String)
        /// A thought: the thinking markdown in body secondary (`SelectableProse`).
        case thinking(String)
        var isThinking: Bool { if case .thinking = self { true } else { false } }
    }
    struct Copy: Equatable { var label: String; var text: String }
    indirect enum Piece: Equatable {
        /// One line of body text.
        case line(String, Tone)
        /// The tool's name, with "Copy command" at the right (`HStack { Text; Spacer; copy }`).
        case header(String, copy: Copy?)
        /// Text clamped to `clamp` with its own scroll and fades, the copy button beside it.
        case text(Text, clamp: CGFloat, copy: Copy?)
        /// `HStack(alignment: .top) { VStack(spacing: pad-md) { pieces }; copy }`.
        case group([Piece], copy: Copy?)
    }
    var id: String
    var pieces: [Piece]
    var isDark: Bool

    /// Where everything goes, at one width.
    final class Layout {
        enum Item {
            case line(String, Tone, NSRect)
            case text(FeedProseLayout, clip: NSRect)
            case copy(Copy, NSRect)
        }
        var items: [Item] = []
        var height: CGFloat = 0
    }

    @MainActor func layout(width: CGFloat) -> Layout {
        FeedBlockCache.get("step|\(id)|\(isDark)|\(width)", input: [String(describing: pieces)]) {
            let out = Layout()
            // Keep exact fractional height: ToolRunCard sums open cells in one VStack before the
            // outer row rounds up once (per-body ceil added ~0.5-1.5 pt per open step).
            out.height = place(pieces, spacing: DT.L.cdsPadMd, x: 0, y: 0, width: width, into: out)
            return out
        }
    }

    private static var copySide: CGFloat { DT.L.cdsHControlXs }

    /// Lays the pieces out top to bottom; answers their height.
    @MainActor private func place(_ pieces: [Piece], spacing: CGFloat, x: CGFloat, y: CGFloat, width: CGFloat, into out: Layout) -> CGFloat {
        var top = y
        for (k, p) in pieces.enumerated() {
            if k > 0 { top += spacing }
            top += place(p, x: x, y: top, width: width, into: out)
        }
        return top - y
    }

    @MainActor private func place(_ p: Piece, x: CGFloat, y: CGFloat, width: CGFloat, into out: Layout) -> CGFloat {
        let line = FeedActivityRow.bodyLineHeight()
        let side = Self.copySide, gap = DT.L.cdsPadXs
        switch p {
        case .line(let s, let tone):
            out.items.append(.line(s, tone, NSRect(x: x, y: y, width: width, height: line)))
            return line
        case .header(let s, let copy):
            let h = max(line, copy == nil ? 0 : side)
            out.items.append(.line(s, .secondary, NSRect(x: x, y: y + (h - line) / 2, width: width - (copy == nil ? 0 : side), height: line)))
            if let copy { out.items.append(.copy(copy, NSRect(x: x + width - side, y: y + (h - side) / 2, width: side, height: side))) }
            return h
        case .text(let t, let clamp, let copy):
            let w = max(1, width - (copy == nil ? 0 : side + gap))
            let l = text(t, width: w)
            // SwiftUI rounds each selectable `Text` up to whole points, as `SelectableProse` is.
            let clipH = min(l.height, clamp)
            out.items.append(.text(l, clip: NSRect(x: x, y: y, width: w, height: clipH)))
            if let copy { out.items.append(.copy(copy, NSRect(x: x + w + gap, y: y, width: side, height: side))) }
            return max(clipH, copy == nil ? 0 : side)
        case .group(let inner, let copy):
            let w = max(1, width - (copy == nil ? 0 : side + gap))
            let h = place(inner, spacing: DT.L.cdsPadMd, x: x, y: y, width: w, into: out)
            if let copy { out.items.append(.copy(copy, NSRect(x: x + w + gap, y: y, width: side, height: side))) }
            return max(h, copy == nil ? 0 : side)
        }
    }

    @MainActor private func text(_ t: Text, width: CGFloat) -> FeedProseLayout {
        switch t {
        case .code(let s, let tone):
            let m = FeedTextMetrics.of("stepcode", proposed: true) {
                AnyView(SwiftUI.Text($0).font(.claude(.code, mono: true)).lineSpacing(ClaudeType.code.lineSpacing).textSelection(.enabled))
            }
            let a = NSAttributedString(string: String(s.prefix(20_000)), attributes: [
                .font: ClaudeFonts.nsFont(size: ClaudeType.code.size, cssWeight: 400, mono: true), .foregroundColor: Self.color(tone),
            ])
            return FeedProseLayout.build(FeedTextMetrics.fixed(a, m), width: width, trim: m.trim)
        case .diff(let o, let n):
            let m = FeedTextMetrics.of("diff", proposed: true) { s in
                let ns = MarkdownRenderer.renderEditDiff(oldString: s, newString: "", isDark: false)
                return AnyView(SwiftUI.Text((try? AttributedString(ns, including: \.appKit)) ?? AttributedString(s)))
            }
            let a = MarkdownRenderer.renderEditDiff(oldString: String(o.prefix(20_000)), newString: String(n.prefix(20_000)), isDark: isDark)
            return FeedProseLayout.build(FeedTextMetrics.fixed(a, m), width: width, trim: m.trim)
        case .thinking(let s):
            return FeedProseLayout.build(FeedProseSource(text: s, isDark: isDark, streaming: false, style: .thought), width: width)
        }
    }

    @MainActor static func color(_ tone: Tone) -> NSColor {
        switch tone {
        case .secondary: ClaudeTheme.textSecondaryNS
        case .muted: ClaudeTheme.textMutedNS
        case .danger: ClaudeTheme.dangerNS
        }
    }
}

/// A clamped text: its own vertical scroll with the eased `.scroll-fade-y` edges; a wheel that it
/// cannot use (the text fits) goes on to the feed.
@MainActor final class FeedClampScroll: NSScrollView {
    private let fade = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        verticalScrollElasticity = .none
        horizontalScrollElasticity = .none
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification, object: contentView)
        wantsLayer = true
        layer?.mask = fade
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private var scrolls: Bool { (documentView?.frame.height ?? 0) > bounds.height + 0.5 }

    override func scrollWheel(with event: NSEvent) {
        if scrolls, abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) { super.scrollWheel(with: event) }
        else { nextResponder?.scrollWheel(with: event) }
    }

    @objc private func moved() { updateFade() }

    func updateFade() {
        guard let doc = documentView else { return }
        let b = contentView.bounds
        let size = ClaudeClamp.fadeSize
        let top = min(max(0, b.minY), size), bottom = min(max(0, doc.frame.height - b.maxY), size)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        fade.frame = bounds
        if fade.sublayers?.count != 3 { fade.sublayers = (0..<3).map { _ in CAGradientLayer() } }
        let parts = fade.sublayers as? [CAGradientLayer] ?? []
        let ramp = [0, 0.05, 0.15, 0.30, 0.50, 0.70, 0.85, 1].map { NSColor.black.withAlphaComponent($0).cgColor }
        let h = bounds.height, w = bounds.width
        let yUp = !(layer?.contentsAreFlipped() ?? false)
        // Top fade sits at y = h - top in y-up space, or y = 0 in y-down space.
        parts[0].colors = ramp; parts[0].startPoint = CGPoint(x: 0.5, y: yUp ? 1 : 0); parts[0].endPoint = CGPoint(x: 0.5, y: yUp ? 0 : 1)
        parts[0].frame = CGRect(x: 0, y: yUp ? h - top : 0, width: w, height: top)
        parts[1].colors = [NSColor.black.cgColor, NSColor.black.cgColor]
        parts[1].frame = CGRect(x: 0, y: yUp ? bottom : top, width: w, height: max(0, h - top - bottom))
        parts[2].colors = ramp; parts[2].startPoint = CGPoint(x: 0.5, y: yUp ? 0 : 1); parts[2].endPoint = CGPoint(x: 0.5, y: yUp ? 1 : 0)
        parts[2].frame = CGRect(x: 0, y: yUp ? 0 : h - bottom, width: w, height: bottom)
        CATransaction.commit()
    }
}

/// An opened step's body in a native run: text pieces in clamped scrolls, single lines drawn, copy
/// buttons (AppKit, made when the body is shown) that appear while the cell is hovered.
@MainActor final class FeedStepBodyView: NSView {
    let hover = FeedHover()
    private var shown: FeedStepBody.Layout?
    private var clips: [(scroll: FeedClampScroll, doc: FeedFlippedView, box: FeedTextBox)] = []
    private var copies: [CCopyButton] = []
    private var copyTexts: [String] = []
    var onSettle: ((TextSelectionInfo?) -> Void)?
    var openURL: ((URL) -> Void)?

    override var isFlipped: Bool { true }

    func show(_ l: FeedStepBody.Layout) {
        guard l !== shown else { return }
        shown = l
        var c = 0, k = 0
        for item in l.items {
            switch item {
            case .line: break
            case .text(let t, let r):
                if c == clips.count {
                    let s = FeedClampScroll(frame: .zero), d = FeedFlippedView(), b = FeedTextBox()
                    s.documentView = d
                    d.addSubview(b.view)
                    addSubview(s)
                    clips.append((s, d, b))
                }
                let e = clips[c]
                e.scroll.isHidden = false
                e.box.configure(onSettle: onSettle, openURL: openURL)
                e.box.show(t)
                e.scroll.frame = r
                e.doc.frame = NSRect(x: 0, y: 0, width: r.width, height: t.height)
                e.box.place(at: .zero)
                e.box.view.frame.size.width = r.width
                e.scroll.contentView.scroll(to: .zero)
                e.scroll.updateFade()
                c += 1
            case .copy(let copy, let r):
                if k == copies.count {
                    copyTexts.append("")
                    let i = k
                    let h = feedHoverCopy(copy.label, hover: hover) { [weak self] in self?.copyTexts[i] ?? "" }
                    addSubview(h)
                    copies.append(h)
                    if hover.onChange == nil { hover.onChange = { [weak self] on in feedShowCopies(self?.copies ?? [], on) } }
                }
                copies[k].setLabel(copy.label)
                copyTexts[k] = copy.text
                copies[k].isHidden = false
                copies[k].frame = r
                k += 1
            }
        }
        for e in clips.dropFirst(c) { e.box.clear(); e.scroll.isHidden = true }
        for h in copies.dropFirst(k) { h.isHidden = true }
        needsDisplay = true
    }

    func clear() {
        shown = nil
        for e in clips { e.box.clear(); e.scroll.isHidden = true }
        hover.on = false
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let shown, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let font = ClaudeFonts.nsFont(size: ClaudeType.body.size, cssWeight: ClaudeType.body.defaultWeight)
        for item in shown.items {
            guard case .line(let s, let tone, let r) = item else { continue }
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: FeedStepBody.color(tone)]))
            let textH = font.ascender - font.descender
            ctx.saveGState()
            ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            ctx.textPosition = CGPoint(x: r.minX, y: r.minY + (r.height - textH) / 2 + font.ascender)
            if let cut = CTLineCreateTruncatedLine(line, Double(r.width), .end, nil) { CTLineDraw(cut, ctx) } else { CTLineDraw(line, ctx) }
            ctx.restoreGState()
        }
    }
}

extension FeedStepBody {
    /// What `ToolStepBody` / `ThinkingBody` show for a step, as pieces.
    static func of(_ step: ActivityStep, isDark: Bool) -> FeedStepBody {
        switch step.kind {
        case .thinking(let text):
            return FeedStepBody(id: step.id, pieces: [.text(.thinking(text), clamp: ClaudeClamp.output,
                                                             copy: Copy(label: "Copy as quote", text: ThinkingBody.quote(text)))], isDark: isDark)
        case .tool(let t):
            var pieces: [Piece] = []
            let bash = t.category == .bash
            pieces.append(.header(bash ? "Bash" : t.name,
                                  copy: bash && !t.detail.isEmpty ? Copy(label: "Copy command", text: t.detail.hasPrefix("$ ") ? String(t.detail.dropFirst(2)) : t.detail) : nil))
            if let o = t.oldStr, let n = t.newStr {
                pieces.append(.text(.diff(old: o, new: n), clamp: ClaudeClamp.output, copy: nil))
            } else if bash {
                if !t.detail.isEmpty { pieces.append(.text(.code(t.detail, .secondary), clamp: ClaudeClamp.command, copy: nil)) }
                if let out = BashOutput.parse(result: t.result, isError: t.isError) {
                    var inner: [Piece] = []
                    if let code = out.exitCode { inner.append(.line("Exit code \(code)", code != 0 ? .danger : .muted)) }
                    if out.noOutput { inner.append(.line("No output", .muted)) }
                    if !out.text.isEmpty {
                        inner.append(.text(.code(out.text, t.isError && out.exitCode == nil ? .danger : .secondary), clamp: ClaudeClamp.output, copy: nil))
                    }
                    if out.stopped { inner.append(.line("Stopped", .muted)) }
                    pieces.append(.group(inner, copy: out.text.isEmpty ? nil : Copy(label: "Copy output", text: out.text)))
                }
            } else {
                if !t.detail.isEmpty { pieces.append(.text(.code(t.detail, .secondary), clamp: ClaudeClamp.input, copy: nil)) }
                if let r = t.result, !r.isEmpty {
                    pieces.append(.text(.code(r, t.isError ? .danger : .secondary), clamp: ClaudeClamp.output, copy: Copy(label: "Copy output", text: r)))
                }
            }
            return FeedStepBody(id: step.id, pieces: pieces, isDark: isDark)
        }
    }
}
