import AppKit
import Foundation

/// Performance probes for the test copy only (reached through TestHooks `perf ...`).
///
///   perf switch <id>...     open each session, ms until its messages arrive and until the window
///                           has painted them and gone quiet (main thread pumped by hand)
///   perf close <id>...      close the tabs of those sessions
///   perf mem                physical footprint in MB
///   perf hitch start|stop   a background thread pings the main queue every 4 ms; stop answers
///                           the count of pings later than 16 / 33 / 100 ms and the worst
///   perf stream <secs> [hz] feed fake stream deltas (and a message every 2 s) to the active
///                           test tab like the daemon does while a turn runs; answers hitches
/// Milestones since the process started (kernel start time), for `perf boot`.
enum BootClock {
    nonisolated(unsafe) private static var marks: [(String, Double)] = []
    private static let lock = NSLock()
    /// Seconds since this process was created by the kernel.
    static func sinceLaunch() -> Double {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return 0 }
        let st = info.kp_proc.p_un.__p_starttime
        return Date().timeIntervalSince1970 - (Double(st.tv_sec) + Double(st.tv_usec) / 1e6)
    }
    static func mark(_ name: String) {
        lock.lock(); defer { lock.unlock() }
        if !marks.contains(where: { $0.0 == name }) { marks.append((name, sinceLaunch())) }
    }
    static var report: String {
        lock.lock(); defer { lock.unlock() }
        return marks.map { String(format: "%@=%.0f", $0.0, $0.1 * 1000) }.joined(separator: " ") + " (ms since launch)"
    }
}

/// Marks inside one session open (`perf switch` prints them as ms since the open call).
enum SwitchTrace {
    nonisolated(unsafe) static var t0 = 0.0
    nonisolated(unsafe) static var marks: [String] = []
    static func mark(_ name: String) {
        guard t0 > 0 else { return }
        marks.append(String(format: "%@@%.0f", name, (CFAbsoluteTimeGetCurrent() - t0) * 1000))
    }
}

@MainActor
enum PerfProbe {
    private static var pings: [Double] = []
    private static var pinger: Thread?
    private static var pingStop = false
    private static let lock = NSLock()

    static func run(_ arg: String, state: AppState, win: NSWindow) -> String {
        let parts = arg.split(separator: " ").map(String.init)
        guard let op = parts.first else { return "err perf switch|close|mem|hitch|stream" }
        let rest = Array(parts.dropFirst())
        switch op {
        case "rpc":
            if rest.first == "reset" { RPCStats.reset(); return "ok" }
            return "ok " + RPCStats.report
        case "boot": return "ok " + BootClock.report
        case "mem": return String(format: "ok footprint=%.0f MB", footprintMB())
        case "close":
            for p in rest { if let t = state.tabs.first(where: { $0.sessionId?.hasPrefix(p) == true }) { state.closeTab(id: t.id) } }
            pump(0.3, win)
            return String(format: "ok tabs=%d footprint=%.0f MB", state.tabs.count, footprintMB())
        case "cycle":
            // cycle <n> <id>...: open then close each session n times (profile target and the
            // memory-comes-back check); answers footprint before and after.
            let n = Int(rest.first ?? "") ?? 5
            let ids = Array(rest.dropFirst())
            let before = footprintMB()
            var lines: [String] = []
            for _ in 0..<n {
                for id in ids {
                    lines.append(run("switch \(id)", state: state, win: win))
                    _ = run("close \(id)", state: state, win: win)
                }
            }
            return String(format: "ok cycles=%d footprint %.0f -> %.0f MB", n, before, footprintMB())
        case "switch":
            var out: [String] = []
            for p in rest {
                guard let s = state.sessions.first(where: { $0.sessionId.hasPrefix(p) }) else { out.append("\(p):none"); continue }
                let cached = state.tabs.contains { $0.sessionId == s.sessionId }
                let t0 = CFAbsoluteTimeGetCurrent()
                SwitchTrace.marks = []; SwitchTrace.t0 = t0
                state.openSession(s)
                SwitchTrace.mark("opened")
                var tMsgs = -1.0
                var quiet = 0
                var tPaint = -1.0
                while CFAbsoluteTimeGetCurrent() - t0 < 10 {
                    let t1 = CFAbsoluteTimeGetCurrent()
                    RunLoop.current.run(until: Date().addingTimeInterval(0.001))
                    win.displayIfNeeded()
                    CATransaction.flush()
                    let dt = (CFAbsoluteTimeGetCurrent() - t1) * 1000
                    let loaded = state.activeTab.map { $0.sessionId == s.sessionId && !$0.isLoadingTranscript } ?? false
                    if loaded && tMsgs < 0 { tMsgs = (CFAbsoluteTimeGetCurrent() - t0) * 1000 }
                    if loaded { quiet = dt < 3 ? quiet + 1 : 0; if quiet >= 4 { tPaint = (CFAbsoluteTimeGetCurrent() - t0) * 1000 - 4; break } }
                }
                out.append(String(format: "%@%@ msgs=%.0f painted=%.0f ms n=%d [%@]", String(p.prefix(8)), cached ? "(cached)" : "", tMsgs, tPaint, state.activeTab?.messages.count ?? 0, SwitchTrace.marks.joined(separator: " ")))
            }
            return "ok " + out.joined(separator: " | ") + String(format: " | footprint=%.0f MB", footprintMB())
        case "hitch":
            if rest.first == "start" {
                lock.lock(); pings = []; pingStop = false; lock.unlock()
                let th = Thread {
                    while true {
                        lock.lock(); let stop = pingStop; lock.unlock()
                        if stop { return }
                        let t0 = CFAbsoluteTimeGetCurrent()
                        DispatchQueue.main.async {
                            let d = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                            lock.lock(); pings.append(d); lock.unlock()
                        }
                        Thread.sleep(forTimeInterval: 0.004)
                    }
                }
                th.start(); pinger = th
                return "ok"
            }
            return hitchReport()
        case "stream":
            let secs = Double(rest.first ?? "") ?? 10
            let hz = Double(rest.dropFirst().first ?? "") ?? 40
            guard let t = state.activeTab, let sid = t.sessionId,
                  t.cwd.hasPrefix("/private/tmp/") else { return "err need an active test tab with a session" }
            lock.lock(); pings = []; pingStop = false; lock.unlock()
            _ = run("hitch start", state: state, win: win)
            let t0 = CFAbsoluteTimeGetCurrent()
            var n = 0, msgs = 0
            var nextMsg = 2.0
            var lagMax = 0.0
            while CFAbsoluteTimeGetCurrent() - t0 < secs {
                let due = t0 + Double(n) / hz
                let now = CFAbsoluteTimeGetCurrent()
                if now < due { RunLoop.current.run(until: Date().addingTimeInterval(min(0.002, due - now))); win.displayIfNeeded(); continue }
                lagMax = max(lagMax, now - due)
                if n == 0 { state.simulate(.contentBlockStart(sessionId: sid, parentToolUseId: nil, blockIndex: 0, blockType: "text", toolId: nil, toolName: nil)) }
                state.simulate(.streamDelta(sessionId: sid, parentToolUseId: nil, deltaKind: "text", blockIndex: 0, text: "token\(n) lorem ipsum dolor sit amet "))
                n += 1
                if CFAbsoluteTimeGetCurrent() - t0 > nextMsg {
                    nextMsg += 2
                    msgs += 1
                    let m = TranscriptMessage(id: "sim-\(msgs)", role: "assistant", timestamp: nil, model: nil, parentToolUseId: nil,
                                              blocks: [.text(String(repeating: "Simulated reply paragraph with **bold** and `code`. ", count: 6))])
                    state.simulate(.messageComplete(sessionId: sid, message: m))
                }
                RunLoop.current.run(until: Date())
            }
            pump(0.3, win)
            return "ok deltas=\(n) messages=\(msgs) " + hitchReport()
        default: return "err unknown perf op"
        }
    }

    private static func hitchReport() -> String {
        lock.lock(); pingStop = true; let p = pings.sorted(); lock.unlock()
        guard !p.isEmpty else { return "no pings" }
        func q(_ f: Double) -> Double { p[min(p.count - 1, Int(Double(p.count) * f))] }
        return String(format: "main-queue latency n=%d median=%.1f p95=%.1f p99=%.1f max=%.0f ms; >16ms: %d, >33ms: %d, >100ms: %d",
                      p.count, q(0.5), q(0.95), q(0.99), p.last!, p.filter { $0 > 16 }.count, p.filter { $0 > 33 }.count, p.filter { $0 > 100 }.count)
    }

    private static func pump(_ secs: Double, _ win: NSWindow) {
        let end = CFAbsoluteTimeGetCurrent() + secs
        while CFAbsoluteTimeGetCurrent() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            win.displayIfNeeded()
        }
    }

    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }
}
