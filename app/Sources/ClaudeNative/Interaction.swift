import AppKit
import SwiftUI

// MARK: - Shared interaction layer
//
// Claude.app gives every clickable thing the same three states: a quiet resting
// state, a soft fill on hover, and a slightly stronger fill while pressed, plus a
// dark tooltip (with an optional shortcut chip) after a short delay. Before this
// file every button here was `.buttonStyle(.claudeGhost)` with no hover at all, so the
// states live in one place and every control opts in through a style.

enum ClaudeHover {
    /// Ghost/icon buttons: --cds-fill-button-ghost-hover.
    static let buttonFill = DT.C.cdsFillButtonGhostHover
    /// Rows, menu items, list cells: --cds-fill-ghost-hover.
    static let fill = DT.C.cdsFillGhostHover
    /// Selected / open / toggled-on: --cds-fill-ghost-selected.
    static let selected = DT.C.cdsFillGhostSelected
    /// While held Claude.app stacks one more ghost-hover layer (no scale).
    static let pressedLayer = DT.C.cdsFillGhostHover
    /// Claude.app swaps hover backgrounds instantly (only shadows animate, 60 ms).
    static let animation: Animation? = nil
}

// MARK: - Motion
//
// Claude.app animates with CSS transitions, never springs: `ease-out` curves from the
// design tokens with a handful of durations (bundle 18.21953.0: ease-out x514 / --cds-ease-out
// x317, duration-fast x238, duration-base x211, snap x46, slow x17, sheet x9). Every animation
// here goes through one of these roles, so a token change in Claude.app flows in through
// tools/re/update.sh without touching views.
enum ClaudeMotion {
    typealias Curve = (x1: Double, y1: Double, x2: Double, y2: Double)

    static func css(_ e: Curve, _ duration: TimeInterval) -> Animation {
        .timingCurve(e.x1, e.y1, e.x2, e.y2, duration: duration)
    }

    /// Sidebar, environment panel, side drawer, peek overlay (duration-base, cds-ease-out).
    static var panel: Animation { css(DT.E.cdsEaseOut, DT.T.cdsDurBase) }
    /// A Step opening or closing (thinking, a run of tool calls): Claude.app 18.21953.0 Step `Ka`
    /// `[transition:grid-template-rows_350ms_cubic-bezier(.3,.1,.2,1),opacity_200ms_ease]`.
    static let step = (duration: 0.35, curve: (x1: 0.3, y1: 0.1, x2: 0.2, y2: 1.0))
    /// Disclosure rows, expanding sections, HUDs (duration-base, cds-ease-out).
    static var reveal: Animation { css(DT.E.cdsEaseOut, DT.T.cdsDurBase) }
    /// Menus, submenus, chips, small toggles (duration-snap, cds-ease-snap).
    static var snap: Animation { css(DT.E.cdsEaseSnap, DT.T.cdsDurSnap) }
    /// Colour/opacity feedback such as tooltips (duration-fast, cds-ease-out).
    static var fade: Animation { css(DT.E.cdsEaseOut, DT.T.cdsDurFast) }
    /// Tooltips: opacity + scale .98 over duration-snap with cds-ease-fade (`transition-[opacity,scale]`).
    static var tooltip: Animation { css(DT.E.cdsEaseFade, DT.T.cdsDurSnap) }
    /// Message action bar: fades in after a short delay, out at once (Claude's own tokens).
    static func messageActions(visible: Bool) -> Animation {
        visible
            ? css(DT.E.cdsMessageActionsRevealInEase, DT.T.cdsMessageActionsRevealInDuration).delay(DT.T.cdsMessageActionsRevealInDelay)
            : css(DT.E.cdsMessageActionsRevealOutEase, DT.T.cdsMessageActionsRevealOutDuration)
    }
}

// MARK: Icon button (top bar, sidebar header, composer, message actions)

struct ClaudeIconButtonStyle: ButtonStyle {
    var size: CGFloat = 28.z
    var radius: CGFloat = 7.z
    var isActive: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        IconButtonBody(configuration: configuration, size: size, radius: radius, isActive: isActive)
    }

    private struct IconButtonBody: View {
        let configuration: Configuration
        let size: CGFloat
        let radius: CGFloat
        let isActive: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .foregroundStyle(foreground)
                .frame(width: size, height: size)
                .background(
                    ZStack {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(baseFill)
                        if configuration.isPressed {
                            RoundedRectangle(cornerRadius: radius, style: .continuous)
                                .fill(ClaudeHover.pressedLayer)
                        }
                    }
                )
                .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                .claudeFocusRing(radius: radius)
                .claudeOnHover { h in hovering = h && isEnabled }
        }

        private var foreground: Color {
            if !isEnabled { return ClaudeTheme.textSecondary.opacity(DT.N.cdsOpacityDisabled) }
            return (hovering || isActive || configuration.isPressed) ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary
        }

        private var baseFill: Color {
            if isActive { return ClaudeHover.selected }
            if hovering || configuration.isPressed { return ClaudeHover.buttonFill }
            return .clear
        }
    }
}

// MARK: Row button (sidebar rows, menu-like lists, activity rows)

struct ClaudeRowButtonStyle: ButtonStyle {
    var radius: CGFloat = 8.z
    var isSelected: Bool = false
    var horizontalPadding: CGFloat = 0
    var verticalPadding: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        RowBody(configuration: configuration, radius: radius, isSelected: isSelected,
                hPad: horizontalPadding, vPad: verticalPadding)
    }

    private struct RowBody: View {
        let configuration: Configuration
        let radius: CGFloat
        let isSelected: Bool
        let hPad: CGFloat
        let vPad: CGFloat
        @State private var hovering = false

        var body: some View {
            configuration.label
                .padding(.horizontal, hPad)
                .padding(.vertical, vPad)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(fill)
                )
                .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                .claudeFocusRing(radius: radius)
                .claudeOnHover { h in hovering = h }
        }

        private var fill: Color {
            if isSelected { return ClaudeHover.selected }
            if configuration.isPressed { return ClaudeHover.selected }
            return hovering ? ClaudeHover.fill : .clear
        }
    }
}

// MARK: Text / chip button (composer footer chips, "Send now", links in chrome)

struct ClaudeChipButtonStyle: ButtonStyle {
    var radius: CGFloat = 6.z
    var horizontalPadding: CGFloat = 6.z
    var height: CGFloat = 24.z
    /// Text-like chips brighten their label on hover instead of only filling.
    var brightensLabel: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        ChipBody(configuration: configuration, radius: radius, hPad: horizontalPadding,
                 height: height, brightens: brightensLabel)
    }

    private struct ChipBody: View {
        let configuration: Configuration
        let radius: CGFloat
        let hPad: CGFloat
        let height: CGFloat
        let brightens: Bool
        @State private var hovering = false

        var body: some View {
            configuration.label
                .padding(.horizontal, hPad)
                .frame(height: height)
                .background(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(configuration.isPressed ? ClaudeHover.selected : (hovering ? ClaudeHover.buttonFill : .clear))
                )
                .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                .foregroundStyle(brightens && hovering ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
                .claudeFocusRing(radius: radius)
                .claudeOnHover { h in hovering = h }
        }
    }
}

// MARK: - Tooltips
//
// Claude.app shows a dark rounded label right under the control after a short delay, with the
// shortcut in a muted chip ("Show side panel  ⌘."). One layer at the window root draws it above
// everything, so a tooltip is never clipped by a scroll view or a panel edge.
//
// Why it is built this way (2026-12-04, docs/perf/tooltips.md): the window is an AppKit shell with
// many small NSHostingViews (panes, feed rows, action bars, copy buttons). SwiftUI environment and
// named coordinate spaces stop at each hosting view, so the old modifier found no tooltip centre
// inside feed rows and only the system `.help()` bubble showed there, misdrawn. Now the centre is
// one object, every anchor is read from AppKit at hover time (the same for SwiftUI and AppKit
// controls), the system bubble is gone, and the bubble and its placement are Layouts that size and
// place in one pass. `TestHooks` "tooltips audit" checks every tooltip in the window.

@MainActor
final class TooltipCenter: ObservableObject {
    struct Tip: Equatable {
        let id: UUID
        let text: String
        let shortcut: String?
        let detail: String?
        let anchor: CGRect
        let edge: Edge
        /// The window whose layer draws it.
        var window: ObjectIdentifier? = nil
    }

    /// What a control shows; the audit reads every live one.
    final class Source {
        weak var view: NSView?
        var text = ""
        var shortcut: String?
        var detail: String?
        var edge: Edge = .bottom
    }

    static let shared = TooltipCenter()
    @Published private(set) var current: Tip?
    /// Where the layer last placed the bubble, in the layer's space.
    var placed: CGRect = .zero
    private var pending: Task<Void, Never>?
    private var lastHiddenAt: Date = .distantPast
    private let sources = NSHashTable<AnyObject>.weakObjects()
    /// One layer view per window that draws tooltips (the main window, each sheet and popover).
    private let layers = NSHashTable<NSView>.weakObjects()

    func addLayer(_ v: NSView) { layers.add(v) }
    func layer(in window: NSWindow?) -> NSView? {
        guard let window else { return nil }
        return layers.allObjects.first { $0.window === window }
    }

    /// Delay before the first tooltip; once one was visible, neighbours show instantly
    /// (the "skip delay" behaviour of Radix tooltips used by Claude.app).
    var showDelay: Duration = .milliseconds(300)
    var skipDelayWindow: TimeInterval = 0.3

    func register(_ s: Source) { sources.add(s) }
    var liveSources: [Source] { sources.allObjects.compactMap { $0 as? Source } }

    /// A view's frame in its window's tooltip layer (top-left origin), or nil when that window has no
    /// layer: there is nowhere to draw.
    func anchor(of view: NSView) -> CGRect? {
        guard let layer = layer(in: view.window) else { return nil }
        let r = view.convert(view.bounds, to: layer)
        return layer.isFlipped ? r : CGRect(x: r.minX, y: layer.bounds.height - r.maxY, width: r.width, height: r.height)
    }

    func hover(id: UUID, text: String, shortcut: String?, detail: String? = nil, from view: NSView, edge: Edge) {
        guard !text.isEmpty, let anchor = anchor(of: view), let w = view.window else { return }
        pending?.cancel()
        let tip = Tip(id: id, text: text, shortcut: shortcut, detail: detail, anchor: anchor, edge: edge, window: ObjectIdentifier(w))
        if current != nil || Date().timeIntervalSince(lastHiddenAt) < skipDelayWindow {
            current = tip
            return
        }
        pending = Task { [weak self] in
            try? await Task.sleep(for: self?.showDelay ?? .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.current = tip
        }
    }

    /// Shows a tip at once (the audit).
    func show(_ tip: Tip?) {
        pending?.cancel()
        current = tip
    }

    func leave(id: UUID) {
        pending?.cancel()
        if current?.id == id {
            current = nil
            lastHiddenAt = Date()
        }
    }

    func dismissAll() {
        pending?.cancel()
        if current != nil { lastHiddenAt = Date() }
        current = nil
    }
}

extension View {
    /// The root of a shell pane (its own NSHostingView).
    func paneRoot(_ state: AppState) -> some View {
        self.environment(state)
    }
}

/// A zero-size AppKit view behind the control: its frame in the window is the tooltip's anchor,
/// whatever hosting view or scroll view the control sits in.
private struct TooltipProbe: NSViewRepresentable {
    let source: TooltipCenter.Source
    let text: String
    let shortcut: String?
    let detail: String?
    let edge: Edge

    final class PassView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
    func makeNSView(context: Context) -> NSView {
        let v = PassView()
        source.view = v
        TooltipCenter.shared.register(source)
        return v
    }
    func updateNSView(_ v: NSView, context: Context) {
        source.view = v
        source.text = text
        source.shortcut = shortcut
        source.detail = detail
        source.edge = edge
    }
}

private struct ClaudeTooltipModifier: ViewModifier {
    let text: String
    let shortcut: String?
    var detail: String? = nil
    let edge: Edge
    @State private var id = UUID()
    @State private var source = TooltipCenter.Source()

    func body(content: Content) -> some View {
        content
            .background(TooltipProbe(source: source, text: text, shortcut: shortcut, detail: detail, edge: edge))
            .claudeOnHover { inside in
                let c = TooltipCenter.shared
                if inside, let v = source.view {
                    c.hover(id: id, text: text, shortcut: shortcut, detail: detail, from: v, edge: edge)
                } else {
                    c.leave(id: id)
                }
            }
            .simultaneousGesture(TapGesture().onEnded { TooltipCenter.shared.dismissAll() })
            .onDisappear { TooltipCenter.shared.leave(id: id) }
            // AXHelp for tests and VoiceOver; no `.help()`: that is the system bubble.
            .accessibilityHint([text, detail, shortcut].compactMap { $0 }.joined(separator: " "))
    }
}

extension View {
    /// Claude-style tooltip. `shortcut` is shown in a muted chip, e.g. "⌘B"; `detail` is the muted
    /// second line of Claude.app's two-line variant.
    func claudeTooltip(_ text: String, shortcut: String? = nil, detail: String? = nil, edge: Edge = .bottom) -> some View {
        modifier(ClaudeTooltipModifier(text: text, shortcut: shortcut, detail: detail, edge: edge))
    }
}

/// Install at the root of every window that has tooltips (`.tooltipRoot()`): the main window, each
/// sheet and popover. It draws the tips whose control is in its window.
struct TooltipLayer: ViewModifier {
    @ObservedObject private var center = TooltipCenter.shared
    @State private var marker = LayerMarker.Box()

    func body(content: Content) -> some View {
        let tip = center.current.flatMap { t in t.window != nil && t.window == marker.window ? t : nil }
        return content
            .background(LayerMarker(box: marker))
            .overlay(alignment: .topLeading) {
                TooltipPlacementLayout(anchor: tip?.anchor ?? .zero, edge: tip?.edge ?? .bottom) {
                    if let tip {
                        TooltipBubble(text: tip.text, shortcut: tip.shortcut, detail: tip.detail)
                            .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    }
                }
                .animation(ClaudeMotion.tooltip, value: tip)
                .allowsHitTesting(false)
            }
    }
}

extension View {
    /// The root of a window, sheet or popover: tooltips of controls inside it are drawn here.
    func tooltipRoot() -> some View { modifier(TooltipLayer()) }
}

/// The layer's own AppKit view, filling the root: anchors are measured against it, so they are right
/// whatever the window's content view is.
private struct LayerMarker: NSViewRepresentable {
    final class Box { var window: ObjectIdentifier? }
    let box: Box

    final class Marker: NSView {
        var box: Box?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            box?.window = window.map(ObjectIdentifier.init)
            if window != nil { TooltipCenter.shared.addLayer(self) }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Marker, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
    func makeNSView(context: Context) -> Marker { let m = Marker(); m.box = box; return m }
    func updateNSView(_ m: Marker, context: Context) { m.box = box }
}

struct TooltipBubble: View {
    let text: String
    let shortcut: String?
    var detail: String? = nil

    static var maxWidth: CGFloat { 240.z }

    /// Measured on the owner's Claude.app screenshots (reference/sidebar/open, 2.4 device px per
    /// CSS px): a one-line tip is 22 px tall with 6 px side padding; the bundle's multi-line
    /// variant is a column with a 11 px detail line, max width 240, py 6.
    /// `CappedWidth` decides the width before the text lays out, so the box is always the text's box;
    /// each text keeps its full height at that width (a stack can propose a hair less and SwiftUI then
    /// drops a line and adds "...").
    var body: some View {
        CappedWidth(max: Self.maxWidth) {
            if let detail {
                VStack(alignment: .leading, spacing: 2.z) {
                    Text(text).font(.claude(.footnote)).foregroundStyle(DT.C.cdsTooltipFg).fixedSize(horizontal: false, vertical: true)
                    Text(detail).font(.claude(.micro)).foregroundStyle(DT.C.cdsTextMuted).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 8.z)
                .padding(.vertical, 6.z)
            } else {
                HStack(spacing: 8.z) {
                    Text(text).font(.claude(.footnote)).foregroundStyle(DT.C.cdsTooltipFg).fixedSize(horizontal: false, vertical: true)
                    if let shortcut, !shortcut.isEmpty {
                        Text(shortcut).font(.claude(.caption)).foregroundStyle(DT.C.cdsTextMuted)
                    }
                }
                .padding(.horizontal, 6.z)
                .padding(.vertical, 3.z)
                .frame(minHeight: 22.z)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 6.z, style: .continuous)
                .fill(DT.C.cdsTooltipBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6.z, style: .continuous)
                .strokeBorder(DT.C.cdsBorder, lineWidth: 1)
        )
        // In the accessibility tree as the page's tooltip is: VoiceOver reads it and the behaviour
        // contract (tools/ax/contract.py) finds it with its text frames. Before the shadow, so its
        // frame is the box and not the box plus the shadow.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tooltip")
        .shadow(color: .black.opacity(0.16), radius: 4.z, y: 1)
    }
}

/// Width = the content's natural width up to `max`, height = the content's height at that width.
/// `.fixedSize().frame(maxWidth:)` around wrapping text measured the box at one width and drew the
/// text at another: the text ran out of its box.
struct CappedWidth: Layout {
    let max: CGFloat

    /// The width the content is laid out at: its own ideal width when that fits (no proposal, so a
    /// text never wraps for a rounding hair), else the cap. Placement uses the same width and not the
    /// bounds it is given, which the parent may have rounded to pixels (that wrapped "Quote in chat"
    /// onto two lines inside a one-line box at a fractional position).
    private func width(_ s: LayoutSubview) -> CGFloat? {
        s.sizeThatFits(.unspecified).width <= max ? nil : max
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let s = subviews.first else { return .zero }
        let w = width(s)
        let size = s.sizeThatFits(ProposedViewSize(width: w, height: nil))
        // A text that wraps keeps the full cap, as a CSS fit-content box with max-width does.
        return CGSize(width: w ?? size.width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let s = subviews.first else { return }
        s.place(at: bounds.origin, proposal: ProposedViewSize(width: width(s), height: nil))
    }
}

/// Where a bubble of `size` goes next to `anchor` inside `container`: on the requested side, flipped
/// to the other side when it does not fit, then kept inside the container. Pure, so the audit checks
/// the very function the layer uses.
enum TooltipGeometry {
    static func frame(size: CGSize, anchor: CGRect, edge: Edge, container: CGSize) -> CGRect {
        let gap = 4.z, margin = 6.z
        var x: CGFloat
        switch edge {
        case .leading: x = anchor.minX - size.width - gap
        case .trailing: x = anchor.maxX + gap
        default: x = anchor.midX - size.width / 2
        }
        x = min(max(margin, x), max(margin, container.width - size.width - margin))
        var y: CGFloat
        switch edge {
        case .top:
            y = anchor.minY - size.height - gap
            if y < margin { y = anchor.maxY + gap }
        case .bottom:
            y = anchor.maxY + gap
            if y + size.height > container.height - margin { y = anchor.minY - size.height - gap }
        default: y = anchor.midY - size.height / 2
        }
        y = min(max(margin, y), max(margin, container.height - size.height - margin))
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }
}

/// Fills the window and places the bubble in the same layout pass that sizes it: no measuring
/// round trip, so the first frame is already in the right place.
private struct TooltipPlacementLayout: Layout {
    let anchor: CGRect
    let edge: Edge

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            let f = TooltipGeometry.frame(size: size, anchor: anchor, edge: edge, container: bounds.size)
            MainActor.assumeIsolated { TooltipCenter.shared.placed = f }
            s.place(at: CGPoint(x: bounds.minX + f.minX, y: bounds.minY + f.minY), proposal: ProposedViewSize(size))
        }
    }
}

// MARK: - Ghost style (default for every plain button)
//
// The general replacement for `.buttonStyle(.claudeGhost)`: keeps the label's own layout
// and adds Claude.app's ghost hover fill + press layer behind it. Use the specific
// styles above when a control needs a fixed square or a row shape.

struct ClaudeGhostButtonStyle: ButtonStyle {
    var radius: CGFloat = DT.L.cdsRadius
    var fill: Color = ClaudeHover.fill

    func makeBody(configuration: Configuration) -> some View {
        GhostBody(configuration: configuration, radius: radius, fill: fill)
    }

    private struct GhostBody: View {
        let configuration: Configuration
        let radius: CGFloat
        let fill: Color
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .contentShape(Rectangle())
                .background(
                    ZStack {
                        if hovering || configuration.isPressed {
                            RoundedRectangle(cornerRadius: radius, style: .continuous).fill(fill)
                        }
                        if configuration.isPressed {
                            RoundedRectangle(cornerRadius: radius, style: .continuous).fill(ClaudeHover.pressedLayer)
                        }
                    }
                )
                .claudeFocusRing(radius: radius)
                .claudeOnHover { h in hovering = h && isEnabled }
        }
    }
}

extension ButtonStyle where Self == ClaudeGhostButtonStyle {
    static var claudeGhost: ClaudeGhostButtonStyle { ClaudeGhostButtonStyle() }
}

/// Hover fill for things that are not Buttons (Menu labels, tappable rows).
private struct ClaudeHoverFill: ViewModifier {
    var radius: CGFloat
    var isActive: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(isActive ? ClaudeHover.selected : (hovering ? ClaudeHover.buttonFill : .clear))
            )
            .claudeOnHover { hovering = $0 }
    }
}

extension View {
    func claudeHoverFill(radius: CGFloat = DT.L.cdsRadius, isActive: Bool = false) -> some View {
        modifier(ClaudeHoverFill(radius: radius, isActive: isActive))
    }
}

// MARK: - Button (cds Button: primary / secondary / ghost / danger)
//
// Class strings of Claude.app's Button (shared-frame `variant` maps): primary = bg-fill-primary
// (hover fill-primary-hover) text-on-primary font-medium; secondary = bg-fill-secondary (hover
// layers ghost-hover) text-primary font-control; ghost = transparent (hover fill-button-ghost-hover)
// text-primary font-control; danger = bg-danger (hover danger-layer) text-danger font-medium.
// Disabled: fill-disabled and text-button-disabled. Height --cds-h-control, radius --cds-radius,
// focus-visible shadow-focus (danger uses the danger ring). One style for every dialog and panel.
struct ClaudeButtonStyle: ButtonStyle {
    enum Variant { case primary, secondary, ghost, danger }
    var variant: Variant
    var horizontalPadding: CGFloat = 10.z

    init(_ variant: Variant, horizontalPadding: CGFloat = 10.z) {
        self.variant = variant
        self.horizontalPadding = horizontalPadding
    }

    init(primary: Bool) { self.init(primary ? .primary : .secondary) }

    func makeBody(configuration: Configuration) -> some View {
        ButtonBody(configuration: configuration, variant: variant, hPad: horizontalPadding)
    }

    private struct ButtonBody: View {
        let configuration: Configuration
        let variant: Variant
        let hPad: CGFloat
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: DT.L.cdsRadius, style: .continuous)
            configuration.label
                .font(.claude(.body, css: weight))
                .foregroundStyle(enabled ? foreground : DT.C.cdsTextButtonDisabled)
                .padding(.horizontal, hPad)
                .frame(height: DT.L.cdsHControl)
                .background(shape.fill(enabled ? fill : (variant == .ghost ? .clear : DT.C.cdsFillDisabled)))
                .overlay(
                    shape.fill(ClaudeHover.pressedLayer)
                        .opacity(configuration.isPressed && enabled ? 1 : 0)
                )
                .contentShape(shape)
                .claudeFocusRing(radius: DT.L.cdsRadius)
                .claudeOnHover { hovering = $0 && enabled }
        }

        private var weight: CGFloat {
            switch variant {
            case .primary, .danger: return CGFloat(DT.N.cdsFontWeightMedium)
            case .secondary, .ghost: return CGFloat(DT.N.cdsFontWeightControl)
            }
        }

        private var foreground: Color {
            switch variant {
            case .primary: return Color(nsColor: DT.C.cdsOnPrimaryNS)
            case .secondary, .ghost: return ClaudeTheme.textPrimary
            case .danger: return ClaudeTheme.danger
            }
        }

        private var fill: Color {
            switch variant {
            case .primary: return hovering ? DT.C.cdsFillPrimaryHover : DT.C.cdsFillPrimary
            case .secondary: return hovering ? DT.C.cdsFillSecondaryHover : DT.C.cdsFillSecondary
            case .ghost: return hovering ? DT.C.cdsFillButtonGhostHover : .clear
            case .danger: return hovering ? Color(nsColor: DT.C.cdsBgDangerLayerNS) : Color(nsColor: DT.C.cdsBgDangerNS)
            }
        }
    }
}

// MARK: - Switch (cds Switch)
//
// Claude.app `[data-cds=Switch]`: width `--cds-switch-h * 1.8`, height `--cds-switch-h`, track
// `--cds-switch-track` (hover `-track-hover`), checked `fill-accent`, knob `--cds-switch-knob`
// inset 2 px, a duration-snap slide.
struct ClaudeToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        SwitchBody(configuration: configuration)
    }

    private struct SwitchBody: View {
        let configuration: ToggleStyleConfiguration
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            let h = DT.L.cdsSwitchH
            let inset = 2.z
            let on = configuration.isOn
            Button { configuration.isOn.toggle() } label: {
                Capsule()
                    .fill(on ? DT.C.cdsFillAccent : (hovering ? DT.C.cdsSwitchTrackHover : DT.C.cdsSwitchTrack))
                    .frame(width: h * 1.8, height: h)
                    .overlay(alignment: on ? .trailing : .leading) {
                        Circle().fill(DT.C.cdsSwitchKnob)
                            .frame(width: h - inset * 2, height: h - inset * 2)
                            .padding(inset)
                    }
                    .animation(ClaudeMotion.snap, value: on)
                    .opacity(enabled ? 1 : DT.N.cdsOpacityDisabled)
                    .contentShape(Capsule())
            }
            .buttonStyle(.claudeBare)
            .claudeFocusRing(radius: h / 2)
            .claudeOnHover { hovering = $0 && enabled }
            .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
        }
    }
}

extension ToggleStyle where Self == ClaudeToggleStyle {
    static var claude: ClaudeToggleStyle { ClaudeToggleStyle() }
}

// MARK: Focus ring
//
// Claude.app `shadow-focus` (--cds-focus-shadow): `inset 0 0 0 1px page-bg, 0 0 0 <ring-focus-width>
// fill-accent, 0 0 6px 1px accent-600 at 60%`, drawn only for keyboard focus (focus-visible). The
// system ring is switched off so the two never stack.
private struct ClaudeFocusRing: ViewModifier {
    var radius: CGFloat
    @Environment(\.isFocused) private var isFocused

    func body(content: Content) -> some View {
        content
            .focusEffectDisabled()
            .overlay {
                if isFocused {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .inset(by: -2.z / 2)
                        .stroke(DT.C.cdsFillAccent, lineWidth: 2.z)
                        .shadow(color: DT.C.cdsFillAccent.opacity(0.6), radius: 6.z / 2)
                        .allowsHitTesting(false)
                }
            }
    }
}

extension View {
    func claudeFocusRing(radius: CGFloat = DT.L.cdsRadius) -> some View {
        modifier(ClaudeFocusRing(radius: radius))
    }
}

/// For buttons nested in a container that already owns the hover state (sidebar
/// rows, cards): no fill of its own, so fills never stack.
struct ClaudeBareButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(Rectangle())
    }
}

extension ButtonStyle where Self == ClaudeBareButtonStyle {
    static var claudeBare: ClaudeBareButtonStyle { ClaudeBareButtonStyle() }
}


// MARK: - Hover with a test channel
//
// SwiftUI hover comes from AppKit tracking areas fed by the window server for a real cursor, and a
// test copy has none (its window ignores the mouse). Every hover in the app goes through
// `claudeOnHover`: it is plain `.onHover` in the shipped app, and in test mode it also follows the
// point set by `testctl hover x y` (window points, top-left origin), so hover fills, tooltips and
// hover-revealed controls can be driven and snapshotted without a cursor.

@MainActor
final class TestHoverPoint: ObservableObject {
    static let shared = TestHoverPoint()
    @Published var point: CGPoint?
}

private struct ClaudeOnHover: ViewModifier {
    let action: (Bool) -> Void
    @State private var testInside = false

    func body(content: Content) -> some View {
        if TestHooks.hoverChannel {
            content
                .onHover(perform: action)
                .background(GeometryReader { g in
                    Color.clear.onReceive(TestHoverPoint.shared.$point) { p in
                        let inside = p.map { g.frame(in: .global).contains($0) } ?? false
                        if inside != testInside { testInside = inside; action(inside) }
                    }
                })
        } else {
            content.onHover(perform: action)
        }
    }
}

extension View {
    func claudeOnHover(perform action: @escaping (Bool) -> Void) -> some View {
        modifier(ClaudeOnHover(action: action))
    }
}
