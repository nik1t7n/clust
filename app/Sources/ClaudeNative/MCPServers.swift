import AppKit
import Foundation
import Network

// MCP servers of a session: model and actions behind Claude.app's "MCP servers" dialog.
// Why this shape and where each rule comes from: docs/re/10-mcp.md.
//
// Secrets: `mcp_status` carries each server's config (URL, headers, env). Only the fields the
// dialog shows are copied out of the answer (name, status, scope, transport, tool count, error);
// the raw answer is dropped right after parsing, so nothing sensitive reaches state, logs or
// snapshots. The tool list (name, description, read-only hint) comes from the same answer.

/// `status` of one server, as the CLI reports it.
enum MCPStatus: Equatable, Sendable {
    case connected, pending, failed, needsAuth, disabled
    case other(String)

    init(_ raw: String) {
        switch raw {
        case "connected": self = .connected
        case "pending": self = .pending
        case "failed": self = .failed
        case "needs-auth": self = .needsAuth
        case "disabled": self = .disabled
        default: self = .other(raw)
        }
    }

    var needsAttention: Bool { self == .failed || self == .needsAuth }
}

/// Where a server is configured (`scope` in the CLI answer). Claude.app maps the CLI scopes to
/// the badges Project, User, Local, Managed, Agent (`S` map in the renderer's c9081d688).
enum MCPSource: String, Sendable {
    case project, user, local, managed, agent

    init?(scope: String?) {
        switch scope {
        case "project": self = .project
        case "user": self = .user
        case "local", "flag": self = .local
        case "enterprise", "managed": self = .managed
        case "agent": self = .agent
        default: return nil
        }
    }

    var badge: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}

/// One tool a server exposes, from `tools[]` of the `mcp_status` answer. Claude.app lists tools per
/// connector with a "Read-only" or "Write/delete" tag from the tool annotations (renderer chunk
/// caa47d26c); write tools sort first. How the tag is derived here: see `init`.
struct MCPTool: Identifiable, Equatable, Sendable {
    enum Access: Int, Sendable { case write = 0, readOnly = 1, unknown = 2 }
    let name: String
    let description: String?
    let access: Access
    var id: String { name }

    init?(_ json: JSONValue) {
        guard let name = json["name"]?.stringValue, !name.isEmpty else { return nil }
        self.name = name
        description = json["description"]?.stringValue.flatMap { $0.isEmpty ? nil : String($0.prefix(400)) }
        // Claude.app tags any tool that has an annotations object but no read-only hint as write. This
        // CLI answers `annotations: {}` for a tool that sets none and keeps only the keys `readOnly`,
        // `destructive`, `openWorld` (measured: the MCP `*Hint` names are shortened, a false hint is
        // dropped), so tagging every tool with an object would tag all of them. A tag needs a real
        // hint: read-only true, or destructive true / read-only hint false. Both spellings are read.
        let ann = json["annotations"]
        func flag(_ keys: String...) -> Bool? { keys.lazy.compactMap { ann?[$0]?.asBool }.first }
        if flag("readOnly", "readOnlyHint") == true { access = .readOnly }
        else if flag("destructive", "destructiveHint") == true || flag("readOnlyHint") == false { access = .write }
        else { access = .unknown }
    }

    /// Write tools first, then read-only, then untagged; by name inside each.
    static func ordered(_ tools: [MCPTool]) -> [MCPTool] {
        tools.sorted { ($0.access.rawValue, $0.name.lowercased()) < ($1.access.rawValue, $1.name.lowercased()) }
    }
}

struct MCPServer: Identifiable, Equatable, Sendable {
    let name: String
    let status: MCPStatus
    let source: MCPSource?
    /// `stdio`, `http`, `sse`, `ws`, `claudeai-proxy`; nil when the CLI gave none.
    let transport: String?
    /// Tools the server exposes; nil when the CLI gave no list (disabled, still connecting).
    let tools: [MCPTool]?
    var toolCount: Int? { tools?.count }
    /// The CLI's error text with URL queries and user info removed.
    let error: String?
    var id: String { name }

    /// Transports the CLI can sign in to from here (`Nn.n`, `Nn.i` in Claude.app's main process).
    var signsInOverHTTP: Bool { transport == "http" || transport == "sse" }

    init(name: String, status: MCPStatus, source: MCPSource? = nil, transport: String? = nil,
         tools: [MCPTool]? = nil, error: String? = nil) {
        self.name = name; self.status = status; self.source = source
        self.transport = transport; self.tools = tools; self.error = error
    }

    /// Copies the displayable fields out of one `mcpServers[]` entry. Nothing else is kept.
    init?(_ json: JSONValue) {
        guard let name = json["name"]?.stringValue, !name.isEmpty else { return nil }
        self.name = name
        status = MCPStatus(json["status"]?.stringValue ?? "")
        source = MCPSource(scope: json["scope"]?.stringValue)
        transport = json["config"]?["type"]?.stringValue
            ?? (json["config"]?["command"] != nil ? "stdio" : nil)
        if case .array(let list)? = json["tools"] { tools = list.compactMap(MCPTool.init) } else { tools = nil }
        error = json["error"]?.stringValue.map(MCPServer.redact)
    }

    /// Keeps the part of every URL that names the host and drops credentials, path and query.
    /// A structural rule for any URL, not a list of known secrets.
    static func redact(_ text: String) -> String {
        guard text.contains("://") else { return String(text.prefix(400)) }
        var out = ""
        for token in text.split(separator: " ", omittingEmptySubsequences: false) {
            if let u = URL(string: String(token)), let host = u.host, let scheme = u.scheme {
                out += "\(scheme)://\(host)" + (u.port.map { ":\($0)" } ?? "")
            } else {
                out += token
            }
            out += " "
        }
        return String(out.trimmingCharacters(in: .whitespaces).prefix(400))
    }
}

/// What the buttons of a server may do, from Claude.app's `actionsFor` (`h` in c9081d688) for a
/// server whose CLI runs on this computer.
enum MCPVerb: String, Sendable {
    case authenticate, reauthenticate, clearAuth, reconnect, turnOn

    static func actions(for s: MCPServer) -> [MCPVerb] {
        switch s.status {
        case .needsAuth: return [.reconnect] + (s.signsInOverHTTP || s.transport == nil ? [.authenticate] : [])
        case .failed: return [.reconnect] + (s.signsInOverHTTP ? [.authenticate] : [])
        case .connected:
            if s.transport == "stdio" { return [.reconnect] }
            return s.signsInOverHTTP ? [.reauthenticate, .clearAuth] : []
        case .disabled: return [.turnOn]
        default: return []
        }
    }

    var label: String {
        switch self {
        case .authenticate: return "Connect"
        case .reauthenticate: return "Re-authenticate"
        case .clearAuth: return "Clear authentication"
        case .reconnect: return "Reconnect"
        case .turnOn: return "Turn on"
        }
    }

    /// The button drawn as primary for a row in the given state (`cr` map in the renderer).
    static func primary(for s: MCPServer) -> MCPVerb? {
        switch s.status {
        case .needsAuth, .failed: return s.signsInOverHTTP || s.status == .needsAuth ? .authenticate : .reconnect
        case .disabled: return .turnOn
        default: return nil
        }
    }
}

/// What a server row is doing right now (Claude.app's `phases` and `busy`).
enum MCPPhase: Equatable, Sendable {
    case authorizing        // "Opening sign-in..."
    case awaitingCallback   // "Complete sign-in in your browser..."
    case reconnecting, clearing, turningOn
}

@MainActor
final class MCPSessionStore: ObservableObject {
    @Published private(set) var servers: [MCPServer] = []
    @Published private(set) var loaded = false
    @Published private(set) var loadFailed = false
    @Published private(set) var phases: [String: MCPPhase] = [:]
    /// One sentence per server for the last failed action (Claude.app's `failures`).
    @Published private(set) var failures: [String: String] = [:]

    private let state: AppState
    let sessionId: String?
    let cwd: String
    private var pollTask: Task<Void, Never>?
    private var signIn: MCPLoopback?

    init(state: AppState, sessionId: String?, cwd: String) {
        self.state = state; self.sessionId = sessionId; self.cwd = cwd
    }

    deinit { pollTask?.cancel() }

    // MARK: status

    /// `mcp_status`. A server that is still `pending` makes the store poll until it settles, as the
    /// dialog does while the CLI connects.
    func refresh() async {
        do {
            let answer = try await state.cli(.mcpStatus, session: sessionId, cwd: cwd, timeout: 20)
            guard case .array(let list)? = answer["mcpServers"] else { throw CLIError(message: "no mcpServers") }
            // A disabled server comes back without scope and config: keep what was known before.
            let known = Dictionary(servers.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
            servers = list.compactMap(MCPServer.init).map { s in
                guard s.source == nil, let old = known[s.name] else { return s }
                return MCPServer(name: s.name, status: s.status, source: old.source,
                                 transport: s.transport ?? old.transport, tools: s.tools, error: s.error)
            }
            loaded = true; loadFailed = false
        } catch {
            if !loaded { loadFailed = true }
        }
        schedulePollIfPending()
    }

    private func schedulePollIfPending() {
        pollTask?.cancel()
        guard servers.contains(where: { $0.status == .pending }) || phases.values.contains(.reconnecting) else { return }
        pollTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }

    func stop() { pollTask?.cancel(); signIn?.stop(); signIn = nil }

    // MARK: sorting (the order of Claude.app's table)

    /// Servers that need attention first, then connected, then the rest; by name inside each.
    var ordered: [MCPServer] {
        func rank(_ s: MCPServer) -> Int { s.status.needsAttention ? 0 : (s.status == .connected ? 1 : 2) }
        return servers.sorted { (rank($0), $0.name.lowercased()) < (rank($1), $1.name.lowercased()) }
    }

    // MARK: verbs

    func run(_ verb: MCPVerb, on server: MCPServer) {
        failures[server.name] = nil
        switch verb {
        case .reconnect: Task { await reconnect(server.name, phase: .reconnecting) }
        case .turnOn: Task { await turnOn(server.name) }
        case .clearAuth: Task { await clearAuth(server.name) }
        case .authenticate, .reauthenticate: Task { await authenticate(server.name) }
        }
    }

    private func set(_ name: String, _ phase: MCPPhase?) {
        phases[name] = phase
        schedulePollIfPending()
    }

    /// `mcp_reconnect`.
    @discardableResult
    func reconnect(_ name: String, phase: MCPPhase) async -> Bool {
        set(name, phase)
        defer { set(name, nil) }
        do {
            _ = try await state.cli(.mcpReconnect, session: sessionId, cwd: cwd, body: ["serverName": name], timeout: 75)
            await refresh()
            return servers.first { $0.name == name }?.status == .connected
        } catch {
            failures[name] = "Couldn\u{2019}t reconnect \(name): \(MCPServer.redact(error.localizedDescription))"
            await refresh()
            return false
        }
    }

    /// "Reload servers". Claude.app restarts the session's CLI so it re-reads claude_desktop_config.json,
    /// `.mcp.json` and the user config (main `McpConfigReload.reload`). Clust has no CLI restart, so it
    /// reconnects every server that is on (`mcp_reconnect`, all at once): stdio servers are spawned
    /// again and pick up a rebuilt binary or changed environment, http servers open a new connection,
    /// and the tool lists are read again. A changed `.mcp.json` still needs a new session.
    @Published private(set) var reloading = false

    func reloadAll() async {
        guard !reloading else { return }
        reloading = true
        defer { reloading = false }
        // A server that needs sign-in would only fail again; a test copy leaves the owner's own
        // (user and organisation) servers alone and reloads the ones its throw-away folder defines.
        let names = servers.filter {
            $0.status != .disabled && $0.status != .needsAuth
                && (!TestHooks.enabled || $0.source == .project || $0.source == .local)
        }.map(\.name)
        failures = [:]
        let running = names.map { n in Task { await self.reconnect(n, phase: .reconnecting) } }
        for t in running { _ = await t.value }
        await refresh()
    }

    /// `mcp_toggle` with `enabled: true`: the dialog's "Turn on" for a disabled server.
    func turnOn(_ name: String) async { await toggle(name, enabled: true) }

    /// `mcp_toggle`. Session-scoped in the CLI: nothing is written to the user's MCP config.
    func toggle(_ name: String, enabled: Bool) async {
        set(name, .turningOn)
        defer { set(name, nil) }
        do {
            _ = try await state.cli(.mcpToggle, session: sessionId, cwd: cwd,
                                    body: ["serverName": name, "enabled": enabled], timeout: 30)
        } catch {
            failures[name] = "Couldn\u{2019}t turn \(enabled ? "on" : "off") \(name): \(MCPServer.redact(error.localizedDescription))"
        }
        await refresh()
    }

    /// `mcp_clear_auth`: revokes and deletes the stored credentials of one server.
    func clearAuth(_ name: String) async {
        set(name, .clearing)
        defer { set(name, nil) }
        do {
            _ = try await state.cli(.mcpClearAuth, session: sessionId, cwd: cwd, body: ["serverName": name], timeout: 30)
        } catch {
            failures[name] = "Couldn\u{2019}t clear authentication for \(name): \(MCPServer.redact(error.localizedDescription))"
        }
        await refresh()
    }

    // MARK: sign-in (Claude.app's flow `j` in ce38f2fa6)

    /// `mcp_authenticate` -> open the returned https URL -> wait for the redirect on a loopback
    /// port -> `mcp_oauth_callback_url` -> `mcp_reconnect`.
    func authenticate(_ name: String) async {
        set(name, .authorizing)
        let listener = MCPLoopback()
        signIn?.stop(); signIn = listener
        defer { if signIn === listener { signIn = nil }; listener.stop(); set(name, nil) }
        guard let port = await listener.start() else {
            failures[name] = "Couldn\u{2019}t start sign-in for \(name): no free local port"
            return
        }
        let redirect = "http://localhost:\(port)/callback"
        let answer: JSONValue
        do {
            answer = try await state.cli(.mcpAuthenticate, session: sessionId, cwd: cwd,
                                         body: ["serverName": name, "redirectUri": redirect], timeout: 65)
        } catch {
            failures[name] = "Couldn\u{2019}t start sign-in for \(name): \(MCPServer.redact(error.localizedDescription))"
            return
        }
        if let err = answer["error"]?.stringValue, !err.isEmpty {
            failures[name] = "Couldn\u{2019}t start sign-in for \(name): \(MCPServer.redact(err))"
            return
        }
        guard let authUrl = answer["authUrl"]?.stringValue else {
            // The CLI finished by itself: reconnect to pick the new credentials up.
            await reconnect(name, phase: .reconnecting)
            return
        }
        // https only, as in Claude.app ("Refused to open sign-in URL ... must be https").
        guard let url = URL(string: authUrl), url.scheme == "https" else {
            failures[name] = "Refused to open sign-in URL for \(name): must be https"
            return
        }
        set(name, .awaitingCallback)
        NSWorkspace.shared.open(url)
        guard let callback = await listener.waitForCallback(timeout: 120) else {
            if phases[name] != nil, !Task.isCancelled {
                failures[name] = "Sign-in for \(name) timed out. Click Connect to try again."
            }
            return
        }
        await submitCallback(name, url: callback)
    }

    /// Cancel of the "awaiting callback" state.
    func cancelSignIn() { signIn?.stop() }

    /// `mcp_oauth_callback_url`, then the reconnect that makes the new credentials count.
    func submitCallback(_ name: String, url: String) async {
        set(name, .reconnecting)
        do {
            let r = try await state.cli(.mcpOauthCallbackUrl, session: sessionId, cwd: cwd,
                                        body: ["serverName": name, "callbackUrl": url], timeout: 75)
            if let err = r["error"]?.stringValue, !err.isEmpty { throw CLIError(message: err) }
        } catch {
            failures[name] = "Couldn\u{2019}t complete sign-in for \(name): \(MCPServer.redact(error.localizedDescription))"
            return
        }
        _ = await reconnect(name, phase: .reconnecting)
    }

    // MARK: commands with no button in Claude.app's dialog

    /// `mcp_read_resource`. Claude.app only reads `ui://` resources (MCP Apps views) and caps the
    /// reply; the same guard here (`JA` in the main process).
    func readResource(server: String, uri: String) async -> JSONValue? {
        guard uri.hasPrefix("ui://") else { return nil }
        return try? await state.cli(.mcpReadResource, session: sessionId, cwd: cwd,
                                    body: ["serverName": server, "uri": uri], timeout: 30)
    }

    /// `mcp_set_servers`: replaces the session's dynamic server set (the way Claude.app pushes
    /// desktop and connector servers into a live CLI).
    func setServers(_ servers: [String: [String: Any]]) async -> JSONValue? {
        let r = try? await state.cli(.mcpSetServers, session: sessionId, cwd: cwd, body: ["servers": servers], timeout: 30)
        await refresh()
        return r
    }

    /// `set_mcp_permission_mode_override`: one server's permission mode for this session.
    func setPermissionModeOverride(server: String, mode: String) async -> JSONValue? {
        try? await state.cli(.setMcpPermissionModeOverride, session: sessionId, cwd: cwd,
                             body: ["serverName": server, "mode": mode], timeout: 20)
    }

    /// `channel_enable`: lets a server push channel messages into the session.
    func enableChannel(server: String) async -> JSONValue? {
        try? await state.cli(.channelEnable, session: sessionId, cwd: cwd, body: ["serverName": server], timeout: 20)
    }
}

/// A one-shot HTTP listener on 127.0.0.1 that receives the OAuth redirect of a sign-in.
final class MCPLoopback: @unchecked Sendable {
    private let queue = DispatchQueue(label: "clust.mcp.loopback")
    private var listener: NWListener?
    private var waiter: CheckedContinuation<String?, Never>?
    private var delivered: String?
    private var stopped = false

    /// Starts on an ephemeral port bound to the loopback interface; returns the port.
    func start() async -> UInt16? {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        guard let l = try? NWListener(using: params) else { return nil }
        listener = l
        l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        return await withCheckedContinuation { (c: CheckedContinuation<UInt16?, Never>) in
            nonisolated(unsafe) var done = false
            l.stateUpdateHandler = { st in
                guard !done else { return }
                switch st {
                case .ready: done = true; c.resume(returning: l.port?.rawValue)
                case .failed, .cancelled: done = true; c.resume(returning: nil)
                default: break
                }
            }
            l.start(queue: queue)
        }
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            defer { conn.cancel() }
            guard let self, let data, let head = String(data: data, encoding: .utf8),
                  let line = head.split(separator: "\r\n").first else { return }
            let parts = line.split(separator: " ")
            guard parts.count >= 2, parts[1].hasPrefix("/callback"), let port = self.listener?.port else { return }
            let body = "<html><body style=\"font-family:-apple-system\">You can close this tab and return to Clust.</body></html>"
            let reply = "HTTP/1.1 200 OK\r\ncontent-type: text/html\r\ncontent-length: \(body.utf8.count)\r\nconnection: close\r\n\r\n\(body)"
            conn.send(content: reply.data(using: .utf8), completion: .contentProcessed { _ in })
            self.deliver("http://localhost:\(port.rawValue)\(parts[1])")
        }
    }

    private func deliver(_ url: String) {
        if let w = waiter { waiter = nil; w.resume(returning: url) } else { delivered = url }
    }

    func waitForCallback(timeout: Double) async -> String? {
        let timer = DispatchWorkItem { [weak self] in self?.finish() }
        queue.asyncAfter(deadline: .now() + timeout, execute: timer)
        defer { timer.cancel() }
        return await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
            queue.async {
                if let d = self.delivered { c.resume(returning: d) }
                else if self.stopped { c.resume(returning: nil) }
                else { self.waiter = c }
            }
        }
    }

    private func finish() {
        if let w = waiter { waiter = nil; w.resume(returning: nil) }
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.listener?.cancel()
            self.finish()
        }
    }
}
