import SwiftUI
import AppKit

/// Background test mode: `CLAUDE_NATIVE_TEST_WINDOW=1` (set by tools/ax/t.sh start; see docs/TESTING.md).
///
/// Problem it solves: a test copy must never get in the owner's way, and the owner must never
/// break a running test. The first version put the window on every Space (including
/// full-screen ones) and ordered it back; on a full-screen Space such as Telegram's the window
/// still came up over the owner's app, and Accessibility could not see it anyway (AX only
/// lists windows of the current Space), so tests failed whenever the owner switched Spaces.
///
/// Now the copy is invisible and self-driven:
/// - activation policy `.accessory`: no Dock icon, no menu bar takeover, never activates;
/// - every window is pushed against the right edge of the screens, fully transparent and
///   ignores the mouse, so it is laid out and drawn at full size but never covers anything and
///   never receives the owner's clicks or keys;
/// - tests talk to the app in-process through a command file instead of global AX, keyboard or
///   mouse events, so they work on any Space and in parallel with the owner's work.
///
/// Command channel: the app polls `/private/tmp/claude-native-test/<pid>/cmd` and answers in
/// `out` next to it (tools/ax/testctl.sh wraps this). Commands:
///   snap <png>        render the main window into a PNG (2x), offscreen included
///   find / press <text>  handled by tools/ax/axq (external AX on the main window)
///   menu <title>      run the main-menu item with this exact title
///   click <x> <y>     mouse down/up at window point (top-left origin, points)
///   move <x> <y>      mouse moved to window point (hover)
///   scroll <x> <y> <dy>  scroll wheel at window point, dy in points
///   type <text>       insert text into the focused field; answers with its text
///   key <name>        return | escape | tab | up | down | delete
///   dump              tagged frames, pixels, declared values and colours as JSON (ParityProbe.swift; t.sh parity/dump)
///   theme <mode>      light | dark | system for this copy only
///   tab [n]           list the open tabs, or select tab n (a `click` on a SwiftUI tap gesture, such as a
///                     session tab, is not delivered: Buttons take it, `.onTapGesture` does not)
///   size <w> <h>      resize the window (content size, points)
///   open <path>       open a file the way a transcript artifact link does (browser for html)
///   session <id>      open a session by id or id prefix
///   bench [steps]     live-resize benchmark, main-thread ms per width step
///   info              window frame, zoom, first responder
@MainActor
enum TestHooks {
    /// Extra opt-in (CLAUDE_NATIVE_TEST_HOVER=1): wires the `hover` command into every hover site.
    /// Off for benchmarks, since it adds a GeometryReader per site.
    nonisolated static let hoverChannel: Bool = ProcessInfo.processInfo.environment["CLAUDE_NATIVE_TEST_HOVER"] == "1"
    nonisolated static let enabled: Bool = ProcessInfo.processInfo.environment["CLAUDE_NATIVE_TEST_WINDOW"] == "1"
    private static var dir = URL(fileURLWithPath: "/private/tmp/claude-native-test/\(getpid())")
    private static var timer: Timer?
    private static weak var appState: AppState?

    /// The app state the test channel can act on directly (no UI path needed).
    static func register(_ state: AppState) {
        guard enabled else { return }
        appState = state
    }

    static func applyIfRequested() {
        scheduleResizeBenchIfRequested()
        guard enabled else { return }
        // NSApp is still nil inside App.init; .shared creates the same instance SwiftUI uses.
        NSApplication.shared.setActivationPolicy(.accessory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for delay in [0.05, 0.3, 1.0, 3.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { hideAllWindows() }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeMainNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { hideAllWindows() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated { poll() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: "/private/tmp/claude-native-test/\(getpid())"))
        }
        // Launch handshake: tools/ax/t.sh passes a one-off token and waits for this file, so it
        // learns exactly this process's pid (never another copy's, never the owner's app). The
        // file is written last, once the command channel is listening.
        if let token = ProcessInfo.processInfo.environment["CLAUDE_NATIVE_TEST_RUN"], !token.isEmpty {
            let runs = URL(fileURLWithPath: "/private/tmp/claude-native-test/runs")
            try? FileManager.default.createDirectory(at: runs, withIntermediateDirectories: true)
            try? "\(getpid())".write(to: runs.appendingPathComponent(token), atomically: true, encoding: .utf8)
        }
    }

    /// A copy nobody has driven for this long quits by itself (CLAUDE_NATIVE_TEST_IDLE seconds,
    /// default 15 min), so a test run that forgot `t.sh stop` never leaves windows, timers and
    /// a daemon client running behind the owner's back.
    private static let idleLimit: TimeInterval = {
        Double(ProcessInfo.processInfo.environment["CLAUDE_NATIVE_TEST_IDLE"] ?? "") ?? 900
    }()
    private static var lastCommand = Date()

    /// Just past the right edge of every screen: drawn, never visible, never under the cursor.
    private static func hideAllWindows() {
        let right = NSScreen.screens.map(\.frame.maxX).max() ?? 4000
        for win in NSApp.windows where win.styleMask.contains(.titled) {
            // macOS keeps a strip of every window on screen, so it is also fully transparent;
            // snapshots render the views directly and do not depend on the window's alpha.
            win.alphaValue = 0
            win.ignoresMouseEvents = true
            win.collectionBehavior.remove(.fullScreenAuxiliary)
            if win.frame.minX < right + 50 {
                win.setFrameOrigin(NSPoint(x: right + 100, y: 100))  // screen points // zoom:raw
            }
        }
    }

    private static var mainWindow: NSWindow? {
        NSApp.windows.filter { $0.styleMask.contains(.titled) && $0.isVisible }
            .max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
    }

    private static func poll() {
        let cmdURL = dir.appendingPathComponent("cmd")
        guard let raw = try? String(contentsOf: cmdURL, encoding: .utf8) else {
            if Date().timeIntervalSince(lastCommand) > idleLimit { NSApp.terminate(nil) }
            return
        }
        lastCommand = Date()
        try? FileManager.default.removeItem(at: cmdURL)
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let result = run(line)
        try? result.write(to: dir.appendingPathComponent("out.tmp"), atomically: true, encoding: .utf8)
        _ = try? FileManager.default.replaceItemAt(dir.appendingPathComponent("out"), withItemAt: dir.appendingPathComponent("out.tmp"))
    }

    private static func run(_ line: String) -> String {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        guard let op = parts.first else { return "err empty" }
        let arg = parts.count > 1 ? parts[1] : ""
        guard let win = mainWindow else { return "err no window" }
        switch op {
        case "snap": return snap(win, to: arg)
        case "tooltips": return TooltipAudit.run(win, arg)
        case "axhit":
            // axhit x y: the accessibility element a click at that window point lands on (the app's
            // own accessibility hit test, what the AX server asks; the test window is off screen, so a
            // system-wide hit test from outside finds the menu bar).
            let n = arg.split(separator: " ").compactMap { Double($0) }
            guard n.count >= 2 else { return "err need x y" }
            let screen = win.convertToScreen(NSRect(x: n[0], y: win.frame.height - n[1], width: 0, height: 0)).origin
            guard let first = win.accessibilityHitTest(screen) else { return "ok none" }
            let hit = deepestAX(first, at: screen)
            let d = describe(hit)
            return "ok " + (d.isEmpty ? "\(type(of: hit))" : d) + " @ " + frameString(hit, win)
        case "prose":
            // prose <in.md> <out.png> [width]: the transcript's prose renderer and text view on a
            // markdown file, drawn in the window's appearance at 2x. Spot-checks markdown without
            // a session or a model call.
            let parts = arg.split(separator: " ").map(String.init)
            guard parts.count >= 2, let md = try? String(contentsOfFile: parts[0], encoding: .utf8) else { return "err prose <in.md> <out.png> [width]" }
            let width = parts.count > 2 ? CGFloat(Double(parts[2]) ?? 640) : 640
            var result = "err draw"
            win.effectiveAppearance.performAsCurrentDrawingAppearance {
                let isDark = win.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 10)) // zoom:raw
                tv.textContainer?.replaceLayoutManager(ProseLayoutManager())
                tv.textContainerInset = .zero
                tv.textContainer?.lineFragmentPadding = 0
                tv.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
                tv.appearance = win.effectiveAppearance
                tv.backgroundColor = ClaudeTheme.bg100NS
                tv.textStorage?.setAttributedString(MarkdownRenderer.renderProse(md, isDark: isDark))
                tv.layoutManager?.ensureLayout(for: tv.textContainer!)
                let h = ceil(tv.layoutManager?.usedRect(for: tv.textContainer!).height ?? 10)
                tv.setFrameSize(NSSize(width: width, height: h))
                guard let rep = tv.bitmapImageRepForCachingDisplay(in: tv.bounds) else { return }
                tv.cacheDisplay(in: tv.bounds, to: rep)
                guard let png = rep.representation(using: .png, properties: [:]) else { return }
                result = (try? png.write(to: URL(fileURLWithPath: parts[1]))) != nil ? "ok \(Int(width))x\(Int(h))" : "err write"
            }
            return result
        case "find":
            let hits = elements(in: win).filter { describe($0).localizedCaseInsensitiveContains(arg) }
            return "ok \(hits.count)\n" + hits.prefix(40).map { describe($0) + " @ " + frameString($0, win) }.joined(separator: "\n")
        case "press":
            guard let e = elements(in: win).first(where: { describe($0).localizedCaseInsensitiveContains(arg) }) else { return "err not found" }
            return ((e as? NSAccessibilityProtocol)?.accessibilityPerformPress() ?? false) ? "ok pressed \(describe(e))" : "err press refused \(describe(e))"
        case "menu":
            guard let item = findMenuItem(NSApp.mainMenu, title: arg), let menu = item.menu else { return "err no menu item" }
            // The copy is never the key window, so AppKit's own validation finds no responder; an
            // item aimed at the first responder is validated and sent along this window's chain.
            if item.target == nil, let action = item.action {
                var r: NSResponder? = (win.attachedSheet ?? win).firstResponder
                while let cur = r, !cur.responds(to: action) { r = cur.nextResponder }
                if let r {
                    if let v = r as? NSUserInterfaceValidations, !v.validateUserInterfaceItem(item) { return "err menu item disabled" }
                    NSApp.sendAction(action, to: r, from: item)
                    return "ok"
                }
            }
            menu.performActionForItem(at: menu.index(of: item))
            return "ok"
        case "hover":
            // hover x y (window points, top-left origin), or "hover off": see claudeOnHover.
            let n = arg.split(separator: " ").compactMap { Double($0) }
            let point = n.count >= 2 ? CGPoint(x: n[0], y: n[1]) : nil
            TestHoverPoint.shared.point = point
            TestPointer.move(to: point, in: win)
            return "ok"
        case "select":
            // select <text>: selects the first occurrence of <text> in the transcript prose and
            // settles it the way a mouse-up does, so the selection pill appears.
            guard !arg.isEmpty, let root = win.contentView else { return "err need text" }
            func textViews(_ v: NSView) -> [SelectionTextView] { ((v as? SelectionTextView).map { [$0] } ?? []) + v.subviews.flatMap(textViews) }
            for tv in textViews(root) {
                let r = (tv.string as NSString).range(of: arg)
                guard r.location != NSNotFound else { continue }
                win.makeFirstResponder(tv)
                tv.setSelectedRange(r)
                tv.settle()
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
                let pill = SelectionPillPanel.shared.window
                return "ok selected \(r.length) chars, pill " + (pill.map { "at \($0.frame) children=\(win.childWindows?.count ?? 0)" } ?? "hidden")
            }
            return "err text not on screen"
        case "pillclick":
            // pillclick <fraction>: a real click on the selection pill panel at that fraction of its
            // width (0.3 = "Ask in side chat", 0.8 = "Quote"), through NSApp like a user's click.
            guard let panel = SelectionPillPanel.shared.window, let f = Double(arg) else { return "err no pill" }
            let p = NSPoint(x: panel.frame.width * f, y: panel.frame.height / 2)
            post(.leftMouseUp, at: p, in: panel)
            guard let e = NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return "err event" }
            NSApp.sendEvent(e)
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            return "ok pill " + (SelectionPillPanel.shared.window == nil ? "closed" : "still open")
        case "voiceprobe":
            // voiceprobe <folder>: starts the hidden claude of the dictation bridge in <folder>,
            // types a line into its prompt (no Space hold, so no recording), reads it back, clears
            // it. Runs in the background; "voiceprobe" alone answers the last result.
            if arg.isEmpty { return VoiceProbe.result }
            VoiceProbe.result = "running"
            let dir = arg
            Task.detached { @Sendable in
                let b = ClaudeVoiceBridge.shared
                let t0 = Date()
                var out: String
                do {
                    try await b.ensureReady(cwd: dir)
                    let ready = Date().timeIntervalSince(t0)
                    b.typeForTest("probe from clust")
                    try? await Task.sleep(for: .milliseconds(600))
                    let read = b.promptText() ?? "nil"
                    b.clearPrompt()
                    try? await Task.sleep(for: .milliseconds(400))
                    out = String(format: "ok ready %.1fs read=[%@] after clear=[%@]", ready, read, b.promptText() ?? "nil")
                        + "\n" + b.screenForTest().split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.suffix(4).joined(separator: "\n")
                } catch { out = "err \((error as? DictationError)?.message ?? "\(error)")\n" + b.screenForTest().split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.joined(separator: "\n") }
                await MainActor.run { VoiceProbe.result = out }
            }
            return "ok started"
        case "wheel":
            // wheel x y dy [steps]: real scroll-wheel events (pixel deltas, like a trackpad without
            // momentum) handed straight to the scroll view under the point, never posted to the
            // system. Unlike `scroll`, which moves the clip view behind SwiftUI's back, these go
            // through SwiftUI's own scroll handling, so scrollPosition and scrollTo see them.
            let n = arg.split(separator: " ").compactMap { Double($0) }
            guard n.count >= 3 else { return "err need x y dy [steps]" }
            let p = NSPoint(x: n[0], y: win.frame.height - n[1])
            guard let root = win.contentView, let sv = root.hitTest(root.convert(p, from: nil))?.enclosingScrollView,
                  let doc = sv.documentView else { return "err no scroll view at point" }
            let before = sv.contentView.bounds.origin.y
            let steps = n.count > 3 ? max(1, Int(n[3])) : 1
            for _ in 0..<steps {
                guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                       wheel1: Int32(n[2]), wheel2: 0, wheel3: 0),
                      let ev = NSEvent(cgEvent: cg) else { return "err no event" }
                FeedScrollKeeper.testWheel(ev, to: sv)
                sv.scrollWheel(with: ev)
                RunLoop.current.run(until: Date().addingTimeInterval(0.016))
            }
            return String(format: "ok wheel y %.0f -> %.0f of %.0f", before, sv.contentView.bounds.origin.y, doc.frame.height)
        case "gesture":
            // gesture x y dy steps: a trackpad swipe with phases (began, changed..., ended), each step
            // dy pixels (negative = towards later content), handed to the scroll view under the
            // point. Then the clip's y is sampled every frame for a second: the rubber band at an
            // end must ease out and settle, never jump back and forth.
            let n = arg.split(separator: " ").compactMap { Double($0) }
            guard n.count >= 4 else { return "err need x y dy steps" }
            let p = NSPoint(x: n[0], y: win.frame.height - n[1])
            guard let root = win.contentView, let sv = root.hitTest(root.convert(p, from: nil))?.enclosingScrollView else {
                return "err no scroll view at point"
            }
            func ev(_ dy: Int32, phase: Int64) -> NSEvent? {
                guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0) else { return nil }
                cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(dy))
                cg.location = win.convertPoint(toScreen: p)
                return NSEvent(cgEvent: cg)
            }
            var ys: [Int] = []
            func sample() { ys.append(Int((sv.contentView.bounds.origin.y).rounded())) }
            let steps = max(1, Int(n[3]))
            for k in 0..<steps {
                if let e = ev(Int32(n[2]), phase: k == 0 ? 1 : 2) { sv.scrollWheel(with: e) }
                RunLoop.current.run(until: Date().addingTimeInterval(0.016))
                sample()
            }
            if let e = ev(0, phase: 4) { sv.scrollWheel(with: e) }
            for _ in 0..<60 { RunLoop.current.run(until: Date().addingTimeInterval(0.016)); sample() }
            let docH = Int(sv.documentView?.frame.height ?? 0), clipH = Int(sv.contentView.bounds.height)
            return "ok end=\(docH - clipH) ys=" + ys.map(String.init).joined(separator: ",")
        case "click", "move", "scroll":
            let n = arg.split(separator: " ").compactMap { Double($0) }
            guard n.count >= 2 else { return "err need x y" }
            // Window coordinates, top-left origin like the snapshots (the whole frame, title row
            // included). Flipping against contentLayoutRect.height put every point one title row
            // too low, so a click near the bottom landed on the window's resize edge, where AppKit
            // runs a nested tracking loop that waits for a mouse-up this hook sends only after
            // sendEvent returns: the "hang about 29 pt above the bottom edge". Not an app bug.
            let p = NSPoint(x: n[0], y: win.frame.height - n[1])
            if op == "click", p.x < 4 || p.y < 4 || p.x > win.frame.width - 4 || p.y > win.frame.height - 4 {
                return "err click within 4pt of the window edge (resize zone)"
            }
            if op == "move" { send(.mouseMoved, at: p, in: win) }
            else if op == "click" { post(.leftMouseUp, at: p, in: win); send(.leftMouseDown, at: p, in: win) }
            else { return scroll(dy: n.count > 2 ? n[2] : -100, at: p, in: win) }
            return "ok"
        case "type":
            // Inserted the way the input system does (shouldChange / didChange fire, so drafts,
            // autosize and slash menus react), and the answer carries the field's real text so a
            // test can see that the text landed instead of trusting an "ok".
            guard let tv = (win.attachedSheet ?? win).firstResponder as? NSTextView, tv.isEditable else {
                return "err no focused text field (run focus first)"
            }
            if activeDescription().hasSuffix("test=NO") { return "err active tab is a real session: newtab /private/tmp/<dir> first (" + activeDescription() + ")" }
            tv.insertText(arg, replacementRange: tv.selectedRange())
            return "ok text=\(tv.string.suffix(80))"
        case "typebench":
            // typebench <n>: n characters into the focused composer through the path a key press
            // takes (insertText: shouldChange / didChange, drafts, autosize, autocomplete), one every
            // 25 ms; answers the main thread's CPU time per key (idle run loop time is not counted),
            // the slowest insert call, and how many times the composer applied a change to its views.
            guard let tv = (win.attachedSheet ?? win).firstResponder as? NSTextView, tv.isEditable else {
                return "err no focused text field (run focus first)"
            }
            if activeDescription().hasSuffix("test=NO") { return "err active tab is a real session: newtab /private/tmp/<dir> first" }
            let n = max(1, Int(arg) ?? 100)
            let before = tv.string
            ComposerProbe.reset()
            var worst: UInt64 = 0
            let cpu0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            for i in 0..<n {
                let t = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                tv.insertText(i % 9 == 8 ? " " : "a", replacementRange: tv.selectedRange())
                worst = max(worst, clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - t)
                RunLoop.current.run(until: Date().addingTimeInterval(0.025))
            }
            let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu0
            tv.string = before
            tv.didChangeText()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            return "ok keys=\(n) main_ms_per_key=\(String(format: "%.2f", Double(cpu) / 1e6 / Double(n))) worst_insert_ms=\(String(format: "%.2f", Double(worst) / 1e6)) \(ComposerProbe.summary)"
        case "pasteimage":
            // pasteimage <file>: the file's bytes reach the focused composer the way a paste of
            // image data does (the system pasteboard is the owner's and is never written).
            guard let tv = (win.attachedSheet ?? win).firstResponder as? NativeComposerNSTextView else { return "err no focused composer (run focus first)" }
            guard let data = FileManager.default.contents(atPath: arg) else { return "err cannot read \(arg)" }
            tv.onPasteImage?(data)
            return "ok \(data.count) bytes"
        case "clip":
            // clip <file>|text <words>: put a file (as a Finder copy would), an image's bytes
            // (clip image <file>) or text on a private pasteboard that the composer's Paste reads;
            // then `menu Paste` goes through the real Edit menu, its validation included.
            let pb = NSPasteboard(name: NSPasteboard.Name("clust-test-paste"))
            pb.clearContents()
            let parts = arg.split(separator: " ", maxSplits: 1).map(String.init)
            if parts.first == "text", parts.count == 2 { pb.setString(parts[1], forType: .string) }
            else if parts.first == "image", parts.count == 2, let d = FileManager.default.contents(atPath: parts[1]) { pb.setData(d, forType: .png) }
            else { pb.writeObjects([URL(fileURLWithPath: arg) as NSURL]) }
            NativeComposerNSTextView.pasteboard = pb
            return "ok types=" + (pb.types ?? []).map(\.rawValue).joined(separator: ",")
        case "readable":
            guard let tv = (win.attachedSheet ?? win).firstResponder as? NSTextView else { return "err no text view" }
            return "ok " + tv.readablePasteboardTypes.map(\.rawValue).joined(separator: ",")
        case "draftimages":
            guard let st = appState, let t = st.activeTab else { return "err no tab" }
            let d = DraftStore.shared[t.id]
            return "ok text=\(d.text.suffix(60)) images=" + d.images.map { "\($0.mediaType) \($0.data.count)" }.joined(separator: ", ")
        case "clear":
            // Empties the focused field the way typing would (a rewind puts the old prompt back).
            guard let tv = (win.attachedSheet ?? win).firstResponder as? NSTextView, tv.isEditable else { return "err no focused text field (run focus first)" }
            tv.insertText("", replacementRange: NSRange(location: 0, length: (tv.string as NSString).length))
            return "ok text=\(tv.string.suffix(80))"
        case "key":
            let codes: [String: (String, UInt16)] = ["return": ("\r", 36), "escape": ("\u{1b}", 53), "tab": ("\t", 48),
                                                     "up": ("\u{F700}", 126), "down": ("\u{F701}", 125), "delete": ("\u{7f}", 51)]
            guard let (s, c) = codes[arg] else { return "err unknown key" }
            if arg == "return", activeDescription().hasSuffix("test=NO") { return "err return in a real session refused: newtab /private/tmp/<dir> first" }
            key(s, code: c, in: win)
            return "ok"
        case "sidebar":
            // A fixed sidebar width (CSS px) for the run, never saved: the test copies share the owner's
            // prefs, so the stored width is whatever the owner last dragged to.
            guard let w = Double(arg) else { return "err need a width in css px" }
            SidebarWidth.shared.drag(to: CGFloat(w))
            return "ok"
        case "size":
            let n = arg.split(separator: " ").compactMap { Double($0) }
            guard n.count == 2 else { return "err need w h" }
            win.setContentSize(NSSize(width: n[0], height: n[1]))
            return "ok"
        case "open":
            guard let st = appState else { return "err not registered" }
            st.openArtifactFile(arg)
            return "ok"
        case "catalog":
            // catalog: the model picker's rows and the raw server catalog entries behind them.
            guard let st = appState else { return "err not registered" }
            var out = st.pickerModels.map { "row \($0.value) | \($0.name) | main=\($0.isMain) | disabled=\($0.disabledReason ?? "-") | notice=\($0.notice ?? "-")" }
            for m in st.modelCatalog?.models ?? [] {
                out.append("cat \(m.id) | \(m.name) | \(m.section) | disabled=\(m.disabledReason ?? "-") | ctx=\(m.contextWindow.map(String.init) ?? "-")")
            }
            return "ok " + out.joined(separator: "\n")
        case "session":
            guard let st = appState else { return "err not registered" }
            guard let sess = st.sessions.first(where: { $0.sessionId == arg || $0.sessionId.hasPrefix(arg) }) else { return "err no such session" }
            st.openSession(sess)
            return "ok"
        case "compact":
            // compact on|off: replays the daemon's `compact_status` event for the active tab (no CLI needed).
            guard let st = appState, let sid = st.activeTab?.id else { return "err no tab" }
            st.handleDaemonEvent(.compactStatus(sessionId: sid, compacting: arg == "on"))
            return "ok"
        case "publishes":
            // publishes <secs>: how often AppState announces a change (every view holding it as an
            // environment object re-renders on each) and the process CPU over that time.
            guard let st = appState else { return "err not registered" }
            func cpuNow() -> Double { var u = rusage(); getrusage(RUSAGE_SELF, &u); return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) * 1000 + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1000 }
            if arg.hasPrefix("event") {
                // publishes event status|msg <n>: the main-thread cost of a daemon event. status = a
                // session that is not open goes running/idle (one sidebar dot changes); msg = a tool
                // call lands in the open session (its feed gets a row).
                let parts = arg.split(separator: " ")
                let n = Int(parts.last ?? "") ?? 40
                let kind = parts.count > 1 ? String(parts[1]) : "status"
                let open = Set(st.tabs.compactMap(\.sessionId))
                guard let other = st.sessions.first(where: { !open.contains($0.sessionId) })?.sessionId,
                      let sid = st.activeTab?.sessionId else { return "err need an open session and another" }
                ComposerProbe.reset()
                let c0 = cpuNow(), t0 = CACurrentMediaTime()
                for k in 0..<n {
                    if kind == "msg" {
                        let id = "bench-ev-\(UUID().uuidString.prefix(8))"
                        st.simulate(.messageComplete(sessionId: sid, message: TranscriptMessage(id: id, role: "assistant", timestamp: nil, model: nil, parentToolUseId: nil,
                            blocks: [.toolUse(id: "toolu_\(id)", name: "Bash", input: .object(["command": .string("ls")]))])))
                    } else {
                        st.simulate(.sessionStatus(sessionId: other, status: k % 2 == 0 ? .running : .idle, pid: nil, model: nil, permissionMode: nil))
                    }
                    RunLoop.current.run(until: Date().addingTimeInterval(0.03))
                }
                let cpu = cpuNow() - c0, wall = CACurrentMediaTime() - t0
                return "ok event \(kind) n=\(n) cpu_ms_per_event=\(String(format: "%.2f", cpu / Double(n) - 0.0)) wall=\(String(format: "%.2f", wall)) \(ComposerProbe.summary)"
            }
            return "err publishes event status|msg <n>"
        case "sbhover":
            // sbhover [n]: main-thread ms for n pointer moves over the sidebar rows, each followed by
            // the display flush (the layer colour change reaches the screen in that flush).
            guard let c = SidebarListController.current else { return "err no sidebar" }
            return c.hoverBench(steps: Int(arg) ?? 200, in: win)
        case "sbmenu":
            // sbmenu: the titles of the sidebar's session menu (first row with nested sessions, else the
            // first row) and section menu (first header), built but never shown (a shown menu blocks the
            // main thread in its tracking loop).
            guard let st = appState else { return "err not registered" }
            return SidebarMenus.describe(st)
        case "queue":
            // queue <text>: a queued message in the active (test) tab, to look at its row.
            guard let st = appState, let idx = st.activeTabIndex, st.tabs[idx].cwd.hasPrefix("/private/tmp/") else { return "err not a test tab" }
            st.tabs[idx].queuedMessages.append(QueuedMessage(id: UUID().uuidString, text: arg, images: [], createdAt: Date()))
            return "ok"
        case "reveal":
            // reveal <query> [| <uuid>]: trigger a Cmd+K search reveal on the active test session.
            guard let st = appState, let idx = st.activeTabIndex,
                  let sid = st.tabs[idx].sessionId else { return "err no active session" }
            let parts = arg.split(separator: "|", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            let query = parts.first ?? ""
            let explicitUuid = parts.count > 1 ? parts[1] : nil
            let targetUuid: String
            if let explicitUuid, !explicitUuid.isEmpty {
                targetUuid = explicitUuid
            } else if let m = st.tabs[idx].messages.first(where: { msg in
                msg.blocks.contains { b in
                    if case .text(let t) = b { return t.localizedCaseInsensitiveContains(query) }
                    return false
                }
            }) {
                targetUuid = m.id
            } else {
                return "err no matching message"
            }
            SearchReveal.shared.ask(sessionId: sid, uuid: targetUuid, query: query, terms: [query], snippet: nil)
            return "ok reveal \(targetUuid) query=\(query)"
        case "autoresume":
            // autoresume limit <secs> | arm <secs> [prompt] | edit | cancel | status | tryreal
            // Strictly restricted to /private/tmp/ test sessions (except tryreal, which proves daemon sandbox refuses real sessions).
            guard let st = appState else { return "err not registered" }
            let parts = arg.split(maxSplits: 2, whereSeparator: { $0.isWhitespace }).map(String.init)
            let sub = parts.first ?? "status"
            switch sub {
            case "status":
                let list = AutoResumeStore.shared.schedules.values.map { "\($0.sessionId)@\($0.resumeAtMs)" }.sorted().joined(separator: ",")
                let limits = AutoResumeStore.shared.rateLimits.keys.sorted().joined(separator: ",")
                return "ok armed=[\(list)] limits=[\(limits)] editing=\(AutoResumeStore.shared.editingSessionId ?? "none")"
            case "tryreal":
                guard let real = st.sessions.first(where: { !$0.cwd.hasPrefix("/private/tmp/") && !$0.cwd.hasPrefix("/tmp/") }) else {
                    return "err no real session"
                }
                st.armAutoResume(
                    sessionId: real.sessionId,
                    projectId: real.projectId,
                    cwd: real.cwd,
                    resumeAt: Date().addingTimeInterval(3600),
                    prompt: "sandbox test"
                )
                return "ok tried \(real.sessionId)"
            default:
                guard let idx = st.activeTabIndex, st.tabs[idx].cwd.hasPrefix("/private/tmp/"),
                      let sid = st.tabs[idx].sessionId, !sid.hasPrefix("tab-") else {
                    return "err not a test session"
                }
                switch sub {
                case "limit":
                    let secs = Double(parts.count > 1 ? parts[1] : "7200") ?? 7200
                    let resetEpoch = Date().timeIntervalSince1970 + secs
                    st.simulate(.rateLimit(sessionId: sid, info: .object([
                        "status": .string("rejected"),
                        "resetsAt": .number(resetEpoch),
                        "rateLimitType": .string("five_hour")
                    ])))
                    return "ok limit \(sid)"
                case "arm":
                    let secs = Double(parts.count > 1 ? parts[1] : "3600") ?? 3600
                    let prompt = parts.count > 2 ? parts[2] : nil
                    st.armAutoResumeForTab(st.tabs[idx], resumeAt: Date().addingTimeInterval(secs), prompt: prompt, reason: "test")
                    return "ok arm \(sid)"
                case "edit":
                    AutoResumeStore.shared.editingSessionId = sid
                    return "ok edit \(sid)"
                case "cancel":
                    st.cancelAutoResume(sessionId: sid)
                    AutoResumeStore.shared.editingSessionId = nil
                    AutoResumeStore.shared.clearRateLimit(sessionId: sid)
                    return "ok cancel \(sid)"
                default:
                    return "err autoresume limit|arm|edit|cancel|status|tryreal"
                }
            }
        case "bench":
            // bench engine swiftui|appkit     the feed engine (set before opening the fixture)
            // bench prepare <session> [n]      open the fixture session, load n messages (1500)
            // bench export <fixture>           rows.json for engines outside the app
            // bench run <fixture> <s,s,...>    run scenarios, traces in /private/tmp/clust-bench/traces
            // bench status                     loading / running / done ... (docs/perf/feed-bench.md)
            guard let st = appState else { return "err not registered" }
            let b = FeedBench.shared
            let parts = arg.split(separator: " ").map(String.init)
            switch parts.first {
            case "engine":
                guard parts.count > 1, let e = FeedBench.Engine(rawValue: parts[1]) else { return "err engine swiftui|appkit" }
                FeedBench.active = true
                b.engine = e
                return "ok engine \(e.rawValue)"
            case "prepare":
                guard parts.count > 1 else { return "err prepare <session> [n]" }
                return b.prepare(fixture: parts[1], want: parts.count > 2 ? Int(parts[2]) ?? 1500 : 1500, state: st)
            case "export":
                guard parts.count > 1 else { return "err export <fixture>" }
                return b.export(fixture: parts[1], to: "/private/tmp/clust-bench/fixtures/\(parts[1])")
            case "run":
                guard parts.count > 2 else { return "err run <fixture> <scenarios>" }
                return b.start(fixture: parts[1], scenarios: parts[2].split(separator: ",").map(String.init), state: st, win: win,
                               traceDir: "/private/tmp/clust-bench/traces")
            case "scrollto":
                return b.scrollTo(parts.count > 1 ? parts[1] : "end")
            case "rowcount":
                return "ok \(b.rows.count)"
            case "probes":
                FeedBench.probing = parts.count > 1 && parts[1] == "on"
                return "ok probes \(FeedBench.probing)"
            case "direct":
                FeedBench.direct = parts.count > 1 && parts[1] == "on"
                return "ok direct \(FeedBench.direct)"
            case "nativetext":
                FeedBench.nativeProseText = parts.count > 1 && parts[1] == "on"
                return "ok nativetext \(FeedBench.nativeProseText)"
            case "nativesteps":
                FeedBench.nativeSteps = parts.count > 1 && parts[1] == "on"
                return "ok nativesteps \(FeedBench.nativeSteps)"
            case "opensteps":
                // The run at row N opened with all its steps open (native step bodies).
                guard parts.count > 1, let n = Int(parts[1]), n >= 0, n < b.rows.count else { return "err opensteps <row>" }
                b.toggle.send("steps:" + b.rows[n].stableId)
                return "ok opensteps \(b.rows[n].stableId)"
            case "steptest":
                // Each opened step's body: hosted SwiftUI height against the native layout (rows that differ).
                let w: CGFloat = parts.count > 1 ? CGFloat(Double(parts[1]) ?? 600) : 600
                var out: [String] = []
                for row in b.rows {
                    guard case .activityGroup(_, _, let steps, _, _) = row else { continue }
                    for st in steps {
                        let hosted: CGFloat
                        switch st.kind {
                        case .tool(let t): hosted = NSHostingView(rootView: ToolStepBody(tool: t, streaming: false, isDark: true, hovering: false).frame(width: w)).fittingSize.height
                        case .thinking(let x): hosted = NSHostingView(rootView: ThinkingBody(text: x, streaming: false, isDark: true, hovering: false).frame(width: w)).fittingSize.height
                        }
                        let native = ceil(FeedStepBody.of(st, isDark: true).layout(width: w).height)
                        if abs(native - hosted) > 0.01 {
                            var kind = "think"
                            if case .tool(let t) = st.kind { kind = t.oldStr != nil ? "diff" : t.category == .bash ? "bash(\(BashOutput.parse(result: t.result, isError: t.isError).map { "\($0.exitCode.map(String.init) ?? "-")/\($0.noOutput)/\($0.text.isEmpty)" } ?? "nil"))" : t.name }
                            out.append(String(format: "%@ %.2f/%.2f", kind, hosted, native))
                        }
                        if out.count >= 14 { break }
                    }
                    if out.count >= 14 { break }
                }
                return "ok " + out.joined(separator: " ")
            case "audit":
                return "ok " + (FeedBench.shared.appkit?.audit() ?? "no appkit engine")
            case "motion":
                return "ok " + FeedMotion.log.joined(separator: " || ")
            case "kinds":
                return "ok " + (FeedBench.shared.appkit?.kindsProbe() ?? "no appkit engine")
            case "stale":
                return "ok " + (FeedBench.shared.appkit?.staleProbe() ?? "no appkit engine")
            case "proseprobe":
                return "ok " + (FeedBench.shared.appkit?.proseProbe() ?? "no appkit engine")
            case "native":
                // native off: every row hosted, the A side of an A/B against the native prose rows
                FeedBench.nativeProse = parts.count > 1 && parts[1] == "on"
                return "ok native \(FeedBench.nativeProse)"
            case "status": return "ok " + b.status
            default: return "err bench engine|prepare|export|run|status"
            }
        case "unread":
            // unread leave: the reader leaves the session on screen (its "New" mark is taken); the
            // next rows update of that session counts as a return
            // unread back <n>: as if the reader had left n rows before the end (open another session
            // and come back to see the line)
            if arg == "where" { return "ok " + UnreadLine.shared.testWhere + " " + (FeedBench.shared.appkit?.lineProbe() ?? "no appkit") }
            if arg.hasPrefix("back") { return UnreadLine.shared.testBack(Int(arg.split(separator: " ").last ?? "") ?? 0) }
            UnreadLine.shared.leaveCurrent()
            return "ok left"
        case "turn":
            // turn running|idle         the test tab's turn status, as the daemon reports it
            // turn start                the first queued message is taken by the turn (its lifecycle "started")
            // turn reply <words>        an assistant message completes (markdown)
            // turn send <words>         the owner sends a message (with the draft's images) while idle, as dispatchMessage shows it
            // A message sent while a turn runs, replayed without a model.
            guard let st = appState, let idx = st.activeTabIndex, st.tabs[idx].cwd.hasPrefix("/private/tmp/"),
                  let sid = st.tabs[idx].sessionId else { return "err not a test tab with a session" }
            let parts = arg.split(separator: " ", maxSplits: 1).map(String.init)
            switch parts.first {
            case "running", "idle":
                st.simulate(.sessionStatus(sessionId: sid, status: parts[0] == "running" ? .running : .idle, pid: nil, model: nil, permissionMode: nil))
            case "start":
                guard let q = st.tabs[idx].queuedMessages.first else { return "err nothing queued" }
                st.simulate(.commandLifecycle(sessionId: sid, commandUuid: q.id, state: "started"))
            case "send":
                // The draft's images go along, as the sent copies the transcript keeps.
                let images: [ContentBlock] = DraftStore.shared[st.tabs[idx].id].images.map { .image(mediaType: $0.mediaType, data: $0.data) }
                st.tabs[idx].messages.append(TranscriptMessage(id: "local-\(UUID().uuidString)", role: "user", timestamp: nil, model: nil,
                                                               parentToolUseId: nil, blocks: images + [.text(parts.count > 1 ? parts[1] : "Hi")]))
                st.tabs[idx].streamingBlocks = []
                st.tabs[idx].status = .running
            case "reply":
                let m = TranscriptMessage(id: "sim-\(UUID().uuidString)", role: "assistant", timestamp: nil, model: nil, parentToolUseId: nil,
                                          blocks: [.text((parts.count > 1 ? parts[1] : "Reply.").replacingOccurrences(of: "\\n", with: "\n"))])
                st.simulate(.messageComplete(sessionId: sid, message: m))
            default: return "err turn running|idle|start|reply <words>"
            }
            return "ok"
        case "dump":
            // dump: tagged frames, pixels, declared values and colours as JSON (tools/ax/parity.py; ParityProbe.swift)
            return "ok " + ParityProbe.dump(window: win)
        case "theme":
            // theme light|dark|system: the test copy's own appearance setting (its own preferences domain)
            guard let st = appState, let m = AppAppearanceMode(rawValue: arg) else { return "err theme light|dark|system" }
            st.appearanceMode = m
            return "ok theme=\(m.rawValue)"
        case "tab":
            // tab        list the open tabs ("*" marks the active one)
            // tab <n>    select tab n (1-based) the way the tab strip's action does
            guard let st = appState else { return "err not registered" }
            if let n = Int(arg) {
                guard n >= 1, n <= st.tabs.count else { return "err no tab \(n) (of \(st.tabs.count))" }
                st.selectTab(at: n - 1)
                return "ok " + activeDescription()
            }
            return "ok \(st.tabs.count)\n" + st.tabs.enumerated().map { "\($0.offset + 1)\($0.element.id == st.activeTabId ? "*" : " ") \($0.element.title)" }.joined(separator: "\n")
        case "rename":
            // rename: starts renaming the active tab's title in the header (Escape cancels, nothing saved).
            guard let st = appState, let t = st.activeTab, let sid = t.sessionId else { return "err no session tab" }
            st.startRename(sessionId: sid, projectId: t.projectId, currentTitle: t.title)
            return "ok"
        case "newtab":
            // newtab <dir>: a fresh session tab in <dir>, made active. The way tests get a session
            // of their own; the answer names the active tab so the caller can check it.
            guard let st = appState else { return "err not registered" }
            guard arg.hasPrefix("/tmp/") || arg.hasPrefix("/private/tmp/") else { return "err newtab wants a folder under /private/tmp" }
            try? FileManager.default.createDirectory(atPath: arg, withIntermediateDirectories: true)
            st.openNewTab(cwd: arg)
            return "ok " + activeDescription()
        case "bgevent":
            // bgevent <subtype> <json payload>: feeds a task event to the active test tab's task
            // store (layout checks of the Background tasks pane when the model is unavailable).
            guard let st = appState, let t = st.activeTab, let sid = t.sessionId,
                  t.cwd.hasPrefix("/private/tmp/") || t.cwd.hasPrefix("/tmp/") else { return "err need an active test tab with a session" }
            let parts = arg.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2, let d = parts[1].data(using: .utf8),
                  let v = try? JSONDecoder().decode(JSONValue.self, from: d) else { return "err usage: bgevent <subtype> <json>" }
            st.bgTasks.apply(session: sid, subtype: parts[0], payload: v)
            return "ok"
        case "bench":
            // bench [steps]: resize the window width step by step, main-thread ms per step.
            let steps = Int(arg) ?? 40
            var times: [Double] = []
            var cpus: [Double] = []
            let start = win.frame
            // A user's resize is a live resize, which holds the transcript column (FeedFreeze).
            FeedFreeze.shared.hold("window")
            defer { FeedFreeze.shared.release("window") }
            for i in 0..<steps {
                let w = start.width - CGFloat(i % 20) * 12
                let t0 = CFAbsoluteTimeGetCurrent(), c0 = cpuMs()
                win.setFrame(NSRect(x: start.minX, y: start.minY, width: w, height: start.height), display: true)
                win.displayIfNeeded()
                CATransaction.flush()
                times.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                cpus.append(cpuMs() - c0)
            }
            win.setFrame(start, display: true)
            return summary(times, cpus)
        case "sbench":
            // sbench [steps]: drag the sidebar handle programmatically (SidebarWidth.drag), main-thread ms per tick.
            let steps = Int(arg) ?? 60
            var times: [Double] = []
            var cpus: [Double] = []
            let start = SidebarWidth.shared.css
            for i in 0..<steps {
                let ph = Double(i) * 6.3 + Double(arg.hashValue % 7) // zoom:raw
                let w = CGFloat(220 + abs(ph.truncatingRemainder(dividingBy: 400) - 200)) // zoom:raw
                let t0 = CFAbsoluteTimeGetCurrent(), c0 = cpuMs()
                SidebarWidth.shared.drag(to: w)
                win.displayIfNeeded()
                CATransaction.flush()
                times.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                cpus.append(cpuMs() - c0)
            }
            SidebarWidth.shared.drag(to: start)
            return summary(times, cpus)
        case "scrollbench":
            // scrollbench x y [steps] [dy]: scroll the scroll view under the window point by dy per
            // step (negative = towards later content, like the wheel), main-thread ms per frame.
            // A run that hits an end turns around, so long runs cover a chat back and forth.
            let n = arg.split(separator: " ").compactMap { Double($0) }
            guard n.count >= 2 else { return "err need x y [steps] [dy]" }
            let p = NSPoint(x: n[0], y: win.frame.height - n[1])
            let steps = n.count > 2 ? Int(n[2]) : 120
            var dy = n.count > 3 ? n[3] : 120
            var times: [Double] = [], cpus: [Double] = []
            var lastY = ""
            var worst = (ms: 0.0, at: "")
            for _ in 0..<steps {
                let t0 = CFAbsoluteTimeGetCurrent(), c0 = cpuMs()
                let r = scroll(dy: dy, at: p, in: win)
                win.displayIfNeeded()
                CATransaction.flush()
                times.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                cpus.append(cpuMs() - c0)
                guard r.hasPrefix("ok") else { return r }
                let parts = r.split(separator: " ")
                let y = parts.count > 5 ? String(parts[5]) : ""
                if times[times.count - 1] > worst.ms { worst = (times[times.count - 1], y) }
                if y == lastY { dy = -dy }
                lastY = y
            }
            return summary(times, cpus) + String(format: " | worst %.0f ms at y=%@", worst.ms, worst.at)
        case "perf":
            guard let st = appState else { return "err not registered" }
            return PerfProbe.run(arg, state: st, win: win)
        case "rowscheck":
            // rowscheck: the incremental row build (finished turns cached) equals a full build, and
            // what each costs, for the active tab.
            guard let st = appState, let t = st.activeTab else { return "err no active tab" }
            let c = FeedRowsCache()
            let t0 = CACurrentMediaTime()
            let full = FeedBuilder.buildRows(messages: t.messages, streaming: t.streamingBlocks, viewMode: st.transcriptViewMode)
            let t1 = CACurrentMediaTime()
            _ = c.incremental(tabId: t.id, messages: t.messages, streaming: t.streamingBlocks, viewMode: st.transcriptViewMode)
            let t2 = CACurrentMediaTime()
            let inc = c.incremental(tabId: t.id, messages: t.messages, streaming: t.streamingBlocks, viewMode: st.transcriptViewMode)
            let t3 = CACurrentMediaTime()
            let firstDiff = zip(full, inc).enumerated().first { $0.element.0 != $0.element.1 }.map { "\($0.offset) \(String(describing: $0.element.0).prefix(300)) VS \(String(describing: $0.element.1).prefix(300))" } ?? "-"
            return String(format: "ok equal=%@ rows=%d/%d full=%.2f first=%.2f warm=%.2f ms diff=%@", full == inc ? "yes" : "NO",
                          full.count, inc.count, (t1 - t0) * 1000, (t2 - t1) * 1000, (t3 - t2) * 1000, firstDiff)
        case "rowcost":
            // rowcost: build every row of the active tab off screen at the column width, ms per kind.
            guard let st = appState, let t = st.activeTab else { return "err no active tab" }
            let rows = FeedBuilder.buildRows(messages: t.messages, streaming: t.streamingBlocks, viewMode: st.transcriptViewMode)
            return FeedRowProbe.cost(rows: rows, width: 740 * UIZoom.factor, isDark: true) // zoom:raw
        case "stats":
            // stats reset | stats: prose measure calls and ms since the last reset
            if arg == "reset" { PerfCounters.reset(); return "ok" }
            if arg == "log" { PerfCounters.logWidths = true; PerfCounters.widths = []; return "ok" }
            if arg == "dump" { return "ok " + PerfCounters.widths.joined(separator: " ") }
            var views = 0, layers = 0
            func countLayers(_ l: CALayer) { layers += 1; l.sublayers?.forEach(countLayers) }
            func countViews(_ v: NSView) { views += 1; v.subviews.forEach(countViews) }
            if let root = win.contentView?.superview { countViews(root); if let l = root.layer { countLayers(l) } }
            return String(format: "ok proseMeasure calls=%d ms=%.1f views=%d layers=%d", PerfCounters.proseMeasureCalls, PerfCounters.proseMeasureMs, views, layers)
        case "focus":
            // Clicks cannot focus a text view in a window that is never key: hand it focus directly.
            // `focus` = the editable field the user would see (hidden tabs keep their composers
            // alive, so "the first one in the tree" can be an invisible one); `focus x y` = the
            // field under that window point.
            let focusWin = win.attachedSheet ?? win
            guard let root = focusWin.contentView else { return "err no content" }
            func editable(_ v: NSView?) -> NSTextView? {
                var v = v
                while let x = v { if let t = x as? NSTextView, t.isEditable { return t }; v = x.superview }
                return nil
            }
            func all(_ v: NSView) -> [NSTextView] {
                ((v as? NSTextView).map { $0.isEditable ? [$0] : [] } ?? []) + v.subviews.flatMap(all)
            }
            let target: NSTextView?
            let xy = arg.split(separator: " ").compactMap { Double($0) }
            if xy.count == 2 {
                let p = NSPoint(x: xy[0], y: root.bounds.height - xy[1])  // window points, top-left origin
                target = editable(root.hitTest(p)) ?? editable(root.hitTest(p).flatMap { $0.enclosingScrollView?.documentView })
            } else {
                // SwiftUI draws placeholders and overlays above the field, so a hit test at its
                // centre is not a usable visibility check; on-screen area inside the window is.
                target = all(root)
                    .filter { !$0.isHiddenOrHasHiddenAncestor && !$0.visibleRect.isEmpty }
                    .filter { root.bounds.intersects($0.convert($0.visibleRect, to: root)) }
                    .max { $0.visibleRect.width * $0.visibleRect.height < $1.visibleRect.width * $1.visibleRect.height }
            }
            if target == nil, xy.count == 2 {
                // A single-line field (NSTextField) edits through the window's field editor once it is first responder.
                var v = root.hitTest(NSPoint(x: xy[0], y: root.bounds.height - xy[1]))
                while let x = v, !((x as? NSTextField)?.isEditable ?? false) { v = x.superview }
                if let f = v as? NSTextField { return focusWin.makeFirstResponder(f) ? "ok focused NSTextField" : "err refused" }
            }
            guard let t = target else { return "err no visible text field" }
            return focusWin.makeFirstResponder(t) ? "ok focused \(type(of: t))" : "err refused"
        case "zoom":
            // zoom <factor>: set the UI zoom (not persisted in test mode), e.g. 1.2 to match reference/.
            guard let st = appState, let f = Double(arg), f >= 0.5, f <= 2 else { return "err need factor" }
            st.uiZoom = CGFloat(f)
            return "ok zoom=\(UIZoom.factor)"
        case "hit":
            // The view chain under a window point (top-left origin, like snap and click).
            let n = arg.split(separator: " ").compactMap { Double($0) }
            guard n.count >= 2, let root = win.contentView?.superview else { return "err need x y" }
            var v = root.hitTest(NSPoint(x: n[0], y: win.frame.height - n[1]))
            var chain: [String] = []
            while let x = v, chain.count < 14 { chain.append("\(type(of: x)) \(x.frame.integral)"); v = x.superview }
            return "ok " + chain.joined(separator: " < ")
        case "info":
            return "ok frame=\(win.frame) zoom=\(UIZoom.factor) responder=\(String(describing: win.firstResponder.map { type(of: $0) })) " + activeDescription()
                + (win.contentView?.subviews.first(where: { $0 is CMenuLayer }).map { l in " overlay=\(l.frame) menus=" + l.subviews.map { "\(type(of: $0)) \($0.frame) a=\($0.alphaValue)" }.joined(separator: ";") } ?? "")
        default:
            return "err unknown command"
        }
    }

    /// The active tab as tests see it: its session (or "new"), folder and whether it is a test
    /// tab (folder under /tmp). Typing is only safe when test=yes.
    @MainActor private static func activeDescription() -> String {
        guard let t = appState?.activeTab else { return "active=none" }
        let test = t.cwd.hasPrefix("/tmp/") || t.cwd.hasPrefix("/private/tmp/")
        return "active=\(t.sessionId ?? "new") msgs=\(t.messages.count) older=\(t.hasOlderMessages ? "yes" : "no") cwd=\(t.cwd) test=\(test ? "yes" : "NO")"
    }

    /// Main-thread CPU time in ms (immune to the scheduling noise of a loaded machine).
    private static func cpuMs() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts)
        return Double(ts.tv_sec) * 1000 + Double(ts.tv_nsec) / 1e6
    }

    private static func summary(_ wall: [Double], _ cpu: [Double]) -> String {
        func q(_ a: [Double], _ f: Double) -> Double { let s = a.sorted(); return s[min(s.count - 1, Int(Double(s.count) * f))] }
        return String(format: "ok steps=%d wall median=%.1f p95=%.1f max=%.1f | cpu median=%.1f p95=%.1f ms", wall.count, q(wall, 0.5), q(wall, 0.95), q(wall, 1), q(cpu, 0.5), q(cpu, 0.95))
    }

    // MARK: snapshot

    private static func snap(_ win: NSWindow, to path: String) -> String {
        guard let view = win.contentView?.superview ?? win.contentView else { return "err no view" }
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return "err no bitmap" }
        view.cacheDisplay(in: view.bounds, to: rep)
        // Nothing is drawn on top here: an overlay that only shows when a test paints it by hand is
        // an overlay the owner never sees (2026-12-04: the composer menus lived in SwiftUI's hosting
        // view, which skipped them in this snapshot and composited them under the shell on screen).
        guard let png = rep.representation(using: .png, properties: [:]) else { return "err png" }
        do { try png.write(to: URL(fileURLWithPath: path)) } catch { return "err \(error)" }
        // A SwiftUI sheet is a window of its own and is not part of the main view: render it too,
        // next to the main snapshot as <name>-sheet.png.
        if let sheet = win.attachedSheet, let sv = sheet.contentView?.superview ?? sheet.contentView,
           let srep = sv.bitmapImageRepForCachingDisplay(in: sv.bounds) {
            sv.cacheDisplay(in: sv.bounds, to: srep)
            let sheetPath = (path as NSString).deletingPathExtension + "-sheet.png"
            if let spng = srep.representation(using: .png, properties: [:]) {
                try? spng.write(to: URL(fileURLWithPath: sheetPath))
                return "ok \(rep.pixelsWide)x\(rep.pixelsHigh) sheet=\(sheetPath)"
            }
        }
        return "ok \(rep.pixelsWide)x\(rep.pixelsHigh)"
    }

    // MARK: accessibility, in-process (works on any Space)

    private static func elements(in win: NSWindow) -> [NSObject] {
        var out: [NSObject] = []
        func walk(_ any: Any, _ depth: Int) {
            guard depth < 80, let e = any as? NSObject else { return }
            out.append(e)
            for c in (e as? NSAccessibilityProtocol)?.accessibilityChildren() ?? [] { walk(c, depth + 1) }
        }
        walk(win, 0)
        if let sheet = win.attachedSheet { walk(sheet, 0) }
        for child in win.childWindows ?? [] where child.isVisible { walk(child, 0); if let cv = child.contentView { walk(cv, 0) } }
        return out
    }

    private static func describe(_ e: Any) -> String {
        guard let a = e as? NSAccessibilityProtocol else {
            // SwiftUI's own nodes answer the same methods without declaring the protocol.
            guard let o = e as? NSObject else { return "" }
            let keys = ["accessibilityRole", "accessibilityLabel", "accessibilityTitle", "accessibilityHelp", "accessibilityValue"]
            return keys.compactMap { k in o.responds(to: Selector(k)) ? o.value(forKey: k) as? String : nil }
                .filter { !$0.isEmpty }.joined(separator: "|")
        }
        let role = a.accessibilityRole()?.rawValue ?? ""
        let bits = [a.accessibilityLabel(), a.accessibilityTitle(), a.accessibilityHelp(), a.accessibilityValue() as? String]
            .compactMap { $0 }.filter { !$0.isEmpty }
        return ([role] + bits).joined(separator: "|")
    }

    /// An accessibility element's frame in screen space, from the protocol or (SwiftUI's own nodes)
    /// the same methods without it.
    private static func axFrame(_ e: Any) -> NSRect? {
        if let a = e as? NSAccessibilityProtocol { return a.accessibilityFrame() }
        if let o = e as? NSObject, o.responds(to: Selector(("accessibilityFrame"))),
           let v = o.value(forKey: "accessibilityFrame") as? NSValue { return v.rectValue }
        return nil
    }

    private static func axChildren(_ e: Any) -> [Any] {
        if let a = e as? NSAccessibilityProtocol { return a.accessibilityChildren() ?? [] }
        if let o = e as? NSObject, o.responds(to: Selector(("accessibilityChildren"))) {
            return o.value(forKey: "accessibilityChildren") as? [Any] ?? []
        }
        return []
    }

    /// Below an element a hit test returned, the frontmost descendant that holds the point (a hosting
    /// view answers a hit test with itself; a click still lands on the control drawn there).
    private static func deepestAX(_ e: Any, at p: NSPoint, depth: Int = 0) -> Any {
        guard depth < 40 else { return e }
        for c in axChildren(e).reversed() {
            if let f = axFrame(c), f.width > 0, f.height > 0, f.contains(p) { return deepestAX(c, at: p, depth: depth + 1) }
        }
        return e
    }

    private static func frameString(_ e: Any, _ win: NSWindow) -> String {
        guard let screen = axFrame(e) else { return "?" }
        let f = win.convertFromScreen(screen)
        let h = win.frame.height
        return "x=\(Int(f.minX)) y=\(Int(h - f.maxY)) w=\(Int(f.width)) h=\(Int(f.height))"
    }

    private static func findMenuItem(_ menu: NSMenu?, title: String) -> NSMenuItem? {
        for item in menu?.items ?? [] {
            if item.title == title, item.action != nil || item.target != nil { return item }
            if let hit = findMenuItem(item.submenu, title: title) { return hit }
        }
        return nil
    }

    // MARK: synthetic events, delivered to this window only

    /// The mouse-up is queued before the synchronous mouse-down: NSTextView, window-edge resize
    /// and drag handlers run a nested tracking loop inside mouseDown that waits for the mouse-up,
    /// which a down/up pair sent one after the other could never deliver (the 2026-12-03 hangs).
    /// Plain controls get the queued up right after the down returns.
    private static func post(_ type: NSEvent.EventType, at p: NSPoint, in win: NSWindow) {
        guard let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                         pressure: type == .leftMouseUp ? 0 : 1) else { return }
        NSApp.postEvent(e, atStart: false)
    }

    private static func send(_ type: NSEvent.EventType, at p: NSPoint, in win: NSWindow) {
        guard let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                         pressure: type == .leftMouseUp ? 0 : 1) else { return }
        win.ignoresMouseEvents = false
        NSApp.sendEvent(e)  // not win.sendEvent: local event monitors (menu Esc / outside click) only see NSApp's path
        win.ignoresMouseEvents = true
    }

    /// Scrolls the scroll view under `p` directly. A synthetic wheel event never reaches it:
    /// the test window ignores the mouse, so AppKit drops wheel events before hit testing (the
    /// audit could not reach lists further down a transcript). Moving the clip view is what a
    /// wheel scroll ends up doing, and SwiftUI's lazy stacks load rows from the same bounds
    /// change. dy follows the wheel: negative = towards later content.
    @discardableResult
    private static func scroll(dy: Double, at p: NSPoint, in win: NSWindow) -> String {
        guard let root = win.contentView else { return "err no content" }
        let local = root.convert(p, from: nil)
        func scrollViews(_ v: NSView) -> [NSScrollView] { ((v as? NSScrollView).map { [$0] } ?? []) + v.subviews.flatMap(scrollViews) }
        let hit = root.hitTest(local)?.enclosingScrollView
        let sv = hit ?? scrollViews(root)
            .filter { $0.convert($0.bounds, to: root).contains(local) && ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height }
            .min { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
        guard let sv, let doc = sv.documentView else { return "err no scroll view at point" }
        let clip = sv.contentView
        var o = clip.bounds.origin
        let before = o.y
        o.y += doc.isFlipped ? -dy : dy
        o.y = min(max(0, o.y), max(0, doc.frame.height - clip.bounds.height))
        clip.scroll(to: o)
        sv.reflectScrolledClipView(clip)
        return String(format: "ok scrolled y %.0f -> %.0f of %.0f", before, o.y, doc.frame.height)
    }

    private static func key(_ chars: String, code: UInt16, in win: NSWindow) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: win.windowNumber, context: nil, characters: chars,
                                           charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else { continue }
            NSApp.sendEvent(e)
        }
    }

    /// Test mode: `CLAUDE_NATIVE_TEST_RESIZE_BENCH=<out file>` resizes the window width in 40 steps
    /// ten seconds after launch (a session opened with the hook above) and writes the main-thread
    /// time of each step (set frame, flush layout) to the file: median, p95 and max in ms.
    static func scheduleResizeBenchIfRequested() {
        guard let out = ProcessInfo.processInfo.environment["CLAUDE_NATIVE_TEST_RESIZE_BENCH"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
            guard let win = NSApp.windows.first(where: { $0.styleMask.contains(.titled) }) else { return }
            var times: [Double] = []
            let start = win.frame
            for i in 0..<40 {
                let w = start.width - CGFloat(i % 20) * 12 - (i >= 20 ? 0 : 0)
                let t0 = CFAbsoluteTimeGetCurrent()
                win.setFrame(NSRect(x: start.minX, y: start.minY, width: max(900, w), height: start.height), display: true)
                win.displayIfNeeded()
                CATransaction.flush()
                times.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            let sorted = times.sorted()
            let line = String(format: "steps=%d median=%.1fms p95=%.1fms max=%.1fms mean=%.1fms\n", times.count, sorted[times.count / 2], sorted[Int(Double(times.count) * 0.95)], sorted.last ?? 0, times.reduce(0, +) / Double(times.count))
            try? line.write(toFile: out, atomically: true, encoding: .utf8)
        }
    }

    private static var openedRequestedSession = false

    /// Test mode: `CLAUDE_NATIVE_TEST_OPEN_SESSION=<session id>` opens that session once
    /// the session list has loaded, so a test copy can show a given real transcript
    /// without clicking (no global keyboard events needed).
    static func openRequestedSession(in state: AppState) {
        guard !openedRequestedSession,
              let id = ProcessInfo.processInfo.environment["CLAUDE_NATIVE_TEST_OPEN_SESSION"],
              let session = state.sessions.first(where: { $0.sessionId == id || $0.sessionId.hasPrefix(id) })
        else { return }
        openedRequestedSession = true
        state.openSession(session)
    }
}

@MainActor enum VoiceProbe { static var result = "none" }

/// Where the app keeps its own preferences (theme, zoom, sidebar width, font).
///
/// Why (2026-12-03): the test copy is the same bundle as the owner's Clust, so writes to
/// `UserDefaults.standard` from a test (switching to the light theme, resizing the sidebar)
/// changed the owner's app. A test copy now starts from the owner's values (read-only, in the
/// volatile registration domain) and writes into its own domain, wiped at every launch.
enum Prefs {
    nonisolated(unsafe) static let store: UserDefaults = {
        guard TestHooks.enabled else { return .standard }
        let name = "com.clust.test-copy"
        let d = UserDefaults(suiteName: name) ?? .standard
        d.removePersistentDomain(forName: name)
        d.register(defaults: UserDefaults.standard.dictionaryRepresentation())
        return d
    }()
}
