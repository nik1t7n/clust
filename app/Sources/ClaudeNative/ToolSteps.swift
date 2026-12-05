import Foundation

/// One tool call of a run, with its result. See docs/re/03-transcript.md section 1.1 and 9.
struct ToolStep: Equatable {
    var name: String
    var summary: String
    var detail: String
    var oldStr: String?
    var newStr: String?
    var added: Int
    var removed: Int
    var result: String?
    var isError: Bool
    var isSubagent: Bool
    var filePath: String?

    var category: ToolCategory { ToolCategory(toolName: name) }
    var fileName: String? { filePath.map { URL(fileURLWithPath: $0).lastPathComponent } }
}

/// The categories Claude.app groups tool calls by (`He`/`Qe` in `ion/c24951e9f`), each with
/// the verb and the singular/plural object of the summary row ("Ran 6 commands, edited a file").
enum ToolCategory: String {
    case read, write, edit, notebookEdit, bash, grep, glob, web, webFetch, task, todo, planMode, uncategorized

    init(toolName: String) {
        switch toolName {
        case "Read": self = .read
        case "Write": self = .write
        case "Edit", "MultiEdit": self = .edit
        case "NotebookEdit": self = .notebookEdit
        case "Bash", "PowerShell": self = .bash
        case "Grep": self = .grep
        case "Glob": self = .glob
        case "WebSearch": self = .web
        case "WebFetch": self = .webFetch
        case "Agent", "Task": self = .task
        case "TodoWrite": self = .todo
        case "ExitPlanMode": self = .planMode
        default: self = .uncategorized
        }
    }

    var verb: String {
        switch self {
        case .read: return "read"
        case .write: return "created"
        case .edit, .notebookEdit: return "edited"
        case .bash, .task: return "ran"
        case .grep, .glob, .web: return "searched"
        case .webFetch: return "fetched"
        case .todo: return "updated"
        case .planMode: return "proposed"
        case .uncategorized: return "used"
        }
    }

    /// Verb when every call of the category failed ("tried to read"); nil keeps `verb`.
    var triedVerb: String? {
        switch self {
        case .read: return "tried to read"
        case .write: return "tried to write"
        case .edit, .notebookEdit: return "tried to edit"
        case .bash, .task: return "tried to run"
        case .grep, .glob, .web: return "tried to search"
        case .webFetch: return "tried to fetch"
        default: return nil
        }
    }

    func meta(count: Int) -> String {
        switch self {
        case .read, .write, .edit: return count == 1 ? "a file" : "\(count) files"
        case .notebookEdit: return count == 1 ? "a notebook" : "\(count) notebooks"
        case .bash: return count == 1 ? "a command" : "\(count) commands"
        case .grep: return "code"
        case .glob: return "for files"
        case .web: return count == 1 ? "the web" : "the web \(count) times"
        case .webFetch: return count == 1 ? "a page" : "\(count) pages"
        case .task: return count == 1 ? "a subagent" : "\(count) subagents"
        case .todo: return "todos"
        case .planMode: return "a plan"
        case .uncategorized: return count == 1 ? "a tool" : "\(count) tools"
        }
    }

    /// Calls of these categories name a file, so a run of one reads "Edited Foo.swift".
    var namesFile: Bool { self == .read || self == .write || self == .edit || self == .notebookEdit }
}

/// Summary row of a run, built the way `Qe` + `Je` do: parts per category in order of first
/// appearance, first verb capitalised, ", " between, failures as "(N failed)", and a run of
/// five or more parts folds everything after the third into "and N more actions".
enum ToolRunSummary {
    private struct Part {
        var category: ToolCategory
        var count = 0
        var failed = 0
    }

    static func headline(_ steps: [ToolStep]) -> String? {
        guard !steps.isEmpty else { return nil }
        var parts: [Part] = []
        for s in steps {
            let c = s.category
            if let i = parts.firstIndex(where: { $0.category == c }) {
                parts[i].count += 1
                if s.isError { parts[i].failed += 1 }
            } else {
                parts.append(Part(category: c, count: 1, failed: s.isError ? 1 : 0))
            }
        }

        func phrase(_ p: Part) -> String {
            let allFailed = p.failed >= p.count
            let verb = allFailed ? (p.category.triedVerb ?? p.category.verb) : p.category.verb
            var meta = p.category.meta(count: p.count)
            if steps.count == 1, p.category.namesFile, let name = steps[0].fileName { meta = name }
            if p.failed > 0 { meta += " (\(p.failed) failed)" }
            return "\(verb) \(meta)"
        }

        var texts = parts.map(phrase)
        let keep = 3
        if parts.count >= keep + 2 {
            let rest = parts[keep...]
            let n = rest.reduce(0) { $0 + $1.count }
            let failed = rest.reduce(0) { $0 + $1.failed }
            texts = Array(texts[..<keep]) + ["and \(n) more actions" + (failed > 0 ? ", \(failed) failed" : "")]
        }
        guard let first = texts.first else { return nil }
        return ([first.prefix(1).uppercased() + first.dropFirst()] + texts.dropFirst()).joined(separator: ", ")
    }

    /// Label of one step row inside an opened run: the verb phrase of that single call.
    static func stepLabel(_ s: ToolStep) -> String {
        if s.name == "Bash", !s.summary.isEmpty { return s.summary }
        let c = s.category
        let verb = s.isError ? (c.triedVerb ?? c.verb) : c.verb
        let meta = c.namesFile ? (s.fileName ?? c.meta(count: 1)) : c.meta(count: 1)
        let text = "\(verb) \(meta)"
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}

/// What a command printed, as `KS` in `ion/cb6930dae` lays it out: an "Exit code N" line
/// (danger when not zero), "No output" in the muted colour when nothing was printed, the text
/// itself, and "Stopped" when the user interrupted it. The CLI puts a failed command's code on
/// the first line of the error result ("Exit code 1\n...").
struct BashOutput: Equatable {
    var text: String
    var exitCode: Int?
    var noOutput: Bool
    var stopped: Bool

    private static let exitLine = try! NSRegularExpression(pattern: #"^Exit code (-?\d+)(?:\n|$)"#)

    static func parse(result: String?, isError: Bool) -> BashOutput? {
        guard let result else { return nil }
        var text = result
        var code: Int?
        let ns = text as NSString
        if isError, let m = exitLine.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) {
            code = Int(ns.substring(with: m.range(at: 1)))
            text = ns.substring(from: m.range.location + m.range.length)
        }
        let stopped = isError && text.hasPrefix("[Request interrupted by user")
        if stopped { text = "" }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return BashOutput(text: trimmed, exitCode: code, noOutput: trimmed.isEmpty && !stopped, stopped: stopped)
    }
}

/// A status row between turns (`ContentBlock.notice`): the label is made from the record's
/// own data where it has structure (compaction sizes, retry counters, a directory move) and
/// is the CLI's wording otherwise; nothing is looked up by message text.
struct TranscriptNotice: Equatable {
    var label: String
    var mono: String?
    var trailing: String?
    var danger: Bool
    /// A button at the end of the row (the rewind marker's "Undo rewind").
    var action: NoticeAction? = nil
    /// Text the row opens to (the CLI's note under an idle compaction).
    var detail: String? = nil

    private static func plural(_ n: Int, _ one: String, _ other: String) -> String { n == 1 ? one : other }

    /// Claude.app's token count: compact, short, at most one decimal ("272.1K").
    private static func tokens(_ n: Int) -> String {
        n.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)))
    }

    static func make(level: String, text: String, data: JSONValue) -> TranscriptNotice {
        func int(_ v: JSONValue?) -> Int? {
            if case .number(let d) = v { return Int(d) }
            return nil
        }

        // The rewind marker Clust adds after a rewind (RewindUndo.swift).
        if let m = data["rewindMarker"] {
            let forward = m["variant"]?.stringValue == "forward"
            var time: String?
            if case .number(let at)? = m["at"] { time = Date(timeIntervalSince1970: at).formatted(date: .omitted, time: .shortened) }
            return TranscriptNotice(label: forward ? "Rewind undone" : "Rewound here", mono: nil, trailing: time, danger: false,
                                    action: forward ? .redoRewind : .undoRewind)
        }

        // Desktop metadata `cwdMoves` entry: directory + how the session's files were copied.
        if let dir = data["directory"]?.stringValue {
            var trailing: String?
            if let files = data["files"] {
                let copied = int(files["copied"]) ?? 0
                let there = int(files["alreadyThere"]) ?? 0
                let skipped = int(files["notCopied"]) ?? 0
                switch files["outcome"]?.stringValue {
                case "too_many": trailing = "Too many files to copy"
                case "copied":
                    if there + skipped > 0 { trailing = "Copied \(copied) of \(copied + there + skipped) \(plural(copied + there + skipped, "item", "items"))" }
                    else if copied > 0 { trailing = "Copied \(copied) \(plural(copied, "file", "files"))" }
                default: trailing = "Couldn\u{2019}t copy files"
                }
            }
            return TranscriptNotice(label: "Session moved to", mono: dir, trailing: trailing, danger: trailing?.hasPrefix("Couldn") == true || trailing?.hasPrefix("Too many") == true)
        }

        // Compaction: "Compacted session" with what it saved (`yt` in ion/c80ec48f8).
        if let meta = data["compactMetadata"] {
            let pre = int(meta["preTokens"])
            let post = int(meta["postTokens"])
            // Idle compaction: the CLI applied a summary it wrote while the person was away
            // (`precomputed`); Claude.app names it so, with the size it came from (`Jv(e,t,n,!0)`).
            if meta["precomputed"] == .bool(true) {
                if let pre, pre > 0 {
                    return TranscriptNotice(label: "Compacted session while you were away \u{00B7} from \(tokens(pre)) tokens", mono: nil, trailing: nil, danger: false)
                }
                return TranscriptNotice(label: "Compacted session while you were away", mono: nil, trailing: nil, danger: false)
            }
            if let pre, let post, pre > post {
                return TranscriptNotice(label: "Compacted session \u{00B7} saved \(tokens(pre - post)) tokens", mono: nil, trailing: nil, danger: false)
            }
            if let pre, pre > 0 {
                return TranscriptNotice(label: "Compacted session \u{00B7} from \(tokens(pre)) tokens", mono: nil, trailing: nil, danger: false)
            }
            return TranscriptNotice(label: "Compacted session", mono: nil, trailing: nil, danger: false)
        }

        // API retry: the cause, then the attempt counter (`n$e`).
        if let attempt = int(data["retryAttempt"]), let max = int(data["maxRetries"]) {
            let suffix = attempt > max ? "Still trying" : "Retrying (\(attempt)/\(max))"
            return TranscriptNotice(label: "\(text) \u{00B7} \(suffix)", mono: nil, trailing: nil, danger: true)
        }

        return TranscriptNotice(label: text, mono: nil, trailing: nil, danger: level == "error")
    }
}
