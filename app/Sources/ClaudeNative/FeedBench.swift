import AppKit
import Combine
import SwiftUI

/// The feed bench of the test copy (docs/perf/feed-bench.md): one meter for every feed engine.
///
/// Why (2026-12-04): the owner sees the feed jump, teleport, overlap and lag, and the app use
/// 300-500 MB. Before the feed is rebuilt, the current SwiftUI feed, an AppKit engine
/// (AppKitFeed.swift) and a Rust GPUI prototype (proto/gpui-feed) are measured on the same frozen
/// real sessions, the same scripted scenarios and the same trace format, analysed by
/// tools/bench/analyze.py.
///
/// A frame is a tick of a 120 Hz timer on the main thread (the test window is invisible, so there
/// is no display refresh to follow). Each tick reads where the visible rows are, runs the
/// scenario's action, and writes one trace line; the layout and drawing the action causes delay the
/// next tick, so `dt` is the frame's real cost.
@MainActor
final class FeedBench: ObservableObject {
    static let shared = FeedBench()
    enum Engine: String { case swiftui, appkit }

    /// Set before the session opens: SwiftUI rows then report their frames.
    nonisolated(unsafe) static var active = false
    /// Row frame probes (off: to measure what the probes themselves cost).
    nonisolated(unsafe) static var probing = true
    /// Assistant prose drawn natively by the AppKit feed (off: hosted like every other row).
    nonisolated(unsafe) static var nativeProse = true
    /// Native prose rows draw blank text in the first build of this stage (see the bakeoff doc), so they are off until fixed.
    nonisolated(unsafe) static var nativeProseText = true
    /// Open steps of a run drawn natively (AppKitFeedStep).
    nonisolated(unsafe) static var nativeSteps = true
    /// AppKit only: streamed words go straight into the engine, bypassing the app state, to
    /// separate the engine's own cost from the cost of the state and SwiftUI around it.
    nonisolated(unsafe) static var direct = false
    /// The feed engine. The owner's app: the saved choice (View > Use Classic Feed), AppKit by
    /// default since 2026-12-04 (docs/perf/feed-engine-bakeoff.md). Test copies start on the same
    /// AppKit feed the owner sees (they ran the classic SwiftUI feed until 2026-12-04, so hover and
    /// tooltip bugs of the real feed passed every check); `CLAUDE_NATIVE_TEST_FEED=swiftui` picks the
    /// classic one. Test copies never save the choice.
    @Published var engine: Engine = TestHooks.enabled
        ? (Engine(rawValue: ProcessInfo.processInfo.environment["CLAUDE_NATIVE_TEST_FEED"] ?? "") ?? .appkit)
        : (Engine(rawValue: Prefs.store.string(forKey: "feedEngine") ?? "") ?? .appkit)

    func choose(_ e: Engine) {
        engine = e
        if !TestHooks.enabled { Prefs.store.set(e.rawValue, forKey: "feedEngine") }
    }
    /// The column width the scenario asks for (nil: the feed's own).
    @Published var columnOverride: CGFloat?
    /// Asks the feed to open or close a row (its stableId).
    let toggle = PassthroughSubject<String, Never>()

    /// bench scrollto end|top|<row index>: the same position in either engine, row top at the
    /// viewport top. The SwiftUI feed is scrolled with wheel events towards the row's measured
    /// frame until it holds. Answers the row and its offset.
    func scrollTo(_ what: String) -> String {
        guard let feed = BenchFeed.current(self) else { return "err no feed" }
        let end = what == "end"
        let idx = Int(what)
        if what != "top", !end, idx == nil { return "err scrollto end|top|<row>" }
        func spin(_ s: Double) { RunLoop.current.run(until: Date().addingTimeInterval(s)) }
        if engine == .appkit, let e = appkit {
            e.benchScroll(row: idx, end: end)
            spin(0.4)
        } else {
            // Real wheel events (the keeper and scrollPosition only follow those), towards the row's
            // measured frame; far rows are not built yet, so the first target is an estimate.
            var carry: CGFloat = 0, calm = 0
            for _ in 0..<120 {
                var target: CGFloat = 0
                if end { target = feed.maxOffset }
                else if let i = idx, i >= 0, i < rows.count {
                    if let f = docFrames[rows[i].stableId], live.contains(rows[i].stableId) { target = f.minY }
                    else { target = feed.maxOffset * CGFloat(i) / CGFloat(max(1, rows.count)) }
                }
                let d = target - feed.offset
                if abs(d) < 1 { calm += 1; if calm > 4 { break } } else { calm = 0 }
                _ = feed.scroll(max(-1500, min(1500, d)), carry: &carry)
                spin(0.05)
            }
            spin(0.3)
        }
        let vis = feed.rows()
        let first = vis.first.map { String(format: "row=%d y=%.0f", Int($0[0]), $0[1]) } ?? "none"
        return String(format: "ok offset=%.0f max=%.0f first %@", feed.offset, feed.maxOffset, first)
    }

    /// SwiftUI feed: each built row's frame in the feed document ("feedDoc" space).
    var docFrames: [String: CGRect] = [:]
    /// SwiftUI feed: rows the lazy stack has built now.
    var live: Set<String> = []
    /// The rows the feed shows now, in order.
    var rows: [FeedRowItem] = []
    private var indexOf: [String: Int] = [:]
    private var indexedCount = -1
    private var indexedLast = ""
    /// The AppKit engine, when it is the feed.
    weak var appkit: AppKitFeedEngine?

    private(set) var status = "idle"
    private var run: BenchRun?

    // MARK: setup

    /// Opens the fixture session and loads older pages until `want` messages are in.
    func prepare(fixture sid: String, want: Int, state: AppState) -> String {
        guard let sess = state.sessions.first(where: { $0.sessionId == sid }) else { return "err no session \(sid) (daemon index)" }
        FeedBench.active = true
        state.openSession(sess)
        status = "loading"
        Task { @MainActor in
            var waited = 0
            while waited < 600 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                waited += 1
                guard let t = state.activeTab, t.sessionId == sid else { continue }
                if t.messages.count >= want || (!t.hasOlderMessages && !t.messages.isEmpty) { break }
                if !t.messages.isEmpty, waited % 5 == 0 { state.loadOlderMessages(tabId: t.id) }
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            self.status = "ready messages=\(state.activeTab?.messages.count ?? 0) rows=\(self.rows.count)"
        }
        return "ok loading"
    }

    /// The feed's rows, noted from its body while the bench is on.
    static func note(_ rows: [FeedRowItem]) { if active { shared.rows = rows } }

    func rowIndex(_ id: String) -> Int? {
        if rows.count != indexedCount || rows.last?.stableId != indexedLast {
            indexOf = Dictionary(rows.enumerated().map { ($1.stableId, $0) }, uniquingKeysWith: { a, _ in a })
            indexedCount = rows.count
            indexedLast = rows.last?.stableId ?? ""
        }
        return indexOf[id]
    }

    /// rows.json for engines outside the app.
    func export(fixture: String, to dir: String) -> String {
        let out = rows.enumerated().map { i, r -> [String: Any] in
            var d = BenchRow(r).json
            d["i"] = i
            d["id"] = r.stableId
            return d
        }
        let doc: [String: Any] = ["fixture": fixture, "column_pt": 740, "font_pt": Double(ClaudeType.prose.size),
                                  "mono_pt": Double(ClaudeType.prose.size * 0.875), "spacing_pt": Double(6.z), "rows": out]
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        guard let data = try? JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys]) else { return "err json" }
        let path = (dir as NSString).appendingPathComponent("rows.json")
        do { try data.write(to: URL(fileURLWithPath: path)) } catch { return "err \(error)" }
        return "ok \(rows.count) rows -> \(path)"
    }

    // MARK: runs

    func start(fixture: String, scenarios: [String], state: AppState, win: NSWindow, traceDir: String) -> String {
        guard run == nil else { return "err a run is going" }
        guard let feed = BenchFeed.current(self) else { return "err no feed" }
        try? FileManager.default.createDirectory(atPath: traceDir, withIntermediateDirectories: true)
        status = "running"
        let r = BenchRun(bench: self, feed: feed, state: state, win: win, fixture: fixture, scenarios: scenarios, traceDir: traceDir)
        run = r
        r.onDone = { [weak self] summary in self?.status = "done " + summary; self?.run = nil }
        r.begin()
        return "ok started \(scenarios.joined(separator: ","))"
    }
}

/// What a row is, in the bench's shared vocabulary (rows.json and the AppKit engine).
struct BenchRow {
    enum Kind: String { case user, prose, code, activity, table, block, line }
    var kind: Kind
    var text: String
    var detail = ""
    var lang = ""
    var images = 0
    var height: CGFloat = 0

    init(_ r: FeedRowItem) {
        switch r {
        case .userMessage(_, let p, let imgs):
            kind = .user; text = p.plainText; images = imgs.count
        case .assistantProse(_, let t, _, _, _), .assistantMathProse(_, let t, _, _):
            kind = .prose; text = t
        case .assistantCodeBlock(_, let l, let c):
            kind = .code; text = c; lang = l
        case .assistantMermaid:
            kind = .block; text = "mermaid"; height = 300
        case .assistantTable(_, let h, let rows):
            kind = .table
            text = ([h] + rows).map { "| " + $0.joined(separator: " | ") + " |" }.joined(separator: "\n")
        case .inlineWidget(_, let title, _):
            kind = .block; text = title; height = 320
        case .artifactCard(_, let title, _, _, _):
            kind = .block; text = title; height = 72
        case .sentFiles(_, let caption, let paths):
            kind = .block; text = caption.isEmpty ? paths.joined(separator: " ") : caption; height = 240
        case .wrapUpCard(_, let ask, _, _, _):
            kind = .block; text = ask; height = 120
        case .subagentCard(_, let d, _, _, _, _, _, _, _):
            kind = .line; text = d
        case .chapterMarker(_, let t):
            kind = .line; text = t
        case .activityGroup(_, let headline, let steps, _, _):
            kind = .activity; text = headline
            detail = steps.prefix(40).map { s -> String in
                switch s.kind {
                case .thinking(let t): return "Thinking: " + String(t.prefix(300))
                case .tool(let t): return t.name + " " + t.summary + (t.detail.isEmpty ? "" : "\n" + String(t.detail.prefix(300)))
                }
            }.joined(separator: "\n")
        case .planChecklist(_, let title, let items):
            kind = .block; text = title ?? "Plan"; height = CGFloat(40 + 28 * items.count)
        case .notice(_, _, let n):
            kind = .line; text = n.label
        case .hostCard:
            kind = .block; text = "card"; height = 160
        case .sessionProposal(_, let p):
            kind = .block; text = p.title; height = 120
        case .unreadLine:
            kind = .line; text = "New"
        }
    }

    var json: [String: Any] {
        var d: [String: Any] = ["kind": kind.rawValue, "text": text]
        if !detail.isEmpty { d["detail"] = detail }
        if !lang.isEmpty { d["lang"] = lang }
        if images > 0 { d["images"] = images }
        if height > 0 { d["height_pt"] = Double(height) }
        return d
    }
}

/// The feed the bench drives: where the rows are, the scroll view, the end.
@MainActor
struct BenchFeed {
    let sv: NSScrollView
    let rows: () -> [[Double]]
    let spacing: CGFloat

    static func current(_ b: FeedBench) -> BenchFeed? {
        if b.engine == .appkit, let e = b.appkit {
            return BenchFeed(sv: e.scrollView, rows: { e.visibleRows() }, spacing: e.spacing)
        }
        guard let sv = FeedScrollKeeper.activeScrollView else { return nil }
        return BenchFeed(sv: sv, rows: {
            let clip = sv.contentView.bounds
            var out: [[Double]] = []
            for (id, f) in b.docFrames where b.live.contains(id) {
                let y = f.minY - clip.minY
                guard y < clip.height, y + f.height > 0, let i = b.rowIndex(id) else { continue }
                out.append([Double(i), Double(y), Double(f.height)])
            }
            return out.sorted { $0[0] < $1[0] }
        }, spacing: 6.z)
    }

    var offset: CGFloat { sv.contentView.bounds.minY }
    var maxOffset: CGFloat { max(0, (sv.documentView?.frame.height ?? 0) - sv.contentView.bounds.height) }

    /// A continuous, pixel-unit wheel event, which the scroll view applies 1:1. `dy` > 0 moves
    /// towards the end. Answers the part that could be applied.
    func scroll(_ dy: CGFloat, carry: inout CGFloat) -> CGFloat {
        let room = dy > 0 ? maxOffset - offset : -offset
        var want = dy > 0 ? min(dy, room) : max(dy, room)
        want += carry
        let whole = want.rounded(.towardZero)
        carry = want - whole
        guard whole != 0, let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                           wheel1: Int32(-whole), wheel2: 0, wheel3: 0) else { return 0 }
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        guard let ev = NSEvent(cgEvent: cg) else { return 0 }
        FeedScrollKeeper.testWheel(ev, to: sv)
        sv.scrollWheel(with: ev)
        return whole
    }
}

/// One bench run: scenarios in order, one trace file each.
@MainActor
final class BenchRun {
    let bench: FeedBench
    var feed: BenchFeed
    let state: AppState
    let win: NSWindow
    let fixture: String
    var queue: [String]
    let traceDir: String
    var onDone: ((String) -> Void)?

    private var timer: Timer?
    private var lines: [String] = []
    private var scenario = ""
    private var steps: [Step] = []
    private var k = 0
    private var local = 0
    private var t0 = 0.0
    private var last = 0.0
    private var input: CGFloat = 0
    private var carry: CGFloat = 0
    private var summary: [String] = []
    /// Words of a real reply, streamed by the scenarios.
    private lazy var words: [String] = {
        let text = bench.rows.reversed().lazy.compactMap { r -> String? in
            if case .assistantProse(_, let t, _, _, _) = r, t.count > 400 { return t } else { return nil }
        }.first ?? String(repeating: "Lorem ipsum dolor sit amet, consectetur adipiscing elit. ", count: 40)
        return text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
    }()
    private var wordAt = 0
    private var directRows: [FeedRowItem]?
    private var isDirect: Bool { FeedBench.direct && bench.engine == .appkit && bench.appkit != nil }
    private func pushDirect(_ change: (inout [FeedRowItem]) -> Void) {
        var r = directRows ?? bench.rows
        change(&r)
        directRows = r
        bench.appkit?.direct = true
        bench.appkit?.updateDirect(r)
    }
    private var streamBlock = 0
    private var streamOpen = false
    private var added = 0

    typealias Step = (_ k: Int) -> Bool

    init(bench: FeedBench, feed: BenchFeed, state: AppState, win: NSWindow, fixture: String, scenarios: [String], traceDir: String) {
        self.bench = bench; self.feed = feed; self.state = state; self.win = win
        self.fixture = fixture; self.queue = scenarios; self.traceDir = traceDir
    }

    func begin() { next() }

    private func next() {
        timer?.invalidate()
        if !scenario.isEmpty { finish() }
        guard !queue.isEmpty else { onDone?(summary.joined(separator: " ")); return }
        scenario = queue.removeFirst()
        steps = makeSteps(scenario)
        guard let f = BenchFeed.current(bench) else { onDone?("err feed gone"); return }
        feed = f
        lines = []
        k = 0; local = 0; carry = 0; input = 0
        let meta: [String: Any] = ["ev": "meta", "engine": bench.engine.rawValue, "fixture": fixture, "scenario": scenario,
                                   "rows": bench.rows.count, "viewport_h": Double(feed.sv.contentView.bounds.height),
                                   "column_pt": Double(bench.columnOverride ?? 740), "spacing_pt": Double(feed.spacing),
                                   "font_pt": Double(ClaudeType.prose.size)]
        emit(meta)
        t0 = CACurrentMediaTime() * 1000
        last = t0
        let t = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        t.tolerance = 0
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private var lastCPU = 0.0

    private func finish() {
        emit(["ev": "mem", "name": "after", "mb": PerfProbe.footprintMB()])
        emit(["ev": "end", "t": CACurrentMediaTime() * 1000 - t0])
        let path = "\(traceDir)/\(bench.engine.rawValue)-\(fixture)-\(scenario).jsonl"
        try? (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        summary.append("\(scenario):\(k)")
    }

    private func emit(_ d: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: d), let s = String(data: data, encoding: .utf8) { lines.append(s) }
    }

    private func tick() {
        let now = CACurrentMediaTime() * 1000
        let dt = now - last
        last = now
        // CPU the main thread spent since the last tick: the frame cost without the time the thread
        // waited for a core (other agents' builds share this Mac), so runs are comparable.
        var ts = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts)
        let cpuNow = Double(ts.tv_sec) * 1000 + Double(ts.tv_nsec) / 1e6
        let cdt = cpuNow - lastCPU
        lastCPU = cpuNow
        let rows = feed.rows()
        input = 0
        let done = steps.first.map { $0(local) } ?? true
        local += 1
        if done { if !steps.isEmpty { steps.removeFirst() }; local = 0 }
        var line = String(format: "{\"ev\":\"frame\",\"k\":%d,\"t\":%.2f,\"dt\":%.2f,\"c\":%.2f,\"input\":%.1f,\"rows\":[", k, now - t0, dt, cdt, Double(input))
        line += rows.map { String(format: "[%d,%.1f,%.1f]", Int($0[0]), $0[1], $0[2]) }.joined(separator: ",")
        line += "]}"
        lines.append(line)
        k += 1
        if steps.isEmpty { next() }
    }

    private func mark(_ name: String) { emit(["ev": "mark", "name": name, "t": CACurrentMediaTime() * 1000 - t0]) }
    private func edit(_ what: String) { emit(["ev": "edit", "k": k, "what": what]) }

    // MARK: steps

    private func scroll(_ dy: CGFloat) { input += feed.scroll(dy, carry: &carry) }

    private func settle(_ n: Int) -> Step { { k in k >= n - 1 } }

    private func flick(towardsEnd: Bool, maxTicks: Int = 3000) -> Step {
        var v: CGFloat = 50  // contract velocity, points per tick // zoom:raw
        return { [unowned self] k in
            let edge = towardsEnd ? self.feed.offset >= self.feed.maxOffset - 0.5 : self.feed.offset <= 0.5
            if edge || k >= maxTicks { return true }
            self.scroll(towardsEnd ? v : -v)
            v *= 0.97
            if v < 1 { v = 50 }
            return false
        }
    }

    private func drag(towardsEnd: Bool, perTick: CGFloat = 400, ticks: Int = 100) -> Step {
        { [unowned self] k in
            self.scroll(towardsEnd ? perTick : -perTick)
            return k >= ticks - 1
        }
    }

    private func scrollBy(_ total: CGFloat, perTick: CGFloat = 50) -> Step {
        var done: CGFloat = 0
        return { [unowned self] _ in
            let d = min(perTick, abs(total) - done)
            self.scroll(total > 0 ? d : -d)
            done += d
            return done >= abs(total) - 0.5
        }
    }

    private var sid: String { state.activeTab?.sessionId ?? "" }

    /// Every 3 ticks the next word of a real reply; every 240 ticks the reply is finished, a tool
    /// call and its result follow, and a new reply starts.
    private func stream(_ ticks: Int, end: Bool = true) -> Step {
        { [unowned self] k in
            if k == 0, !self.streamOpen, self.isDirect {
                self.openBlock()
            } else if k == 0, !self.streamOpen {
                self.state.simulate(.sessionStatus(sessionId: self.sid, status: .running, pid: nil, model: nil, permissionMode: nil))
                self.openBlock()
            }
            if k % 3 == 0 {
                let w = self.words[self.wordAt % self.words.count] + " "
                self.wordAt += 1
                if self.isDirect {
                    self.pushDirect { r in
                        if case .assistantProse(let id, let t, _, _, _) = r.last { r[r.count - 1] = .assistantProse(id: id, text: t + w, rawCopyText: nil, timestampLabel: nil, isStreaming: true) }
                    }
                } else { self.state.simulate(.streamDelta(sessionId: self.sid, parentToolUseId: nil, deltaKind: "text", blockIndex: 0, text: w)) }
            }
            if k > 0, k % 240 == 0 { self.closeBlock(withTool: true); self.openBlock() }
            if k >= ticks - 1 {
                guard end else { return true }
                self.closeBlock(withTool: false)
                if self.isDirect { return true }
                self.state.simulate(.sessionStatus(sessionId: self.sid, status: .idle, pid: nil, model: nil, permissionMode: nil))
                return true
            }
            return false
        }
    }

    private func openBlock() {
        streamBlock += 1
        streamOpen = true
        if isDirect {
            pushDirect { $0.append(.assistantProse(id: "bench-direct-\(streamBlock)", text: "", rawCopyText: nil, timestampLabel: nil, isStreaming: true)) }
            edit("stream_open")
            return
        }
        state.simulate(.contentBlockStart(sessionId: sid, parentToolUseId: nil, blockIndex: 0, blockType: "text", toolId: nil, toolName: nil))
        edit("stream_open")
    }

    private func closeBlock(withTool: Bool) {
        guard streamOpen else { return }
        streamOpen = false
        if isDirect {
            pushDirect { r in
                if case .assistantProse(let id, let t, _, _, _) = r.last { r[r.count - 1] = .assistantProse(id: id, text: t, rawCopyText: nil, timestampLabel: nil, isStreaming: false) }
                if withTool { r.append(.chapterMarker(id: "bench-direct-tool-\(streamBlock)", title: "Ran a command")) }
            }
            edit("stream_close")
            if withTool { edit("tool_row") }
            return
        }
        let text = state.activeTab.flatMap { StreamText.shared.merged(tabId: $0.id, $0.streamingBlocks).first?.text } ?? ""
        let id = "bench-\(streamBlock)-\(UUID().uuidString.prefix(8))"
        state.simulate(.messageComplete(sessionId: sid, message: TranscriptMessage(id: id, role: "assistant", timestamp: nil, model: nil,
                                                                                    parentToolUseId: nil, blocks: [.text(text)])))
        edit("stream_close")
        guard withTool else { return }
        let tid = "toolu_bench_\(streamBlock)"
        state.simulate(.messageComplete(sessionId: sid, message: TranscriptMessage(id: id + "-t", role: "assistant", timestamp: nil, model: nil,
                                                                                    parentToolUseId: nil, blocks: [.toolUse(id: tid, name: "Bash", input: .object(["command": .string("ls -la")]))])))
        state.simulate(.messageComplete(sessionId: sid, message: TranscriptMessage(id: id + "-r", role: "user", timestamp: nil, model: nil,
                                                                                    parentToolUseId: nil, blocks: [.toolResult(toolUseId: tid, content: "total 8\nfile.txt", isError: false)])))
        edit("tool_row")
    }

    private func sendUser() -> Step {
        { [unowned self] _ in
            if let i = self.state.activeTabIndex {
                self.state.tabs[i].messages.append(TranscriptMessage(id: "local-bench-\(UUID().uuidString)", role: "user", timestamp: nil, model: nil,
                                                                     parentToolUseId: nil, blocks: [.text("ничего не изменилось")]))
            }
            self.edit("user_row")
            return true
        }
    }

    private func resize(half: Int = 60) -> Step {
        { [unowned self] k in
            let w: CGFloat = k < half ? 740 - 220 * CGFloat(k + 1) / CGFloat(half) : 520 + 220 * CGFloat(k - half + 1) / CGFloat(half)
            self.bench.columnOverride = w
            if k == 0 { self.edit("resize_start") }
            if k >= 2 * half - 1 { self.edit("resize_end"); return true }
            return false
        }
    }

    /// Opens the first closed tool run in the lower half of the viewport, waits, closes it.
    private func toggleStep(close: Bool = true) -> Step {
        var target: String?
        return { [unowned self] k in
            if k == 0 {
                let vh = self.feed.sv.contentView.bounds.height
                // The run nearest the middle of the view (a fixed half missed when a tall row sat there).
                let visible = self.feed.rows().filter { $0[1] >= 0 && $0[1] < Double(vh) }
                    .sorted { abs($0[1] - Double(vh) / 2) < abs($1[1] - Double(vh) / 2) }
                let rows = self.bench.rows
                let isRun: (Int) -> Bool = { i in
                    guard i >= 0, i < rows.count, case .activityGroup = rows[i] else { return false }
                    return true
                }
                if let r = visible.first(where: { isRun(Int($0[0])) }) {
                    target = self.bench.rows[Int(r[0])].stableId
                } else if let mid = visible.first.map({ Int($0[0]) }),
                          let i = (0..<rows.count).filter(isRun).min(by: { abs($0 - mid) < abs($1 - mid) }) {
                    // None in view: bring the nearest one in first, so the toggle is measured alone.
                    target = self.bench.rows[i].stableId
                    self.bench.appkit?.benchScroll(row: i, end: false)
                }
                if target == nil { self.edit("expand none"); return true }
            }
            if k == 10, let t = target { self.bench.toggle.send(t); self.edit("expand \(self.bench.rows.firstIndex { $0.stableId == t } ?? -1)") }
            if close, k == 70, let t = target { self.bench.toggle.send(t); self.edit("collapse") }
            return k >= (close ? 130 : 70)
        }
    }

    /// Opens the Environment panel, then the workspace drawer next to it, closes both again, 40 ticks
    /// apart: the shell's open/close slide (one layout, a Core Animation transition, one re-wrap).
    private func panelStep() -> Step {
        { [unowned self] k in
            switch k {
            case 0: self.edit("panel_env_open"); self.state.showEnvironmentPanel = true
            case 40: self.edit("panel_drawer_open"); self.state.showWorkspaceDrawer = true
            case 80: self.edit("panel_close"); self.state.showEnvironmentPanel = false; self.state.showWorkspaceDrawer = false
            default: break
            }
            return k >= 120
        }
    }

    private func memStep(_ name: String) -> Step {
        { [unowned self] _ in self.emit(["ev": "mem", "name": name, "mb": PerfProbe.footprintMB()]); return true }
    }

    private func toEnd() -> Step {
        { [unowned self] k in
            if self.feed.offset >= self.feed.maxOffset - 0.5 || k > 400 { return true }
            self.scroll(min(4000, self.feed.maxOffset - self.feed.offset))
            return false
        }
    }

    private func makeSteps(_ name: String) -> [Step] {
        let start: [Step] = [toEnd(), settle(120)]
        let quick: [Step] = [toEnd(), settle(15)]
        switch name {
        case "open": return [memStep("open"), settle(120)]
        case "flick_up": return start + [flick(towardsEnd: false), memStep("top")]
        case "flick_down": return [flick(towardsEnd: true), memStep("end")]
        case "drag": return start + [drag(towardsEnd: false), settle(30), drag(towardsEnd: true), memStep("drag")]
        case "stream_end": return start + [stream(960), memStep("streamed")]
        case "stream_reading": return start + [scrollBy(-1500), settle(30), stream(600)]
        case "send_midturn": return start + [stream(240, end: false), sendUser(), stream(360)]
        case "resize": return start + [scrollBy(-3000), settle(30), resize(), settle(60), { [unowned self] _ in self.bench.columnOverride = nil; return true }]
        case "expand": return start + [scrollBy(-3000), settle(30), toggleStep()]
        case "panel": return quick + [panelStep()]
        case "idle": return start + [settle(360)]
        // Spot versions (tools/bench/quick.sh): the same motions, a few seconds each.
        case "flick": return quick + [flick(towardsEnd: false, maxTicks: 180)]
        case "stream": return quick + [stream(180)]
        case "grow": return quick + [scrollBy(-1500, perTick: 150), settle(10), toggleStep()]
        case "reveal": return quick + [scrollBy(-1500, perTick: 150), settle(10), toggleStep(close: false)]
        case "width": return quick + [scrollBy(-1500, perTick: 150), settle(10), resize(half: 30), settle(10), { [unowned self] _ in self.bench.columnOverride = nil; return true }]
        default: return [settle(1)]
        }
    }
}
