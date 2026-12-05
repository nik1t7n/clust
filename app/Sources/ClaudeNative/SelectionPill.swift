import AppKit
import SwiftUI

// MARK: - Selectable message text
//
// Claude.app (ion/cc43287c9 `Zo`, ion/c91441d19 `He`/`l`): selecting text inside a message shows a
// raised toolbar just above the selection with "Ask in side chat" and "Quote" (and a
// "Dictate a reply" microphone only when a dictation port is ready). SwiftUI `Text` gives no
// access to its selection, so message prose is drawn by an NSTextView that reports the settled
// selection (after the mouse button goes up) with its rect in window space. One text view per
// prose block, so a selection runs across lines and paragraphs like any text view.

struct TextSelectionInfo: Equatable {
    let text: String
    /// Selection bounds in SwiftUI global space (origin top-left of the window content).
    let rect: CGRect
    /// The window the selection is in (the pill panel is its child).
    var windowNumber: Int = 0
}

final class SelectionTextView: NSTextView {
    var onSettle: ((TextSelectionInfo?) -> Void)?

    /// The text wraps at the width the view is placed at. `sizeThatFits` probes other widths (and
    /// answers cached heights without touching the container), so the container kept the last
    /// probed width: a column widened after a narrow window stayed wrapped narrow.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if let c = textContainer, newSize.width > 0, abs(c.containerSize.width - newSize.width) > 0.01 {
            c.containerSize = NSSize(width: newSize.width, height: .greatestFiniteMagnitude)
        }
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)  // runs the drag-selection loop until the button goes up
        settle()
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { setSelectedRange(NSRange(location: 0, length: 0)) }
        return ok
    }

    func settle() {
        let range = selectedRange()
        guard range.length > 0,
              let layout = layoutManager, let container = textContainer, let window
        else { onSettle?(nil); return }
        let text = (string as NSString).substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { onSettle?(nil); return }
        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
        rect.origin.x += textContainerOrigin.x
        rect.origin.y += textContainerOrigin.y
        let inWindow = convert(rect, to: nil)
        let height = window.contentView?.bounds.height ?? window.frame.height
        onSettle?(TextSelectionInfo(
            text: text,
            rect: CGRect(x: inWindow.minX, y: height - inWindow.maxY, width: inWindow.width, height: inWindow.height),
            windowNumber: window.windowNumber
        ))
    }
}

extension SelectionTextView {
    /// The text view every assistant prose block is drawn with: the classic feed's `SelectableProse`
    /// and the AppKit feed's native prose rows (AppKitFeedProse.swift) build it here, so the two
    /// cannot differ. Its text container, layout manager and storage are the caller's to set.
    static func makeProse() -> SelectionTextView {
        let tv = SelectionTextView(frame: .zero)
        // Box decorations of prose (inline code, quote bars, hr) are drawn by the layout manager.
        tv.textContainer?.replaceLayoutManager(ProseLayoutManager())
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = false
        tv.isHorizontallyResizable = false
        tv.isVerticallyResizable = false
        tv.linkTextAttributes = [:]
        // The transcript has no ::selection rule of its own (the system highlight shows through in
        // Claude.app); the closest Claude token is the editor selection fill, translucent blue.
        tv.selectedTextAttributes = [.backgroundColor: DT.C.cdsBgEditorSelectionNS]
        // Glyph rasterising was the second largest scroll cost on the main thread (sample profile
        // 2026-12-03, `draw_glyph_bitmaps` under CA commit). An asynchronous layer records the
        // drawing and Core Animation renders it on its own threads.
        tv.wantsLayer = true
        tv.layer?.drawsAsynchronously = true
        return tv
    }
}

/// Test-only counters (read by `testctl stats`): cost of measuring prose blocks during layout.
@MainActor
enum PerfCounters {
    static var proseMeasureMs = 0.0
    static var proseMeasureCalls = 0
    static var logWidths = false
    static var widths: [String] = []
    static func reset() { proseMeasureMs = 0; proseMeasureCalls = 0 }
}

struct SelectableProse: NSViewRepresentable {
    let text: NSAttributedString
    var onSettle: (TextSelectionInfo?) -> Void
    @Environment(\.openURL) private var openURL

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> SelectionTextView {
        let tv = SelectionTextView.makeProse()
        tv.delegate = context.coordinator
        return tv
    }

    func updateNSView(_ tv: SelectionTextView, context: Context) {
        tv.onSettle = onSettle
        context.coordinator.openURL = openURL
        // The render cache hands back the same instance until the text changes, so identity is
        // the cheap test; only a new instance pays for the full attributed-string comparison.
        if context.coordinator.lastText !== text, tv.textStorage?.isEqual(to: text) != true {
            tv.textStorage?.setAttributedString(text)
            context.coordinator.heights.removeAll(keepingCapacity: true)
        }
        context.coordinator.lastText = text
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView tv: SelectionTextView, context: Context) -> CGSize? {
        let t0 = CFAbsoluteTimeGetCurrent()
        defer { PerfCounters.proseMeasureMs += (CFAbsoluteTimeGetCurrent() - t0) * 1000; PerfCounters.proseMeasureCalls += 1 }
        // An unbounded proposal (.infinity: a stack asking for the largest size, as an opened
        // thought does) has no width to wrap at; Int(infinity) below crashed the app (2026-12-04).
        let asked = proposal.width ?? 600.z
        let width = asked.isFinite ? max(1, asked) : 600.z
        // SwiftUI asks the same width several times per layout pass (min / ideal / max probes of the
        // enclosing stacks); a full TextKit layout per ask was the bulk of a live resize.
        let key = Int((width * 4).rounded())
        if PerfCounters.logWidths { PerfCounters.widths.append("\(proposal.width.map { String(format: "%.1f", $0) } ?? "nil")") }
        if let h = context.coordinator.heights[key] { return CGSize(width: width, height: h) }
        guard let container = tv.textContainer, let layout = tv.layoutManager else { return nil }
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        let h = ceil(used.height)
        if context.coordinator.heights.count > 12 { context.coordinator.heights.removeAll(keepingCapacity: true) }
        context.coordinator.heights[key] = h
        return CGSize(width: width, height: h)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var openURL: OpenURLAction?
        /// Measured height per proposed width (quarter points); cleared when the text changes.
        var heights: [Int: CGFloat] = [:]
        var lastText: NSAttributedString?

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
            guard let url, let openURL else { return false }
            openURL(url)
            return true
        }
    }
}

// MARK: - The pill

/// `Or` toolbar (elevation raised) with `Zo`'s actions, separated by thin dividers.
struct SelectionPillView: View {
    let onAskSideChat: () -> Void
    let onQuote: () -> Void
    var onDictate: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 0) {
            pillButton("Ask in side chat", action: onAskSideChat)
            divider
            pillButton("Quote", action: onQuote)
            if let onDictate {
                divider
                Button(action: onDictate) {
                    ClaudeIcon(glyph: .microphone, px: 16, fallback: "mic")
                        .foregroundStyle(ClaudeTheme.textPrimary)
                        .frame(width: DT.L.cdsHControl, height: DT.L.cdsHControl)
                }
                .buttonStyle(.claudeGhost)
                .claudeTooltip("Dictate a reply")
            }
        }
        .padding(DT.L.cdsPadXs)
        .background(RoundedRectangle(cornerRadius: DT.L.radiusXl, style: .continuous).fill(DT.C.cdsSurfacePopover))
        .overlay(RoundedRectangle(cornerRadius: DT.L.radiusXl, style: .continuous).strokeBorder(DT.C.cdsBorder, lineWidth: 1))
        .fixedSize()
    }

    private var divider: some View {
        Rectangle().fill(DT.C.cdsBorder).frame(width: 1, height: DT.L.cdsHControl * 0.6)
    }

    private func pillButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.claude(.body, css: CGFloat(DT.N.cdsFontWeightControl)))
                .foregroundStyle(ClaudeTheme.textPrimary)
                .padding(.horizontal, DT.L.cdsPadMd)
                .frame(height: DT.L.cdsHControl)
        }
        .buttonStyle(.claudeGhost)
    }
}

/// The pill lives in its own borderless child panel above the feed.
///
/// Why (2026-12-03, the owner: "this feature does not work at all"): drawn by SwiftUI over the
/// feed, the pill had no view of its own for AppKit hit testing. A press on it went to the prose
/// text view underneath (which started a new, empty selection and hid the pill) or, between
/// blocks, to the dismiss monitor; either way the button never saw the mouse-up. A child panel is
/// a real window: it is hit first, takes the first click without becoming key (the selection and
/// the composer keep focus), and moves with the main window.
@MainActor
final class SelectionPillPanel {
    static let shared = SelectionPillPanel()

    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }
    private final class FirstMouseHost: NSHostingView<AnyView> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private var panel: Panel?
    private var host: FirstMouseHost?

    var window: NSWindow? { panel?.isVisible == true ? panel : nil }

    /// Shows `content` centred above `rect` (window content coordinates, top-left origin), below it
    /// when there is no room, kept inside the window.
    func show<V: View>(_ content: V, over rect: CGRect, in window: NSWindow) {
        let p = panel ?? makePanel()
        let view = AnyView(content.environment(\.colorScheme, window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light))
        host?.rootView = view
        let size = host?.fittingSize ?? .zero
        guard let cv = window.contentView else { return }
        let H = cv.bounds.height, W = cv.bounds.width
        let gap = 8.z
        var top = rect.minY - gap - size.height
        if top < 0 { top = rect.maxY + gap }
        let x = min(max(rect.midX - size.width / 2, 8.z), max(8.z, W - size.width - 8.z))
        let inWindow = NSRect(x: x, y: H - top - size.height, width: size.width, height: size.height)
        let onScreen = window.convertToScreen(cv.convert(inWindow, to: nil))
        p.setFrame(onScreen, display: true)
        // The panel's own parent, not a remembered one: orderOut detaches a child window from its
        // parent, so after hide() a remembered `parent` still equalled `window` and the pill came
        // back as a loose floating panel that no longer followed the window or stacked above it.
        if p.parent !== window {
            p.parent?.removeChildWindow(p)
            window.addChildWindow(p, ordered: .above)
        }
        p.orderFront(nil)
    }

    func hide() {
        guard let p = panel, p.isVisible else { return }
        p.orderOut(nil)
    }

    private func makePanel() -> Panel {
        let p = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        p.animationBehavior = .none
        let h = FirstMouseHost(rootView: AnyView(EmptyView()))
        h.sizingOptions = []
        p.contentView = h
        panel = p
        host = h
        return p
    }
}
