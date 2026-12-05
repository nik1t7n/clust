import Darwin
import Foundation

/// Dictation through the official `claude` CLI's own voice mode: the same Anthropic speech service,
/// model, language handling and latency as Claude.app and Claude Code, and the account's sign-in
/// stays inside `claude` (Clust never reads a token).
///
/// How (2026-12-03, CLI 2.1.308, read from its bundle): voice mode is a terminal feature. With
/// settings `voice.enabled`, mode `hold`, `autoSubmit` false, holding Space in the prompt records
/// from the microphone (the CLI's own native audio module), streams to `voice_stream`, and writes
/// the interim transcript into the prompt line, then the final text. Holding is seen as key
/// repeat, so Clust sends Space every 35 ms for as long as it listens. Clust keeps one hidden
/// `claude` in a pseudo-terminal (settings passed by `--settings`, so the owner's settings file
/// is not touched; no MCP servers), renders its screen with a small VT parser, and reads the
/// prompt line. Nothing is ever submitted: the prompt is cleared after every dictation.
///
/// Rejected: calling `voice_stream` directly (needs the account token, which Clust does not use);
/// Apple on-device speech (worse quality and speed than Claude's service, the owner asked for
/// Claude's recogniser one to one).
final class ClaudeVoiceBridge: @unchecked Sendable {
    static let shared = ClaudeVoiceBridge()

    private let q = DispatchQueue(label: "clust.voice")
    private var pid: pid_t = 0
    private var fd: Int32 = -1
    private var reader: DispatchSourceRead?
    private var screen = VTScreen(rows: 40, cols: 160)
    private var cwd = ""
    private var holdTimer: DispatchSourceTimer?
    private var idleKill: DispatchWorkItem?

    /// Text in the prompt line now (nil while the CLI is not at its prompt).
    func promptText() -> String? { q.sync { screen.promptText() } }

    var isRunning: Bool { q.sync { pid > 0 && kill(pid, 0) == 0 } }

    /// Starts the hidden CLI if needed and waits until its prompt is drawn.
    func ensureReady(cwd wanted: String, timeout: TimeInterval = 25) async throws {
        try q.sync { try startIfNeeded(cwd: wanted) }
        let end = Date().addingTimeInterval(timeout)
        var lastDown = Date.distantPast
        var yesSince: Date? = nil
        var trustAsked: Date? = nil
        while Date() < end {
            if promptText() != nil { return }
            let text = q.sync { screen.text() }
            if text.contains("trust this folder") {
                // The folder of a session the owner works in here: Claude.app marks such a folder
                // trusted when it opens a session in it (`hasTrustDialogAccepted`), Clust answers
                // Claude Code's own question the same way, so the CLI records it in ~/.claude.json
                // under its own lock. The CLI draws the question twice on start and the second
                // draw resets the choice (measured: a Down sent at once is lost and Enter then
                // picks "No, exit"), so Clust reads the screen: Down until the marked row is
                // "Yes", Enter only once it has stayed there.
                trustAsked = trustAsked ?? Date()
                let marked = text.split(separator: "\n").first { $0.contains("\u{276F}") } ?? ""
                if marked.contains("Yes") {
                    yesSince = yesSince ?? Date()
                    if Date().timeIntervalSince(yesSince!) >= 0.3 {
                        send("\r")
                        yesSince = nil
                        try await Task.sleep(for: .milliseconds(500))
                        continue
                    }
                } else {
                    yesSince = nil
                    if Date().timeIntervalSince(lastDown) > 0.4 {
                        send("\u{1b}[B")
                        lastDown = Date()
                    }
                }
                if let t = trustAsked, Date().timeIntervalSince(t) > 8 {
                    throw DictationError(message: "Claude Code doesn\u{2019}t trust this folder yet. Open it once in Claude Code, then try again.")
                }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw DictationError(message: "Couldn\u{2019}t start dictation. You can try again.")
    }

    /// Test hook only: the rendered screen.
    func screenForTest() -> String { q.sync { "pid=\(pid) " + screen.text() } }

    /// Test hook only: type into the hidden prompt to check that Clust reads it back.
    func typeForTest(_ s: String) { send(s) }

    func clearPrompt() { send("\u{15}\u{15}\u{15}") }

    /// Holding Space: the CLI records while repeats keep coming.
    func beginHold() {
        q.async { [self] in
            holdTimer?.cancel()
            let t = DispatchSource.makeTimerSource(queue: q)
            t.schedule(deadline: .now(), repeating: .milliseconds(35))
            t.setEventHandler { [weak self] in self?.write(" ") }
            t.resume()
            holdTimer = t
            idleKill?.cancel()
        }
    }

    func endHold() {
        q.async { [self] in
            holdTimer?.cancel()
            holdTimer = nil
            // A warm CLI costs memory; ten quiet minutes and it goes, the next dictation starts it again.
            let w = DispatchWorkItem { [weak self] in self?.stopLocked() }
            idleKill = w
            q.asyncAfter(deadline: .now() + 600, execute: w)
        }
    }

    func stop() { q.async { [self] in stopLocked() } }

    /// On quit: the hidden claude goes with the app.
    func stopNow() { q.sync { if pid > 0 { kill(pid, SIGKILL) }; stopLocked() } }

    private func send(_ s: String) { q.async { [self] in write(s) } }

    private func write(_ s: String) {
        guard fd >= 0 else { return }
        let bytes = Array(s.utf8)
        _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    }

    // MARK: process

    private static let pidFile = FileManager.default.homeDirectoryForCurrentUser.path + "/.claude-native/voice.pid"

    /// A hidden claude left by a Clust that crashed or was killed (no quit handler ran): it was
    /// reparented to launchd and still holds memory. Only that exact process is stopped.
    private static func reapOrphan() {
        guard let s = try? String(contentsOfFile: pidFile, encoding: .utf8), let old = pid_t(s.trimmingCharacters(in: .whitespacesAndNewlines)), old > 0 else { return }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        if proc_pidinfo(old, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_ppid == 1 {
            var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            if proc_pidpath(old, &buf, UInt32(buf.count)) > 0, String(cString: buf).hasSuffix("claude") || String(cString: buf).contains("claude-code") {
                kill(old, SIGKILL)
            }
        }
        try? FileManager.default.removeItem(atPath: pidFile)
    }

    private func startIfNeeded(cwd wanted: String) throws {
        if pid > 0, kill(pid, 0) == 0, cwd == wanted { return }
        stopLocked()
        Self.reapOrphan()
        guard let bin = Self.claudeBinary() else {
            throw DictationError(message: "Claude Code isn\u{2019}t installed, so dictation can\u{2019}t start.")
        }
        var master: Int32 = -1, slave: Int32 = -1
        var ws = winsize(ws_row: UInt16(screen.rows), ws_col: UInt16(screen.cols), ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&master, &slave, nil, nil, &ws) == 0 else { throw DictationError(message: "Couldn\u{2019}t start dictation. You can try again.") }

        var fa: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&fa)
        posix_spawn_file_actions_adddup2(&fa, slave, 0)
        posix_spawn_file_actions_adddup2(&fa, slave, 1)
        posix_spawn_file_actions_adddup2(&fa, slave, 2)
        posix_spawn_file_actions_addclose(&fa, master)
        posix_spawn_file_actions_addchdir_np(&fa, wanted)
        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))

        let settings = #"{"voice":{"enabled":true,"mode":"hold","autoSubmit":false}}"#
        let args = [bin, "--settings", settings, "--strict-mcp-config", "--disable-slash-commands"]
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["COLUMNS"] = String(screen.cols)
        env["LINES"] = String(screen.rows)
        env.removeValue(forKey: "CLAUDE_CODE_CHILD_SESSION")
        let cArgs = args.map { strdup($0) } + [nil]
        let cEnv = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { cArgs.forEach { free($0) }; cEnv.forEach { free($0) } }
        var child: pid_t = 0
        let rc = posix_spawn(&child, bin, &fa, &attr, cArgs, cEnv)
        posix_spawn_file_actions_destroy(&fa)
        posix_spawnattr_destroy(&attr)
        close(slave)
        guard rc == 0 else { close(master); throw DictationError(message: "Couldn\u{2019}t start dictation. You can try again.") }

        pid = child
        try? String(child).write(toFile: Self.pidFile, atomically: true, encoding: .utf8)
        fd = master
        cwd = wanted
        screen = VTScreen(rows: screen.rows, cols: screen.cols)
        let src = DispatchSource.makeReadSource(fileDescriptor: master, queue: q)
        src.setEventHandler { [weak self] in self?.readAvailable() }
        src.setCancelHandler { close(master) }
        src.resume()
        reader = src
    }

    private func readAvailable() {
        var buf = [UInt8](repeating: 0, count: 65536)
        let n = read(fd, &buf, buf.count)
        guard n > 0 else { stopLocked(); return }
        let chunk = Array(buf[0..<n])
        for reply in screen.feed(chunk) { write(reply) }
    }

    private func stopLocked() {
        holdTimer?.cancel()
        holdTimer = nil
        if pid > 0 { kill(pid, SIGTERM); let p = pid; q.asyncAfter(deadline: .now() + 2) { kill(p, SIGKILL); var s: Int32 = 0; waitpid(p, &s, WNOHANG) } }
        pid = 0
        reader?.cancel()
        reader = nil
        fd = -1
    }

    static func claudeBinary() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var c = ["/opt/homebrew/bin/claude", "/usr/local/bin/claude", home + "/.local/bin/claude", home + "/.claude/local/claude"]
        c += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/claude" }
        return c.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

/// The CLI's voice mode as a SpeechEngine: it records the microphone itself.
final class ClaudeVoiceEngine: SpeechEngine, @unchecked Sendable {
    let cwd: String
    private var poll: Task<Void, Never>?
    private var last = ""
    private var onText: (@Sendable (String, Bool) -> Void)?
    init(cwd: String) { self.cwd = cwd }

    func start(onText: @escaping @Sendable (String, Bool) -> Void) async throws {
        let bridge = ClaudeVoiceBridge.shared
        try await bridge.ensureReady(cwd: cwd)
        bridge.clearPrompt()
        try await Task.sleep(for: .milliseconds(80))
        self.onText = onText
        last = ""
        bridge.beginHold()
        poll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(60))
                guard let self else { return }
                let t = Self.heard(bridge.promptText())
                if t != self.last { self.last = t; onText(t, false) }
            }
        }
    }

    /// Release Space, then wait until the CLI has put the final text in and it stops changing.
    func finish() async {
        let bridge = ClaudeVoiceBridge.shared
        bridge.endHold()
        poll?.cancel()
        var text = last
        var stableSince = Date()
        let end = Date().addingTimeInterval(6)
        while Date() < end {
            try? await Task.sleep(for: .milliseconds(80))
            let t = Self.heard(bridge.promptText())
            if t != text { text = t; stableSince = Date(); onText?(t, false) }
            if Date().timeIntervalSince(stableSince) > 0.9 { break }
        }
        onText?(text, true)
        bridge.clearPrompt()
    }

    func cancel() {
        poll?.cancel()
        ClaudeVoiceBridge.shared.endHold()
        ClaudeVoiceBridge.shared.clearPrompt()
    }

    /// The prompt line without the Spaces that the hold itself typed during the CLI's warm-up.
    static func heard(_ prompt: String?) -> String {
        (prompt ?? "").trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - A small VT screen

/// Enough of a VT100/xterm screen to read Claude Code's prompt: cursor moves, erases, scrolling,
/// SGR and OSC skipped, and answers to the terminal queries Ink waits for (DA1, XTVERSION, the
/// kitty keyboard query, cursor position).
struct VTScreen {
    let rows: Int
    let cols: Int
    private var grid: [[Character]]
    /// Cells drawn faint (SGR 2): the prompt's placeholder, never typed or heard text.
    private var faint: [[Bool]]
    private var isFaint = false
    private var r = 0, c = 0
    private var saved = (0, 0)
    private var pending: [UInt8] = []

    init(rows: Int, cols: Int) {
        self.rows = rows
        self.cols = cols
        grid = Array(repeating: Array(repeating: " ", count: cols), count: rows)
        faint = Array(repeating: Array(repeating: false, count: cols), count: rows)
    }

    func text() -> String { grid.map { String($0) }.joined(separator: "\n") }

    /// The input line(s): from the row that starts with the prompt mark to the rule under it,
    /// without faint cells (the placeholder).
    func promptText() -> String? {
        func isMark(_ y: Int) -> Bool { grid[y][0] == "\u{276F}" || grid[y][0] == ">" }
        guard let start = (0..<rows).last(where: { isMark($0) && (grid[$0][1] == " " || grid[$0][1] == "\u{A0}") }) else { return nil }
        guard ((start + 1)..<rows).contains(where: { grid[$0][0] == "\u{2500}" }) else { return nil }
        var parts: [String] = []
        var y = start
        while y < rows, y == start || grid[y][0] != "\u{2500}" {
            var line = ""
            for x in 2..<cols where !faint[y][x] { line.append(grid[y][x]) }
            parts.append(line.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression))
            y += 1
        }
        return parts.joined(separator: "\n").replacingOccurrences(of: "\u{A0}", with: " ").trimmingCharacters(in: .newlines)
    }

    /// Feeds output; returns replies to send back.
    mutating func feed(_ bytes: [UInt8]) -> [String] {
        let data = pending + bytes
        pending = []
        var replies: [String] = []
        // Keep an incomplete UTF-8 sequence at the end for the next read.
        var end = data.count
        var k = data.count - 1
        while k >= 0, k >= data.count - 4 {
            let byte = data[k]
            if byte & 0xC0 == 0x80 { k -= 1; continue }
            let need = byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC0 ? 2 : 1
            if data.count - k < need { end = k; pending = Array(data[k...]) }
            break
        }
        let s = Array(String(decoding: data[0..<end], as: UTF8.self))
        var i = 0
        while i < s.count {
            let ch = s[i]
            if ch == "\u{1B}" {
                guard i + 1 < s.count else { pending = Array(String(s[i...]).utf8) + pending; break }
                let n = s[i + 1]
                if n == "[" {
                    var j = i + 2
                    while j < s.count, !(s[j].isLetter || s[j] == "@" || s[j] == "`" || s[j] == "~") { j += 1 }
                    guard j < s.count else { pending = Array(String(s[i...]).utf8) + pending; break }
                    let body = String(s[(i + 2)..<j])
                    csi(body, s[j], &replies)
                    i = j + 1
                    continue
                } else if n == "]" || n == "P" || n == "_" || n == "^" {
                    var j = i + 2
                    while j < s.count, s[j] != "\u{07}", !(s[j] == "\u{1B}" && j + 1 < s.count && s[j + 1] == "\\") { j += 1 }
                    guard j < s.count else { pending = Array(String(s[i...]).utf8) + pending; break }
                    i = s[j] == "\u{07}" ? j + 1 : j + 2
                    continue
                } else if n == "7" { saved = (r, c); i += 2; continue }
                else if n == "8" { (r, c) = saved; i += 2; continue }
                else if n == "(" || n == ")" { i += 3; continue }
                else { i += 2; continue }
            }
            switch ch {
            case "\r": c = 0
            case "\n", "\r\n": lineFeed(); if ch == "\r\n" { c = 0 }
            case "\u{08}": c = max(0, c - 1)
            case "\t": c = min(cols - 1, (c / 8 + 1) * 8)
            default:
                if let a = ch.unicodeScalars.first?.value, a < 32 { break }
                if c >= cols { c = 0; lineFeed() }
                grid[r][c] = ch
                faint[r][c] = isFaint
                c += 1
            }
            i += 1
        }
        return replies
    }

    private mutating func lineFeed() {
        if r == rows - 1 {
            grid.removeFirst()
            grid.append(Array(repeating: " ", count: cols))
            faint.removeFirst()
            faint.append(Array(repeating: false, count: cols))
        } else { r += 1 }
    }

    private mutating func csi(_ body: String, _ f: Character, _ replies: inout [String]) {
        let priv = body.first.map { "?>=<".contains($0) } ?? false
        let nums = (priv ? String(body.dropFirst()) : body).split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
        let n = max(1, nums.first ?? 1)
        if priv {
            if body == ">0" || body == ">", f == "q" { replies.append("\u{1B}P>|xterm(388)\u{1B}\\") }
            if body == "?", f == "u" { replies.append("\u{1B}[?0u") }
            return
        }
        switch f {
        case "A": r = max(0, r - n)
        case "B": r = min(rows - 1, r + n)
        case "C": c = min(cols - 1, c + n)
        case "D": c = max(0, c - n)
        case "E": r = min(rows - 1, r + n); c = 0
        case "F": r = max(0, r - n); c = 0
        case "G", "`": c = min(cols - 1, n - 1)
        case "d": r = min(rows - 1, n - 1)
        case "H", "f":
            r = min(rows - 1, max(0, (nums.first ?? 1) - 1))
            c = min(cols - 1, max(0, (nums.count > 1 ? nums[1] : 1) - 1))
        case "K":
            let m = nums.first ?? 0
            let cc = min(c, cols)
            if m == 0 { for k in cc..<cols { grid[r][k] = " " } }
            else if m == 1 { for k in 0..<min(cc + 1, cols) { grid[r][k] = " " } }
            else { grid[r] = Array(repeating: " ", count: cols) }
        case "J":
            let m = nums.first ?? 0
            if m == 0 {
                for k in min(c, cols)..<cols { grid[r][k] = " " }
                for y in (r + 1)..<rows { grid[y] = Array(repeating: " ", count: cols) }
            } else if m == 1 {
                for y in 0..<r { grid[y] = Array(repeating: " ", count: cols) }
            } else {
                grid = Array(repeating: Array(repeating: " ", count: cols), count: rows)
            }
        case "m":
            var k = 0
            let ps = nums.isEmpty ? [0] : nums
            while k < ps.count {
                switch ps[k] {
                case 0, 22: isFaint = false
                case 2: isFaint = true
                case 38, 48, 58: k += (k + 1 < ps.count && ps[k + 1] == 5) ? 2 : 4
                default: break
                }
                k += 1
            }
        case "c": replies.append("\u{1B}[?62;22c")
        case "n": if nums.first == 6 { replies.append("\u{1B}[\(r + 1);\(c + 1)R") }
        case "s": saved = (r, c)
        case "u": (r, c) = saved
        default: break
        }
    }
}
