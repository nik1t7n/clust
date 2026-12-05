import AppKit

/// A click trace of the real app, for bugs that only the owner's window shows (2026-12-04: the model
/// and permission triggers ignored clicks in the installed app, never in a test copy). On only while
/// `~/.claude-native/trace-clicks` exists; it writes `~/.claude-native/clicks.log`: where each press
/// lands (the view chain), which button takes it, when a composer menu opens or closes and why.
@MainActor
enum ClickTrace {
    private static let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude-native")
    static let on = FileManager.default.fileExists(atPath: dir.appendingPathComponent("trace-clicks").path)
    private static var monitor: Any?

    static func log(_ s: @autoclosure () -> String) {
        guard on else { return }
        let line = "\(String(format: "%.3f", Date().timeIntervalSince1970)) \(s())\n"
        let url = dir.appendingPathComponent("clicks.log")
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: url, atomically: false, encoding: .utf8) }
    }

    static func install() {
        guard on, monitor == nil else { return }
        log("trace on, pid \(ProcessInfo.processInfo.processIdentifier)")
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { e in
            guard let w = e.window else { log("\(e.type == .leftMouseDown ? "down" : "up") no window"); return e }
            let root = w.contentView?.superview ?? w.contentView
            var v = root?.hitTest(root?.superview?.convert(e.locationInWindow, from: nil) ?? e.locationInWindow)
            var chain: [String] = []
            while let x = v, chain.count < 5 { chain.append("\(type(of: x))"); v = x.superview }
            log("\(e.type == .leftMouseDown ? "down" : "up") at \(Int(e.locationInWindow.x)),\(Int(w.frame.height - e.locationInWindow.y)) key=\(w.isKeyWindow) win=\(w.windowNumber) \(type(of: w)) -> \(chain.joined(separator: " < "))")
            return e
        }
    }

    /// The callers of a function, short (who closed a menu).
    static func callers() -> String {
        Thread.callStackSymbols.dropFirst(2).prefix(4).map { s in
            s.split(separator: " ", omittingEmptySubsequences: true).dropFirst(3).prefix(1).joined()
        }.joined(separator: " < ")
    }
}
