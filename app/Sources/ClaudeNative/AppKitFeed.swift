import AppKit
import Combine
import SwiftUI

/// The chat feed as an AppKit engine; the owner's default feed since 2026-12-04 (View > Use Classic
/// Feed switches back to the SwiftUI LazyVStack). Why and measurements: docs/perf/feed-engine-bakeoff.md.
///
/// From first principles: a chat feed is rows appended at the end, with only the last one growing.
/// The SwiftUI feed jumped because LazyVStack estimates the heights of rows it has not built and
/// several mechanisms fought over the scroll position. Here
/// 1. every row is the same SwiftUI view the classic feed shows (one source for the look, all the
///    reverse-engineered rows), hosted in a recycled NSHostingView;
/// 2. a row's height is measured once per width and variant (expanded, open steps, flash) before
///    it is placed; rows not measured yet take no space, so nothing is ever estimated;
/// 3. the scroll position has one owner: pinned to the end, or "row N plus an offset", restored by
///    arithmetic after any height change, so nothing on screen moves unless the reader scrolls;
/// 4. only rows within a screen and a half of the viewport have views; building them ahead is
///    spread over idle main-loop turns with a time budget, rows far away keep only their heights.
struct AppKitFeedView: NSViewRepresentable {
    let rows: [FeedRowItem]
    var liveRows: (() -> [FeedRowItem])? = nil
    let hosting: AppKitRowHosting
    let column: CGFloat
    var held: CGFloat? = nil
    /// Where the reader's open rows live; the engine registers itself so a toggle reaches it directly.
    var toggles: FeedToggles? = nil
    var onReachTop: (() -> Void)? = nil
    /// Commands: a changed nonce asks once.
    var endNonce = 0
    var rowRequest: (row: Int, nonce: Int)? = nil
    var reveal: (uuid: String, nonce: Int)? = nil
    var callbacks = AppKitFeedCallbacks()

    @MainActor final class Coordinator { var engine: AppKitFeedEngine? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    /// Fills what it is offered; without this SwiftUI asks AppKit's constraint engine for a fitting
    /// size on every layout pass (5 percent of a resize frame across the window's representables).
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
    func makeNSView(context: Context) -> NSScrollView {
        let e = AppKitFeedEngine()
        context.coordinator.engine = e
        toggles?.engine = e
        FeedBench.shared.appkit = e
        return e.scrollView
    }
    func updateNSView(_ v: NSScrollView, context: Context) {
        guard let e = context.coordinator.engine else { return }
        toggles?.engine = e
        e.liveRows = liveRows
        e.onReachTop = onReachTop
        e.callbacks = callbacks
        let heldBefore = e.held
        e.held = held
        e.hosting = hosting
        if heldBefore != held { e.columnSourceChanged() }
        if !e.direct { e.update(rows: rows, column: column) }
        e.command(end: endNonce, row: rowRequest, reveal: reveal)
    }
}

/// How the engine draws rows: the classic feed's row view and what else a row depends on.
struct AppKitRowHosting {
    /// The row as the SwiftUI feed draws it (with its environment).
    var content: (FeedRowItem) -> AnyView = { _ in AnyView(EmptyView()) }
    /// Everything besides the item that changes the row (expanded, open steps, flash, theme...).
    var variant: (FeedRowItem) -> Int = { _ in 0 }
    /// Rows after the transcript: queued messages and the working row.
    var tail: AnyView = AnyView(EmptyView())
    var tailKey = 0
    /// Rows drawn natively (assistant prose, collapsed activity rows), nil for every other row.
    var native: (FeedRowItem) -> FeedNativeSpec? = { _ in nil }
    /// The selection of a native row settled (the pill), and a link in one was clicked.
    var onSettle: (TextSelectionInfo?) -> Void = { _ in }
    var openURL: (URL) -> Void = { _ in }
}

/// A row the engine draws itself instead of hosting its SwiftUI view.
enum FeedNativeSpec {
    case prose(FeedProseSpec)
    case activity(FeedActivitySpec)
    case block(FeedBlockSpec)
}

struct AppKitFeedCallbacks {
    var atEnd: (Bool) -> Void = { _ in }
    /// The first row in view (the reading position) while away from the end.
    var topRow: (Int) -> Void = { _ in }
    var scrolled: () -> Void = {}
    /// A search jump landed on this row id.
    var revealed: (String, Int) -> Void = { _, _ in }
}

/// Rows whose next variant change the reader asked for (open / close): the engine animates it.
@MainActor enum FeedMotion {
    /// Row id -> the reader is opening it (true) or closing it (false).
    static var pending: [String: Bool] = [:]
    static var trace = "" { didSet { if trace.hasSuffix(" ms") { log = Array((log + [trace]).suffix(4)) } } }
    static var log: [String] = []
}

final class FeedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// A hosted row. Its content can change its own height (an image decoded, a diagram rendered, a
/// widget reporting its size): the engine hears it and measures again.
final class FeedRowHost: NSHostingView<AnyView> {
    var onResize: (() -> Void)?
    /// The height the engine placed the row at.
    var placedHeight: CGFloat = 0
    /// The width it was measured at: a layout at another width is the engine's own re-measure.
    var placedWidth: CGFloat = 0
    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        onResize?()
    }
    /// A content height change inside the row (a diagram's web view reporting its height through
    /// @State) re-lays the hosting view out without calling invalidateIntrinsicContentSize: a
    /// mermaid card grew from 244 to 459 pt while its row stayed 244 and drew over its neighbours
    /// (similarity check, 2026-12-04). The row's content reports its height from its own layout
    /// pass (onGeometryChange), so no extra sizing pass runs: asking intrinsicContentSize in
    /// layout() cost a full SwiftUI sizing per layout and tripled the expand bench (51 -> 150 ms/s).
    func contentHeight(_ h: CGFloat) {
        guard onResize != nil, abs(bounds.width - placedWidth) < 0.5, abs(ceil(h) - placedHeight) > 0.5 else { return }
        onResize?()
    }
}

@MainActor
final class AppKitFeedEngine: NSObject {
    let scrollView = NSScrollView()
    private let doc = FeedDocumentView()
    /// The column's parity probe (test mode only, ParityProbe.swift).
    private var columnProbe: ProbeNSView?
    let spacing: CGFloat = 6.z
    private let topPad = 14.z
    private let bottomPad = 12.z
    private static let tailId = "__feed_tail__"

    var hosting = AppKitRowHosting()
    var callbacks = AppKitFeedCallbacks()
    var held: CGFloat?

    private var ids: [String] = []
    private var index: [String: Int] = [:]
    private func rebuildIndex() {
        index = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
    }
    private var items: [FeedRowItem?] = []   // nil: the tail
    private var heights: [CGFloat] = []
    private var tops: [CGFloat] = []
    /// What each measured height was measured for.
    private var measured: [String: Measure] = [:]
    private struct Measure: Equatable { var width: CGFloat; var variant: Int }
    private var column: CGFloat = 740  // replaced by the first update // zoom:raw
    private var pinned = true
    private var adjusting = false
    /// The view of every row near the viewport: a hosted SwiftUI row (`FeedRowHost`) or a native
    /// prose row (`FeedProseRow`).
    private var hosts: [String: NSView] = [:]
    private var hostVariant: [String: Int] = [:]
    private var pool: [FeedRowHost] = []
    private var prosePool: [FeedProseRow] = []
    private var activityPool: [FeedActivityRow] = []
    private var blockPool: [ObjectIdentifier: [FeedBlockRow]] = [:]
    /// Native prose rows: laid-out text per row (kept near the viewport), the layouts being built, the
    /// height of the action bar (the same for every row, measured once).
    private struct ProseState { var layout: FeedProseLayout; var source: FeedProseSource; var variant: Int }
    private var proseStates: [String: ProseState] = [:]
    private let pipeline = FeedProsePipeline()
    private var lastWidthChange: CFTimeInterval = 0
    private var lastViewportWidth: CGFloat = 0
    private var bag: Set<AnyCancellable> = []
    private var lastAtEnd: Bool?
    private var lastTopRow = -1
    private var fillScheduled = false
    /// Width at which all offscreen rows have already been measured (skips O(N) full scan on tail events).
    private var fullScanWidth: CGFloat = -1
    private var lastScroll = Date.distantPast
    private var resizePending: Set<String> = []

    override init() {
        super.init()
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.documentView = doc
        let clip = scrollView.contentView
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification, object: clip)
        NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged), name: NSView.frameDidChangeNotification, object: clip)
        NotificationCenter.default.addObserver(self, selector: #selector(liveScrollStarted), name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        NotificationCenter.default.addObserver(self, selector: #selector(liveScrollEnded), name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        observeLive()
        pipeline.deliver = { [weak self] r in self?.proseBuilt(r) }
    }

    // MARK: geometry (FeedColumnLayout of the classic feed)

    private func gutter(_ total: CGFloat) -> CGFloat { min(32.z, max(16.z, (total - column - 16.z) * 0.4 + 16.z)) }
    private var colWidth: CGFloat {
        if let held { return held }
        let total = scrollView.contentView.bounds.width
        let w = max(0, min(column, total - 2 * gutter(total)))
        FeedFreeze.shared.lastWidth = w
        return w
    }
    private var colX: CGFloat {
        let total = scrollView.contentView.bounds.width, w = colWidth, g = gutter(total)
        return total >= w + 2 * g ? (total - w) / 2 : min(g, (total - w) / 2)
    }

    private func rebuildTops() {
        tops = []
        tops.reserveCapacity(heights.count)
        var y = topPad
        for h in heights {
            tops.append(y)
            if h > 0 { y += h + spacing }
        }
        // y carries one spacing after the last placed row; the classic feed has none there.
        let total = max(y - (heights.contains { $0 > 0 } ? spacing : 0) + bottomPad, scrollView.contentView.bounds.height)
        let w = scrollView.contentView.bounds.width
        if doc.frame.size != NSSize(width: w, height: total) {
            // The clip view clamps its origin to the new document size: that is the engine moving the
            // view, not the reader (a clamp while streaming read as a scroll and let go of the end).
            let was = adjusting
            adjusting = true
            doc.setFrameSize(NSSize(width: w, height: total))
            adjusting = was
        }
        if TestHooks.enabled {
            if columnProbe == nil { columnProbe = ProbeNSView.attach("feed.column", to: doc) }
            columnProbe?.frame = NSRect(x: colX, y: 0, width: colWidth, height: total)
        }
    }

    private var atEnd: Bool {
        let clip = scrollView.contentView.bounds
        return clip.maxY >= doc.frame.height - 2
    }

    /// The reader's gesture (with its momentum and rubber band) is running.
    private var liveScrolling = false
    @objc private func liveScrollStarted() { liveScrolling = true }
    @objc private func liveScrollEnded() {
        liveScrolling = false
        if pinned { setOffset(.greatestFiniteMagnitude) }
        tile()
    }

    private func setOffset(_ y: CGFloat) {
        let clip = scrollView.contentView
        let maxY = max(0, doc.frame.height - clip.bounds.height)
        // Past an end during the reader's gesture the rubber band owns the position and brings it
        // back itself. Setting it here clamped it to the end for one frame and the band pulled it
        // out again on the next: with a live turn streaming (an update every few frames) the feed
        // shook at the end (2026-12-05, measured on the owner's recording: 22, -4, 19, 17, -4 px).
        // The end is applied when the gesture ends (liveScrollEnded).
        if liveScrolling, clip.bounds.minY > maxY + 0.5 || clip.bounds.minY < -0.5 { return }
        let target = min(max(0, y), maxY)
        guard abs(clip.bounds.minY - target) > 0.25 else { return }
        adjusting = true
        clip.setBoundsOrigin(NSPoint(x: 0, y: target))
        scrollView.reflectScrolledClipView(clip)
        adjusting = false
    }

    private func firstRow(atOrAfter y: CGFloat) -> Int? {
        guard !tops.isEmpty else { return nil }
        var lo = 0, hi = tops.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if tops[mid] + heights[mid] < y { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// The first row in view and how far the viewport top is into it.
    private func anchorId() -> (String, CGFloat)? {
        let y = scrollView.contentView.bounds.minY
        guard let i = firstRow(atOrAfter: y) else { return nil }
        return (ids[i], y - tops[i])
    }

    /// Heights changed: the end stays the end, otherwise the anchor row stays where it was.
    private func applyHeights(keeping a: (String, CGFloat)?) {
        rebuildTops()
        if pinned {
            setOffset(.greatestFiniteMagnitude)
        } else if let (id, off) = a, let i = index[id] {
            setOffset(tops[i] + off)
        }
        tile()
    }

    // MARK: input from SwiftUI

    /// Asks for older messages when the reader nears the top (nil: none left).
    var onReachTop: (() -> Void)?
    private var askedOlderAt = -1

    /// Rows with the live streaming text; read once per main-loop turn after tokens arrive, so
    /// SwiftUI does not run for the window per token.
    var liveRows: (() -> [FeedRowItem])?
    private var liveSub: AnyCancellable?
    private var livePending = false
    private func observeLive() {
        liveSub = StreamText.shared.$revision.dropFirst().sink { [weak self] _ in
            guard let self, !self.livePending else { return }
            self.livePending = true
            DispatchQueue.main.async { MainActor.assumeIsolated {
                self.livePending = false
                guard !self.direct, let r = self.liveRows?() else { return }
                self.update(rows: r, column: self.column)
            } }
        }
    }

    /// Bench: rows come straight from the scenario, not from the app state (`bench direct on`).
    var direct = false
    func updateDirect(_ rows: [FeedRowItem]) { update(rows: rows, column: column) }

    private var tailKey = Int.min

    func update(rows: [FeedRowItem], column: CGFloat) {
        let widthChanged = column != self.column
        if widthChanged { lastWidthChange = CACurrentMediaTime() }
        self.column = column
        let tailChanged = hosting.tailKey != tailKey
        tailKey = hosting.tailKey
        // The same rows (every view update while the column width animates or the window resizes):
        // no ids are built and nothing is diffed. Equal rows share their string storage, so this
        // compare is a pointer check per row (the full path cost 95 of 1100 busy samples in a resize).
        if !tailChanged, rows.count + 1 == items.count, zip(rows, items).allSatisfy({ $0 == $1 }) {
            if widthChanged { fullScanWidth = -1; applyHeights(keeping: anchorId()) } else { refreshVariants() }
            return
        }
        // Fast path for live turns: same ids (e.g. growing activityGroup or prose at the end) or
        // pure tail append (1..k rows added at the end). Skips rebuilding 5 O(N) dicts and Set(ids).
        let oldRowCount = max(0, ids.count - 1)
        if !widthChanged, oldRowCount > 0, rows.count >= oldRowCount,
           rows.first?.stableId == ids.first,
           (0..<oldRowCount).allSatisfy({ ids[$0] == rows[$0].stableId }) {
            let keep = anchorId()
            var changedIndices: [Int] = []
            for i in 0..<oldRowCount where items[i] != rows[i] {
                items[i] = rows[i]
                changedIndices.append(i)
            }
            if rows.count > oldRowCount {
                let tailHeight = heights.removeLast()
                let tailItem = items.removeLast()
                let tailId = ids.removeLast()
                for i in oldRowCount..<rows.count {
                    let r = rows[i]
                    let rid = r.stableId
                    ids.append(rid)
                    index[rid] = i
                    items.append(r)
                    heights.append(0)
                    changedIndices.append(i)
                }
                ids.append(tailId)
                index[tailId] = ids.count - 1
                items.append(tailItem)
                heights.append(tailHeight)
            }
            if tailChanged { changedIndices.append(ids.count - 1) }
            for i in changedIndices {
                let id = ids[i]
                if hosts[id] is FeedProseRow, kind(i) == .prose {
                    requestProse(i, keep: true)
                } else {
                    measured[id] = nil
                    if hosts[id] != nil {
                        refill(id, row: i)
                    } else if i >= oldRowCount {
                        // Newly appended row: measure immediately so tops are accurate right away.
                        ensureMeasured(i)
                    }
                }
            }
            refreshVariants(apply: false)
            applyHeights(keeping: keep)
            return
        }
        fullScanWidth = -1
        let newIds = rows.map(\.stableId) + [Self.tailId]
        let newItems: [FeedRowItem?] = rows.map { $0 } + [nil]
        // The reading position is taken before the rows change (older rows may be prepended).
        let keep = anchorId()
        // Another session (no row in common): open at its end, or at its "New" line when the
        // replies since the last visit are taller than what the end shows (Claude.app's
        // bringLineUp: the reader starts at the first reply they have not seen).
        let opened = !rows.isEmpty && !rows.contains(where: { index[$0.stableId] != nil })
        if !ids.isEmpty, opened {
            pinned = true
            askedOlderAt = -1
            measured = [:]
        }
        let old = Dictionary(zip(ids, items), uniquingKeysWith: { a, _ in a })
        let oldHeights = Dictionary(zip(ids, heights), uniquingKeysWith: { a, _ in a })
        ids = newIds
        rebuildIndex()
        items = newItems
        heights = ids.map { oldHeights[$0] ?? 0 }
        let live = Set(ids)
        measured = measured.filter { live.contains($0.key) }
        proseStates = proseStates.filter { live.contains($0.key) }
        for (i, id) in ids.enumerated() {
            let changed = i == ids.count - 1 ? tailChanged : old[id].map { $0 != newItems[i] } ?? true
            if changed {
                if hosts[id] is FeedProseRow, kind(i) == .prose {
                    // A native row keeps its text and height until the new layout is built off the
                    // main thread (a streaming row changes with every word).
                    requestProse(i, keep: true)
                } else {
                    measured[id] = nil
                    refill(id, row: i)
                }
            }
        }
        for (id, h) in hosts where !live.contains(id) { recycle(id, h) }
        refreshVariants(apply: false)
        applyHeights(keeping: keep)
        if opened, pendingReveal == nil, let i = items.firstIndex(where: { if case .unreadLine? = $0 { return true }; return false }) {
            scroll(toRow: i, center: false)
        }
        tryExecutePendingReveal()
    }

    /// Rows whose variant changed (expanded, open steps, flash, theme) are drawn and measured again.
    /// A change the reader asked for (FeedMotion) moves like Claude.app's collapsible: everything is
    /// laid out once at the end state, then Core Animation carries the frames there.
    /// The reader opened or closed a row: its variant changed without a SwiftUI pass (FeedToggles).
    func refreshNow() { refreshVariants() }

    private var activeMotionCleanup: [() -> Void] = []
    private var motionGen = 0

    private func cancelActiveMotion() {
        motionGen &+= 1
        let todo = activeMotionCleanup
        activeMotionCleanup = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for v in hosts.values { v.layer?.removeAnimation(forKey: "feed.slide") }
        todo.forEach { $0() }
        CATransaction.commit()
    }

    private func refreshVariants(apply: Bool = true) {
        let a = apply ? anchorId() : nil
        let changed = hosts.keys.filter { id in index[id].map { hostVariant[id] != variant($0) } ?? false }
        guard !changed.isEmpty else { return }
        if apply { fullScanWidth = -1 }
        let moving = apply ? changed.filter { FeedMotion.pending[$0] != nil } : []
        let closing = Set(moving.filter { FeedMotion.pending[$0] == false })
        for id in changed { FeedMotion.pending[id] = nil }
        if !moving.isEmpty { cancelActiveMotion() }
        let t0 = CACurrentMediaTime()
        let before = moving.isEmpty ? nil : motionBefore(moving, closing: closing)
        let t1 = CACurrentMediaTime()
        for id in changed { if let i = index[id] { refill(id, row: i) } }
        let t2 = CACurrentMediaTime()
        guard apply else { return }
        applyHeights(keeping: a)
        let t3 = CACurrentMediaTime()
        if !moving.isEmpty { FeedMotion.trace = "" }
        if let before { animateMotion(from: before) }
        if !moving.isEmpty {
            let kinds = changed.compactMap { index[$0] }.map { i in switch kind(i) { case .prose: "N"; case .activity: "A"; case .block: "B"; case .hosted: "H" } }
            FeedMotion.trace += String(format: " changed=%@ snap=%.1f refill=%.1f heights=%.1f anim=%.1f ms", kinds.joined(), (t1 - t0) * 1000, (t2 - t1) * 1000, (t3 - t2) * 1000, (CACurrentMediaTime() - t3) * 1000)
        }
    }

    // MARK: motion (open / close of a row)

    private struct MotionBefore {
        var offset: CGFloat
        var frames: [String: NSRect]
        var moving: [String: (height: CGFloat, image: CGImage?)]
    }

    private func motionBefore(_ ids: [String], closing: Set<String>) -> MotionBefore {
        var m = MotionBefore(offset: scrollView.contentView.bounds.minY, frames: [:], moving: [:])
        for (id, v) in hosts where !v.isHidden { m.frames[id] = v.frame }
        for id in ids {
            guard let v = hosts[id], !v.isHidden, v.bounds.height > 0 else { continue }
            // The old look of the row, for a close: the new (shorter) row is drawn at once, the old
            // one is clipped away above it.
            var image: CGImage?
            if closing.contains(id), let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: rep)
                image = rep.cgImage
            }
            m.moving[id] = (v.frame.height, image)
        }
        return m
    }

    private func animateMotion(from b: MotionBefore) {
        let off = scrollView.contentView.bounds.minY
        let dur = ClaudeMotion.step.duration
        let curve = CAMediaTimingFunction(controlPoints: Float(ClaudeMotion.step.curve.x1), Float(ClaudeMotion.step.curve.y1),
                                          Float(ClaudeMotion.step.curve.x2), Float(ClaudeMotion.step.curve.y2))
        func anim(_ key: String, from: Any, to: Any) -> CABasicAnimation {
            let x = CABasicAnimation(keyPath: key)
            x.fromValue = from; x.toValue = to; x.duration = dur; x.timingFunction = curve
            x.isRemovedOnCompletion = true
            return x
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var cleanup: [() -> Void] = []
        // Every row slides from where the reader saw it to where it is now.
        for (id, v) in hosts where !v.isHidden {
            guard let layer = v.layer, let old = b.frames[id] else { continue }
            let dy = (old.minY - b.offset) - (v.frame.minY - off)
            if abs(dy) > 0.5 { layer.add(anim("transform.translation.y", from: dy, to: 0), forKey: "feed.slide") }
        }
        for (id, was) in b.moving {
            guard let v = hosts[id], let layer = v.layer else { continue }
            let h1 = v.frame.height, h0 = was.height, w = v.frame.width
            // Use cumulative contentsAreFlipped(), NOT local isGeometryFlipped: child layers inside
            // flipped FeedDocumentView inherit Y-down space while their own isGeometryFlipped is false.
            let yUp = !layer.contentsAreFlipped()
            FeedMotion.trace += " | \(type(of: v)) \(Int(h0))->\(Int(h1))"
            let prevZ = layer.zPosition
            layer.zPosition = -1
            cleanup.append { [weak layer] in layer?.zPosition = prevZ }
            if h1 >= h0 {
                // Open: the row is drawn at its full height and uncovered smoothly from top down.
                let mask = CALayer()
                mask.backgroundColor = NSColor.black.cgColor
                mask.anchorPoint = .zero
                mask.frame = CGRect(x: -w, y: 0, width: 3 * w, height: h1)  // wide: what bleeds sideways stays visible // zoom:raw
                mask.add(anim("bounds.size.height", from: h0, to: h1), forKey: "feed.reveal")
                if yUp {
                    mask.add(anim("position.y", from: h1 - h0, to: 0), forKey: "feed.reveal.y")
                }
                layer.mask = mask
                cleanup.append { [weak layer] in if layer?.mask === mask { layer?.mask = nil } }
            } else if let image = was.image {
                // Close: fixed-size snapshot inside a top-anchored clipping container shrinks h0 -> h1.
                // Using a clip container avoids contentsGravity flip quirks across Y-up / Y-down layers.
                let prevMaskToBounds = layer.masksToBounds
                layer.masksToBounds = false
                let clip = CALayer()
                clip.masksToBounds = true
                clip.anchorPoint = .zero
                clip.frame = CGRect(x: 0, y: 0, width: w, height: h1)
                // Opaque in the canvas colour: the snapshot is transparent between its glyphs, and the
                // row's new (shorter) content under it showed through, so "Thought process" and the
                // next steps were drawn over the closing command's text (owner's recording 2026-12-05).
                var canvas = NSColor.clear.cgColor
                v.effectiveAppearance.performAsCurrentDrawingAppearance { canvas = ClaudeTheme.bg100NS.cgColor }
                clip.backgroundColor = canvas
                let snap = CALayer()
                snap.contents = image
                snap.contentsScale = v.window?.backingScaleFactor ?? 2
                snap.contentsGravity = .resize
                snap.anchorPoint = .zero
                snap.frame = CGRect(x: 0, y: yUp ? h1 - h0 : 0, width: w, height: h0)
                clip.addSublayer(snap)
                clip.add(anim("bounds.size.height", from: h0, to: h1), forKey: "feed.clip")
                if yUp {
                    clip.add(anim("position.y", from: h1 - h0, to: 0), forKey: "feed.clip.y")
                    snap.add(anim("position.y", from: 0, to: h1 - h0), forKey: "feed.snap.y")
                }
                layer.addSublayer(clip)
                cleanup.append { [weak layer] in clip.removeFromSuperlayer(); layer?.masksToBounds = prevMaskToBounds }
            }
        }
        CATransaction.commit()
        if !cleanup.isEmpty {
            motionGen &+= 1
            let gen = motionGen
            activeMotionCleanup = cleanup
            DispatchQueue.main.asyncAfter(deadline: .now() + dur + 0.02) { [weak self] in
                guard let self, self.motionGen == gen else { return }
                let todo = self.activeMotionCleanup
                self.activeMotionCleanup = []
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                todo.forEach { $0() }
                CATransaction.commit()
            }
        }
    }

    private func variant(_ i: Int) -> Int {
        guard let item = items[i] else { return tailKey }
        return hosting.variant(item)
    }

    // MARK: commands

    private var endNonce = 0, rowNonce = 0, revealNonce = 0
    private var pendingReveal: SearchReveal.Request? = nil
    private var haloView: NSView? = nil
    private var haloRowId: String? = nil
    private var haloGen = 0

    func command(end: Int, row: (row: Int, nonce: Int)?, reveal: (uuid: String, nonce: Int)?) {
        if end != endNonce {
            endNonce = end
            pinned = true
            setOffset(.greatestFiniteMagnitude)
            tile()
        }
        if let row, row.nonce != rowNonce {
            rowNonce = row.nonce
            scroll(toRow: row.row, center: false)
        }
        if let reveal, reveal.nonce != revealNonce, reveal.nonce > SearchReveal.shared.consumed {
            let full = SearchReveal.shared.request.flatMap { $0.nonce == reveal.nonce ? $0 : nil }
                ?? SearchReveal.Request(sessionId: "", uuid: reveal.uuid, query: nil, terms: [], snippet: nil, nonce: reveal.nonce)
            if pendingReveal?.nonce != full.nonce {
                pendingReveal = full
            }
            tryExecutePendingReveal()
        }
    }

    /// Executes a pending search jump only once the scroll view has real non-zero geometry and
    /// the target row exists. Prevents consuming the reveal during a newly opened tab's zero-size
    /// initial layout pass.
    private func tryExecutePendingReveal() {
        guard let req = pendingReveal else { return }
        if req.nonce <= SearchReveal.shared.consumed {
            pendingReveal = nil
            return
        }
        let clipBounds = scrollView.contentView.bounds
        guard clipBounds.height > 1, colWidth > 1, !ids.isEmpty else { return }
        let terms = Self.effectiveTerms(query: req.query, terms: req.terms)
        guard let i = revealRowIndex(uuid: req.uuid, terms: terms, snippet: req.snippet) else { return }

        revealNonce = req.nonce
        pendingReveal = nil
        if let prevId = haloRowId, prevId != ids[i], let prevProse = hosts[prevId] as? FeedProseRow {
            prevProse.clearMatchHighlights()
        }
        // Measure target row first so intra-row match coordinates are known before scrolling,
        // then apply visual highlights AFTER scroll(toRow:) so doc resize during rebuildTops()
        // cannot recycle the view and clear its match layers.
        ensureMeasured(i)
        let intraRowY: CGFloat? = (hosts[ids[i]] as? FeedProseRow)?.flashMatches(terms: terms, snippet: req.snippet)
        scroll(toRow: i, center: true, intraRowY: intraRowY)
        if let prose = hosts[ids[i]] as? FeedProseRow {
            _ = prose.flashMatches(terms: terms, snippet: req.snippet)
        }
        flashRowHalo(rowId: ids[i])
        callbacks.revealed(ids[i], req.nonce)
    }

    private static func effectiveTerms(query: String?, terms: [String]) -> [String] {
        var out: [String] = []
        var seen: Set<String> = []
        for t in terms {
            let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty, seen.insert(clean.lowercased()).inserted { out.append(clean) }
        }
        if let raw = query {
            let cleanFull = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanFull.count >= 2, !cleanFull.contains(":"), seen.insert(cleanFull.lowercased()).inserted {
                out.append(cleanFull)
            }
            for part in raw.split(whereSeparator: { $0.isWhitespace || $0 == "\"" }) {
                let s = String(part)
                if s.hasPrefix("-") || s.contains(":") || s.count < 2 { continue }
                if seen.insert(s.lowercased()).inserted { out.append(s) }
            }
        }
        return out
    }

    /// Picks the exact row of a message (prose, code block, table, plan, user bubble, activity
    /// step) that holds the hit, scoring by search terms and snippet when a message spans multiple
    /// rows, and falling back to snippet/term match across loaded rows if the record uuid merged.
    private func revealRowIndex(uuid: String, terms: [String], snippet: String?) -> Int? {
        func text(of item: FeedRowItem) -> String {
            switch item {
            case .assistantProse(_, let t, _, _, _), .assistantMathProse(_, let t, _, _): return t
            case .assistantCodeBlock(_, _, let c): return c
            case .assistantTable(_, let h, let rows): return (h + rows.flatMap { $0 }).joined(separator: " ")
            case .planChecklist(_, let title, let items): return (title ?? "") + " " + items.map(\.content).joined(separator: " ")
            case .userMessage(_, let p, _): return p.plainText
            case .activityGroup(_, let head, let steps, _, _):
                let stepText = steps.map { s -> String in
                    switch s.kind {
                    case .thinking(let t): return t
                    case .tool(let t): return "\(t.name) \(t.detail) \(t.result ?? "")"
                    }
                }.joined(separator: " ")
                return head + " " + stepText
            case .notice(_, _, let n): return "\(n.label) \(n.mono ?? "")"
            case .wrapUpCard(_, let ask, let recap, _, _): return "\(ask) \(recap)"
            default: return ""
            }
        }

        let cleanSnip = snippet?
            .replacingOccurrences(of: "\u{2026}", with: "")
            .replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let snipProbe = cleanSnip.flatMap { $0.count >= 10 ? String($0.prefix(40)).lowercased() : nil }
        let lowerTerms = terms.map { $0.lowercased() }.filter { $0.count >= 2 }

        func score(_ idx: Int) -> Int {
            guard let item = items[idx] else { return 0 }
            let hay = text(of: item).lowercased()
            if hay.isEmpty { return 0 }
            var s = 0
            if let p = snipProbe, hay.contains(p) { s += 100 }
            for t in lowerTerms where hay.contains(t) { s += 10 + min(t.count, 12) }
            return s
        }

        // Direct match by row stableId or by step id inside an activityGroup.
        let matches = ids.indices.filter { idx in
            if ids[idx].contains(uuid) { return true }
            if case .activityGroup(_, _, let steps, _, _)? = items[idx] {
                return steps.contains { $0.id.contains(uuid) }
            }
            return false
        }
        if let first = matches.first {
            if matches.count == 1 { return first }
            if let best = matches.max(by: { score($0) < score($1) }), score(best) > 0 {
                return best
            }
            return first
        }

        // Fallback: if the record uuid was merged into an adjacent row (or focus mode collapsed a
        // tool call), locate the exact row carrying the search engine's snippet or matched terms.
        if snipProbe != nil || !lowerTerms.isEmpty {
            var bestIdx: Int? = nil
            var bestScore = 0
            for idx in items.indices {
                let sc = score(idx)
                if sc > bestScore {
                    bestScore = sc
                    bestIdx = idx
                }
            }
            if bestScore > 0, let bestIdx { return bestIdx }
        }
        return nil
    }

    private func flashRowHalo(rowId: String) {
        haloGen &+= 1
        let gen = haloGen
        haloRowId = rowId
        let view = haloView ?? {
            let v = NSView(frame: .zero)
            v.wantsLayer = true
            v.layer?.cornerRadius = DT.L.cdsRadius
            v.layer?.cornerCurve = .continuous
            v.layer?.borderWidth = 1.5
            doc.addSubview(v, positioned: .below, relativeTo: nil)
            haloView = v
            return v
        }()
        if let l = view.layer {
            l.removeAllAnimations()
            scrollView.effectiveAppearance.performAsCurrentDrawingAppearance {
                l.backgroundColor = DT.C.cdsBgEditorHighlightBlueNS.cgColor
                l.borderColor = DT.C.cdsFillAccentNS.withAlphaComponent(0.45).cgColor
            }
            l.opacity = 1
        }
        updateHaloFrame()
        view.isHidden = false

        if let l = view.layer {
            let fadeIn = CABasicAnimation(keyPath: "opacity")
            fadeIn.fromValue = 0.0
            fadeIn.toValue = 1.0
            fadeIn.duration = 0.16
            fadeIn.timingFunction = CAMediaTimingFunction(name: .easeOut)
            l.add(fadeIn, forKey: "halo.in")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
            guard let self, self.haloGen == gen, let v = self.haloView, let l = v.layer else { return }
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, self.haloGen == gen else { return }
                self.haloRowId = nil
                self.haloView?.isHidden = true
            }
            let fadeOut = CABasicAnimation(keyPath: "opacity")
            fadeOut.fromValue = 1.0
            fadeOut.toValue = 0.0
            fadeOut.duration = 0.65
            fadeOut.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            l.opacity = 0
            l.add(fadeOut, forKey: "halo.out")
            CATransaction.commit()
        }
    }

    private func updateHaloFrame() {
        guard let v = haloView, let rid = haloRowId, let i = index[rid], i < tops.count, heights[i] > 0 else {
            haloView?.isHidden = true
            return
        }
        if let prose = hosts[rid] as? FeedProseRow {
            let content = prose.haloContentRect
            let isBubble = prose.style == .user
            let padX: CGFloat = isBubble ? 4.z : 8.z
            let padY: CGFloat = isBubble ? 4.z : 4.z
            v.layer?.cornerRadius = isBubble ? (DT.L.radiusCard + 3.z) : DT.L.cdsRadius
            v.frame = NSRect(
                x: max(2.z, colX + content.minX - padX),
                y: max(0, tops[i] + content.minY - padY),
                width: content.width + 2 * padX,
                height: content.height + 2 * padY
            )
            return
        }
        let padX = 8.z
        let padY = 4.z
        v.layer?.cornerRadius = DT.L.cdsRadius
        v.frame = NSRect(
            x: max(2.z, colX - padX),
            y: max(0, tops[i] - padY),
            width: colWidth + 2 * padX,
            height: heights[i] + 2 * padY
        )
    }

    /// Puts row `i` at the top (or the centre) of the view, measuring it and its neighbours first
    /// so the target is where the arithmetic says. When `intraRowY` is given (e.g. a search hit
    /// deep inside a long prose block), centres the viewport on that exact line inside row `i`.
    private func scroll(toRow i: Int, center: Bool, intraRowY: CGFloat? = nil) {
        guard i >= 0, i < ids.count else { return }
        let clipH = scrollView.contentView.bounds.height
        var y = 0.0, k = i
        while k < ids.count, y < clipH * 2 { ensureMeasured(k); y += heights[k] + spacing; k += 1 }
        // The rows above too, a band's worth: unmeasured rows take no room, so without them row i
        // would sit at the very top of the document and the view would open there (at row 0).
        y = 0; k = i - 1
        while k >= 0, y < clipH * 2 { ensureMeasured(k); y += heights[k] + spacing; k -= 1 }
        rebuildTops()
        pinned = false
        let focusY = intraRowY.map { tops[i] + min(max(0, $0), heights[i]) } ?? (tops[i] + heights[i] / 2)
        let target = center ? focusY - clipH / 2 : tops[i] - topPad
        setOffset(target)
        pinned = atEnd
        tile()
    }

    /// Test hook (bench scrollto): row `i` (or the end, or the very top) at the viewport top.
    func benchScroll(row i: Int?, end: Bool) {
        if end { pinned = true; setOffset(.greatestFiniteMagnitude); tile(); return }
        guard let i, i >= 0, i < ids.count else { pinned = false; setOffset(0); tile(); return }
        let clipH = scrollView.contentView.bounds.height
        var y = 0.0, k = i
        while k < ids.count, y < clipH * 2 { ensureMeasured(k); y += heights[k] + spacing; k += 1 }
        rebuildTops()
        pinned = false
        setOffset(tops[i])
        pinned = atEnd
        tile()
    }

    // MARK: hosting

    private func makeHost() -> FeedRowHost {
        if let h = pool.popLast() { h.isHidden = false; return h }
        let h = FeedRowHost(rootView: AnyView(EmptyView()))
        h.sizingOptions = [.intrinsicContentSize]
        doc.addSubview(h)
        return h
    }

    private func makeActivityRow() -> FeedActivityRow {
        if let a = activityPool.popLast() { a.isHidden = false; return a }
        let a = FeedActivityRow(frame: .zero)
        doc.addSubview(a)
        return a
    }

    private func makeBlockRow(_ type: FeedBlockRow.Type) -> FeedBlockRow {
        if let b = blockPool[ObjectIdentifier(type)]?.popLast() { b.isHidden = false; return b }
        let b = type.init()
        doc.addSubview(b)
        return b
    }

    private func makeProseRow() -> FeedProseRow {
        if let p = prosePool.popLast() { p.isHidden = false; return p }
        let p = FeedProseRow()
        doc.addSubview(p)
        return p
    }

    private func recycle(_ id: String, _ v: NSView) {
        if let h = v as? FeedRowHost {
            h.onResize = nil
            h.isHidden = true
            pool.append(h)
        } else if let p = v as? FeedProseRow {
            p.clear()
            prosePool.append(p)
        } else if let a = v as? FeedActivityRow {
            a.clear()
            activityPool.append(a)
        } else if let b = v as? FeedBlockRow {
            b.clear()
            blockPool[ObjectIdentifier(type(of: b)), default: []].append(b)
        }
        hosts[id] = nil
        hostVariant[id] = nil
    }

    private func nativeSpec(_ i: Int) -> FeedNativeSpec? { items[i].flatMap(hosting.native) }
    private func proseSpec(_ i: Int) -> FeedProseSpec? {
        if case .prose(let p)? = nativeSpec(i) { return p }
        return nil
    }
    private enum Kind { case hosted, prose, activity, block }
    private func kind(_ i: Int) -> Kind {
        switch nativeSpec(i) {
        case .prose?: return .prose
        case .activity?: return .activity
        case .block?: return .block
        case nil: return .hosted
        }
    }
    private func kind(of v: NSView) -> Kind {
        v is FeedProseRow ? .prose : v is FeedActivityRow ? .activity : v is FeedBlockRow ? .block : .hosted
    }
    private var proseWidth: CGFloat { max(1, colWidth - 2 * FeedProseRow.padX) }
    /// The width a native text row lays its text out at.
    private func activityHeight(_ i: Int) -> CGFloat {
        guard case .activity(let spec)? = nativeSpec(i) else { return FeedActivityRow.height() }
        return FeedActivityRow.height(cells: spec.cells, width: colWidth)
    }

    private func textWidth(_ s: FeedProseSource) -> CGFloat {
        switch s.style {
        case .user: FeedProseRow.userTextWidth(column: colWidth)
        case .thought: FeedProseRow.thoughtTextWidth(column: colWidth)
        case .answer: proseWidth
        }
    }

    /// A view of the kind row `i` needs: the old one when it fits, else a new one.
    private func viewFor(_ id: String, row i: Int) -> NSView {
        let want = kind(i)
        let block: FeedBlockRow.Type? = if case .block(let b)? = nativeSpec(i) { b.rowType } else { nil }
        if let v = hosts[id] {
            if want == kind(of: v), block.map({ type(of: v) == $0 }) ?? true { return v }
            recycle(id, v)
        }
        let v: NSView
        switch want {
        case .prose: v = makeProseRow()
        case .activity: v = makeActivityRow()
        case .block: v = makeBlockRow(block ?? FeedCodeRow.self)
        case .hosted: v = makeHost()
        }
        hosts[id] = v
        return v
    }

    /// Draws row `i` again in a view of the right kind (it changed, or its variant did).
    private func refill(_ id: String, row i: Int) {
        guard hosts[id] != nil else { return }
        fill(viewFor(id, row: i), row: i)
    }

    /// Draws row `i` into `v` and measures it at the column width.
    private func fill(_ v: NSView, row i: Int) {
        if let p = v as? FeedProseRow { fillProse(p, row: i) }
        else if let a = v as? FeedActivityRow { fillActivity(a, row: i) }
        else if let b = v as? FeedBlockRow { fillBlock(b, row: i) }
        else if let h = v as? FeedRowHost { fillHosted(h, row: i) }
    }

    private func fillHosted(_ h: FeedRowHost, row i: Int) {
        let id = ids[i], w = colWidth
        let v = variant(i)
        let content = items[i].map(hosting.content) ?? hosting.tail
        h.rootView = AnyView(content.frame(width: w, alignment: .leading)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { [weak h] in h?.contentHeight($0) })
        hostVariant[id] = v
        h.onResize = { [weak self] in self?.rowResized(id) }
        measure(h, id: id, row: i, width: w, variant: v)
    }

    private func measure(_ h: FeedRowHost, id: String, row i: Int, width w: CGFloat, variant v: Int) {
        let height = ceil(h.fittingSize.height)
        heights[i] = height
        h.placedHeight = height
        h.placedWidth = w
        measured[id] = Measure(width: w, variant: v)
        h.frame = NSRect(x: colX, y: i < tops.count ? tops[i] : 0, width: w, height: height)
    }

    private func fillActivity(_ a: FeedActivityRow, row i: Int) {
        guard case .activity(let spec)? = nativeSpec(i) else { return }
        let id = ids[i], w = colWidth, v = variant(i)
        a.onSettle = hosting.onSettle
        a.openURL = hosting.openURL
        a.configure(spec)
        hostVariant[id] = v
        heights[i] = FeedActivityRow.height(cells: spec.cells, width: w)
        measured[id] = Measure(width: w, variant: v)
        a.frame = NSRect(x: colX, y: i < tops.count ? tops[i] : 0, width: w, height: heights[i])
        a.needsDisplay = true
    }

    private func fillBlock(_ b: FeedBlockRow, row i: Int) {
        guard case .block(let spec)? = nativeSpec(i) else { return }
        let id = ids[i], w = colWidth, v = variant(i)
        b.onSettle = hosting.onSettle
        b.openURL = hosting.openURL
        heights[i] = spec.height(width: w)
        b.frame = NSRect(x: colX, y: i < tops.count ? tops[i] : 0, width: w, height: heights[i])
        b.show(spec, width: w)
        hostVariant[id] = v
        measured[id] = Measure(width: w, variant: v)
    }

    // MARK: native prose

    /// The row's height for text of height `h`: a thought is clamped, user adds rounded chrome,
    /// answers add their chrome.
    private func proseHeight(_ spec: FeedProseSpec, text h: CGFloat) -> CGFloat {
        switch spec.source.style {
        case .thought: return FeedProseRow.thoughtHeight(text: h)
        case .user: return h + ceil(FeedProseRow.userChrome())
        case .answer: return h + proseChrome(spec)
        }
    }

    /// Height of the row around the text: the vertical padding and the bar.
    private func proseChrome(_ spec: FeedProseSpec) -> CGFloat {
        if spec.source.style == .user { return FeedProseRow.userChrome() }
        return 2 * FeedProseRow.padY + (spec.hasBar ? FeedProseRow.barGap + FeedProseRow.answerBar : 0)
    }

    /// Draws a native prose row now: with the laid-out text it has, or one built here.
    private func fillProse(_ p: FeedProseRow, row i: Int) {
        guard let spec = proseSpec(i) else { return }
        let id = ids[i], v = variant(i), tw = textWidth(spec.source)
        let layout: FeedProseLayout
        if let st = proseStates[id], st.source == spec.source, st.variant == v {
            layout = st.layout
            if layout.width != tw { layout.relayout(width: tw) }  // the same glyphs, new lines
        } else {
            layout = FeedProseLayout.build(spec.source, width: tw)
        }
        proseStates[id] = ProseState(layout: layout, source: spec.source, variant: v)
        present(p, row: i, layout: layout, spec: spec, variant: v)
    }

    private func present(_ p: FeedProseRow, row i: Int, layout: FeedProseLayout, spec: FeedProseSpec, variant v: Int) {
        let id = ids[i], w = colWidth
        p.configure(onSettle: hosting.onSettle, openURL: hosting.openURL)
        p.show(layout)
        p.setStyle(spec.source.style)
        p.setHeader(spec.header)
        p.setBar(spec.bar, height: spec.hasBar ? (spec.source.style == .answer ? FeedProseRow.answerBar : DT.L.cdsHControlXs) : 0)
        hostVariant[id] = v
        heights[i] = proseHeight(spec, text: layout.height)
        measured[id] = Measure(width: w, variant: v)
        p.frame = NSRect(x: colX, y: i < tops.count ? tops[i] : 0, width: w, height: heights[i])
    }

    /// Builds row `i`'s text off the main thread. One build per row at a time: a request that comes
    /// while one runs is answered when it lands, with the newest text.
    private var proseInflight: Set<String> = []
    private func requestProse(_ i: Int, keep: Bool) {
        guard let spec = proseSpec(i) else { return }
        let id = ids[i]
        guard proseInflight.insert(id).inserted else { return }
        pipeline.submit([.init(id: id, source: spec.source, width: textWidth(spec.source), keep: keep)])
    }

    /// Texts laid out off the main thread arrive: the row's view shows them, its height changes,
    /// and the position holder (the end, or the anchor row) keeps what is on screen where it was.
    private func proseBuilt(_ results: [FeedProsePipeline.Result]) {
        let a = anchorId()
        var any = false
        let near = rows(in: band(1.5))
        for r in results {
            let id = r.job.id
            proseInflight.remove(id)
            guard let i = index[id], let spec = proseSpec(i) else { continue }
            let current = r.job.source == spec.source
            if !current { requestProse(i, keep: r.job.keep || hosts[id] != nil) }
            guard r.job.width == textWidth(spec.source), r.job.source.isDark == spec.source.isDark else { continue }
            let v = variant(i)
            if let layout = r.layout {
                // A newer text for a row not on screen is not worth showing; a row with a view
                // takes whatever is newest (the next one is on its way).
                guard hosts[id] != nil || (current && near.contains(i)) else { continue }
                proseStates[id] = ProseState(layout: layout, source: r.job.source, variant: v)
                let view = hosts[id] as? FeedProseRow ?? ({ let p = makeProseRow(); hosts[id] = p; return p })()
                present(view, row: i, layout: layout, spec: spec, variant: v)
                any = true
            } else if current, hosts[id] == nil, measured[id] != Measure(width: colWidth, variant: v) {
                heights[i] = proseHeight(spec, text: r.height)
                measured[id] = Measure(width: colWidth, variant: v)
                any = true
            }
        }
        if any { applyHeights(keeping: a) }
        if !results.isEmpty { scheduleFill() }
    }

    /// A hosted row changed its own height: measure again after this turn (coalesced).
    private func rowResized(_ id: String) {
        guard !resizePending.contains(id) else { return }
        resizePending.insert(id)
        DispatchQueue.main.async { MainActor.assumeIsolated {
            self.resizePending.remove(id)
            guard let i = self.index[id], let h = self.hosts[id] as? FeedRowHost else { return }
            let height = ceil(h.fittingSize.height)
            h.placedHeight = height
            guard abs(height - self.heights[i]) > 0.5 else { return }
            let a = self.anchorId()
            self.heights[i] = height
            self.applyHeights(keeping: a)
        } }
    }

    /// Row `i` has a view and a height for the current width and variant.
    @discardableResult
    private func ensureMeasured(_ i: Int) -> Bool {
        let id = ids[i]
        let w = colWidth
        if hosts[id] != nil, measured[id] == Measure(width: w, variant: variant(i)),
           hosts[id].map({ kind(of: $0) }) == kind(i) { return false }
        fill(viewFor(id, row: i), row: i)
        return true
    }

    // MARK: tiling

    private func band(_ k: CGFloat) -> ClosedRange<CGFloat> {
        let clip = scrollView.contentView.bounds
        return (clip.minY - clip.height * k)...(clip.maxY + clip.height * k)
    }

    private func rows(in r: ClosedRange<CGFloat>) -> Range<Int> {
        guard let a = firstRow(atOrAfter: r.lowerBound) else { return 0..<0 }
        var b = a
        while b < tops.count, tops[b] <= r.upperBound { b += 1 }
        return a..<b
    }

    /// The clip's size at the last bounds change: a size change is the viewport resizing (the pane
    /// around it changed), not the reader scrolling, so it keeps the end (viewportChanged follows).
    private var lastClipSize = NSSize.zero

    @objc private func boundsChanged() {
        let size = scrollView.contentView.bounds.size
        let resized = size != lastClipSize
        lastClipSize = size
        if !adjusting, !resized {
            pinned = atEnd
            lastScroll = Date()
            callbacks.scrolled()
        }
        tile()
        let clip = scrollView.contentView.bounds
        if !adjusting, !pinned, clip.minY < clip.height, let ask = onReachTop, askedOlderAt != ids.count {
            askedOlderAt = ids.count
            ask()
        }
    }

    @objc private func viewportChanged() {
        if colWidth != lastViewportWidth { lastViewportWidth = colWidth; lastWidthChange = CACurrentMediaTime() }
        if pendingReveal != nil {
            tryExecutePendingReveal()
            return
        }
        let a = anchorId()
        rebuildTops()
        if pinned { setOffset(.greatestFiniteMagnitude) } else if let (id, off) = a, let i = index[id] { setOffset(tops[i] + off) }
        tile()
    }

    /// Rows in view get hosts and heights now; rows nearby are built ahead in idle turns.
    private var tiling = false
    private func tile() {
        guard !ids.isEmpty, !tiling else { return }
        tiling = true
        defer { tiling = false }
        let keepRange = rows(in: band(2))
        for (id, h) in hosts {
            guard let i = index[id], keepRange.contains(i) else { recycle(id, h); continue }
        }
        // Laid-out text is kept for rows near the view only; far rows keep their heights.
        if proseStates.count > 80 {
            let keepIds = Set(ids[rows(in: band(3))])
            proseStates = proseStates.filter { keepIds.contains($0.key) || hosts[$0.key] != nil }
        }
        // Rows in view: measured now, walking from what holds the position (the end, or the anchor
        // row) until the view is covered. Rows above the anchor are measured later; the anchor
        // absorbs their heights.
        let a = anchorId()
        let clipH = scrollView.contentView.bounds.height
        var changed = false
        if pinned {
            var acc: CGFloat = 0, i = ids.count - 1
            while i >= 0, acc < clipH {
                if ensureMeasured(i) { changed = true }
                if heights[i] > 0 { acc += heights[i] + spacing }
                i -= 1
            }
        } else if let (id, off) = a, var i = index[id] {
            var acc = -off
            while i < ids.count, acc < clipH {
                if ensureMeasured(i) { changed = true }
                if heights[i] > 0 { acc += heights[i] + spacing }
                i += 1
            }
        }
        if changed {
            rebuildTops()
            if pinned { setOffset(.greatestFiniteMagnitude) } else if let (id, off) = a, let i = index[id] { setOffset(tops[i] + off) }
        }
        place()
        report()
        scheduleFill()
    }

    private func place() {
        let x = colX, w = colWidth
        // While the width is changing, rows out of view keep their width (only their place moves):
        // a new width re-lays a hosted row's SwiftUI content, and the rows kept two screens around
        // the view were a third of the main thread in a resize. They are laid out at the new width
        // when they come into view, measured again at that width.
        let resizing = CACurrentMediaTime() - lastWidthChange < 0.3
        let inView = resizing ? rows(in: band(0.25)) : 0..<0
        for (id, h) in hosts {
            guard let i = index[id] else { continue }
            if resizing, !inView.contains(i), h.frame.width > 0 {
                let f = NSRect(x: x, y: tops[i], width: h.frame.width, height: h.frame.height)
                if h.frame != f { h.frame = f }
                h.isHidden = heights[i] <= 0
                continue
            }
            let f = NSRect(x: x, y: tops[i], width: w, height: heights[i])
            if h.frame != f { h.frame = f }
            h.isHidden = heights[i] <= 0
        }
        updateHaloFrame()
    }

    private func report() {
        let end = atEnd
        if end != lastAtEnd { lastAtEnd = end; callbacks.atEnd(end) }
        if !end, let i = firstRow(atOrAfter: scrollView.contentView.bounds.minY), i != lastTopRow {
            lastTopRow = i
            callbacks.topRow(i)
        }
    }

    /// Builds the rows within a screen and a half of the view ahead of time, a few milliseconds per
    /// main-loop turn, nearest first; then, when the reader is not scrolling, measures the rest of
    /// the transcript (so the scroller is true) without keeping their views.
    private func scheduleFill() {
        guard !fillScheduled else { return }
        fillScheduled = true
        DispatchQueue.main.async { MainActor.assumeIsolated { self.fillScheduled = false; self.fillStep() } }
    }

    private func fillStep() {
        guard !ids.isEmpty else { return }
        // A width still changing (a window or sidebar drag): only the rows in view are measured, by
        // tile(); the rest waits for the hand to stop.
        if CACurrentMediaTime() - lastWidthChange < 0.15 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { MainActor.assumeIsolated { self.scheduleFill() } }
            return
        }
        let start = CACurrentMediaTime()
        let budget = 0.004
        let near = rows(in: band(1.5))
        let clip = scrollView.contentView.bounds
        let order = near.sorted { abs(tops[$0] - clip.midY) < abs(tops[$1] - clip.midY) }
        let a = anchorId()
        let w = colWidth
        var did = false, more = false
        var jobs: [FeedProsePipeline.Job] = []
        for i in order {
            let id = ids[i]
            let stale = hosts[id] == nil || measured[id] != Measure(width: w, variant: variant(i))
            if let spec = proseSpec(i) {
                // Native prose: laid out in the background, nearest first.
                if stale, proseInflight.insert(id).inserted { jobs.append(.init(id: id, source: spec.source, width: textWidth(spec.source), keep: true)) }
            } else if kind(i) == .activity || kind(i) == .block {
                if stale { ensureMeasured(i); did = true }   // its height on main, no SwiftUI
            } else if CACurrentMediaTime() - start < budget {
                if ensureMeasured(i) { did = true }
            } else if stale { more = true }
        }
        if !more, fullScanWidth != w, Date().timeIntervalSince(lastScroll) > 0.3 {
            // The rest, without views: native prose in the background (its height only), the other
            // rows by one sizing host.
            for i in ids.indices where measured[ids[i]] != Measure(width: w, variant: variant(i)) {
                let id = ids[i]
                guard hosts[id] == nil else { continue }
                if let spec = proseSpec(i) {
                    if jobs.count < 160, proseInflight.insert(id).inserted { jobs.append(.init(id: id, source: spec.source, width: textWidth(spec.source), keep: false)) }
                    continue
                }
                if kind(i) == .activity {
                    heights[i] = activityHeight(i)
                    measured[id] = Measure(width: w, variant: variant(i))
                    did = true
                    continue
                }
                if CACurrentMediaTime() - start >= budget { more = true; break }
                if case .block(let spec)? = nativeSpec(i) {
                    heights[i] = spec.height(width: w)
                    measured[id] = Measure(width: w, variant: variant(i))
                    did = true
                    continue
                }
                let h = sizer
                let v = variant(i)
                h.rootView = AnyView((items[i].map(hosting.content) ?? hosting.tail).frame(width: w, alignment: .leading))
                heights[i] = ceil(h.fittingSize.height)
                measured[id] = Measure(width: w, variant: v)
                did = true
            }
            sizer.rootView = AnyView(EmptyView())
            if !more && jobs.isEmpty { fullScanWidth = w }
        }
        pipeline.submit(jobs)
        if did { applyHeights(keeping: a) }
        if more { scheduleFill() }
    }

    private lazy var sizer: FeedRowHost = FeedRowHost(rootView: AnyView(EmptyView()))

    // MARK: bench

    /// Native rows against the hosted SwiftUI original, at the current width: the height of each
    /// (they must be equal, so a row does not move when it changes kind) and the count checked.
    func audit() -> String {
        let w = colWidth
        var checked = 0, bad: [String] = []
        let probe = FeedRowHost(rootView: AnyView(EmptyView()))
        for i in ids.indices {
            guard let item = items[i] else { continue }
            let native: CGFloat
            switch nativeSpec(i) {
            case .prose(let spec)?:
                native = proseHeight(spec, text: FeedProseLayout.build(spec.source, width: textWidth(spec.source)).height)
            case .activity(let spec)?:
                native = FeedActivityRow.height(cells: spec.cells, width: w)
            case .block(let spec)?:
                native = spec.height(width: w)
            case nil:
                continue
            }
            probe.rootView = AnyView(hosting.content(item).frame(width: w, alignment: .leading))
            let hosted = ceil(probe.fittingSize.height)
            checked += 1
            if abs(hosted - native) > 0.5 { bad.append("\(ids[i].prefix(12)) native=\(native) hosted=\(hosted)") }
        }
        return "audit checked=\(checked) differ=\(bad.count) \(bad.prefix(6).joined(separator: "; "))"
    }

    func visibleRows() -> [[Double]] {
        let clip = scrollView.contentView.bounds
        return hosts.compactMap { id, _ -> [Double]? in
            guard let i = index[id], i < tops.count, heights[i] > 0 else { return nil }  // the tail too: pinned follow is measured at the content end
            let y = tops[i] - clip.minY
            guard y < clip.height, y + heights[i] > 0 else { return nil }
            return [Double(i), Double(y), Double(heights[i])]
        }.sorted { $0[0] < $1[0] }
    }
}

extension AppKitFeedEngine {
    /// Test probe: rows by case and engine kind, with the share of measured height each holds.
    func kindsProbe() -> String {
        var n: [String: Int] = [:], h: [String: CGFloat] = [:], first: [String: Int] = [:]
        var total: CGFloat = 0
        for i in ids.indices {
            guard let it = items[i] else { continue }
            let c = String(String(describing: it).prefix(while: { $0 != "(" }))
            let k: String = switch kind(i) { case .prose: "N"; case .activity: "A"; case .block: "B"; case .hosted: "H" }
            let key = k + ":" + c
            n[key, default: 0] += 1; h[key, default: 0] += heights[i]; total += heights[i]
            if first[key] == nil { first[key] = i }
        }
        let measuredRows = heights.filter { $0 > 0 }.count
        return "rows=\(ids.count) measured=\(measuredRows) " + n.keys.sorted { h[$0]! > h[$1]! }.map {
            "\($0)=\(n[$0]!)/\(Int(100 * h[$0]! / max(total, 1)))%@\(first[$0]!)"
        }.joined(separator: " ")
    }

    /// Test probe: where the "New" line row is and where the view is.
    func lineProbe() -> String {
        let clip = scrollView.contentView.bounds
        guard let i = items.firstIndex(where: { if case .unreadLine? = $0 { return true }; return false }) else { return "noline rows=\(ids.count) y=\(Int(clip.minY)) pinned=\(pinned)" }
        return "line=\(i)/\(ids.count) top=\(Int(tops[i])) h=\(Int(heights[i])) y=\(Int(clip.minY)) pinned=\(pinned)"
    }

    /// The held width (a drag, a live resize) began or ended: lay the column out at the width now in force.
    func columnSourceChanged() { viewportChanged() }
}

extension AppKitFeedEngine {
    /// Test probe: hosted rows whose placed height is not what their content measures now.
    func staleProbe() -> String {
        var out: [String] = []
        for (id, v) in hosts {
            guard let h = v as? FeedRowHost, let i = index[id] else { continue }
            let now = ceil(h.fittingSize.height)
            if abs(now - heights[i]) > 0.5 { out.append("\(i) placed=\(heights[i]) now=\(now) frame=\(h.frame.height)") }
        }
        return "stale=\(out.count) " + out.joined(separator: "; ")
    }

    /// Test probe: the state of the first native prose row's text view.
    func proseProbe() -> String {
        guard let p = doc.subviews.compactMap({ $0 as? FeedProseRow }).first(where: { !$0.isHidden }) else { return "no prose row" }
        return p.probe()
    }
}
