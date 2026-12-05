import AppKit
import SwiftUI

/// The collapsed activity row ("Ran 3 commands >") drawn natively by the AppKit feed: a third of a
/// transcript, and the row kind whose SwiftUI hosting cost most scroll time (sample profile
/// 2026-12-04: 38% of the main thread in a flick was `NSHostingView.layout`). Why and numbers:
/// docs/perf/feed-engine-bakeoff.md, "Stage 3b".
///
/// It is the classic row's header (`FeedRowView.activityGroup`, not expanded, not streaming, no
/// thumbnails, no "run in background" button), at the same place with the same type and colours:
/// `VStack { HStack { Button { HStack(spacing: 6) { Text(headline); chevron }
/// .padding(.vertical, 3).padding(.leading, 2) } .claudeGhost; Spacer(minLength: 8) } }
/// .padding(.vertical, 2)`. The hover and pressed fills of `ClaudeGhostButtonStyle` are drawn by
/// the row itself. Its height does not depend on the width or on the headline (one line), so it is
/// the height of the same stack measured once with the real SwiftUI text.
struct FeedActivitySpec {
    var headline: String
    var toggle: () -> Void
    /// The opened run (`ToolRunCard` with every step closed): a divided card, a cell per step. Nil
    /// when the run is closed.
    var cells: [FeedActivityCell]? = nil
    var toggleStep: (String) -> Void = { _ in }
    /// The run is open (its chevron points down) even without cells: a lone thought's header.
    var open = false
    /// Live streaming run: accent `⁘` prefix and brighter headline text.
    var streaming = false
    /// Optional trailing "Run in background" button for an active unfinished Bash call at the tail.
    var background: FeedRunInBackgroundButton.Target? = nil
    weak var state: AppState? = nil
}

/// One step of an opened run as `ToolRunCell` shows it closed: its label (danger when a non-bash
/// call failed), the "+a -r" of an edit, a caret on hover.
struct FeedActivityCell: Equatable {
    let id: String
    let label: String
    let failed: Bool
    let diff: String?
    /// The step is open: what it shows under its label.
    var body: FeedStepBody? = nil
}

@MainActor
final class FeedActivityRow: NSView {
    private var headline = ""
    private var toggle: (() -> Void)?
    private var cells: [FeedActivityCell]?
    private var open = false
    private var streaming = false
    private var bgButton: FeedRunInBackgroundButton?
    private var toggleStep: ((String) -> Void)?
    private var hoverCell: Int?
    private var pressedCell: Int?
    private var hovering = false
    private var pressed = false
    private var tracking: NSTrackingArea?
    private var line: CTLine?
    private var lineWidth: CGFloat = 0

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.drawsAsynchronously = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    // MARK: metrics

    private static var font: NSFont { ClaudeFonts.nsFont(size: ClaudeType.body.size, cssWeight: 400) }
    private static var chevronFont: NSFont { ClaudeFonts.nsFont(size: ClaudeType.micro.size, cssWeight: 500) }
    private static var padTop: CGFloat { 2.z + 3.z }
    private static var padLeading: CGFloat { 2.z }
    private static var gap: CGFloat { 6.z }

    /// The row's height: the same stack as the header with the real SwiftUI text, measured once.
    static func height() -> CGFloat {
        if let cached = cachedHeight, cachedZoom == UIZoom.factor { return cached }
        let host = NSHostingView(rootView: Text("Ag").font(.claude(.body, weight: .regular)).lineLimit(1)
            .padding(.vertical, 3.z).padding(.vertical, 2.z))
        let h = ceil(host.fittingSize.height)
        cachedHeight = h
        cachedZoom = UIZoom.factor
        return h
    }
    private static var cachedHeight: CGFloat?
    private static var cachedZoom: CGFloat = 0

    /// The opened run: the header, `VStack(spacing: 6)`, the card padded `top: cds-pad-xs,
    /// bottom: 6`, cells of one text line padded `cds-pad-sm` and 1 pt dividers between them.
    static func height(cells n: Int) -> CGFloat {
        guard n > 0 else { return height() }
        return ceil(cardTop() + CGFloat(n) * cellHeight() + CGFloat(n - 1) + 6.z + 2.z)
    }

    /// With open steps: an open cell is `VStack(spacing: cds-pad-sm) { label; body }` padded sm.
    static func height(cells: [FeedActivityCell]?, width: CGFloat) -> CGFloat {
        guard let cells, !cells.isEmpty else { return height() }
        if !cells.contains(where: { $0.body != nil }) { return height(cells: cells.count) }
        return ceil(cardTop() + cells.reduce(0) { $0 + cellHeight($1, width: width) } + CGFloat(cells.count - 1) + 6.z + 2.z)
    }
    static func bodyWidth(_ width: CGFloat) -> CGFloat { max(1, width - 4.z - 2 * DT.L.cdsPadMd) }
    static func cellHeight(_ c: FeedActivityCell, width: CGFloat) -> CGFloat {
        guard let b = c.body else { return cellHeight() }
        return cellHeight() + DT.L.cdsPadSm + b.layout(width: bodyWidth(width)).height
    }
    static func bodyLineHeight() -> CGFloat { cellHeight() - 2 * DT.L.cdsPadSm }
    private static func cardTop() -> CGFloat {
        // Exact unrounded header inside VStack: outer top 2 + header (body + 6) + spacing 6 + card top pad.
        2.z + (bodyLineHeight() + 6.z) + 6.z + DT.L.cdsPadXs
    }
    static func cellHeight() -> CGFloat {
        if let cached = cachedCell, cachedCellZoom == UIZoom.factor { return cached }
        // Measure 20 stacked cells so NSHostingView's single-view ceil doesn't add ~0.5 pt per cell.
        let host = NSHostingView(rootView: VStack(spacing: 0) {
            ForEach(0..<20, id: \.self) { _ in
                Text("Ag").font(.claude(.body)).lineLimit(1).padding(.vertical, DT.L.cdsPadSm)
            }
        })
        let h = host.fittingSize.height / 20
        cachedCell = h
        cachedCellZoom = UIZoom.factor
        return h
    }
    private static var cachedCell: CGFloat?
    private static var cachedCellZoom: CGFloat = 0
    private static var cellFont: NSFont { ClaudeFonts.nsFont(size: ClaudeType.body.size, cssWeight: ClaudeType.body.defaultWeight) }
    private static var diffFont: NSFont { ClaudeFonts.nsFont(size: ClaudeType.caption.size, cssWeight: 400, mono: true) }

    // MARK: content

    func configure(_ spec: FeedActivitySpec) {
        toggle = spec.toggle
        toggleStep = spec.toggleStep
        if spec.open != open { open = spec.open; needsDisplay = true }
        if spec.streaming != streaming { streaming = spec.streaming; line = nil; needsDisplay = true }
        if spec.cells != cells {
            cells = spec.cells
            hoverCell = nil
            needsDisplay = true
        }
        if let t = spec.background {
            let b = bgButton ?? {
                let v = FeedRunInBackgroundButton()
                v.onSize = { [weak self] in self?.layoutBgButton() }
                addSubview(v)
                bgButton = v
                return v
            }()
            b.bind(t, state: spec.state)
            layoutBgButton()
        } else {
            bgButton?.bind(nil, state: nil)
        }
        layoutBodies()
        if spec.headline != headline {
            headline = spec.headline
            line = nil
            setAccessibilityLabel(spec.headline)
            needsDisplay = true
        }
    }

    private func layoutBgButton() {
        guard let b = bgButton, !b.isHidden else { return }
        let s = b.intrinsicContentSize
        let h = Self.height()
        b.frame = NSRect(x: max(0, bounds.width - s.width), y: (h - s.height) / 2, width: s.width, height: s.height)
    }

    /// Open steps' bodies, by cell index.
    private var bodies: [Int: FeedStepBodyView] = [:]
    private var spareBodies: [FeedStepBodyView] = []
    var onSettle: ((TextSelectionInfo?) -> Void)?
    var openURL: ((URL) -> Void)?
    private var tops: [CGFloat] = []
    private var heightsOfCells: [CGFloat] = []

    override func layout() { super.layout(); layoutBgButton(); layoutBodies() }
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize.width != frame.width
        super.setFrameSize(newSize)
        if changed {
            layoutBgButton()
            if cells != nil { layoutBodies() }
        }
    }

    /// The cells' places at the current width, and the open ones' bodies in them.
    private func layoutBodies() {
        let w = bounds.width
        tops = []; heightsOfCells = []
        var y = Self.cardTop()
        var used = Set<Int>()
        for (i, c) in (cells ?? []).enumerated() {
            let h = Self.cellHeight(c, width: w)
            tops.append(y); heightsOfCells.append(h)
            if let b = c.body {
                let v = bodies[i] ?? { let v = spareBodies.popLast() ?? FeedStepBodyView(); v.isHidden = false; addSubview(v); bodies[i] = v; return v }()
                v.onSettle = onSettle; v.openURL = openURL
                let l = b.layout(width: Self.bodyWidth(w))
                v.frame = NSRect(x: 4.z + DT.L.cdsPadMd, y: y + Self.cellHeight(), width: Self.bodyWidth(w), height: l.height)
                v.show(l)
                v.hover.on = hoverCell == i
                used.insert(i)
            }
            y += h + 1
        }
        for (i, v) in bodies where !used.contains(i) { v.clear(); v.isHidden = true; spareBodies.append(v); bodies[i] = nil }
    }

    func clear() {
        for (_, v) in bodies { v.clear(); v.isHidden = true; spareBodies.append(v) }
        bodies = [:]
        toggle = nil
        toggleStep = nil
        cells = nil
        streaming = false
        bgButton?.bind(nil, state: nil)
        hoverCell = nil
        pressedCell = nil
        hovering = false
        pressed = false
        isHidden = true
    }

    private func textLine() -> CTLine {
        if let line { return line }
        let attributed = NSMutableAttributedString()
        if streaming {
            let bold = ClaudeFonts.nsFont(size: ClaudeType.body.size, cssWeight: 700)
            attributed.append(NSAttributedString(string: "⁘ ", attributes: [.font: bold, .foregroundColor: ClaudeTheme.accentNS]))
        }
        let color = streaming
            ? ClaudeTheme.textPrimaryNS.withAlphaComponent(0.84)
            : DT.C.cdsTextSecondaryNS.withAlphaComponent(DT.C.cdsTextSecondaryNS.alphaComponent * 0.88)
        attributed.append(NSAttributedString(string: headline, attributes: [.font: Self.font, .foregroundColor: color]))
        let l = CTLineCreateWithAttributedString(attributed)
        line = l
        lineWidth = CGFloat(CTLineGetTypographicBounds(l, nil, nil, nil))
        return l
    }

    /// The button's label box (the hover and pressed fill) and where its pieces go.
    private struct Geometry { var label: NSRect; var text: NSRect; var chevron: NSRect }
    private func geometry() -> Geometry {
        _ = textLine()
        let f = Self.font
        let textH = ceil(f.ascender - f.descender + f.leading)
        let chevron = Self.chevronImage()
        let cw = chevron?.size.width ?? 0, ch = chevron?.size.height ?? 0
        // The button is as wide as its label, and at most the row less the spacer (8) and the gap (8).
        let room = max(0, bounds.width - 2 * 8.z)
        let tw = min(lineWidth, max(0, room - Self.padLeading - Self.gap - cw))
        let labelW = Self.padLeading + tw + Self.gap + cw
        let labelH = Self.height() - 2 * 2.z
        let top = 2.z
        let textTop = top + 3.z + (labelH - 6.z - textH) / 2
        return Geometry(
            label: NSRect(x: 0, y: top, width: labelW, height: labelH),
            text: NSRect(x: Self.padLeading, y: textTop, width: tw, height: textH),
            chevron: NSRect(x: Self.padLeading + tw + Self.gap, y: top + (labelH - ch) / 2, width: cw, height: ch)
        )
    }

    private static func chevronImage(open: Bool = false) -> NSImage? {
        ClaudeIconFont.nsImage(open ? .caretDown : .caretRight, px: 12)
    }

    /// The card and its cells, in row coordinates.
    private var cardRect: NSRect {
        let n = CGFloat(cells?.count ?? 0)
        if tops.count != cells?.count ?? 0 { layoutBodies() }
        return NSRect(x: 4.z, y: Self.cardTop(), width: max(0, bounds.width - 4.z), height: heightsOfCells.reduce(0, +) + max(0, n - 1))
    }
    /// The whole cell (its label and an open step's body).
    private func cellRect(_ i: Int) -> NSRect {
        let c = cardRect
        return NSRect(x: c.minX, y: tops[i], width: c.width, height: heightsOfCells[i])
    }
    /// The cell's button: its label line.
    private func headRect(_ i: Int) -> NSRect {
        let r = cellRect(i)
        return NSRect(x: r.minX, y: r.minY, width: r.width, height: Self.cellHeight())
    }
    private func cell(at p: NSPoint) -> Int? {
        guard let cells, cardRect.contains(p) else { return nil }
        return cells.indices.first { cellRect($0).contains(p) }
    }
    private func head(at p: NSPoint) -> Int? {
        cell(at: p).flatMap { headRect($0).contains(p) ? $0 : nil }
    }

    private func drawCard(_ ctx: CGContext) {
        guard let cells, !cells.isEmpty else { return }
        let card = cardRect
        let shape = NSBezierPath(roundedRect: card.insetBy(dx: 0.5, dy: 0.5), xRadius: DT.L.radiusCard - 0.5, yRadius: DT.L.radiusCard - 0.5)
        DT.C.cdsBorderNS.setFill()
        for i in 1..<max(1, cells.count) { NSRect(x: card.minX, y: cellRect(i).minY - 1, width: card.width, height: 1).fill(using: .sourceOver) }
        DT.C.cdsBorderNS.setStroke()
        shape.lineWidth = 1
        shape.stroke()
        let f = Self.cellFont
        let textH = ceil(f.ascender - f.descender + f.leading)
        for (i, c) in cells.enumerated() {
            let r = headRect(i)
            guard r.intersects(ctx.boundingBoxOfClipPath) else { continue }
            let hover = hoverCell == i || pressedCell == i
            let color = c.failed ? ClaudeTheme.dangerNS : (hover ? ClaudeTheme.textPrimaryNS : ClaudeTheme.textSecondaryNS)
            let caret = 12.z
            let left = r.minX + DT.L.cdsPadMd, right = r.maxX - DT.L.cdsPadMd - caret - 6.z
            let top = r.minY + (r.height - textH) / 2
            var x = left
            func draw(_ str: String, _ font: NSFont, _ color: NSColor, max w: CGFloat) -> CGFloat {
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: str, attributes: [.font: font, .foregroundColor: color]))
                let lw = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                ctx.saveGState()
                ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                ctx.textPosition = CGPoint(x: x, y: top + f.ascender)
                if lw > w + 0.5, let cut = CTLineCreateTruncatedLine(line, Double(max(0, w)), .end, nil) { CTLineDraw(cut, ctx) } else { CTLineDraw(line, ctx) }
                ctx.restoreGState()
                return min(lw, w)
            }
            x += draw(c.label, f, color, max: right - x)
            if let d = c.diff, right - x > 6.z {
                x += 6.z
                _ = draw(d, Self.diffFont, ClaudeTheme.successNS, max: right - x)
            }
            if hover || c.body != nil, let path = ClaudeIconFont.path(c.body != nil ? .caretDown : .caretRight, px: 12, stroke: nil) {
                ctx.saveGState()
                ctx.translateBy(x: r.maxX - DT.L.cdsPadMd - caret, y: r.midY + caret / 2)
                ctx.scaleBy(x: 1, y: -1)
                ctx.addPath(path)
                ctx.setFillColor(ClaudeTheme.textSecondaryNS.cgColor)
                ctx.fillPath()
                ctx.restoreGState()
            }
        }
    }

    // MARK: drawing

    override func draw(_ dirtyRect: NSRect) {
        let g = geometry()
        if hovering || pressed {
            DT.C.cdsFillGhostHoverNS.setFill()
            NSBezierPath(roundedRect: g.label, xRadius: DT.L.cdsRadius, yRadius: DT.L.cdsRadius).fill()
            if pressed { NSBezierPath(roundedRect: g.label, xRadius: DT.L.cdsRadius, yRadius: DT.L.cdsRadius).fill() }
        }
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        // Text: one line, cut with an ellipsis when the button is narrower than it.
        ctx.saveGState()
        ctx.clip(to: g.text.insetBy(dx: -1, dy: -4))
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: g.text.minX, y: g.text.minY + Self.font.ascender)
        let l = textLine()
        if lineWidth > g.text.width + 0.5, let cut = CTLineCreateTruncatedLine(l, Double(g.text.width), .end, nil) {
            CTLineDraw(cut, ctx)
        } else {
            CTLineDraw(l, ctx)
        }
        ctx.restoreGState()
        drawCard(ctx)
        // Chevron: the symbol tinted with the secondary text colour at 55%.
        if let img = Self.chevronImage(open: open || cells != nil) {
            let tint = DT.C.cdsTextSecondaryNS.withAlphaComponent(DT.C.cdsTextSecondaryNS.alphaComponent * 0.55)
            img.isTemplate = true
            let tinted = NSImage(size: img.size, flipped: false) { r in
                img.draw(in: r)
                tint.set()
                r.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(in: g.chevron, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }

    // MARK: mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    private func inLabel(_ event: NSEvent) -> Bool {
        geometry().label.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseEntered(with event: NSEvent) { track(event) }
    override func mouseMoved(with event: NSEvent) { track(event) }
    override func mouseExited(with event: NSEvent) { setHover(false); setHoverCell(nil) }

    private func track(_ event: NSEvent) {
        setHover(inLabel(event))
        setHoverCell(cell(at: convert(event.locationInWindow, from: nil)))
    }

    private func setHoverCell(_ i: Int?) {
        guard i != hoverCell else { return }
        let old = hoverCell
        hoverCell = i
        for k in [old, i].compactMap({ $0 }) { setNeedsDisplay(headRect(k)); bodies[k]?.hover.on = k == i }
    }

    private func setHover(_ on: Bool) {
        guard on != hovering else { return }
        hovering = on
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        if let i = head(at: convert(event.locationInWindow, from: nil)), let id = cells?[i].id {
            pressedCell = i
            while let e = window?.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
                if e.type == .leftMouseUp {
                    let fire = head(at: convert(e.locationInWindow, from: nil)) == i
                    pressedCell = nil
                    setNeedsDisplay(headRect(i))
                    if fire { toggleStep?(id) }
                    break
                }
            }
            return
        }
        guard inLabel(event) else { return }
        pressed = true
        needsDisplay = true
        // Follow the press until the button goes up (a drag out of the label cancels it).
        while let e = window?.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            let inside = inLabel(e)
            if pressed != inside { pressed = inside; needsDisplay = true }
            if e.type == .leftMouseUp {
                let fire = pressed
                pressed = false
                needsDisplay = true
                if fire { toggle?() }
                break
            }
        }
    }

    // MARK: accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityPerformPress() -> Bool { toggle?(); return toggle != nil }
}
