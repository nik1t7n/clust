import AppKit
import SwiftUI

/// Native assistant prose rows for the AppKit feed (the hot row kind: a third of a transcript, and
/// the one that streams). Why and measurements: docs/perf/feed-engine-bakeoff.md, "Stage 3b".
///
/// A prose row of the classic feed is `VStack { SelectableProse; action bar }` with
/// `.padding(.horizontal, 4.z)` on the text and `.padding(.vertical, 3.z)` around the stack. Here
/// the same text view (`SelectionTextView.makeProse`, shared with `SelectableProse`) sits at the
/// same place, but its whole text system is laid out off the main thread: the storage, the
/// `ProseLayoutManager` and the container are built and laid out on a background queue, and main
/// only hands the finished container to a recycled text view (`container.textView = view`), so it
/// never lays text out. The text is the feed's own attributed string (`RenderedTextCache.renderAnswer`).

/// What a prose row is made of. Sendable: it crosses to the layout queue.
struct FeedProseSource: Sendable, Equatable {
    var text: String
    var isDark: Bool
    var streaming: Bool
    var style: FeedProseStyle = .answer
    /// User text: SwiftUI's line pitch and first-line height for the bubble's font (UserTextMetrics).
    var pitch: CGFloat = 0
    var first: CGFloat = 0
}

/// How SwiftUI lays out the bubble's `Text` (prose font, regular, prose lineSpacing): lines are the
/// font's natural height rounded SwiftUI's way, with the spacing only between lines. Measured once per
/// zoom with SwiftUI itself, so the native bubble is exactly as tall as the hosted one.
@MainActor enum UserTextMetrics {
    private static var cache: (zoom: CGFloat, pitch: CGFloat, first: CGFloat)?
    static func current() -> (pitch: CGFloat, first: CGFloat) {
        if let c = cache, c.zoom == UIZoom.factor { return (c.pitch, c.first) }
        func height(_ s: String) -> CGFloat {
            let v = NSHostingView(rootView: Text(s).font(.claude(.prose)).lineSpacing(ClaudeType.prose.lineSpacing).fixedSize())
            return v.fittingSize.height
        }
        // The pitch over 100 lines: single-view NSHostingView rounding shrinks below 0.01 pt/line.
        let one = height("Mg"), many = height(Array(repeating: "Mg", count: 101).joined(separator: "\n"))
        let pitch = (many - one) / 100
        cache = (UIZoom.factor, pitch, one)
        return (pitch, one)
    }
}

/// What kind of text a native prose row shows.
enum FeedProseStyle: Sendable, Equatable {
    /// An answer: markdown, the prose type.
    case answer
    /// The reader's message: plain text in a bubble (`[data-cds=UserMessage]`, `text-prose font-normal`).
    case user
    /// An opened lone thought (ThoughtPanel): the run's header, then the thinking markdown in the
    /// secondary colour at body size, clamped to 400 with its own scroll and fades, copy on hover.
    case thought
}

/// The prose row as the hosting closure describes it: the text and the bar under it.
struct FeedProseSpec {
    var source: FeedProseSource
    /// Copy, fork, quote, pin and the time under an answer, the user bubble's actions, a thought's copy.
    var bar: FeedBar?
    var hasBar: Bool { bar != nil }
    /// A thought's run header (the row it opened from).
    var header: FeedActivitySpec? = nil
}

/// One prose text laid out for one width. Built on any thread, then used on main only; never touched by
/// two threads at once.
final class FeedProseLayout: @unchecked Sendable {
    let storage: NSTextStorage
    let manager: ProseLayoutManager
    let container: NSTextContainer
    private(set) var width: CGFloat
    private(set) var height: CGFloat
    /// The width the lines take (a bubble is as wide as its text: `width: fit-content`).
    private(set) var usedWidth: CGFloat
    /// How far the text is drawn above its view's top (user text: TextKit's fixed lines carry the
    /// first line's spacing above it, SwiftUI's do not).
    private(set) var trim: CGFloat = 0
    /// The height before rounding: SwiftUI's `Text` keeps fractions, so pieces summed into one row use this.
    var exact: CGFloat { manager.usedRect(for: container).height - trim }

    private init(storage: NSTextStorage, manager: ProseLayoutManager, container: NSTextContainer, width: CGFloat, height: CGFloat, usedWidth: CGFloat) {
        self.storage = storage; self.manager = manager; self.container = container; self.width = width; self.height = height
        self.usedWidth = usedWidth
    }

    /// The same text at another width (a resize): the glyphs are kept, only the lines are laid out again.
    func relayout(width new: CGFloat) {
        width = max(1, new)
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        manager.ensureLayout(for: container)
        let used = manager.usedRect(for: container)
        height = ceil(used.height - trim)
        usedWidth = ceil(used.width)
    }

    /// The text laid out for the width, in the same way `SelectableProse.sizeThatFits` measures: the
    /// container as wide as proposed, laid out in full, `ceil` of the used height.
    static func build(_ source: FeedProseSource, width: CGFloat) -> FeedProseLayout {
        autoreleasepool {
            let attributed: NSAttributedString
            switch source.style {
            case .answer: attributed = RenderedTextCache.renderAnswer(source.text, isDark: source.isDark, isStreaming: source.streaming)
            case .user: attributed = userText(source.text, pitch: source.pitch)
            case .thought: attributed = MarkdownRenderer.renderProse(source.text, isDark: source.isDark, fontSize: ClaudeType.body.size,
                                                                     color: ClaudeTheme.textSecondaryNS)
            }
            return build(attributed, width: width, trim: source.style == .user ? max(0, source.pitch - source.first) : 0)
        }
    }

    /// Any attributed text laid out for a width, as SwiftUI's `Text` measures it when its lines are
    /// fixed at SwiftUI's pitch (`FeedTextMetrics`): `trim` is how far the first line's extra room
    /// reaches above the text.
    static func build(_ attributed: NSAttributedString, width: CGFloat, trim: CGFloat) -> FeedProseLayout {
        let storage = NSTextStorage(attributedString: attributed)
        let manager = ProseLayoutManager()
        // Prevent off-main NSLayoutManager registration in AppKit's non-thread-safe dirty list.
        manager.backgroundLayoutEnabled = false
        let container = NSTextContainer(size: NSSize(width: max(1, width), height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        let used = manager.usedRect(for: container)
        let l = FeedProseLayout(storage: storage, manager: manager, container: container, width: max(1, width),
                                height: ceil(used.height - trim), usedWidth: ceil(used.width))
        l.trim = trim
        return l
    }

    /// The bubble's text as SwiftUI drew it: `.claude(.prose)` at the regular weight, the prose
    /// line spacing, primary text.
    static func userText(_ text: String, pitch: CGFloat) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        // Every line the prose line height (SwiftUI's lineSpacing adds the rest of it to the
        // font's natural line; TextKit's natural line is shorter, so a fixed line is the match).
        let line = pitch > 0 ? pitch : ClaudeType.prose.lineHeight
        para.minimumLineHeight = line
        para.maximumLineHeight = line
        return NSAttributedString(string: text, attributes: [
            .font: ClaudeFonts.nsFont(size: ClaudeType.prose.size, cssWeight: 400),
            .foregroundColor: ClaudeTheme.textPrimaryNS,
            .paragraphStyle: para,
        ])
    }
}

/// Builds prose layouts on background queues and hands them to main in batches.
final class FeedProsePipeline: @unchecked Sendable {
    struct Job: Sendable {
        var id: String
        var source: FeedProseSource
        var width: CGFloat
        /// Keep the laid-out text (a row near the view) or only its height (a far row).
        var keep: Bool
    }
    struct Result: @unchecked Sendable {
        var job: Job
        var height: CGFloat
        /// Only when the job asked to keep it.
        var layout: FeedProseLayout?
    }

    // Serial off-main queue + main-thread release: NSLayoutManager's global dirty list
    // (_NSRemoveDirtyLayoutManager) is not thread-safe and aborts if dealloc'd concurrently off-main.
    private let queue = DispatchQueue(label: "clust.feed.prose", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let lock = NSLock()
    private var done: [Result] = []
    private var drainScheduled = false
    /// Called on main with the finished layouts.
    @MainActor var deliver: (@MainActor ([Result]) -> Void)?

    /// Lays the jobs out off the main thread, nearest (first) first.
    func submit(_ jobs: [Job]) {
        guard !jobs.isEmpty else { return }
        for job in jobs {
            queue.async { [self] in
                let layout = FeedProseLayout.build(job.source, width: job.width)
                let h = layout.height
                lock.lock()
                // Always hand layout to main so NSLayoutManager.dealloc runs on the main thread.
                done.append(Result(job: job, height: h, layout: layout))
                let schedule = !drainScheduled
                drainScheduled = true
                lock.unlock()
                if schedule { DispatchQueue.main.async { MainActor.assumeIsolated { self.drain() } } }
            }
        }
    }

    @MainActor private func drain() {
        lock.lock()
        var batch = done
        done = []
        drainScheduled = false
        lock.unlock()
        for i in batch.indices where !batch[i].job.keep { batch[i].layout = nil }
        deliver?(batch)
    }
}

/// A prose row's view: the text view at the classic row's place, and the action bar below it.
@MainActor
final class FeedProseRow: NSView {
    static var padX: CGFloat { 4.z }
    static var padY: CGFloat { 3.z }
    static var barGap: CGFloat { 5.z }

    let text: SelectionTextView = .makeProse()
    private var bar: FeedActionBar?
    private var shown: FeedProseLayout?
    private var barHeight: CGFloat = 0
    /// What the text view shows while it has no row: an empty text system of its own.
    private let idleStorage = NSTextStorage()
    private let idleManager = ProseLayoutManager()
    private let idleContainer = NSTextContainer(size: NSSize(width: 1, height: 1))
    private let linkDelegate = FeedProseDelegate()

    override var isFlipped: Bool { true }

    /// The reader's message: the text sits in a right-aligned bubble and the bar shows on hover.
    private(set) var style: FeedProseStyle = .answer
    let hover = FeedHover()
    private let bubble = CALayer()
    /// Parity probes of the bubble (test mode only, ParityProbe.swift).
    private var probeBubble: ProbeNSView?
    private var probeContent: ProbeNSView?
    private let matchView = FeedFlippedOverlayView()
    private var matchGen = 0
    private var activeMatchTerms: [String] = []
    private var activeMatchSnippet: String? = nil
    private var tracking: NSTrackingArea?

    /// Room around a user bubble (UserBubbleView): 12 above, the bubble's own padding, 2 to the
    /// actions, the actions row, 2 below.
    static var userTop: CGFloat { 12.z }
    static var userGap: CGFloat { 2.z }
    static var userBottom: CGFloat { 2.z }
    static var userBar: CGFloat { DT.L.cdsHControlXs }
    /// An answer's bar slot: the hosted row rounded its bar up to whole points, so the native one does.
    static var answerBar: CGFloat { ceil(DT.L.cdsHControlXs) }
    static var userPadX: CGFloat { DT.L.cdsPadLg }
    static var userPadY: CGFloat { DT.L.cdsPadMd }
    static let userShare: CGFloat = 0.85
    static func userChrome() -> CGFloat { userTop + 2 * userPadY + userGap + userBar + userBottom }
    /// The text width of a bubble in a column: `max-width: 85%` minus the bubble's padding.
    static func userTextWidth(column: CGFloat) -> CGFloat { max(1, floor(column * userShare) - 2 * userPadX) }

    func setStyle(_ new: FeedProseStyle) {
        guard new != style else { return }
        style = new
        bubble.isHidden = new != .user
        probeBubble?.isHidden = new != .user
        probeContent?.isHidden = new != .user
        hover.on = false
        if new == .thought {
            let c = clip ?? makeClip()
            c.isHidden = false
            if text.superview !== c.contentView { c.documentView = text }
        } else {
            clip?.isHidden = true
            if text.superview !== self { addSubview(text) }
            header?.isHidden = true
        }
        updateTrackingAreas()
        needsLayout = true
    }

    // MARK: thought

    /// ThoughtPanel's place under the run header: `VStack(spacing: 6)`, `.padding(.leading, 4)
    /// .padding(.top, cds-pad-xs).padding(.bottom, 6)`, the run's `.padding(.vertical, 2)`.
    static var thoughtLead: CGFloat { 4.z }
    static func thoughtTop() -> CGFloat { FeedActivityRow.height() - 2.z + 6.z + DT.L.cdsPadXs }
    static func thoughtChrome() -> CGFloat { thoughtTop() + 6.z + 2.z }
    /// The text beside the copy button (`HStack(alignment: .top, spacing: cds-pad-xs)`).
    static func thoughtTextWidth(column: CGFloat) -> CGFloat { max(1, column - thoughtLead - DT.L.cdsHControlXs - DT.L.cdsPadXs) }
    static func thoughtHeight(text h: CGFloat) -> CGFloat { thoughtChrome() + min(h, ClaudeClamp.output) }

    private var header: FeedActivityRow?
    private var clip: NSScrollView?
    private let fade = CALayer()

    func setHeader(_ spec: FeedActivitySpec?) {
        guard let spec else { header?.isHidden = true; return }
        let h = header ?? { let a = FeedActivityRow(frame: .zero); addSubview(a); header = a; return a }()
        h.configure(spec)
        h.isHidden = false
    }

    private func makeClip() -> NSScrollView {
        let c = NSScrollView()
        c.drawsBackground = false
        c.hasVerticalScroller = true
        c.autohidesScrollers = true
        c.scrollerStyle = .overlay
        c.verticalScrollElasticity = .none
        c.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(clipScrolled), name: NSView.boundsDidChangeNotification, object: c.contentView)
        c.wantsLayer = true
        c.layer?.mask = fade
        addSubview(c)
        clip = c
        return c
    }

    @objc private func clipScrolled() { updateFade() }

    /// `.scroll-fade-y`: the edge that has more text above or below it fades over 12.
    private func updateFade() {
        guard let c = clip, let doc = c.documentView else { return }
        let b = c.contentView.bounds
        let size = ClaudeClamp.fadeSize
        let top = min(max(0, b.minY), size), bottom = min(max(0, doc.frame.height - b.maxY), size)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        fade.frame = c.bounds
        if fade.sublayers?.count != 3 {
            fade.sublayers = (0..<3).map { _ in CAGradientLayer() }
        }
        let parts = fade.sublayers as? [CAGradientLayer] ?? []
        let alphas: [CGFloat] = [0, 0.05, 0.15, 0.30, 0.50, 0.70, 0.85, 1]
        let ramp = alphas.map { NSColor.black.withAlphaComponent($0).cgColor }
        let h = c.bounds.height, w = c.bounds.width
        let yUp = !(c.layer?.contentsAreFlipped() ?? false)
        // Top fade sits at y = h - top in y-up space, or y = 0 in y-down space.
        parts[0].colors = ramp; parts[0].startPoint = CGPoint(x: 0.5, y: yUp ? 1 : 0); parts[0].endPoint = CGPoint(x: 0.5, y: yUp ? 0 : 1)
        parts[0].frame = CGRect(x: 0, y: yUp ? h - top : 0, width: w, height: top)
        parts[1].colors = [NSColor.black.cgColor, NSColor.black.cgColor]
        parts[1].frame = CGRect(x: 0, y: yUp ? bottom : top, width: w, height: max(0, h - top - bottom))
        parts[2].colors = ramp; parts[2].startPoint = CGPoint(x: 0.5, y: yUp ? 0 : 1); parts[2].endPoint = CGPoint(x: 0.5, y: yUp ? 1 : 0)
        parts[2].frame = CGRect(x: 0, y: yUp ? 0 : h - bottom, width: w, height: bottom)
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        guard bar.map({ !$0.isHidden }) == true || style == .user || style == .thought else { tracking = nil; return }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(t)
        tracking = t
    }
    override func mouseEntered(with event: NSEvent) {
        hover.on = true
        bar?.setRevealed(true)
    }
    override func mouseExited(with event: NSEvent) {
        hover.on = false
        bar?.setRevealed(false)
    }
    /// The bar's buttons stay reachable (VoiceOver, tests) while the bar is faded out: AppKit drops
    /// views at alpha 0 from the accessibility tree, the web page keeps opacity-0 buttons in it.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityChildren() -> [Any]? {
        var c = super.accessibilityChildren() ?? []
        if let bar, !bar.isHidden {
            for b in bar.buttons where !c.contains(where: { ($0 as AnyObject) === b }) { c.append(b) }
        }
        return c
    }

    /// Whether the pointer is over the row now (a recycled row gets a bar while under the pointer).
    private var isPointerInside: Bool {
        guard let w = window else { return false }
        return bounds.contains(convert(w.mouseLocationOutsideOfEventStream, from: nil))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paintBubble()
    }
    private func paintBubble() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            bubble.backgroundColor = ClaudeTheme.bgUserBubbleNS.cgColor
        }
        matchView.needsDisplay = true
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        bubble.cornerRadius = DT.L.radiusCard
        bubble.cornerCurve = .continuous
        bubble.isHidden = true
        bubble.actions = ["position": NSNull(), "bounds": NSNull(), "hidden": NSNull()]
        layer?.addSublayer(bubble)
        matchView.wantsLayer = true
        matchView.isHidden = true
        addSubview(matchView)
        paintBubble()
        idleContainer.lineFragmentPadding = 0
        idleContainer.widthTracksTextView = false
        idleManager.addTextContainer(idleContainer)
        idleStorage.addLayoutManager(idleManager)
        text.delegate = linkDelegate
        addSubview(text)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func configure(onSettle: @escaping (TextSelectionInfo?) -> Void, openURL: @escaping (URL) -> Void) {
        text.onSettle = onSettle
        linkDelegate.openURL = openURL
    }

    /// Shows a finished layout (the text view takes its container; nothing is laid out here).
    func show(_ new: FeedProseLayout) {
        // The same layout re-wrapped in place (a width change): its lines moved, so the frames follow
        // (a bubble kept its old width while its text was wider after a resize).
        guard shown !== new else { layoutNow(); return }
        detach()
        shown = new
        attach(new.container)
        text.needsDisplay = true
        needsLayout = true
        layoutNow()
    }

    /// The text view draws through `textContainer`: setting only `container.textView` leaves the
    /// view on its previous container (no storage), and the row drew blank (2026-12-04).
    /// Lets go of the shown text only if this view still holds it: a layout passes from row view to
    /// row view (recycling), and clearing a container another view took clears that view's
    /// container too, which drew that row blank.
    private func detach() {
        if let c = shown?.container, c.textView === text { c.textView = nil }
    }

    private var attaches = 0
    private func attach(_ c: NSTextContainer) {
        attaches += 1
        // The container the view had (at first its own, from makeProse) still names this view;
        // when it is freed later it sets the view's container to nil, and the row drew blank.
        if let old = text.textContainer, old !== c, old.textView === text { old.textView = nil }
        c.textView = text
        if text.textContainer !== c { text.textContainer = c }
    }

    /// The bar's own width: its buttons do not change with the column, so a resize only moves it.
    private var barWidth: CGFloat = 0

    func setBar(_ spec: FeedBar?, height: CGFloat) {
        barHeight = height
        if let spec {
            let b = bar ?? { let v = FeedActionBar(); addSubview(v); return v }()
            bar = b
            b.show(spec)
            barWidth = b.naturalWidth
            b.isHidden = false
            b.setRevealed(isPointerInside, animated: false)
        } else {
            bar?.isHidden = true
            barWidth = 0
        }
        updateTrackingAreas()
        needsLayout = true
    }

    /// Back to the pool: the text view lets go of the row's text system.
    func clear() {
        clearMatchHighlights()
        detach()
        shown = nil
        attach(idleContainer)
        text.onSettle = nil
        setBar(nil, height: 0)
        isHidden = true
    }

    /// Adaptive search highlight: draws native CALayer highlight pills behind matched terms/snippet
    /// without mutating NSTextStorage, and returns the local vertical midpoint of the first match
    /// (in FeedProseRow coordinates) so the feed can scroll straight to the exact line.
    @discardableResult
    func flashMatches(terms: [String], snippet: String?, duration: TimeInterval = 2.6) -> CGFloat? {
        clearMatchHighlights()
        guard let l = shown else { return nil }
        layoutNow()
        let ranges = Self.findMatchRanges(in: l.storage.string, terms: terms, snippet: snippet)
        guard !ranges.isEmpty else { return nil }

        activeMatchTerms = terms
        activeMatchSnippet = snippet
        matchGen &+= 1
        let gen = matchGen

        matchView.isHidden = false
        let firstY = rebuildMatchLayers(layout: l, ranges: ranges)
        matchView.needsDisplay = true

        // Fade in quickly, hold so the reader's eye lands cleanly on the match, then fade out.
        if let ml = matchView.layer {
            ml.opacity = 1
            let fadeIn = CABasicAnimation(keyPath: "opacity")
            fadeIn.fromValue = 0.0
            fadeIn.toValue = 1.0
            fadeIn.duration = 0.16
            fadeIn.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ml.add(fadeIn, forKey: "match.in")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self, self.matchGen == gen, let ml = self.matchView.layer else { return }
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, self.matchGen == gen else { return }
                self.clearMatchHighlights()
            }
            let fadeOut = CABasicAnimation(keyPath: "opacity")
            fadeOut.fromValue = 1.0
            fadeOut.toValue = 0.0
            fadeOut.duration = 0.6
            fadeOut.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            ml.opacity = 0
            ml.add(fadeOut, forKey: "match.out")
            CATransaction.commit()
        }
        return firstY
    }

    func clearMatchHighlights() {
        matchGen &+= 1
        activeMatchTerms = []
        activeMatchSnippet = nil
        matchView.layer?.removeAllAnimations()
        matchView.rects = []
        matchView.layer?.opacity = 0
        matchView.isHidden = true
    }

    private func rebuildMatchLayers(layout l: FeedProseLayout, ranges: [NSRange]) -> CGFloat? {
        matchView.frame = bounds
        let origin = style == .thought ? (clip?.frame.origin ?? .zero) : text.frame.origin
        var firstMidY: CGFloat? = nil
        var firstLocalRect: CGRect? = nil
        var boxes: [NSRect] = []

        for range in ranges.prefix(16) {
            let glyphRange = l.manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { continue }
            l.manager.enumerateEnclosingRects(
                forGlyphRange: glyphRange,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: l.container
            ) { rect, _ in
                guard rect.width > 0.5, rect.height > 0.5 else { return }
                if firstLocalRect == nil { firstLocalRect = rect }
                if self.style == .thought { return }
                let box = NSRect(
                    x: origin.x + rect.minX - 2.z,
                    y: origin.y + rect.minY - 1.z,
                    width: rect.width + 4.z,
                    height: rect.height + 2.z
                )
                boxes.append(box)
                if firstMidY == nil { firstMidY = box.midY }
            }
        }
        matchView.rects = boxes
        if style == .thought, let r = firstLocalRect, let c = clip {
            let targetY = max(0, r.midY - c.contentView.bounds.height / 2)
            c.contentView.setBoundsOrigin(NSPoint(x: 0, y: targetY))
            c.reflectScrolledClipView(c.contentView)
            firstMidY = c.frame.midY
        }
        return firstMidY
    }

    /// Finds character ranges matching search terms, preferring occurrences near the snippet anchor
    /// when a long message contains the same word many times.
    static func findMatchRanges(in text: String, terms: [String], snippet: String?) -> [NSRange] {
        let ns = text as NSString
        guard ns.length > 0 else { return [] }
        let opts: NSString.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

        // 1. Anchor window from the search engine's snippet (handles long messages & semantic hits).
        var anchorRange: NSRange? = nil
        if let rawSnip = snippet {
            let clean = rawSnip
                .replacingOccurrences(of: "\u{2026}", with: "")
                .replacingOccurrences(of: "...", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.count >= 12 {
                let probeLen = min(clean.count, 48)
                let head = String(clean.prefix(probeLen))
                let r = ns.range(of: head, options: opts)
                if r.location != NSNotFound { anchorRange = r }
                else if clean.count > probeLen {
                    let midStart = clean.index(clean.startIndex, offsetBy: max(0, (clean.count - probeLen) / 2))
                    let mid = String(clean[midStart..<clean.index(midStart, offsetBy: probeLen)])
                    let mr = ns.range(of: mid, options: opts)
                    if mr.location != NSNotFound { anchorRange = mr }
                }
            }
        }

        // 2. Collect term occurrences (preferring longest/most specific terms first).
        let uniqueTerms = terms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 2 }
            .sorted { $0.count > $1.count }

        var found: [NSRange] = []
        let searchWindow: NSRange
        if let a = anchorRange {
            let lo = max(0, a.location - 200)
            let hi = min(ns.length, a.location + a.length + 400)
            searchWindow = NSRange(location: lo, length: hi - lo)
        } else {
            searchWindow = NSRange(location: 0, length: ns.length)
        }

        func collect(in window: NSRange) {
            for term in uniqueTerms {
                var pos = window.location
                let end = window.location + window.length
                while pos < end && found.count < 24 {
                    let r = ns.range(of: term, options: opts, range: NSRange(location: pos, length: end - pos))
                    if r.location == NSNotFound { break }
                    if !found.contains(where: { NSIntersectionRange($0, r).length > 0 }) {
                        found.append(r)
                    }
                    pos = r.location + max(1, r.length)
                }
            }
        }

        collect(in: searchWindow)
        if found.isEmpty && anchorRange != nil {
            collect(in: NSRange(location: 0, length: ns.length))
        }
        // Pure semantic hit where query words do not appear verbatim: highlight the anchored snippet.
        if found.isEmpty, let a = anchorRange {
            found.append(a)
        }
        found.sort { $0.location < $1.location }
        return found
    }

    /// Tight visual bounds of the row's content (in row coordinates) for the search reveal halo:
    /// wraps the right-aligned bubble for user messages and the text block for assistant prose.
    var haloContentRect: NSRect {
        if style == .user, !bubble.isHidden, bubble.frame.width > 0 {
            return bubble.frame
        }
        if style == .thought, let c = clip {
            return NSRect(x: 0, y: 0, width: bounds.width, height: c.frame.maxY)
        }
        if let l = shown {
            return NSRect(x: 0, y: 0, width: bounds.width, height: Self.padY + l.height + Self.padY)
        }
        return bounds
    }

    func probe() -> String {
        let t = text
        return "row=\(frame) hidden=\(isHidden) text=\(t.frame) thidden=\(t.isHidden) lm=\(t.layoutManager === shown?.manager) tc=\(t.textContainer === shown?.container) len=\(t.textStorage?.length ?? -1) slen=\(shown?.storage.length ?? -1) glyphs=\(shown?.manager.numberOfGlyphs ?? -1) tcnil=\(t.textContainer == nil) idle=\(t.textContainer === idleContainer) back=\(shown?.container.textView === t) attaches=\(attaches) tk2=\(t.textLayoutManager != nil) layer=\(t.layer != nil) super=\(t.superview === self) win=\(t.window != nil)"
    }

    override func layout() {
        super.layout()
        layoutNow()
    }

    private func layoutNow() {
        guard let l = shown else { return }
        if style == .thought, let c = clip {
            header?.frame = NSRect(x: 0, y: 0, width: bounds.width, height: FeedActivityRow.height())
            let top = Self.thoughtTop()
            let frame = NSRect(x: Self.thoughtLead, y: top, width: l.width, height: min(l.height, ClaudeClamp.output))
            if c.frame != frame { c.frame = frame }
            text.frame = NSRect(x: 0, y: 0, width: l.width, height: l.height)
            if let bar, !bar.isHidden {
                bar.frame = NSRect(x: frame.maxX + DT.L.cdsPadXs, y: top, width: barWidth, height: DT.L.cdsHControlXs)
            }
            updateFade()
            return
        }
        if style == .user {
            let w = min(l.usedWidth + 2 * Self.userPadX, floor(bounds.width * Self.userShare))
            let box = NSRect(x: bounds.width - w, y: Self.userTop, width: w, height: l.height + 2 * Self.userPadY)
            bubble.frame = box
            if TestHooks.enabled {
                if probeBubble == nil {
                    probeBubble = ProbeNSView.attach("feed.userBubble", to: self, declared: ["radius": Double(DT.L.radiusCard / UIZoom.factor)])
                    probeContent = ProbeNSView.attach("feed.userBubble.content", to: self)
                }
                probeBubble?.frame = box
                probeContent?.frame = box.insetBy(dx: Self.userPadX, dy: Self.userPadY)
            }
            if bubble.cornerRadius != DT.L.radiusCard { bubble.cornerRadius = DT.L.radiusCard }
            text.frame = NSRect(x: box.minX + Self.userPadX, y: box.minY + Self.userPadY - l.trim, width: l.width, height: l.height + l.trim)
            if let bar, !bar.isHidden {
                let bw = min(barWidth, bounds.width)
                bar.frame = NSRect(x: bounds.width - bw, y: box.maxY + Self.userGap, width: bw, height: Self.userBar)
            }
            if !activeMatchTerms.isEmpty || activeMatchSnippet != nil {
                let ranges = Self.findMatchRanges(in: l.storage.string, terms: activeMatchTerms, snippet: activeMatchSnippet)
                if !ranges.isEmpty { _ = rebuildMatchLayers(layout: l, ranges: ranges) }
            }
            return
        }
        text.frame = NSRect(x: Self.padX, y: Self.padY, width: l.width, height: l.height)
        if let bar, !bar.isHidden {
            bar.frame = NSRect(x: 0, y: Self.padY + l.height + Self.barGap, width: min(barWidth, bounds.width), height: barHeight)
        }
        if !activeMatchTerms.isEmpty || activeMatchSnippet != nil {
            let ranges = Self.findMatchRanges(in: l.storage.string, terms: activeMatchTerms, snippet: activeMatchSnippet)
            if !ranges.isEmpty { _ = rebuildMatchLayers(layout: l, ranges: ranges) }
        }
    }
}

/// Whether the pointer is over a native row (hosted bits inside it show their buttons then).
@MainActor final class FeedHover {
    var on = false { didSet { if on != oldValue { onChange?(on) } } }
    var onChange: ((Bool) -> Void)?
}

/// Links in prose go to the feed's own handler (session links in the app, web links in their apps).
@MainActor final class FeedProseDelegate: NSObject, NSTextViewDelegate {
    var openURL: ((URL) -> Void)?
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
        guard let url, let openURL else { return false }
        openURL(url)
        return true
    }
}

/// Flipped, hit-test-transparent view that draws adaptive match highlight pills behind prose text.
private final class FeedFlippedOverlayView: NSView {
    var rects: [NSRect] = [] { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        guard !rects.isEmpty else { return }
        DT.C.cdsBgHighlightNS.setFill()
        let r = 3.z
        for box in rects {
            NSBezierPath(roundedRect: box, xRadius: r, yRadius: r).fill()
        }
    }
}
