import AppKit

// MARK: - Slash and @ autocomplete (data and rules)
//
// The rules are Claude.app's (shared-31 `GY` ranking, shared-36 `Xz`/`iB` trigger, provider
// `ccd-files` for file rows); the views that show the result are in ComposerView.swift.

struct BuiltinSlashCmd: Identifiable {
    let name: String
    let description: String
    var id: String { name }
}

enum MentionOption: Identifiable {
    case session(SessionSummary)
    case file(String)

    var id: String {
        switch self {
        case .session(let s): return "s-\(s.sessionId)"
        case .file(let f): return "f-\(f)"
        }
    }
}

@MainActor
final class ComposerAutocomplete {
    enum Kind { case none, slash, file }

    private(set) var kind: Kind = .none
    private(set) var query = ""
    var highlighted = 0
    /// Escape closes the menu for this trigger until the user types a new one.
    var dismissedSlashAt: String.Index?
    private(set) var slash: [CommandInfo] = []
    private(set) var mentions: [MentionOption] = []

    /// CLI-side entries Claude.app lists, then every host command from HostSlash's table.
    private static let cliSlashCommands: [BuiltinSlashCmd] = [
        BuiltinSlashCmd(name: "compact", description: "Compact conversation history to free up context window"),
        BuiltinSlashCmd(name: "clear", description: "Start a fresh conversation in this directory"),
        BuiltinSlashCmd(name: "review", description: "Review local git changes and open diffs"),
    ]
    private static let builtinSlashCommands: [BuiltinSlashCmd] =
        cliSlashCommands + HostSlash.all.map { BuiltinSlashCmd(name: $0.name, description: $0.description) }

    var count: Int { kind == .slash ? slash.count : (kind == .file ? mentions.count : 0) }
    var isOpen: Bool { count > 0 }

    func reset() {
        kind = .none; query = ""; highlighted = 0; dismissedSlashAt = nil; slash = []; mentions = []
    }

    func close() { kind = .none; slash = []; mentions = [] }

    /// The "/" that opens the menu: the last one at the start of the draft or after a space whose
    /// tail has no whitespace, is at most 50 characters and does not start with a space.
    static func slashTriggerStart(in text: String) -> String.Index? {
        guard let i = text.lastIndex(of: "/") else { return nil }
        if i != text.startIndex, text[text.index(before: i)] != " " { return nil }
        let tail = text[text.index(after: i)...]
        if tail.count > 50 || tail.contains(where: { $0.isWhitespace }) { return nil }
        return i
    }

    /// Runs on typed text. Returns the file query when a `@` menu opened and the files must be
    /// fetched.
    @discardableResult
    func update(for text: String, state: AppState, sessionId: String?) -> String? {
        highlighted = 0
        // Claude.app slash trigger: "/" at the start or after a space, query of at most 50
        // characters, no leading space; a space after the word ends the command.
        if let start = Self.slashTriggerStart(in: text), start != dismissedSlashAt {
            query = String(text[text.index(after: start)...])
            kind = .slash
            mentions = []
            slash = Self.slashMatches(query: query, state: state)
            return nil
        }
        if Self.slashTriggerStart(in: text) == nil { dismissedSlashAt = nil }
        slash = []

        if let atRange = text.range(of: "@", options: .backwards) {
            let tail = String(text[atRange.upperBound...])
            if !tail.contains(" ") && !tail.contains("\n") && tail.count <= 40 {
                query = tail
                kind = .file
                refreshMentions(state: state, sessionId: sessionId)
                return tail
            }
        }
        kind = .none
        mentions = []
        return nil
    }

    func refreshMentions(state: AppState, sessionId: String?) {
        guard kind == .file else { return }
        let q = query.lowercased()
        let sessions = state.sessions
            .filter { $0.sessionId != sessionId }
            .filter { q.isEmpty || $0.title.lowercased().contains(q) || $0.projectName.lowercased().contains(q) }
            .prefix(3)
            .map { MentionOption.session($0) }
        let files = state.autocompleteFiles.prefix(10).map { MentionOption.file($0) }
        mentions = sessions + files
        highlighted = min(highlighted, max(0, mentions.count - 1))
    }

    /// Claude.app's slash matcher (shared-31 `GY`, the non-wasm ranking): the NAME only, never the
    /// description. Rank 0 exact, 2 name prefix, 4 name contains; anything else is dropped; ties
    /// keep registry order. An empty query lists everything; more than 50 characters lists nothing.
    static func slashMatches(query: String, state: AppState) -> [CommandInfo] {
        var seen = Set<String>()
        var combined: [CommandInfo] = []
        for b in builtinSlashCommands {
            seen.insert(b.name)
            combined.append(CommandInfo(name: b.name, description: b.description, argumentHint: ""))
        }
        for c in (state.daemonInfo?.commands ?? []) where seen.insert(c.name).inserted {
            combined.append(c)
        }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if q.count > 50 { return [] }
        let rank: (CommandInfo) -> Int? = { c in
            let n = c.name.lowercased()
            if q.isEmpty || n == q { return 0 }
            if n.hasPrefix(q) { return 2 }
            return n.contains(q) ? 4 : nil
        }
        return combined.enumerated()
            .compactMap { o in rank(o.element).map { (rank: $0, offset: o.offset, cmd: o.element) } }
            .sorted { ($0.rank, $0.offset) < ($1.rank, $1.offset) }
            .map(\.cmd)
    }

    // MARK: Accepting

    /// The draft after the highlighted entry is accepted; nil when nothing is highlighted.
    func accepted(in text: String) -> String? {
        switch kind {
        case .slash where highlighted < slash.count:
            return Self.inserting(command: slash[highlighted].name, into: text)
        case .file where highlighted < mentions.count:
            return Self.inserting(mention: mentions[highlighted], into: text)
        default:
            return nil
        }
    }

    func accepted(index: Int, in text: String) -> String? {
        highlighted = index
        return accepted(in: text)
    }

    static func inserting(command name: String, into text: String) -> String {
        var t = text
        if let start = slashTriggerStart(in: t) {
            t.replaceSubrange(start..<t.endIndex, with: "/\(name) ")
            return t
        }
        return "/\(name) "
    }

    static func inserting(mention opt: MentionOption, into text: String) -> String? {
        let file: String
        switch opt {
        case .session(let s): file = s.title
        case .file(let f): file = f
        }
        var current = text
        guard let atRange = current.range(of: "@", options: .backwards) else { return nil }
        current.replaceSubrange(atRange.lowerBound..<current.endIndex, with: "@\(file) ")
        return current
    }
}
