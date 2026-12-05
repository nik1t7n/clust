import AppKit
import SwiftUI

// MARK: - AppKit pieces of the composer
//
// Why this file exists (2026-12-04, docs/perf/appkit-composer.md): the composer was a SwiftUI view
// around one NSTextView, and every keystroke re-evaluated the whole view (bodies of ~25 nodes, popup
// lists, the footer) because the draft lived in an ObservableObject the view observed. These are the
// small views the AppKit composer is built from: layer-backed, laid out by hand, colours from the
// same tokens (`ClaudeTheme.*NS`, `DT.C.*NS`), every length through `.z`.

/// Flipped, layer-backed view with a token-coloured fill, radius and border that follow the
/// appearance (dynamic NSColors are resolved when the style is applied, and again when the
/// appearance changes).
class CView: NSView {
    override var isFlipped: Bool { true }
    override var allowsVibrancy: Bool { false }

    var fill: NSColor? { didSet { applyStyle() } }
    var radius: CGFloat = 0 { didSet { applyStyle() } }
    var border: NSColor? { didSet { applyStyle() } }
    var borderWidth: CGFloat = 1 { didSet { applyStyle() } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
    }
    required init?(coder: NSCoder) { fatalError() }

    func resolved(_ c: NSColor) -> CGColor {
        var out = c.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { out = c.cgColor }
        return out
    }

    func applyStyle() {
        guard let l = layer else { return }
        l.cornerRadius = radius
        l.backgroundColor = fill.map(resolved)
        l.borderColor = border.map(resolved)
        l.borderWidth = border == nil ? 0 : borderWidth
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
        appearanceDidChange()
    }
    func appearanceDidChange() {}
}


// MARK: Text

enum CFont {
    static func role(_ r: ClaudeType, weight: CGFloat? = nil, mono: Bool = false) -> NSFont {
        ClaudeFonts.nsFont(size: r.size, cssWeight: weight ?? (mono ? 400 : r.defaultWeight), mono: mono)
    }
}

/// One line of text (or a wrapped paragraph) drawn directly: no NSTextField, no cell.
final class CLabel: CView {
    var text: String { didSet { if text != oldValue { natural = nil; needsDisplay = true } } }
    var font: NSFont { didSet { natural = nil; needsDisplay = true } }
    var color: NSColor { didSet { needsDisplay = true } }
    var mode: NSLineBreakMode = .byTruncatingTail
    /// Wrapped paragraphs (the description card, permission rows) set a line spacing.
    var wraps = false
    var lineSpacing: CGFloat = 0
    private var natural: NSSize?

    init(_ text: String = "", role: ClaudeType = .body, weight: CGFloat? = nil, mono: Bool = false, color: NSColor = ClaudeTheme.textPrimaryNS) {
        self.text = text
        self.font = CFont.role(role, weight: weight, mono: mono)
        self.color = color
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    private var attrs: [NSAttributedString.Key: Any] {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = wraps ? .byWordWrapping : mode
        p.lineSpacing = lineSpacing
        return [.font: font, .foregroundColor: color, .paragraphStyle: p]
    }

    /// The font's exact line height (what SwiftUI centres a Text by; `size` rounds it up).
    var lineHeight: CGFloat { font.ascender - font.descender + font.leading }

    /// Size of the text on one line.
    var size: NSSize {
        if let natural { return natural }
        let s = (text as NSString).size(withAttributes: [.font: font])
        let r = NSSize(width: ceil(s.width), height: ceil(font.ascender - font.descender + font.leading))
        natural = r
        return r
    }

    func height(forWidth w: CGFloat) -> CGFloat {
        guard wraps else { return size.height }
        let r = (text as NSString).boundingRect(with: NSSize(width: w, height: .greatestFiniteMagnitude),
                                                options: [.usesLineFragmentOrigin], attributes: attrs)
        return ceil(r.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !text.isEmpty else { return }
        let h = wraps ? bounds.height : min(bounds.height, size.height)
        let y = wraps ? 0 : (bounds.height - h) / 2
        (text as NSString).draw(with: NSRect(x: 0, y: y, width: bounds.width, height: h),
                                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
    }
}

// MARK: Icons

/// A Claude glyph (the Anthropicons font outline). Claude.app draws every icon with this font, so
/// there is no SF Symbol initializer: `fallback` is drawn only when the font itself is missing
/// (Claude.app not installed). uilint refuses SF Symbols in views.
final class CIcon: CView {
    var glyph: CI?
    var px: CGFloat
    var symbol: String?
    var color: NSColor { didSet { needsDisplay = true } }

    init(glyph: CI, px: CGFloat, fallback: String, color: NSColor = ClaudeTheme.textSecondaryNS) {
        self.glyph = glyph; self.px = px; self.symbol = fallback; self.color = color
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    var side: CGFloat { px.z }
    override var intrinsicContentSize: NSSize { NSSize(width: side, height: side) }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        if let glyph, let path = ClaudeIconFont.path(glyph, px: px, stroke: nil) {
            ctx.saveGState()
            ctx.translateBy(x: (bounds.width - side) / 2, y: (bounds.height + side) / 2)
            ctx.scaleBy(x: 1, y: -1)
            ctx.addPath(path)
            ctx.setFillColor(resolved(color))
            ctx.fillPath()
            ctx.restoreGState()
            return
        }
        guard let symbol,
              let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)? // uilint:fallback
                .withSymbolConfiguration(.init(pointSize: side * 0.8, weight: .regular)) else { return }
        let tinted = img.copy() as! NSImage
        tinted.lockFocus()
        color.set()
        NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
        tinted.unlockFocus()
        let r = NSRect(x: (bounds.width - tinted.size.width) / 2, y: (bounds.height - tinted.size.height) / 2,
                       width: tinted.size.width, height: tinted.size.height)
        tinted.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

// MARK: Badge pill (`BadgePill`)

final class CBadge: CView {
    let label: CLabel
    init(_ text: String, warning: Bool = false) {
        label = CLabel(text, role: .caption, color: warning ? DT.C.cdsTextWarningNS : ClaudeTheme.textSecondaryNS)
        super.init(frame: .zero)
        fill = ClaudeTheme.bg300NS
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        NSSize(width: label.size.width + 14.z, height: label.size.height + 2.z)
    }
    override func layout() {
        super.layout()
        radius = bounds.height / 2
        label.frame = NSRect(x: 7.z, y: 1.z, width: bounds.width - 14.z, height: bounds.height - 2.z)
    }
}

// MARK: Button

struct CTip {
    var text: String
    var shortcut: String? = nil
    var detail: String? = nil
    var edge: Edge = .bottom
}

/// Hover / pressed / active fill, click, tooltip. Never takes keyboard focus, so a click leaves the
/// text view the first responder.
class CButton: CView {
    /// `.title`: the title row's ghost icon buttons (TitleIconButtonStyle): ghost-button fill on hover
    /// or while active, the selected fill while held.
    enum Style { case ghost, trigger, row, icon, title }
    var style: Style = .ghost { didSet { updateFill() } }
    var onClick: (() -> Void)?
    var onHover: ((Bool) -> Void)?
    var onLayout: ((CButton) -> Void)?
    var tip: CTip? {
        didSet {
            guard let tip else { return }
            let src = tipSource ?? TooltipCenter.Source()
            if tipSource == nil { src.view = self; TooltipCenter.shared.register(src); tipSource = src }
            src.text = tip.text; src.shortcut = tip.shortcut; src.detail = tip.detail; src.edge = tip.edge
        }
    }
    /// What the tooltip audit sees for this button.
    private var tipSource: TooltipCenter.Source?
    /// Fill at rest (a pill that keeps its colour); nil = none.
    var baseFill: NSColor? { didSet { updateFill() } }
    var showsHover = true
    var isActive = false { didSet { updateFill() } }
    var isEnabled = true { didSet { alphaValue = isEnabled ? 1 : CGFloat(DT.N.cdsOpacityDisabled); updateFill() } }
    private(set) var hovering = false { didSet { updateFill() } }
    private(set) var pressed = false { didSet { updateFill() } }
    private let pressedLayer = CALayer()
    private let tipID = UUID()
    private var area: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        pressedLayer.isHidden = true
        pressedLayer.cornerCurve = .continuous
        layer?.addSublayer(pressedLayer)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    /// The whole button is one target, as an NSButton is: its labels and icons are decoration. A
    /// press on the text went to the label, which neither accepts the first mouse nor is the button,
    /// so in a window that was not yet key (just reopened, or the reader came from another app) the
    /// model and permission triggers ignored clicks on their names (2026-12-04).
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let v = super.hitTest(point) else { return nil }
        if v === self || v is CButton || v is NSControl || v is NSText || v is NSScrollView { return v }
        var p = v.superview
        while let s = p, s !== self { if s is CButton || s is NSControl || s is NSScrollView { return v }; p = s.superview }
        return self
    }

    private var hoverColor: NSColor {
        switch style {
        case .ghost: return ClaudeTheme.bg300NS          // --cds-fill-ghost-hover
        case .trigger: return DT.C.cdsFillButtonGhostHoverNS
        case .row: return ClaudeTheme.bg300NS
        case .icon: return DT.C.cdsFillButtonGhostHoverNS  // ClaudeIconButtonStyle
        case .title: return DT.C.cdsFillButtonGhostHoverNS
        }
    }

    func updateFill() {
        let on = isEnabled
        if style == .title {
            fill = pressed && on ? DT.C.cdsFillGhostSelectedNS : ((isActive || hovering) && on ? hoverColor : baseFill)
            pressedLayer.isHidden = true
            return
        }
        if isActive && (style == .trigger || style == .icon) { fill = DT.C.cdsFillGhostSelectedNS }
        else if pressed && style == .row { fill = DT.C.cdsFillGhostSelectedNS }
        else if (hovering || pressed) && on && showsHover { fill = hoverColor }
        else { fill = baseFill }
        pressedLayer.isHidden = !(pressed && (style == .ghost || style == .icon))
        pressedLayer.backgroundColor = resolved(style == .icon ? DT.C.cdsFillGhostHoverNS : ClaudeTheme.bg300NS)
        pressedLayer.cornerRadius = radius
    }

    override func applyStyle() {
        super.applyStyle()
        pressedLayer.frame = bounds
    }

    override func layout() {
        super.layout()
        pressedLayer.frame = bounds
        onLayout?(self)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(a)
        area = a
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        onHover?(true)
        if let tip {
            TooltipCenter.shared.hover(id: tipID, text: tip.text, shortcut: tip.shortcut, detail: tip.detail, from: self, edge: tip.edge)
        }
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        onHover?(false)
        TooltipCenter.shared.leave(id: tipID)
    }

    /// Shows the tooltip again with its new text (a copy button turning into "Copied").
    func refreshTip() {
        guard hovering, let tip else { return }
        TooltipCenter.shared.hover(id: tipID, text: tip.text, shortcut: tip.shortcut, detail: tip.detail, from: self, edge: tip.edge)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { TooltipCenter.shared.leave(id: tipID) }
    }

    override func mouseDown(with event: NSEvent) {
        ClickTrace.log("button down \(accessibilityLabel() ?? "?") enabled=\(isEnabled)")
        guard isEnabled else { return }
        pressed = true
        TooltipCenter.shared.dismissAll()
    }

    override func mouseUp(with event: NSEvent) {
        guard pressed else { return }
        pressed = false
        let p = convert(event.locationInWindow, from: nil)
        ClickTrace.log("button up \(accessibilityLabel() ?? "?") inside=\(bounds.contains(p)) click=\(onClick != nil)")
        if bounds.contains(p) { onClick?() }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    /// A button is named by what it says: an explicit label, else its visible text, else its tooltip.
    /// The model and permission triggers had no name at all (VoiceOver read "button"; the behaviour
    /// contract's "every button has a name" found them, 2026-12-04).
    override func accessibilityLabel() -> String? {
        if let l = super.accessibilityLabel(), !l.isEmpty { return l }
        func words(_ v: NSView) -> [String] {
            v.subviews.flatMap { s -> [String] in
                if s.isHidden { return [] }
                if let l = s as? CLabel { return l.text.isEmpty ? [] : [l.text] }
                return s is CButton ? [] : words(s)
            }
        }
        let shown = words(self).joined(separator: " ")
        return shown.isEmpty ? tip?.text : shown
    }
    override func accessibilityHelp() -> String? {
        if let h = super.accessibilityHelp(), !h.isEmpty { return h }
        guard let tip else { return nil }
        return [tip.text, tip.detail, tip.shortcut].compactMap { $0 }.joined(separator: " ")
    }
    override func accessibilityPerformPress() -> Bool { onClick?(); return onClick != nil }
}

/// The size a row lays a view out at: a label's text, else the view's intrinsic size.
func naturalSize(_ v: NSView) -> NSSize {
    if let l = v as? CLabel { return l.size }
    let s = v.intrinsicContentSize
    return s.width == NSView.noIntrinsicMetric ? v.frame.size : s
}

// MARK: Surfaces

/// A menu card (`MenuSurface`): popover surface, 14 px radius, subtle border, soft shadow.
/// `shadowY` is SwiftUI's `y` (positive = down), so the values of the old views carry over.
final class CSurface: CView {
    private let shadowY: CGFloat
    init(radius r: CGFloat = 14.z, shadowRadius: CGFloat = 16.z, shadowY: CGFloat = 4.z) {
        self.shadowY = shadowY
        super.init(frame: .zero)
        fill = ClaudeTheme.bg000NS
        radius = r
        border = ClaudeTheme.borderSubtleNS
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.28
        layer?.shadowRadius = shadowRadius
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        layer?.shadowOffset = CGSize(width: 0, height: (layer?.contentsAreFlipped() ?? false) ? shadowY : -shadowY)
    }
}

final class CDivider: CView {
    override init(frame: NSRect) { super.init(frame: frame); fill = ClaudeTheme.borderSubtleNS }
    required init?(coder: NSCoder) { fatalError() }
    static var height: CGFloat { 1 + 8.z }
}

// MARK: Vertical flow

/// Places views top to bottom (the little stacks inside menus).
struct CFlow {
    var y: CGFloat = 0
    let x: CGFloat
    let width: CGFloat
    init(x: CGFloat, y: CGFloat, width: CGFloat) { self.x = x; self.y = y; self.width = width }
    mutating func place(_ v: NSView, height: CGFloat, spacing: CGFloat = 0, inset: CGFloat = 0) {
        v.frame = NSRect(x: x + inset, y: y, width: width - 2 * inset, height: height)
        y += height + spacing
    }
}

// MARK: Overlay layer for menus

/// One transparent view over the whole window content that holds the open menu (it must not be
/// clipped by the composer's bounds). Clicks fall through everywhere except on the menu.
final class CMenuLayer: CView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let v = super.hitTest(point)
        return v === self ? nil : v
    }

    /// The layer lives in the window's frame view, right above the content view, never inside it.
    /// Why (2026-12-04): the content view is SwiftUI's hosting view, which owns the order of its
    /// layers; a view added into it was first in the view list (and in every snapshot) but was
    /// composited under the window's AppKit shell, so in the owner's window the composer menus
    /// opened and closed on click without ever being seen.
    static func attach(to window: NSWindow) -> CMenuLayer? {
        guard let content = window.contentView, let frameView = content.superview else { return nil }
        if let l = frameView.subviews.first(where: { $0 is CMenuLayer }) as? CMenuLayer { return l }
        let l = CMenuLayer(frame: content.frame)
        l.autoresizingMask = [.width, .height]
        frameView.addSubview(l, positioned: .above, relativeTo: content)
        return l
    }

    /// Fade with a Core Animation opacity animation on the layer (the model value changes at once, so
    /// a window that never draws still ends in the right state).
    func fade(_ v: NSView, in show: Bool, done: (() -> Void)? = nil) {
        let e = DT.E.cdsEaseSnap
        v.wantsLayer = true
        let from: Float = show ? 0 : 1
        v.alphaValue = show ? 1 : 0
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = from
        a.toValue = show ? 1 : 0
        a.duration = DT.T.cdsDurSnap
        a.timingFunction = CAMediaTimingFunction(controlPoints: Float(e.x1), Float(e.y1), Float(e.x2), Float(e.y2))
        v.layer?.add(a, forKey: "fade")
        if let done { DispatchQueue.main.asyncAfter(deadline: .now() + DT.T.cdsDurSnap, execute: done) }
    }
}

// MARK: Virtual list (slash and @ menus)

/// A list of fixed-height rows that draws only what is visible: a 100-command list costs as much
/// as the ten rows on screen.
final class CListView: CView {
    var rowHeight: CGFloat = 30.z
    /// Space above the first and below the last row.
    var inset: CGFloat = 0
    var count = 0 { didSet { setFrameSize(NSSize(width: frame.width, height: contentHeight)) } }
    var highlighted = 0 { didSet { if oldValue != highlighted { setNeedsDisplay(rowRect(oldValue)); setNeedsDisplay(rowRect(highlighted)) } } }
    var drawRow: ((Int, NSRect, Bool) -> Void)?
    var onPick: ((Int) -> Void)?
    var onHighlight: ((Int) -> Void)?
    private var area: NSTrackingArea?
    var contentHeight: CGFloat { CGFloat(count) * rowHeight + 2 * inset }

    func rowRect(_ i: Int) -> NSRect { NSRect(x: 0, y: inset + CGFloat(i) * rowHeight, width: bounds.width, height: rowHeight) }

    override func draw(_ dirtyRect: NSRect) {
        guard rowHeight > 0, count > 0 else { return }
        let first = max(0, Int((dirtyRect.minY - inset) / rowHeight))
        let last = min(count - 1, Int((dirtyRect.maxY - inset) / rowHeight))
        guard first <= last else { return }
        for i in first...last { drawRow?(i, rowRect(i), i == highlighted) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(a)
        area = a
    }

    private func index(at event: NSEvent) -> Int? {
        let p = convert(event.locationInWindow, from: nil)
        let i = Int((p.y - inset) / rowHeight)
        return p.y >= inset && (0..<count).contains(i) ? i : nil
    }

    override func mouseMoved(with event: NSEvent) {
        if let i = index(at: event), i != highlighted { highlighted = i; onHighlight?(i) }
    }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { if let i = index(at: event) { onPick?(i) } }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func scrollToHighlighted() { scrollToVisible(rowRect(highlighted)) }
    func scrollToTop() { scrollToVisible(NSRect(x: 0, y: 0, width: 1, height: 1)) }
}

