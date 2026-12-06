import Foundation

enum SessionRuntimeStatus: String, Codable, Sendable, Equatable {
    case hibernated
    case starting
    case running
    case waitingPermission = "waiting_permission"
    case idle
    case error
}

enum TranscriptViewMode: String, CaseIterable, Identifiable {
    case normal = "Normal"
    case focus = "Focus"
    case thinking = "Thinking"
    case verbose = "Verbose"
    var id: String { rawValue }
}

struct QueuedMessage: Identifiable, Equatable {
    /// The message uuid sent to the CLI (`cancel_async_message` and `command_lifecycle` use it).
    let id: String
    let text: String
    let images: [ImageAttachmentPayload]
    let createdAt: Date
}

struct LightboxImageItem: Identifiable, Equatable {
    let id: String
    let title: String
    let source: ThumbnailSource
    /// Where the thumbnail that opened it sits, in window points from the top left: the picture
    /// grows out of it and goes back into it.
    var origin: CGRect? = nil
    var filePath: String? { if case .file(let p) = source { return p }; return nil }
}

/// The open image viewer: every image of the conversation, and the one shown.
struct LightboxState: Equatable {
    var items: [LightboxImageItem]
    var index: Int
}

struct SessionBreadcrumb: Identifiable, Equatable {
    let id: String
    let sessionId: String
    let title: String
    let projectName: String
    let isParent: Bool
}

enum RightDrawerTool: String, CaseIterable, Identifiable {
    case launcher
    case changes
    case files
    case terminal
    case tasks
    case browser
    var id: String { rawValue }
}

struct ImageAttachmentPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String { "\(mediaType)-\(data.prefix(24))" }
    let mediaType: String
    let data: String
    var filename: String? = nil

    enum CodingKeys: String, CodingKey {
        case mediaType = "media_type"
        case data
    }
}

struct ProjectSummary: Codable, Sendable, Identifiable, Hashable {
    var id: String { projectId }
    let projectId: String
    let name: String
    let cwd: String
    let sessionCount: Int
    let lastUpdated: Int64

    enum CodingKeys: String, CodingKey {
        case projectId = "project_id"
        case name, cwd
        case sessionCount = "session_count"
        case lastUpdated = "last_updated"
    }
}

struct SessionSummary: Codable, Sendable, Identifiable, Hashable {
    var id: String { sessionId }
    let sessionId: String
    var localSessionId: String?
    let projectId: String
    let projectName: String
    let cwd: String
    var title: String
    var gitBranch: String?
    var model: String?
    var effort: String?
    var permissionMode: String?
    /// Fast mode the session was last sent with from Clust (nil: never set here).
    var fastMode: Bool?
    var parentSessionId: String?
    var section: String?
    /// Claude.app's sidebar key ("code:<local session id>")
    var key: String
    /// CLI id of the session this one nests under in the sidebar
    var nestParentSessionId: String?
    /// awaiting | error | ready (live running is derived from `status`)
    var dot: String?
    /// Claude.app `errorCategory` behind an "error" dot (picks the row glyph)
    var errorCategory: String?
    /// `createdAt` of the desktop record (ms), for the "Date created" sort
    var createdAt: Int64?
    var prState: String?
    var prCount: Int
    var isPinned: Bool
    var isUnread: Bool
    var isArchived: Bool
    var forkCount: Int
    var updatedAt: Int64
    var sizeBytes: UInt64
    var contextTokens: UInt64?
    var status: SessionRuntimeStatus
    var hasPendingPermission: Bool

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case localSessionId = "local_session_id"
        case projectId = "project_id"
        case projectName = "project_name"
        case cwd, title
        case gitBranch = "git_branch"
        case model, effort
        case permissionMode = "permission_mode"
        case fastMode = "fast_mode"
        case parentSessionId = "parent_session_id"
        case section, key, dot
        case errorCategory = "error_category"
        case createdAt = "created_at"
        case nestParentSessionId = "nest_parent_session_id"
        case prState = "pr_state"
        case prCount = "pr_count"
        case isPinned = "is_pinned"
        case isUnread = "is_unread"
        case isArchived = "is_archived"
        case forkCount = "fork_count"
        case updatedAt = "updated_at"
        case sizeBytes = "size_bytes"
        case contextTokens = "context_tokens"
        case status
        case hasPendingPermission = "has_pending_permission"
    }
}

/// Sidebar state resolved by the daemon: Claude.app's own sidebar (read-only) merged with the
/// clone's overlay. Sections, pins, folds and nesting come from here, not from the session list.
struct SidebarSection: Codable, Sendable, Hashable, Identifiable {
    let id: String
    let kind: String
    var name: String
    var order: Double
    var collapsed: Bool
    var shown: Bool
    var sortBy: String
    var ascending: Bool
    /// none | date | status | folder; empty = flat list
    @Missing var groupBy: String = ""
    enum CodingKeys: String, CodingKey {
        case id, kind, name, order, collapsed, shown
        case sortBy = "sort_by"
        case ascending
        case groupBy = "group_by"
    }
}

struct SidebarModel: Codable, Sendable, Equatable {
    @Missing var scope: String = ""
    var sidebarWidth: Double?
    @Missing var sections: [SidebarSection] = []
    @Missing var pinned: [String] = []
    @Missing var assignments: [String: String] = [:]
    @Missing var order: [String: [String]] = [:]
    @Missing var filedApart: [String] = []
    @Missing var collapsedFamilies: [String] = []
    @Missing var unread: [String] = []
    @Missing var source: String = ""
    enum CodingKeys: String, CodingKey {
        case scope
        case sidebarWidth = "sidebar_width"
        case sections, pinned, assignments, order
        case filedApart = "filed_apart"
        case collapsedFamilies = "collapsed_families"
        case unread, source
    }
}

struct EnvironmentInfo: Codable, Sendable, Equatable {
    let instructionsPath: String?
    let instructionsPreview: String?
    let memoryPath: String?
    let memoryPreview: String?
    let connectors: [String]

    enum CodingKeys: String, CodingKey {
        case instructionsPath = "instructions_path"
        case instructionsPreview = "instructions_preview"
        case memoryPath = "memory_path"
        case memoryPreview = "memory_preview"
        case connectors
    }
}

struct GitDiffFile: Codable, Sendable, Identifiable, Equatable {
    var id: String { path }
    let status: String
    let path: String
}

struct GitDiffResponse: Codable, Sendable, Equatable {
    let files: [GitDiffFile]
    let diff: String
}

struct FileReadResponse: Codable, Sendable, Equatable {
    let path: String?
    let content: String
    let truncated: Bool?
    let error: String?
}

struct ShellRunResponse: Codable, Sendable, Equatable {
    let exitCode: Int
    let stdout: String
    let stderr: String

    enum CodingKeys: String, CodingKey {
        case exitCode = "exit_code"
        case stdout, stderr
    }
}

enum JSONValue: Codable, Sendable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? container.decode(Double.self) {
            self = .number(n)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([JSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: JSONValue].self) {
            self = .object(obj)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .number(let n): try container.encode(n)
        case .bool(let b): try container.encode(b)
        case .object(let o): try container.encode(o)
        case .array(let a): try container.encode(a)
        case .null: try container.encodeNil()
        }
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var intValue: Int? {
        if case .number(let n) = self { return Int(n) }
        if case .string(let s) = self { return Int(s) }
        return nil
    }

    subscript(key: String) -> JSONValue? {
        if case .object(let dict) = self { return dict[key] }
        return nil
    }

    func prettyPrinted() -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(self), let s = String(data: data, encoding: .utf8) {
            return s
        }
        return ""
    }
}

enum ContentBlock: Codable, Sendable, Equatable {
    case text(String)
    case thinking(String)
    case toolUse(id: String, name: String, input: JSONValue)
    case toolResult(toolUseId: String, content: String, isError: Bool)
    case image(mediaType: String, data: String?)
    /// A status row (system record of the jsonl or desktop session metadata); `text` is the
    /// CLI's own wording, `data` the record the row is formatted from.
    case notice(subtype: String, level: String, text: String, data: JSONValue)

    enum CodingKeys: String, CodingKey {
        case type, text, thinking, id, name, input, subtype, level
        case toolUseId = "tool_use_id"
        case content
        case isError = "is_error"
        case mediaType = "media_type"
        case data
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let typ = try c.decode(String.self, forKey: .type)
        switch typ {
        case "text":
            self = .text(try c.decodeIfPresent(String.self, forKey: .text) ?? "")
        case "thinking":
            self = .thinking(try c.decodeIfPresent(String.self, forKey: .thinking) ?? "")
        case "tool_use":
            let id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
            let name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Tool"
            let input = try c.decodeIfPresent(JSONValue.self, forKey: .input) ?? .null
            self = .toolUse(id: id, name: name, input: input)
        case "tool_result":
            let tid = try c.decodeIfPresent(String.self, forKey: .toolUseId) ?? ""
            let content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
            let isErr = try c.decodeIfPresent(Bool.self, forKey: .isError) ?? false
            self = .toolResult(toolUseId: tid, content: content, isError: isErr)
        case "image":
            let mt = try c.decodeIfPresent(String.self, forKey: .mediaType) ?? "image/png"
            let data = try c.decodeIfPresent(String.self, forKey: .data)
            self = .image(mediaType: mt, data: data)
        case "notice":
            self = .notice(
                subtype: try c.decodeIfPresent(String.self, forKey: .subtype) ?? "",
                level: try c.decodeIfPresent(String.self, forKey: .level) ?? "",
                text: try c.decodeIfPresent(String.self, forKey: .text) ?? "",
                data: try c.decodeIfPresent(JSONValue.self, forKey: .data) ?? .null
            )
        default:
            self = .text("")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let s):
            try c.encode("text", forKey: .type)
            try c.encode(s, forKey: .text)
        case .thinking(let s):
            try c.encode("thinking", forKey: .type)
            try c.encode(s, forKey: .thinking)
        case .toolUse(let id, let name, let input):
            try c.encode("tool_use", forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encode(name, forKey: .name)
            try c.encode(input, forKey: .input)
        case .toolResult(let tid, let content, let isErr):
            try c.encode("tool_result", forKey: .type)
            try c.encode(tid, forKey: .toolUseId)
            try c.encode(content, forKey: .content)
            try c.encode(isErr, forKey: .isError)
        case .image(let mt, let data):
            try c.encode("image", forKey: .type)
            try c.encode(mt, forKey: .mediaType)
            try c.encodeIfPresent(data, forKey: .data)
        case .notice(let st, let lv, let tx, let d):
            try c.encode("notice", forKey: .type)
            try c.encode(st, forKey: .subtype)
            try c.encode(lv, forKey: .level)
            try c.encode(tx, forKey: .text)
            try c.encode(d, forKey: .data)
        }
    }
}

struct TranscriptMessage: Codable, Sendable, Identifiable, Equatable {
    let id: String
    let role: String
    let timestamp: String?
    let model: String?
    let parentToolUseId: String?
    var blocks: [ContentBlock]

    enum CodingKeys: String, CodingKey {
        case id, role, timestamp, model
        case parentToolUseId = "parent_tool_use_id"
        case blocks
    }
}

struct PendingPermission: Codable, Sendable, Identifiable, Equatable {
    var id: String { requestId }
    let requestId: String
    let toolUseId: String
    let toolName: String
    let input: JSONValue
    let title: String?
    let displayName: String?
    let description: String?
    let decisionReason: String?
    let permissionSuggestions: JSONValue?

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case toolUseId = "tool_use_id"
        case toolName = "tool_name"
        case input, title
        case displayName = "display_name"
        case description
        case decisionReason = "decision_reason"
        case permissionSuggestions = "permission_suggestions"
    }
}

struct ModelInfo: Codable, Sendable, Identifiable, Hashable {
    var id: String { value }
    let value: String
    let displayName: String
    let description: String
    let supportedEffortLevels: [String]
    @Missing var resolvedModel: String = ""
    @Missing var supportsEffort: Bool = false
    @Missing var supportsFastMode: Bool = false
    @Missing var supportsAutoMode: Bool = false
    /// The CLI lists it under "More models" (its `overflow` flag), not in the main rows.
    @Missing var overflow: Bool = false

    enum CodingKeys: String, CodingKey {
        case value
        case displayName = "display_name"
        case description
        case supportedEffortLevels = "supported_effort_levels"
        case resolvedModel = "resolved_model"
        case supportsEffort = "supports_effort"
        case supportsFastMode = "supports_fast_mode"
        case supportsAutoMode = "supports_auto_mode"
        case overflow
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        value = try c.decode(String.self, forKey: .value)
        displayName = try c.decode(String.self, forKey: .displayName)
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        supportedEffortLevels = try c.decodeIfPresent([String].self, forKey: .supportedEffortLevels) ?? []
        resolvedModel = try c.decodeIfPresent(String.self, forKey: .resolvedModel) ?? ""
        supportsEffort = try c.decodeIfPresent(Bool.self, forKey: .supportsEffort) ?? false
        supportsFastMode = try c.decodeIfPresent(Bool.self, forKey: .supportsFastMode) ?? false
        supportsAutoMode = try c.decodeIfPresent(Bool.self, forKey: .supportsAutoMode) ?? false
        overflow = try c.decodeIfPresent(Bool.self, forKey: .overflow) ?? false
    }

    init(value: String, displayName: String, description: String, supportedEffortLevels: [String]) {
        self.value = value
        self.displayName = displayName
        self.description = description
        self.supportedEffortLevels = supportedEffortLevels
    }
}

struct CommandInfo: Codable, Sendable, Identifiable, Hashable {
    var id: String { name }
    let name: String
    let description: String
    let argumentHint: String

    enum CodingKeys: String, CodingKey {
        case name, description
        case argumentHint = "argument_hint"
    }
}

struct DaemonInfo: Codable, Sendable, Equatable {
    let daemonVersion: String
    let claudeBin: String
    let claudeVersion: String?
    let accountEmail: String?
    let subscriptionType: String?
    let models: [ModelInfo]
    let commands: [CommandInfo]
    let fastModeState: String?
    let fastModeDisabledReason: String?
    let activeWorkers: Int
    let daemonPid: UInt32
    let idleTimeoutSecs: UInt64
    let maxWarmWorkers: Int

    enum CodingKeys: String, CodingKey {
        case daemonVersion = "daemon_version"
        case claudeBin = "claude_bin"
        case claudeVersion = "claude_version"
        case accountEmail = "account_email"
        case subscriptionType = "subscription_type"
        case models, commands
        case fastModeState = "fast_mode_state"
        case fastModeDisabledReason = "fast_mode_disabled_reason"
        case activeWorkers = "active_workers"
        case daemonPid = "daemon_pid"
        case idleTimeoutSecs = "idle_timeout_secs"
        case maxWarmWorkers = "max_warm_workers"
    }
}

struct StreamingBlockSnapshot: Codable, Sendable, Identifiable, Equatable {
    var id: String { "\(blockIndex)-\(blockType)-\(toolId ?? "")" }
    let blockIndex: Int
    let blockType: String
    var text: String
    let toolId: String?
    let toolName: String?

    enum CodingKeys: String, CodingKey {
        case blockIndex = "block_index"
        case blockType = "block_type"
        case text
        case toolId = "tool_id"
        case toolName = "tool_name"
    }
}

struct ActiveSessionState: Codable, Sendable, Identifiable {
    var id: String { sessionId }
    let sessionId: String
    let projectId: String
    let cwd: String
    let status: SessionRuntimeStatus
    let pid: UInt32?
    let model: String?
    let permissionMode: String?
    let pendingPermissions: [PendingPermission]
    let streamingBlocks: [StreamingBlockSnapshot]
    var remoteControl: RemoteControlInfo? = nil

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case projectId = "project_id"
        case cwd, status, pid, model
        case permissionMode = "permission_mode"
        case pendingPermissions = "pending_permissions"
        case streamingBlocks = "streaming_blocks"
        case remoteControl = "remote_control"
    }
}

/// A process outside Clust (Claude.app's Code tab, a terminal) that holds a session right now
/// (the CLI's session registry, read by clauded; docs/perf/session-sync.md).
struct SessionHolder: Codable, Sendable, Equatable {
    let pid: UInt32
    let sessionId: String
    let busy: Bool
    let app: String
    let bridgeSessionId: String?
    let name: String?

    enum CodingKeys: String, CodingKey {
        case pid, busy, app, name
        case sessionId = "session_id"
        case bridgeSessionId = "bridge_session_id"
    }

    /// The app's name as the banner says it.
    var appName: String {
        switch app {
        case "claude_app": return "Claude.app"
        case "terminal": return "a terminal"
        default: return "another app"
        }
    }
}

struct HolderState: Sendable, Equatable {
    var holder: SessionHolder
    /// Messages sent here that wait for that app's turn to end.
    var queued: Int
}

/// Remote Control of a session clauded runs: off | connecting | ready | connected | error.
struct RemoteControlInfo: Codable, Sendable, Equatable {
    var state: String
    var url: String?
    var bridgeSessionId: String?
    var error: String?

    enum CodingKeys: String, CodingKey {
        case state, url, error
        case bridgeSessionId = "bridge_session_id"
    }

    var isOn: Bool { ["connecting", "ready", "connected", "reconnecting"].contains(state) }
}

struct GitStatusInfo: Codable, Sendable, Equatable {
    let branch: String?
    let dirtyCount: Int

    enum CodingKeys: String, CodingKey {
        case branch
        case dirtyCount = "dirty_count"
    }
}

// MARK: - Lenient decoding

/// A value with a default that a missing key falls back to.
///
/// Why (2026-12-03): Swift's synthesised `Decodable` ignores `var x: T = default` and requires the
/// key, so one field added on the app side (the sidebar's `group_by` and `order`) made every
/// answer of an older daemon fail to decode, and the whole session list came back empty. App and
/// daemon versions will drift (remote daemons, sync), so new fields must be optional or `@Missing`.
protocol EmptyDefault { static var empty: Self { get } }
extension String: EmptyDefault { static var empty: String { "" } }
extension Bool: EmptyDefault { static var empty: Bool { false } }
extension Array: EmptyDefault { static var empty: Array { [] } }
extension Dictionary: EmptyDefault { static var empty: Dictionary { [:] } }

@propertyWrapper
struct Missing<T: Codable & EmptyDefault>: Codable {
    var wrappedValue: T
    init(wrappedValue: T) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws { wrappedValue = try decoder.singleValueContainer().decode(T.self) }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(wrappedValue)
    }
}
extension Missing: Equatable where T: Equatable {}
extension Missing: Hashable where T: Hashable {}
extension Missing: Sendable where T: Sendable {}

extension KeyedDecodingContainer {
    func decode<T>(_ type: Missing<T>.Type, forKey key: Key) throws -> Missing<T> {
        try decodeIfPresent(type, forKey: key) ?? Missing(wrappedValue: .empty)
    }
}
