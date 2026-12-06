import Darwin
import Foundation

enum DaemonEventPayload: Sendable {
    case sessionBound(clientTabId: String, sessionId: String, projectId: String, cwd: String)
    case sessionStatus(sessionId: String, status: SessionRuntimeStatus, pid: UInt32?, model: String?, permissionMode: String?)
    case streamDelta(sessionId: String, parentToolUseId: String?, deltaKind: String, blockIndex: Int, text: String)
    case contentBlockStart(sessionId: String, parentToolUseId: String?, blockIndex: Int, blockType: String, toolId: String?, toolName: String?)
    case messageComplete(sessionId: String, message: TranscriptMessage)
    case permissionRequest(sessionId: String, request: PendingPermission)
    case permissionResolved(sessionId: String, requestId: String)
    case turnComplete(sessionId: String, isError: Bool, durationMs: UInt64?, totalCostUsd: Double?, resultText: String?)
    case subagentUpdate(sessionId: String, subtype: String, summary: String, payload: JSONValue)
    case sessionError(sessionId: String, message: String)
    case metadataUpdated(info: DaemonInfo)
    case commandLifecycle(sessionId: String, commandUuid: String, state: String)
    case rateLimit(sessionId: String, info: JSONValue)
    case compactStatus(sessionId: String, compacting: Bool)
    case scheduledResumeUpdate(sessionId: String, status: String, schedule: ScheduledResume?, error: String?)
    case sessionHolder(sessionId: String, holder: SessionHolder?, queued: Int)
    case transcriptChanged(sessionId: String)
    case remoteControl(sessionId: String, info: RemoteControlInfo)
    /// Another session changed this one's settings (ccd_session_mgmt set_session_*).
    case sessionSettings(sessionId: String, model: String?, effort: String?, permissionMode: String?, fastMode: Bool?)
    /// clauded titled a new session after its first turn (Claude.app's auto title).
    case sessionTitle(sessionId: String, title: String)
    /// Terminal panel: a tab's new output, or the session's tab list (JSON) and a tab to bring up.
    case terminal(sessionId: String, tabId: String?, data: String?, tabsJSON: String?, show: String?)
    /// A session moved folders (change_directory), or could not.
    case sessionMoved(sessionId: String, cwd: String, projectId: String, error: String?)
    /// A host tool only the app answers (panes, folder picker, computer use).
    case hostToolCall(callId: String, sessionId: String?, server: String, tool: String, argsJSON: String, timeoutSecs: Int)
}

final class DaemonClient: @unchecked Sendable {
    let socketPath: String
    private let ioQueue = DispatchQueue(label: "claudenative.daemon.io", qos: .userInitiated)
    private let stateLock = NSLock()
    private var fd: Int32 = -1
    private var pending: [String: CheckedContinuation<Data, Error>] = [:]
    private var readSource: DispatchSourceRead?
    private var readBuffer = Data()
    private var scanned = 0
    private var isStopped = false

    var onEvent: (@Sendable (DaemonEventPayload) -> Void)?
    var onConnectionChanged: (@Sendable (Bool) -> Void)?

    init(socketPath: String? = nil) {
        // Prevent SIGPIPE from ever killing the app when clauded restarts mid-write
        Darwin.signal(SIGPIPE, SIG_IGN)
        // CLAUDE_NATIVE_SOCKET (or CLAUDE_NATIVE_TEST_SOCKET) lets a test copy talk to its own
        // daemon instead of the owner's.
        let env = ProcessInfo.processInfo.environment
        if let custom = socketPath ?? env["CLAUDE_NATIVE_SOCKET"] ?? env["CLAUDE_NATIVE_TEST_SOCKET"] {
            self.socketPath = custom
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            self.socketPath = "\(home)/.claude-native/clauded.sock"
        }
    }

    /// `notify: false` is for the start-up caller, which runs the first refresh itself.
    func connectOrLaunchDaemon(notify: Bool = true) async throws {
        await retireStaleDaemon()
        if tryConnectSync() {
            if notify { onConnectionChanged?(true) }
            return
        }
        launchDetachedDaemonIfPresent()
        for _ in 0..<40 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if tryConnectSync() {
                if notify { onConnectionChanged?(true) }
                return
            }
        }
        throw NSError(
            domain: "DaemonClient",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Could not connect to clauded at \(socketPath)"]
        )
    }

    /// A daemon keeps running across app updates, so an updated app used to talk to the daemon
    /// of an older build (2026-12-03: the owner's daemon still ran from a deleted
    /// dist/ClaudeNative.app while the new app expected new control fields). Before connecting,
    /// the daemon behind the socket is asked who it is (peer pid, its executable, its start time);
    /// when its binary is gone, was replaced since it started, or is older than this app's bundled
    /// one, and it has no child processes (no live CLI turn to cut), it is stopped and a fresh one
    /// is launched below. A daemon with live children is kept and checked again on the next start.
    private func retireStaleDaemon() async {
        guard let pid = peerPID() else { return }
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { return }
        let started = Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec))
        // proc_pidpath fails with ENOENT once the executable was deleted (measured 2026-12-03 on
        // the owner's daemon from a removed dist/ClaudeNative.app): that is the stalest case, not
        // a reason to give up. Any other failure (not ours, gone) leaves the daemon alone.
        var buf = [CChar](repeating: 0, count: 4096)
        let pathLen = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard pathLen > 0 || errno == ENOENT else { return }
        let exe = pathLen > 0 ? String(cString: buf) : ""
        let fm = FileManager.default
        func mtime(_ path: String) -> Date? { (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date }
        let bundled = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("clauded").path
        let exeTime = exe.isEmpty ? nil : mtime(exe)
        var reason: String?
        if exeTime == nil { reason = "its binary is gone" }
        else if let t = exeTime, t > started.addingTimeInterval(1) { reason = "its binary changed since it started" }
        else if let b = bundled, b != exe, let bt = mtime(b), let t = exeTime, bt > t { reason = "the bundled daemon is newer" }
        guard let why = reason else { return }
        var kids = [pid_t](repeating: 0, count: 64)
        let n = proc_listchildpids(pid, &kids, Int32(kids.count * MemoryLayout<pid_t>.size))
        guard n == 0 else {
            NSLog("clauded %d is stale (%@) but has live children; keeping it", pid, why)
            return
        }
        NSLog("clauded %d is stale (%@); restarting it", pid, why)
        kill(pid, SIGTERM)
        for _ in 0..<30 where kill(pid, 0) == 0 { try? await Task.sleep(nanoseconds: 100_000_000) }
        if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        try? fm.removeItem(atPath: socketPath)
    }

    /// Pid of the process listening on the socket, without keeping the connection.
    private func peerPID() -> pid_t? {
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        defer { Darwin.close(sock) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = socketPath.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in bytes.withUnsafeBytes { raw.copyBytes(from: $0) } }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else { return nil }
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(sock, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) == 0, pid > 0 else { return nil }
        return pid
    }

    private func launchDetachedDaemonIfPresent() {
        let bundledPath: String? = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("clauded")
            .path(percentEncoded: false)
        let devPath: String = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Projects/claude-native/daemon/target/release/clauded")
            .path(percentEncoded: false)
        let candidates: [String] = [
            bundledPath,
            devPath,
            "/usr/local/bin/clauded",
            "/opt/homebrew/bin/clauded"
        ].compactMap { $0 }

        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return
        }

        // Launch detached so clauded stays alive even if ClaudeNative.app quits
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
        proc.arguments = [bin, "--socket", socketPath]
        proc.standardInput = FileHandle.nullDevice
        // The log lives next to the socket, so a test daemon never writes into the owner's
        // ~/.claude-native/clauded.log; it is appended to, never truncated, so an app restart
        // keeps the daemon history.
        let logDir = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logPath = logDir.appendingPathComponent("clauded.log").path
        if !FileManager.default.fileExists(atPath: logPath) {
            FileManager.default.createFile(atPath: logPath, contents: nil)
        }
        if let fh = FileHandle(forWritingAtPath: logPath) {
            fh.seekToEndOfFile()
            proc.standardOutput = fh
            proc.standardError = fh
        }
        try? proc.run()
    }

    private func tryConnectSync() -> Bool {
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            Darwin.close(sock)
            return false
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            pathBytes.withUnsafeBytes { src in
                raw.copyBytes(from: src)
            }
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(sock, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if res != 0 {
            Darwin.close(sock)
            return false
        }

        // Prevent SIGPIPE on socket writes & set non-blocking for DispatchSource reading
        var noSigPipe: Int32 = 1
        Darwin.setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)

        // Cancel any previous DispatchSource first so its cancelHandler is the SOLE owner closing its FD (prevents double-close)
        stateLock.lock()
        let prevSource = readSource
        readSource = nil
        fd = sock
        readBuffer.removeAll(keepingCapacity: true)
        scanned = 0
        stateLock.unlock()
        prevSource?.cancel()

        startReader(sock: sock)
        return true
    }

    private func startReader(sock: Int32) {
        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.drainSocket(sock: sock)
        }
        source.setCancelHandler {
            Darwin.close(sock)
        }
        stateLock.lock()
        let old = readSource
        readSource = source
        stateLock.unlock()
        old?.cancel()
        source.resume()
    }

    private func drainSocket(sock: Int32) {
        var chunk = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            let n = Darwin.read(sock, &chunk, chunk.count)
            if n > 0 {
                readBuffer.append(chunk, count: n)
                processLines()
            } else if n == 0 {
                handleDisconnect()
                return
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                }
                handleDisconnect()
                return
            }
        }
    }

    /// Splits complete lines off the buffer. Only bytes not yet scanned are searched (`scanned`),
    /// so a multi-megabyte answer that arrives in many chunks is scanned once, not once per chunk;
    /// the consumed prefix is dropped once per drain, not once per line.
    private func processLines() {
        var start = 0
        var from = max(scanned, 0)
        while true {
            let nl: Int? = readBuffer.withUnsafeBytes { raw -> Int? in
                guard from < raw.count, let base = raw.baseAddress else { return nil }
                guard let hit = memchr(base + from, 0x0A, raw.count - from) else { return nil }
                return base.distance(to: UnsafeRawPointer(hit))
            }
            guard let end = nl else { break }
            if end > start { handleLine(readBuffer[readBuffer.startIndex + start ..< readBuffer.startIndex + end]) }
            start = end + 1
            from = start
        }
        if start > 0 { readBuffer.removeSubrange(readBuffer.startIndex ..< readBuffer.startIndex + start) }
        scanned = readBuffer.count
    }

    private func isConnectedOrStopped() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isStopped || fd >= 0
    }

    private func handleDisconnect() {
        stateLock.lock()
        let src = readSource
        readSource = nil
        fd = -1
        let failed = pending
        pending.removeAll()
        let stopped = isStopped
        stateLock.unlock()

        src?.cancel()
        let err = NSError(
            domain: "DaemonClient",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Disconnected from clauded"]
        )
        for (_, cont) in failed {
            cont.resume(throwing: err)
        }
        onConnectionChanged?(false)

        if !stopped {
            Task.detached { [weak self] in
                let delays: [UInt64] = [1, 2, 4, 5]
                var attempt = 0
                while let self {
                    if self.isConnectedOrStopped() { break }
                    let sec = delays[min(attempt, delays.count - 1)]
                    try? await Task.sleep(nanoseconds: sec * 1_000_000_000)
                    if (try? await self.connectOrLaunchDaemon()) != nil {
                        break
                    }
                    attempt += 1
                }
            }
        }
    }

    func disconnect() {
        stateLock.lock()
        isStopped = true
        let src = readSource
        readSource = nil
        fd = -1
        stateLock.unlock()
        src?.cancel()
    }

    func request<T: Decodable>(_ payload: [String: Any], as type: T.Type, timeoutSeconds: Double = 30.0) async throws -> T {
        // Test copy only (SearchMock.swift): inert unless the test switch is set.
        if SearchMock.active {
            if let mocked = try await SearchMock.intercept(self, payload, as: type) { return mocked }
            if let mocked = await SearchMock.fallback(self, payload, as: type) { return mocked }
        }
        return try await requestReal(payload, as: type, timeoutSeconds: timeoutSeconds)
    }

    func requestReal<T: Decodable>(_ payload: [String: Any], as type: T.Type, timeoutSeconds: Double = 30.0) async throws -> T {
        let reqId = UUID().uuidString
        let tStart = CFAbsoluteTimeGetCurrent()
        var obj = payload
        obj["id"] = reqId
        let data = try JSONSerialization.data(withJSONObject: obj)

        let respData: Data = try await withCheckedThrowingContinuation { cont in
            stateLock.lock()
            let currentFd = fd
            if currentFd < 0 {
                stateLock.unlock()
                cont.resume(throwing: NSError(
                    domain: "DaemonClient",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Not connected to clauded"]
                ))
                return
            }
            pending[reqId] = cont
            stateLock.unlock()

            // Guard against leaked continuations on stalled RPCs
            ioQueue.asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                self?.failPending(id: reqId, message: "Daemon request timed out")
            }

            ioQueue.async { [weak self] in
                var framed = data
                framed.append(0x0A)
                let ok = framed.withUnsafeBytes { raw -> Bool in
                    guard let base = raw.baseAddress else { return false }
                    var offset = 0
                    while offset < framed.count {
                        let written = Darwin.write(currentFd, base.advanced(by: offset), framed.count - offset)
                        if written > 0 {
                            offset += written
                        } else if errno == EAGAIN || errno == EWOULDBLOCK {
                            usleep(1000)
                        } else {
                            return false
                        }
                    }
                    return true
                }
                if !ok {
                    self?.failPending(id: reqId, message: "Socket write failed")
                }
            }
        }

        let tResp = CFAbsoluteTimeGetCurrent()
        let decoder = JSONDecoder()
        let out = try decoder.decode(T.self, from: respData)
        RPCStats.record(op: payload["op"] as? String ?? "?", bytes: respData.count, waitMs: (tResp - tStart) * 1000, decodeMs: (CFAbsoluteTimeGetCurrent() - tResp) * 1000)
        return out
    }

    private func failPending(id: String, message: String) {
        stateLock.lock()
        let cont = pending.removeValue(forKey: id)
        stateLock.unlock()
        cont?.resume(throwing: NSError(
            domain: "DaemonClient",
            code: 4,
            userInfo: [NSLocalizedDescriptionKey: message]
        ))
    }

    /// The daemon writes an answer as `{"kind":"response","id":"<id>","ok":true,"data":<payload>}`
    /// (protocol.rs ServerMessage, field order fixed by the struct). Reading the id and cutting
    /// the payload out of those bytes spares parsing and re-serialising the whole answer; any
    /// line that does not have exactly this shape takes the general path below.
    private static let responsePrefix = Array(#"{"kind":"response","id":""#.utf8)
    private static let okData = Array(#"","ok":true,"data":"#.utf8)

    private func fastResponse(_ line: Data) -> (id: String, payload: Data)? {
        let pre = Self.responsePrefix, mid = Self.okData
        guard line.count > pre.count + mid.count + 2 else { return nil }
        return line.withUnsafeBytes { raw -> (String, Data)? in
            let b = raw.bindMemory(to: UInt8.self)
            guard memcmp(b.baseAddress!, pre, pre.count) == 0 else { return nil }
            var i = pre.count
            while i < b.count, b[i] != 0x22 { if b[i] == 0x5C { return nil }; i += 1 }
            guard i + mid.count < b.count, memcmp(b.baseAddress! + i, mid, mid.count) == 0, b[b.count - 1] == 0x7D else { return nil }
            let id = String(decoding: UnsafeBufferPointer(rebasing: b[pre.count..<i]), as: UTF8.self)
            let from = i + mid.count
            return (id, Data(bytes: b.baseAddress! + from, count: b.count - 1 - from))
        }
    }

    private func handleLine(_ data: Data) {
        if let fast = fastResponse(data) {
            stateLock.lock()
            let cont = pending.removeValue(forKey: fast.id)
            stateLock.unlock()
            cont?.resume(returning: fast.payload)
            return
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = root["kind"] as? String else {
            return
        }

        if kind == "response" {
            let id = root["id"] as? String ?? ""
            let ok = root["ok"] as? Bool ?? false
            stateLock.lock()
            let cont = pending.removeValue(forKey: id)
            stateLock.unlock()
            guard let cont else { return }

            if ok {
                let payloadObj = root["data"] ?? [:]
                // `.fragmentsAllowed`: a control answer may be null, a string or a number (for
                // example mcp_reconnect answers `null`); without it NSJSONSerialization raises an
                // Objective-C exception, which `try?` cannot catch, and the app aborts.
                if let payloadData = try? JSONSerialization.data(withJSONObject: payloadObj, options: .fragmentsAllowed) {
                    cont.resume(returning: payloadData)
                } else {
                    cont.resume(returning: Data("{}".utf8))
                }
            } else {
                let msg = root["error"] as? String ?? "Unknown daemon error"
                cont.resume(throwing: NSError(
                    domain: "DaemonClient",
                    code: 5,
                    userInfo: [NSLocalizedDescriptionKey: msg]
                ))
            }
            return
        }

        if kind == "event", let ev = root["event"] as? [String: Any] {
            if let parsed = parseEvent(ev) {
                onEvent?(parsed)
            }
        }
    }

    private func parseEvent(_ ev: [String: Any]) -> DaemonEventPayload? {
        guard let typ = ev["type"] as? String else { return nil }
        let decoder = JSONDecoder()
        switch typ {
        case "session_bound":
            return .sessionBound(
                clientTabId: ev["client_tab_id"] as? String ?? "",
                sessionId: ev["session_id"] as? String ?? "",
                projectId: ev["project_id"] as? String ?? "",
                cwd: ev["cwd"] as? String ?? ""
            )
        case "compact_status":
            return .compactStatus(sessionId: ev["session_id"] as? String ?? "", compacting: ev["compacting"] as? Bool ?? false)
        case "session_status":
            let sid = ev["session_id"] as? String ?? ""
            let rawSt = ev["status"] as? String ?? "hibernated"
            let st = SessionRuntimeStatus(rawValue: rawSt) ?? .hibernated
            let pid = (ev["pid"] as? NSNumber)?.uint32Value
            return .sessionStatus(
                sessionId: sid,
                status: st,
                pid: pid,
                model: ev["model"] as? String,
                permissionMode: ev["permission_mode"] as? String
            )
        case "stream_delta":
            return .streamDelta(
                sessionId: ev["session_id"] as? String ?? "",
                parentToolUseId: ev["parent_tool_use_id"] as? String,
                deltaKind: ev["delta_kind"] as? String ?? "text",
                blockIndex: (ev["block_index"] as? NSNumber)?.intValue ?? 0,
                text: ev["text"] as? String ?? ""
            )
        case "content_block_start":
            return .contentBlockStart(
                sessionId: ev["session_id"] as? String ?? "",
                parentToolUseId: ev["parent_tool_use_id"] as? String,
                blockIndex: (ev["block_index"] as? NSNumber)?.intValue ?? 0,
                blockType: ev["block_type"] as? String ?? "text",
                toolId: ev["tool_id"] as? String,
                toolName: ev["tool_name"] as? String
            )
        case "message_complete":
            let sid = ev["session_id"] as? String ?? ""
            if let msgObj = ev["message"],
               let msgData = try? JSONSerialization.data(withJSONObject: msgObj),
               let msg = try? decoder.decode(TranscriptMessage.self, from: msgData) {
                return .messageComplete(sessionId: sid, message: msg)
            }
            return nil
        case "permission_request":
            let sid = ev["session_id"] as? String ?? ""
            if let reqObj = ev["request"],
               let reqData = try? JSONSerialization.data(withJSONObject: reqObj),
               let req = try? decoder.decode(PendingPermission.self, from: reqData) {
                return .permissionRequest(sessionId: sid, request: req)
            }
            return nil
        case "permission_resolved":
            return .permissionResolved(
                sessionId: ev["session_id"] as? String ?? "",
                requestId: ev["request_id"] as? String ?? ""
            )
        case "turn_complete":
            return .turnComplete(
                sessionId: ev["session_id"] as? String ?? "",
                isError: ev["is_error"] as? Bool ?? false,
                durationMs: (ev["duration_ms"] as? NSNumber)?.uint64Value,
                totalCostUsd: (ev["total_cost_usd"] as? NSNumber)?.doubleValue,
                resultText: ev["result_text"] as? String
            )
        case "subagent_update":
            let sid = ev["session_id"] as? String ?? ""
            let sub = ev["subtype"] as? String ?? ""
            let payload = ev["payload"] as? [String: Any]
            let summary = (payload?["description"] as? String)
                ?? (payload?["summary"] as? String)
                ?? (payload?["status"] as? String)
                ?? sub
            let full = (ev["payload"]).flatMap { try? JSONSerialization.data(withJSONObject: $0) }
                .flatMap { try? decoder.decode(JSONValue.self, from: $0) } ?? .null
            return .subagentUpdate(sessionId: sid, subtype: sub, summary: summary, payload: full)
        case "session_error":
            return .sessionError(
                sessionId: ev["session_id"] as? String ?? "",
                message: ev["message"] as? String ?? "Error"
            )
        case "metadata_updated":
            if let infoObj = ev["info"],
               let infoData = try? JSONSerialization.data(withJSONObject: infoObj),
               let info = try? decoder.decode(DaemonInfo.self, from: infoData) {
                return .metadataUpdated(info: info)
            }
            return nil
        case "command_lifecycle":
            return .commandLifecycle(
                sessionId: ev["session_id"] as? String ?? "",
                commandUuid: ev["command_uuid"] as? String ?? "",
                state: ev["state"] as? String ?? ""
            )
        case "rate_limit":
            if let infoObj = ev["info"],
               let infoData = try? JSONSerialization.data(withJSONObject: infoObj),
               let info = try? decoder.decode(JSONValue.self, from: infoData) {
                return .rateLimit(sessionId: ev["session_id"] as? String ?? "", info: info)
            }
            return nil
        case "session_holder":
            let holder = ev["holder"].flatMap { try? JSONSerialization.data(withJSONObject: $0) }
                .flatMap { try? decoder.decode(SessionHolder.self, from: $0) }
            return .sessionHolder(sessionId: ev["session_id"] as? String ?? "", holder: holder,
                                  queued: (ev["queued"] as? NSNumber)?.intValue ?? 0)
        case "transcript_changed":
            return .transcriptChanged(sessionId: ev["session_id"] as? String ?? "")
        case "remote_control":
            guard let info = ev["info"].flatMap({ try? JSONSerialization.data(withJSONObject: $0) })
                .flatMap({ try? decoder.decode(RemoteControlInfo.self, from: $0) }) else { return nil }
            return .remoteControl(sessionId: ev["session_id"] as? String ?? "", info: info)
        case "terminal":
            var tabsJSON: String? = nil
            if let t = ev["tabs"], let d = try? JSONSerialization.data(withJSONObject: t) { tabsJSON = String(data: d, encoding: .utf8) }
            return .terminal(sessionId: ev["session_id"] as? String ?? "", tabId: ev["tab_id"] as? String, data: ev["data"] as? String,
                             tabsJSON: tabsJSON, show: ev["show"] as? String)
        case "session_moved":
            return .sessionMoved(sessionId: ev["session_id"] as? String ?? "", cwd: ev["cwd"] as? String ?? "",
                                 projectId: ev["project_id"] as? String ?? "", error: ev["error"] as? String)
        case "host_tool_call":
            let args = ev["args"].flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) }.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return .hostToolCall(callId: ev["call_id"] as? String ?? "", sessionId: ev["session_id"] as? String,
                                 server: ev["server"] as? String ?? "", tool: ev["tool"] as? String ?? "", argsJSON: args,
                                 timeoutSecs: ev["timeout_secs"] as? Int ?? 60)
        case "session_title":
            return .sessionTitle(sessionId: ev["session_id"] as? String ?? "", title: ev["title"] as? String ?? "")
        case "session_settings":
            let st = ev["settings"] as? [String: Any] ?? [:]
            return .sessionSettings(sessionId: ev["session_id"] as? String ?? "", model: st["model"] as? String, effort: st["effort"] as? String,
                                    permissionMode: st["permission_mode"] as? String, fastMode: st["fast_mode"] as? Bool)
        case "scheduled_resume_update":
            let sid = ev["session_id"] as? String ?? ""
            let status = ev["status"] as? String ?? ""
            let err = ev["error"] as? String
            var sched: ScheduledResume? = nil
            if let sObj = ev["schedule"],
               let sData = try? JSONSerialization.data(withJSONObject: sObj) {
                sched = try? decoder.decode(ScheduledResume.self, from: sData)
            }
            return .scheduledResumeUpdate(sessionId: sid, status: status, schedule: sched, error: err)
        default:
            return nil
        }
    }
}

/// Per-op RPC timing (wait = send to answer on the socket thread, decode = JSONDecoder on the
/// calling task), read by the test hook `perf rpc`. Cheap enough to stay on.
enum RPCStats {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var rows: [String: (n: Int, bytes: Int, wait: Double, decode: Double, maxDecode: Double)] = [:]
    static func record(op: String, bytes: Int, waitMs: Double, decodeMs: Double) {
        lock.lock(); defer { lock.unlock() }
        var r = rows[op] ?? (0, 0, 0, 0, 0)
        r.n += 1; r.bytes += bytes; r.wait += waitMs; r.decode += decodeMs; r.maxDecode = max(r.maxDecode, decodeMs)
        rows[op] = r
    }
    static func reset() { lock.lock(); rows = [:]; lock.unlock() }
    static var report: String {
        lock.lock(); defer { lock.unlock() }
        return rows.sorted { $0.value.decode > $1.value.decode }.map {
            String(format: "%@ n=%d avgKB=%d wait=%.1f decode=%.1f (max %.1f) ms", $0.key, $0.value.n, $0.value.bytes / $0.value.n / 1024, $0.value.wait / Double($0.value.n), $0.value.decode / Double($0.value.n), $0.value.maxDecode)
        }.joined(separator: " | ")
    }
}
