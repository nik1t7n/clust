import AppKit
import SwiftUI

/// Native block rows of the AppKit feed: code blocks, tables and the plan checklist. Each is a fixed
/// structure of text pieces whose height the main thread computes directly, with no SwiftUI: the
/// text is laid out by TextKit 1 with its lines fixed at the pitch SwiftUI gives the same `Text`
/// (`FeedTextMetrics`, measured once per zoom with SwiftUI itself), so a native row is as tall as
/// the hosted one and lays out its text where SwiftUI did. Why and numbers: docs/perf/appkit-migration.md,
/// "Native blocks".

// MARK: - text metrics and pieces

/// SwiftUI's line pitch and first-line height for one `Text` style.
@MainActor enum FeedTextMetrics {
    struct M {
        let pitch: CGFloat
        let first: CGFloat
        /// TextKit's fixed lines carry the first line's spacing above it, SwiftUI's do not.
        var trim: CGFloat { max(0, pitch - first) }
    }
    private static var cache: [String: M] = [:]
    private static var zoom: CGFloat = 0

    /// `proposed`: measured as a column offers it (a width, the height free), where SwiftUI rounds
    /// each line of a selectable `Text` to whole points; otherwise at its ideal size.
    static func of(_ key: String, proposed: Bool = false, _ text: (String) -> AnyView) -> M {
        if zoom != UIZoom.factor { cache = [:]; zoom = UIZoom.factor }
        if let m = cache[key] { return m }
        func height(_ s: String) -> CGFloat {
            proposed ? NSHostingView(rootView: text(s).frame(width: 2000.z, alignment: .leading)).fittingSize.height
                : NSHostingView(rootView: text(s).fixedSize()).fittingSize.height
        }
        // The pitch over many lines: SwiftUI rounds each line, two lines alone drift by a fraction.
        let one = height("Mg"), many = height(Array(repeating: "Mg", count: 21).joined(separator: "\n"))
        let m = M(pitch: (many - one) / 20, first: one)
        cache[key] = m
        return m
    }

    /// A code block's text: the highlighter's attributed string (code font) with the code line spacing.
    static var code: M {
        of("code") { s in
            let a = (try? AttributedString(NSAttributedString(string: s, attributes: [.font: MarkdownRenderer.codeFont]), including: \.appKit)) ?? AttributedString(s)
            return AnyView(Text(a).lineSpacing(ClaudeType.code.lineSpacing))
        }
    }
    static var body: M { of("body") { AnyView(Text($0).font(.claude(.body))) } }
    static var bodySemibold: M { of("body600") { AnyView(Text($0).font(.claude(.body, weight: .semibold))) } }

    /// The text with every line at the pitch.
    static func fixed(_ a: NSAttributedString, _ m: M) -> NSAttributedString {
        let out = NSMutableAttributedString(attributedString: a)
        let para = NSMutableParagraphStyle()
        para.minimumLineHeight = m.pitch
        para.maximumLineHeight = m.pitch
        out.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: out.length))
        return out
    }

    /// Inline markdown (a table cell, a plan step) as SwiftUI's `Text(AttributedString(markdown:))`
    /// draws it: bold, italic, code spans in the mono face, links, strikethrough.
    static func inline(_ s: String, size: CGFloat, weight: CGFloat, color: NSColor, strike: Bool = false) -> NSAttributedString {
        let a = TableCellText.inline(s)
        let out = NSMutableAttributedString()
        for run in a.runs {
            let intent = run.inlinePresentationIntent ?? []
            var font = intent.contains(.code) ? ClaudeFonts.nsFont(size: size, cssWeight: 400, mono: true)
                : ClaudeFonts.nsFont(size: size, cssWeight: intent.contains(.stronglyEmphasized) ? max(weight, 700) : weight)
            if intent.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            if strike || intent.contains(.strikethrough) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link { attrs[.link] = link; attrs[.foregroundColor] = ClaudeTheme.accentNS }
            out.append(NSAttributedString(string: String(a[run.range].characters), attributes: attrs))
        }
        return out
    }
}

/// Laid-out text kept per block and width (a block is laid out once, not on every frame it is shown).
@MainActor enum FeedBlockCache {
    private static var store: [String: (input: [String], value: AnyObject)] = [:]
    static func get<T: AnyObject>(_ key: String, input: [String], _ make: () -> T) -> T {
        let k = "\(UIZoom.factor)|\(key)"
        if let hit = store[k], hit.input == input, let v = hit.value as? T { return v }
        if store.count > 600 { store.removeAll(keepingCapacity: true) }
        let v = make()
        store[k] = (input, v)
        return v
    }
}

/// A selectable text view that shows a finished layout (it takes the layout's container; nothing is
/// laid out here), as `FeedProseRow` does for prose.
@MainActor final class FeedTextBox {
    let view: SelectionTextView = .makeProse()
    private(set) var shown: FeedProseLayout?
    private let idleStorage = NSTextStorage()
    private let idleManager = ProseLayoutManager()
    private let idleContainer = NSTextContainer(size: NSSize(width: 1, height: 1))
    private let links = FeedProseDelegate()

    init() {
        idleContainer.lineFragmentPadding = 0
        idleContainer.widthTracksTextView = false
        idleManager.addTextContainer(idleContainer)
        idleStorage.addLayoutManager(idleManager)
        view.delegate = links
    }

    func configure(onSettle: ((TextSelectionInfo?) -> Void)?, openURL: ((URL) -> Void)?) {
        view.onSettle = onSettle
        links.openURL = openURL
    }

    func show(_ l: FeedProseLayout) {
        guard shown !== l else { return }
        detach()
        shown = l
        attach(l.container)
        view.needsDisplay = true
    }

    /// Places the text with its top at `origin` (the trimmed first-line room sits above it).
    func place(at origin: NSPoint) {
        guard let l = shown else { return }
        let f = NSRect(x: origin.x, y: origin.y - l.trim, width: max(1, l.usedWidth), height: l.height + l.trim)
        if view.frame != f { view.frame = f }
    }

    func clear() {
        detach()
        shown = nil
        attach(idleContainer)
        view.onSettle = nil
    }

    /// Lets go of the shown text only if this view still holds it (a layout passes between recycled views).
    private func detach() {
        if let c = shown?.container, c.textView === view { c.textView = nil }
    }
    private func attach(_ c: NSTextContainer) {
        if let old = view.textContainer, old !== c, old.textView === view { old.textView = nil }
        c.textView = view
        if view.textContainer !== c { view.textContainer = c }
    }
}

/// A horizontal scroll inside the vertical feed: vertical wheel gestures go on to the feed.
final class FeedHScroll: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        if !hasHorizontalScroller || abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) {
            nextResponder?.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

final class FeedFlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// A copy button that shows while `hover` is on (and while it says "Copied"), as `ClaudeCopyButton`
/// with `visible: hover.on` did.
@MainActor
func feedHoverCopy(_ label: String, hover: FeedHover, text: @escaping () -> String) -> CCopyButton {
    let c = CCopyButton(label: label)
    c.wantsLayer = true
    c.alphaValue = hover.on ? 1 : 0
    c.text = text
    return c
}

@MainActor
func feedShowCopies(_ copies: [CCopyButton], _ on: Bool) {
    for c in copies { feedFade(c, to: on || c.copied ? 1 : 0, duration: DT.T.cdsDurFast, curve: DT.E.cdsEaseOut) }
}

// MARK: - specs

/// A native block row as the hosting closure describes it.
enum FeedBlockSpec {
    case code(FeedCodeBlock)
    case table(FeedTableBlock)
    case plan(FeedPlanBlock)

    var rowType: FeedBlockRow.Type {
        switch self {
        case .code: FeedCodeRow.self
        case .table: FeedTableRow.self
        case .plan: FeedPlanRow.self
        }
    }

    /// Rounded up as the hosted row's measure is.
    @MainActor func height(width: CGFloat) -> CGFloat {
        ceil(rawHeight(width: width))
    }
    @MainActor private func rawHeight(width: CGFloat) -> CGFloat {
        switch self {
        case .code(let b): b.height()
        case .table(let b): b.layout(width: width).height
        case .plan(let b): b.layout(width: width).height
        }
    }
}

/// The base of a native block row: flipped, layer-backed, recycled by the engine per type.
@MainActor class FeedBlockRow: NSView {
    var onSettle: ((TextSelectionInfo?) -> Void)?
    var openURL: ((URL) -> Void)?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    required init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ spec: FeedBlockSpec, width: CGFloat) {}
    func clear() { isHidden = true }

    /// Text boxes reused across shows: `n` of them, the rest emptied and hidden.
    private var pool: [FeedTextBox] = []
    func boxes(_ n: Int, in parent: NSView? = nil) -> [FeedTextBox] {
        while pool.count < n {
            let b = FeedTextBox()
            (parent ?? self).addSubview(b.view)
            pool.append(b)
        }
        for (i, b) in pool.enumerated() {
            if i < n {
                b.view.isHidden = false
                b.configure(onSettle: onSettle, openURL: openURL)
            } else if b.shown != nil {
                b.clear()
                b.view.isHidden = true
            }
        }
        return Array(pool.prefix(n))
    }
    func clearBoxes() { _ = boxes(0) }
}

// MARK: - code block

/// `FeedRowView.assistantCodeBlock`: a card (`bg-code`, radius 10, `border-subtle`) padded 6 above and
/// below; a 32 tall header (language in caption mono medium at 12, the copy button on hover at the
/// right, trailing 4); the highlighted code, unwrapped, in a horizontal scroll padded 12.
struct FeedCodeBlock {
    let id: String
    let language: String
    let code: String
    let isDark: Bool

    static var outer: CGFloat { 6.z }
    static var header: CGFloat { 32.z }
    static var pad: CGFloat { 12.z }

    @MainActor func layout() -> FeedProseLayout {
        FeedBlockCache.get("code|\(id)|\(isDark)", input: [code, language]) {
            let m = FeedTextMetrics.code
            let a = SyntaxHighlighter.highlight(code: code, language: language, isDark: isDark, font: MarkdownRenderer.codeFont)
            return FeedProseLayout.build(FeedTextMetrics.fixed(a, m), width: 1_000_000, trim: m.trim)
        }
    }
    @MainActor func height() -> CGFloat { 2 * Self.outer + Self.header + 2 * Self.pad + layout().height }
}

final class FeedCodeRow: FeedBlockRow {
    private let scroll = FeedHScroll()
    private let doc = FeedFlippedView()
    private var box: FeedTextBox?
    private var text: FeedProseLayout?
    private var language = ""
    private var label: CTLine?
    private var copyText = ""
    private var copy: CCopyButton?
    private let hover = FeedHover()
    private var tracking: NSTrackingArea?

    required init() {
        super.init()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .none
        scroll.documentView = doc
        addSubview(scroll)
    }

    override func show(_ spec: FeedBlockSpec, width: CGFloat) {
        guard case .code(let b) = spec else { return }
        let l = b.layout()
        let box = box ?? boxes(1, in: doc)[0]
        self.box = box
        box.configure(onSettle: onSettle, openURL: openURL)
        box.view.isHidden = false
        box.show(l)
        text = l
        copyText = b.code
        let lang = b.language.isEmpty ? "code" : b.language
        if lang != language {
            language = lang; label = nil; needsDisplay = true
            setAccessibilityRole(.group)
            setAccessibilityLabel("Code block, \(lang)")
        }
        layoutNow()
    }

    override func clear() {
        box?.clear()
        text = nil
        hover.on = false
        super.clear()
    }

    override func layout() { super.layout(); layoutNow() }

    private var card: NSRect { NSRect(x: 0, y: FeedCodeBlock.outer, width: bounds.width, height: max(0, bounds.height - 2 * FeedCodeBlock.outer)) }

    private func layoutNow() {
        guard let l = text else { return }
        let c = card
        let body = NSRect(x: c.minX + 1, y: c.minY + FeedCodeBlock.header, width: max(0, c.width - 2), height: max(0, c.height - FeedCodeBlock.header - 1))
        if scroll.frame != body { scroll.frame = body }
        let pad = FeedCodeBlock.pad
        let wide = l.usedWidth + 2 * pad > body.width + 0.5
        if scroll.hasHorizontalScroller != wide { scroll.hasHorizontalScroller = wide }
        let docFrame = NSRect(x: 0, y: 0, width: max(body.width, l.usedWidth + 2 * pad), height: body.height)
        if doc.frame != docFrame { doc.frame = docFrame }
        box?.place(at: NSPoint(x: pad - 1, y: pad))
        if let copy {
            let s = copy.intrinsicContentSize
            copy.frame = NSRect(x: c.maxX - 4.z - s.width, y: c.minY + (FeedCodeBlock.header - s.height) / 2, width: s.width, height: s.height)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let c = card
        let r = 10.z
        let shape = NSBezierPath(roundedRect: c, xRadius: r, yRadius: r)
        ClaudeTheme.bgCodeNS.setFill()
        shape.fill()
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        ClaudeTheme.bgCodeHeaderNS.setFill()
        NSRect(x: c.minX, y: c.minY, width: c.width, height: FeedCodeBlock.header).fill()
        NSGraphicsContext.restoreGraphicsState()
        let border = NSBezierPath(roundedRect: c.insetBy(dx: 0.5, dy: 0.5), xRadius: r - 0.5, yRadius: r - 0.5)
        border.lineWidth = 1
        ClaudeTheme.borderSubtleNS.setStroke()
        border.stroke()
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let font = ClaudeFonts.nsFont(size: ClaudeType.caption.size, cssWeight: 500, mono: true)
        let line = label ?? CTLineCreateWithAttributedString(NSAttributedString(string: language, attributes: [
            .font: font, .foregroundColor: ClaudeTheme.textSecondaryNS,
        ]))
        label = line
        let textH = font.ascender - font.descender
        ctx.saveGState()
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: c.minX + 12.z, y: c.minY + (FeedCodeBlock.header - textH) / 2 + font.ascender)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        label = nil
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(t)
        tracking = t
    }
    override func mouseEntered(with event: NSEvent) {
        if copy == nil {
            // Made at the first hover: scrolling past a code block builds no button.
            let h = feedHoverCopy("Copy code", hover: hover) { [weak self] in self?.copyText ?? "" }
            addSubview(h)
            copy = h
            hover.onChange = { [weak self] on in if let c = self?.copy { feedShowCopies([c], on) } }
            layoutNow()
        }
        hover.on = true
    }
    override func mouseExited(with event: NSEvent) { hover.on = false }
}

// MARK: - table

/// `FeedRowView.assistantTable`: padded 6 above and below; a header row of semibold body cells
/// (`HStack(alignment: .top, spacing: 14)`, padded 9 vertically and 2 horizontally), then body rows
/// padded 10, 1 pt `border-subtle` dividers under the header and between rows. Every cell of a row
/// is `.frame(maxWidth: .infinity)`, so a row of m cells splits the width in m equal columns.
struct FeedTableBlock {
    let id: String
    let headers: [String]
    let rows: [[String]]
    let isDark: Bool

    final class Layout {
        struct Row { var cells: [FeedProseLayout]; var xs: [CGFloat]; var top: CGFloat; var pad: CGFloat }
        var rows: [Row] = []
        var dividers: [CGFloat] = []
        var height: CGFloat = 0
    }

    @MainActor func layout(width: CGFloat) -> Layout {
        FeedBlockCache.get("table|\(id)|\(isDark)|\(width)", input: headers + rows.flatMap { $0 + ["\u{1}"] }) {
            let out = Layout()
            let gap = 14.z, inset = 2.z
            var y = 6.z
            @MainActor func row(_ cells: [String], bold: Bool, pad: CGFloat) {
                let m = bold ? FeedTextMetrics.bodySemibold : FeedTextMetrics.body
                let n = max(1, cells.count)
                let colW = max(1, (width - 2 * inset - gap * CGFloat(n - 1)) / CGFloat(n))
                var laid: [FeedProseLayout] = [], xs: [CGFloat] = []
                var h: CGFloat = 0
                for (k, c) in cells.enumerated() {
                    let a = FeedTextMetrics.inline(c, size: ClaudeType.body.size, weight: bold ? 600 : ClaudeType.body.defaultWeight,
                                                   color: bold ? ClaudeTheme.textPrimaryNS : ClaudeTheme.textBodyNS)
                    let l = FeedProseLayout.build(FeedTextMetrics.fixed(a, m), width: colW, trim: m.trim)
                    laid.append(l)
                    xs.append(inset + CGFloat(k) * (colW + gap))
                    h = max(h, c.isEmpty ? 0 : l.height)
                }
                out.rows.append(.init(cells: laid, xs: xs, top: y, pad: pad))
                y += h + 2 * pad
            }
            row(headers, bold: true, pad: 9.z)
            for (k, r) in rows.enumerated() {
                out.dividers.append(y)
                y += 1
                row(r, bold: false, pad: 10.z)
                _ = k
            }
            out.height = y + 6.z
            return out
        }
    }
}

final class FeedTableRow: FeedBlockRow {
    private var table: FeedTableBlock.Layout?

    override func show(_ spec: FeedBlockSpec, width: CGFloat) {
        guard case .table(let b) = spec else { return }
        let l = b.layout(width: width)
        if l !== table {
            table = l; needsDisplay = true
            setAccessibilityRole(.table)
            setAccessibilityLabel("Table, \(b.rows.count) rows")
        }
        let all = boxes(l.rows.reduce(0) { $0 + $1.cells.count })
        var k = 0
        for r in l.rows {
            for (c, cell) in r.cells.enumerated() {
                all[k].show(cell)
                all[k].place(at: NSPoint(x: r.xs[c], y: r.top + r.pad))
                k += 1
            }
        }
    }

    override func clear() {
        clearBoxes()
        table = nil
        super.clear()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let table else { return }
        ClaudeTheme.borderSubtleNS.setFill()
        for y in table.dividers { NSRect(x: 0, y: y, width: bounds.width, height: 1).fill() }
    }
}

// MARK: - plan checklist

/// `FeedRowView.planChecklist` (the todo list `$f`): a bordered card (radius card) padded md across
/// and sm down, 6 above and below it; the title in body secondary, then the steps padded xs, xs
/// apart: a 16 px mark in a `cds-pad-lg` by body-line box, 8, the text (primary while in progress,
/// struck through when done).
struct FeedPlanBlock {
    let id: String
    let title: String?
    let items: [PlanChecklistItem]
    let isDark: Bool

    final class Layout {
        var title: FeedProseLayout?
        var titleTop: CGFloat = 0
        var steps: [(text: FeedProseLayout, top: CGFloat, height: CGFloat, status: PlanChecklistItem.Status)] = []
        var height: CGFloat = 0
    }

    static var markBox: CGFloat { DT.L.cdsPadLg }

    @MainActor func layout(width: CGFloat) -> Layout {
        let input = [title ?? ""] + items.flatMap { [$0.content, $0.status.rawValue] }
        return FeedBlockCache.get("plan|\(id)|\(isDark)|\(width)", input: input) {
            let out = Layout()
            let m = FeedTextMetrics.body
            let inner = max(1, width - 2 * DT.L.cdsPadMd)
            var y = 6.z + DT.L.cdsPadSm
            if let title, !title.isEmpty {
                let a = NSAttributedString(string: title, attributes: [
                    .font: ClaudeFonts.nsFont(size: ClaudeType.body.size, cssWeight: ClaudeType.body.defaultWeight),
                    .foregroundColor: ClaudeTheme.textSecondaryNS,
                ])
                let l = FeedProseLayout.build(FeedTextMetrics.fixed(a, m), width: inner, trim: m.trim)
                out.title = l
                out.titleTop = y
                y += l.height + DT.L.cdsPadXs
            }
            y += DT.L.cdsPadXs
            let textW = max(1, inner - Self.markBox - 8.z)
            for (k, step) in items.enumerated() {
                if k > 0 { y += DT.L.cdsGapXs }
                let color = step.status == .inProgress ? ClaudeTheme.textPrimaryNS : ClaudeTheme.textSecondaryNS
                let a = FeedTextMetrics.inline(step.content, size: ClaudeType.body.size, weight: ClaudeType.body.defaultWeight,
                                               color: color, strike: step.status == .completed)
                let l = FeedProseLayout.build(FeedTextMetrics.fixed(a, m), width: textW, trim: m.trim)
                let h = max(ClaudeType.body.lineHeight, l.height)
                out.steps.append((l, y, h, step.status))
                y += h
            }
            y += DT.L.cdsPadXs + DT.L.cdsPadSm + 6.z
            out.height = y
            return out
        }
    }
}

final class FeedPlanRow: FeedBlockRow {
    private var plan: FeedPlanBlock.Layout?

    override func show(_ spec: FeedBlockSpec, width: CGFloat) {
        guard case .plan(let b) = spec else { return }
        let l = b.layout(width: width)
        if l !== plan {
            plan = l; needsDisplay = true
            setAccessibilityRole(.list)
            setAccessibilityLabel(b.title ?? "Plan")
        }
        let all = boxes((l.title == nil ? 0 : 1) + l.steps.count)
        var k = 0
        let x = DT.L.cdsPadMd
        if let t = l.title {
            all[0].show(t)
            all[0].place(at: NSPoint(x: x, y: l.titleTop))
            k = 1
        }
        for s in l.steps {
            all[k].show(s.text)
            all[k].place(at: NSPoint(x: x + FeedPlanBlock.markBox + 8.z, y: s.top))
            k += 1
        }
    }

    override func clear() {
        clearBoxes()
        plan = nil
        super.clear()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let plan, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let card = NSRect(x: 0, y: 6.z, width: bounds.width, height: max(0, bounds.height - 12.z))
        let r = DT.L.radiusCard
        let border = NSBezierPath(roundedRect: card.insetBy(dx: 0.5, dy: 0.5), xRadius: r - 0.5, yRadius: r - 0.5)
        border.lineWidth = 1
        DT.C.cdsBorderNS.setStroke()
        border.stroke()
        let side = 16.z
        for s in plan.steps {
            let glyph: CI = switch s.status { case .completed: .check; case .inProgress: .dotsCircle; case .pending: .placeholder }
            guard let path = ClaudeIconFont.path(glyph, px: 16, stroke: nil) else { continue }
            let box = NSRect(x: DT.L.cdsPadMd, y: s.top, width: FeedPlanBlock.markBox, height: ClaudeType.body.lineHeight)
            let color = s.status == .inProgress ? ClaudeTheme.textPrimaryNS : ClaudeTheme.textSecondaryNS
            ctx.saveGState()
            ctx.translateBy(x: box.midX - side / 2, y: box.midY + side / 2)
            ctx.scaleBy(x: 1, y: -1)
            ctx.addPath(path)
            ctx.setFillColor(color.cgColor)
            ctx.fillPath()
            ctx.restoreGState()
        }
    }
}
