import AppKit
import SwiftUI

struct PlanChecklistItem: Equatable {
    enum Status: String, Equatable {
        case completed
        case inProgress = "in_progress"
        case pending
    }
    let content: String
    var status: Status
}

struct ActivityStep: Equatable, Identifiable {
    enum Kind: Equatable {
        case thinking(text: String)
        case tool(ToolStep)
    }
    let id: String
    let kind: Kind
}

/// Flattened row items of the SwiftUI LazyVStack chat feed.
enum FeedRowItem: Equatable, Identifiable {
    case userMessage(id: String, prompt: UserPrompt, images: [String])
    case assistantProse(id: String, text: String, rawCopyText: String?, timestampLabel: String?, isStreaming: Bool)
    case assistantMathProse(id: String, text: String, rawCopyText: String?, timestampLabel: String?)
    case assistantCodeBlock(id: String, language: String, code: String)
    case assistantMermaid(id: String, source: String)
    case assistantTable(id: String, headers: [String], rows: [[String]])
    case inlineWidget(id: String, title: String, widgetCode: String)
    case artifactCard(id: String, title: String, description: String, filePath: String, icon: String)
    /// Files the model sent with SendUserFile: pictures drawn in the chat, other files as cards.
    case sentFiles(id: String, caption: String, paths: [String])
    /// `mcp__ccd_turn__wrap_up` with a question or replies, placed at the end of its turn. `latest`:
    /// the newest turn's, shown as the turn box under the closing message (WrapUpBoxView); older
    /// turns keep only the settled line (WrapUpSettledRow).
    case wrapUpCard(id: String, ask: String, recap: String, actions: [WrapUpAction], latest: Bool)
    case subagentCard(id: String, description: String, subagentType: String, model: String?, isBackground: Bool, prompt: String, result: String?, isError: Bool, bgStatus: BGTaskStatus?)
    case chapterMarker(id: String, title: String)
    case activityGroup(id: String, headline: String, steps: [ActivityStep], imagePaths: [String], isStreaming: Bool)
    case planChecklist(id: String, title: String?, items: [PlanChecklistItem])
    case notice(id: String, kind: String, notice: TranscriptNotice)
    case hostCard(id: String, card: HostCard)
    /// A session this one started or proposed (`mcp__ccd_session__start_session`).
    case sessionProposal(id: String, proposal: SessionProposal)
    /// Claude.app's "New" line above the first row that came while the session was away (UnreadLine).
    case unreadLine(id: String)

    var id: String { stableId }

    var stableId: String {
        switch self {
        case .userMessage(let id, _, _): return "u-\(id)"
        case .assistantProse(let id, _, _, _, _): return "ap-\(id)"
        case .assistantMathProse(let id, _, _, _): return "am-\(id)"
        case .assistantCodeBlock(let id, _, _): return "ac-\(id)"
        case .assistantMermaid(let id, _): return "mm-\(id)"
        case .assistantTable(let id, _, _): return "at-\(id)"
        case .inlineWidget(let id, _, _): return "iw-\(id)"
        case .artifactCard(let id, _, _, _, _): return "ar-\(id)"
        case .sentFiles(let id, _, _): return "sf-\(id)"
        case .wrapUpCard(let id, _, _, _, _): return "wu-\(id)"
        case .subagentCard(let id, _, _, _, _, _, _, _, _): return "sa-\(id)"
        case .chapterMarker(let id, _): return "ch-\(id)"
        case .activityGroup(let id, _, _, _, _): return "ag-\(id)"
        case .planChecklist(let id, _, _): return "pl-\(id)"
        case .notice(let id, _, _): return "nt-\(id)"
        case .hostCard(let id, _): return "hc-\(id)"
        case .sessionProposal(let id, _): return "sp-\(id)"
        case .unreadLine(let id): return "nl-\(id)"
        }
    }

    var isUserTurn: Bool {
        if case .userMessage = self { return true }
        return false
    }
}

/// What closes the feed: the queued messages (under the last bubble, with "Send now"), then the live
/// status row ("Working..." or "Compacting session...").
struct FeedTail {
    var working = false
    var compactingSince: Date? = nil
    var queued: [QueuedMessage] = []
    /// The session whose background tasks the line under an idle turn counts.
    var sessionId: String? = nil
    init() {}
    init(_ tab: OpenTab) {
        sessionId = tab.sessionId
        working = tab.status == .running || tab.status == .starting
        compactingSince = tab.compactingSince
        queued = tab.queuedMessages
    }
}

@MainActor
enum FeedBuilder {
    static func chapters(_ rows: [FeedRowItem]) -> [(row: Int, title: String)] {
        rows.enumerated().compactMap { i, r in
            if case .chapterMarker(_, let t) = r { return (i, t) } else { return nil }
        }
    }

    /// Whether `msg` opens a turn: a prompt from the reader that becomes a user row. The builder
    /// carries nothing across it (the run and the wrap-up are flushed there), so the rows before it
    /// never change when later messages arrive (FeedRowsCache keeps them).
    static func isTurnStart(_ msg: TranscriptMessage) -> Bool {
        guard msg.role == "user" else { return false }
        var texts: [String] = []
        var imgs = 0
        for block in msg.blocks {
            switch block {
            case .text(let t):
                let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { texts.append(trimmed) }
            case .image(_, let data): if data != nil { imgs += 1 }
            default: break
            }
        }
        guard !texts.isEmpty || imgs > 0 else { return false }
        let joined = texts.joined(separator: "\n\n")
        for marker in ["<side-sessions-event>", "Linked sessions now (status, not an instruction):", "<ci-monitor-event", "<task-notification>", "[Request interrupted by user", "<artifact-content-authored-by-others/>"]
        where joined.hasPrefix(marker) { return false }
        return !UserPrompt.parse(joined).isEmpty || imgs > 0
    }

    /// `indexBase`: where `messages` starts in the transcript (ids of messages without one use it).
    /// `closing: false` builds rows that the next turn follows: the run and the wrap-up are flushed
    /// as the next prompt flushes them, nothing is treated as the feed's end.
    static func buildRows(
        messages: [TranscriptMessage],
        streaming: [StreamingBlockSnapshot],
        viewMode: TranscriptViewMode = .normal,
        indexBase: Int = 0,
        closing: Bool = true
    ) -> [FeedRowItem] {
        var toolResults: [String: (String, Bool)] = [:]
        for msg in messages {
            for block in msg.blocks {
                if case .toolResult(let tid, let content, let isErr) = block {
                    toolResults[tid] = (content, isErr)
                }
            }
        }

        var rows: [FeedRowItem] = []
        var pendingSteps: [ActivityStep] = []

        func extractImagePaths(from steps: [ActivityStep]) -> [String] {
            var paths: [String] = []
            for s in steps {
                if case .tool(let t) = s.kind, t.name == "Read" {
                    let detail = t.detail
                    let lower = detail.lowercased()
                    if (lower.hasSuffix(".png") || lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") || lower.hasSuffix(".webp")),
                       !paths.contains(detail),
                       FileManager.default.fileExists(atPath: detail) {
                        paths.append(detail)
                    }
                }
            }
            return Array(paths.prefix(3))
        }

        func flushActivityGroup(streaming: Bool = false) {
            guard !pendingSteps.isEmpty else { return }
            if viewMode == .focus && !streaming {
                // Focus mode hides non-error routine tool calls so only prose, plans, charts & artifacts remain
                let hasError = pendingSteps.contains {
                    if case .tool(let t) = $0.kind { return t.isError }
                    return false
                }
                if !hasError {
                    pendingSteps.removeAll(keepingCapacity: true)
                    return
                }
            }
            if viewMode == .verbose {
                for step in pendingSteps {
                    let headline = activityHeadline(steps: [step], streaming: streaming)
                    rows.append(.activityGroup(id: step.id, headline: headline, steps: [step], imagePaths: extractImagePaths(from: [step]), isStreaming: streaming))
                }
            } else {
                let groupId = pendingSteps.first?.id ?? UUID().uuidString
                let headline = activityHeadline(steps: pendingSteps, streaming: streaming)
                rows.append(.activityGroup(id: groupId, headline: headline, steps: pendingSteps, imagePaths: extractImagePaths(from: pendingSteps), isStreaming: streaming))
            }
            pendingSteps.removeAll(keepingCapacity: true)
        }

        /// A run of the same kind (API retries) shows once, as its latest state.
        func appendNotice(id: String, kind: String, _ notice: TranscriptNotice) {
            // The CLI's informational note right after a compaction (only the person's own message
            // may sit between them) is that compaction's detail: Claude.app opens it under the
            // "Compacted session while you were away" row instead of a row of its own.
            if kind == "informational" {
                for i in rows.indices.reversed() {
                    if case .userMessage = rows[i] { continue }
                    if case .notice(let cid, "compact_boundary", var c) = rows[i], c.detail == nil {
                        c.detail = notice.label
                        rows[i] = .notice(id: cid, kind: "compact_boundary", notice: c)
                        return
                    }
                    break
                }
            }
            if case .notice(_, let prevKind, _)? = rows.last, prevKind == kind { rows.removeLast() }
            rows.append(.notice(id: id, kind: kind, notice: notice))
        }

        // The turn's wrap-up is called before the closing message, but Claude.app shows it after
        // that message: as the turn box at the end of the feed for the newest turn, as a settled
        // line at the end of its turn for older ones (`ion/cc43287c9` Ms/Xs, `ion/c1c1ec7b9` yKe).
        // So it waits here until the turn ends: the next message from the user, or the feed's end.
        var pendingWrapUp: (id: String, ask: String, recap: String, actions: [WrapUpAction])?
        func flushWrapUp(latest: Bool) {
            guard let w = pendingWrapUp else { return }
            pendingWrapUp = nil
            rows.append(.wrapUpCard(id: w.id, ask: w.ask, recap: w.recap, actions: w.actions, latest: latest))
        }

        // How each background task ended, by the tool call that started it, from the CLI's
        // <task-notification> messages: a background subagent's card reads "Background subagent
        // completed" only once it has, not when its launch returns.
        var bgEnded: [String: BGTaskStatus] = [:]
        for msg in messages where msg.role == "user" && msg.parentToolUseId == nil {
            for case .text(let t) in msg.blocks where t.hasPrefix("<task-notification>") {
                let n = TaskNotification.parse(t)
                if let id = n.toolUseId { bgEnded[id] = n.status }
            }
        }

        for (mLocal, msg) in messages.enumerated() {
            let mIdx = indexBase + mLocal
            // A subagent's own messages (they carry the Agent call's id) belong to its card, not
            // to the main feed: live, the CLI streams them into the session's output, and the
            // feed showed a background subagent's commands and replies as if Claude wrote them.
            if msg.parentToolUseId != nil { continue }
            let isSubagent = false
            if msg.role == "user" {
                var texts: [String] = []
                var imgs: [String] = []
                for block in msg.blocks {
                    switch block {
                    case .text(let t):
                        let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { texts.append(trimmed) }
                    case .image(_, let data):
                        if let d = data { imgs.append(d) }
                    default:
                        break
                    }
                }
                if !texts.isEmpty || !imgs.isEmpty {
                    let joined = texts.joined(separator: "\n\n")
                    flushActivityGroup()
                    flushWrapUp(latest: false)
                    if joined.hasPrefix("<side-sessions-event>") || joined.hasPrefix("Linked sessions now (status, not an instruction):") {
                        // clauded's note from side sessions (side_notes.rs): the notes, then Claude.app's event text.
                        appendNotice(id: msg.id.isEmpty ? "ss\(mIdx)" : msg.id, kind: "side_session",
                                     TranscriptNotice(label: "Side session update", mono: nil, trailing: nil, danger: false))
                    } else if joined.hasPrefix("<ci-monitor-event") {
                        appendNotice(id: msg.id.isEmpty ? "ci\(mIdx)" : msg.id, kind: "ci_monitor",
                                     TranscriptNotice(label: "Pull request update", mono: nil, trailing: nil, danger: false))
                    } else if joined.hasPrefix("<task-notification>") {
                        let n = TaskNotification.parse(joined)
                        appendNotice(id: msg.id.isEmpty ? "tn\(mIdx)" : msg.id, kind: "task_notification",
                                     TranscriptNotice(label: n.label, mono: nil, trailing: nil, danger: n.status == .failed))
                    } else if joined.hasPrefix("[Request interrupted by user") {
                        // The CLI's own marker, not a message: Claude.app words it "You stopped Claude's response"
                        // (`ion/ce60b45fd` `w`, `ion/c06cf64bb` `mh`).
                        appendNotice(id: msg.id.isEmpty ? "int\(mIdx)" : msg.id, kind: "interrupted",
                                     TranscriptNotice(label: "You stopped Claude\u{2019}s response", mono: nil, trailing: nil, danger: false))
                    } else if joined.hasPrefix("<artifact-content-authored-by-others/>") {
                        // Harness context for Claude, not something the user said (hidden in Claude.app too).
                    } else {
                        let prompt = UserPrompt.parse(joined)
                        if !prompt.isEmpty || !imgs.isEmpty {
                            rows.append(.userMessage(id: msg.id.isEmpty ? "u\(mIdx)" : msg.id, prompt: prompt, images: imgs))
                        }
                    }
                }
            } else if msg.role == "system" {
                for block in msg.blocks {
                    guard case .notice(let subtype, let level, let text, let data) = block else { continue }
                    flushActivityGroup()
                    if subtype == "host_card" {
                        rows.append(.hostCard(id: msg.id.isEmpty ? "sys\(mIdx)" : msg.id, card: HostCard(data: data)))
                        continue
                    }
                    appendNotice(id: msg.id.isEmpty ? "sys\(mIdx)" : msg.id, kind: subtype,
                                 TranscriptNotice.make(level: level, text: text, data: data))
                }
            } else if msg.role == "assistant" {
                let allAssistantText = msg.blocks.compactMap { b -> String? in
                    if case .text(let t) = b { return t }
                    return nil
                }.joined(separator: "\n\n")

                var lastProseRowIdx: Int? = nil

                for (bIdx, block) in msg.blocks.enumerated() {
                    let key = "\(msg.id.isEmpty ? "m\(mIdx)" : msg.id)-\(bIdx)"
                    switch block {
                    case .thinking(let th):
                        let trimmed = th.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            pendingSteps.append(ActivityStep(id: key, kind: .thinking(text: trimmed)))
                        }
                    case .toolUse(let tid, let name, let input):
                        // 1. Suppress internal setup calls just like Claude.app
                        if name == "mcp__visualize__read_me" || name.hasSuffix(":read_me") {
                            continue
                        }
                        if name == "Artifact" && input["action"]?.stringValue == "quickstart" && input["file_path"] == nil {
                            continue
                        }
                        // 2. Inline Imagine interactive HTML/SVG/Chart widget (mcp__visualize__show_widget)!
                        if name == "mcp__visualize__show_widget" || name.hasSuffix("show_widget"),
                           let code = input["widget_code"]?.stringValue ?? input["code"]?.stringValue,
                           !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            flushActivityGroup()
                            let wTitle = input["title"]?.stringValue ?? "Visual"
                            rows.append(.inlineWidget(id: tid.isEmpty ? key : tid, title: wTitle, widgetCode: code))
                            continue
                        }
                        // 2b. SendUserFile: the files are in the chat (Claude.app's send_to_user card).
                        if name == "SendUserFile" {
                            let paths: [String] = {
                                guard case .array(let arr) = input["files"] else { return [] }
                                return arr.compactMap { $0.stringValue ?? $0["path"]?.stringValue }.filter { !$0.isEmpty }
                            }()
                            if !paths.isEmpty {
                                flushActivityGroup()
                                rows.append(.sentFiles(id: tid.isEmpty ? key : tid, caption: input["caption"]?.stringValue ?? "", paths: paths))
                                continue
                            }
                        }
                        // 3. Inline clickable Artifact card!
                        if name == "Artifact", let fp = input["file_path"]?.stringValue, !fp.isEmpty {
                            flushActivityGroup()
                            let title = input["title"]?.stringValue ?? URL(fileURLWithPath: fp).lastPathComponent
                            let desc = input["description"]?.stringValue ?? ""
                            let icon = input["icon"]?.stringValue ?? "doc"
                            rows.append(.artifactCard(id: tid.isEmpty ? key : tid, title: title, description: desc, filePath: fp, icon: icon))
                            continue
                        }
                        // 4. Inline Wrap-Up quick-reply action buttons card (mcp__ccd_turn__wrap_up)!
                        if name == "mcp__ccd_turn__wrap_up" || name.hasSuffix("__wrap_up") || name == "WrapUp" {
                            let ask = (input["ask"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                            let recap = (input["recap"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                            var actions: [WrapUpAction] = []
                            if case .array(let arr) = input["actions"] {
                                for a in arr {
                                    guard let l = a["label"]?.stringValue, !l.isEmpty else { continue }
                                    let m = a["message"]?.stringValue ?? ""
                                    actions.append(WrapUpAction(label: l, message: m.isEmpty ? l : m))
                                }
                            }
                            // A recap alone draws nothing: the closing message says it (Claude.app "recap_only").
                            if !ask.isEmpty || !actions.isEmpty {
                                pendingWrapUp = (tid.isEmpty ? key : tid, ask, recap, actions)
                            }
                            continue
                        }
                        // 5a. update_plan without items moves the shown plan on (advance / done / start).
                        if name == "mcp__ccd_turn__update_plan" || name.hasSuffix("__update_plan"), input["items"] == nil,
                           let idx = rows.lastIndex(where: { if case .planChecklist = $0 { return true }; return false }),
                           case .planChecklist(let pid, let ptitle, var items) = rows[idx] {
                            var done: [Int] = []
                            if case .array(let d) = input["done"] { done = d.compactMap { $0.intValue } }
                            if case .bool(true) = input["advance"], let cur = items.firstIndex(where: { $0.status == .inProgress }) {
                                items[cur].status = .completed
                                if let next = items[(cur + 1)...].firstIndex(where: { $0.status == .pending }) { items[next].status = .inProgress }
                            }
                            for n in done where n >= 1 && n <= items.count { items[n - 1].status = .completed }
                            if let st = input["start"]?.intValue, st >= 1, st <= items.count {
                                for i in items.indices where items[i].status == .inProgress { items[i].status = .completed }
                                items[st - 1].status = .inProgress
                            }
                            rows[idx] = .planChecklist(id: pid, title: ptitle, items: items)
                            continue
                        }
                        // 5. Inline live Plan / Todo checklist card!
                        if (name == "TodoWrite" || name == "mcp__ccd_turn__update_plan" || name.hasSuffix("__update_plan") || name == "update_plan"),
                           let checklist = parsePlanChecklist(input: input), !checklist.isEmpty {
                            flushActivityGroup()
                            if let lastIdx = rows.indices.last, case .planChecklist = rows[lastIdx] {
                                rows[lastIdx] = .planChecklist(id: tid.isEmpty ? key : tid, title: nil, items: checklist)
                            } else {
                                rows.append(.planChecklist(id: tid.isEmpty ? key : tid, title: nil, items: checklist))
                            }
                            continue
                        }
                        // 5b. Sessions this one starts or proposes (Claude.app's side-session cards). An
                        // "offer" is the turn's question with Claude.app's two answers as reply buttons.
                        if name == "mcp__ccd_session__start_session" || name.hasSuffix("__start_session") {
                            let res = toolResults[tid]
                            if input["initiation"]?.stringValue == "offer", res?.1 != true {
                                let title = input["title"]?.stringValue ?? ""
                                pendingWrapUp = (tid.isEmpty ? key : tid, title.isEmpty ? "Start this as a new session?" : "Start \u{201C}\(title)\u{201D} as a new session?", "",
                                                 [WrapUpAction(label: "New session", message: "New session"), WrapUpAction(label: "Do it here", message: "Do it here")])
                                continue
                            }
                            let p = SessionProposal.parse(toolId: tid, input: input, result: res)
                            if p.error == nil, p.taskId != nil || p.startedSessionId != nil {
                                flushActivityGroup()
                                rows.append(.sessionProposal(id: tid.isEmpty ? key : tid, proposal: p))
                                continue
                            }
                        }
                        // 6. Chapter marker divider (mcp__ccd_session__mark_chapter)!
                        if name == "mcp__ccd_session__mark_chapter" || name.hasSuffix("__mark_chapter") {
                            let chTitle = input["title"]?.stringValue ?? input["name"]?.stringValue ?? input["summary"]?.stringValue ?? ""
                            if !chTitle.isEmpty {
                                flushActivityGroup()
                                rows.append(.chapterMarker(id: tid.isEmpty ? key : tid, title: chTitle))
                                continue
                            }
                        }
                        // 7. Collapsible Subagent Card (Agent / Task tool calls)!
                        if name == "Agent" || name == "Task" {
                            flushActivityGroup()
                            let desc = input["description"]?.stringValue ?? "Subagent task"
                            let sType = input["subagent_type"]?.stringValue ?? "general-purpose"
                            let sModel = input["model"]?.stringValue
                            let isBg: Bool = {
                                if case .bool(let b) = input["run_in_background"] { return b }
                                return false
                            }()
                            let prompt = input["prompt"]?.stringValue ?? ""
                            let res = toolResults[tid]
                            rows.append(.subagentCard(
                                id: tid.isEmpty ? key : tid,
                                description: desc,
                                subagentType: sType,
                                model: sModel,
                                isBackground: isBg,
                                prompt: prompt,
                                result: res?.0,
                                isError: res?.1 ?? false,
                                bgStatus: isBg ? bgEnded[tid] : nil
                            ))
                            continue
                        }
                        let (summary, detail, oldS, newS) = summarizeTool(name: name, input: input)
                        let res = toolResults[tid]
                        let stats: (Int, Int) = (oldS != nil && newS != nil)
                            ? MarkdownRenderer.diffStats(oldString: oldS!, newString: newS!)
                            : (0, 0)
                        pendingSteps.append(ActivityStep(
                            id: tid.isEmpty ? key : tid,
                            kind: .tool(ToolStep(
                                name: name,
                                summary: summary,
                                detail: detail,
                                oldStr: oldS,
                                newStr: newS,
                                added: stats.0,
                                removed: stats.1,
                                result: res?.0,
                                isError: res?.1 ?? false,
                                isSubagent: isSubagent,
                                filePath: input["file_path"]?.stringValue ?? input["notebook_path"]?.stringValue
                            ))
                        ))
                    case .text(let t):
                        let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { continue }
                        flushActivityGroup()
                        let segments = MarkdownRenderer.splitSegments(trimmed)
                        for (sIdx, seg) in segments.enumerated() {
                            switch seg {
                            case .prose(let p):
                                lastProseRowIdx = rows.count
                                rows.append(.assistantProse(id: "\(key)-p\(sIdx)", text: p, rawCopyText: nil, timestampLabel: nil, isStreaming: false))
                            case .mathProse(let p):
                                lastProseRowIdx = rows.count
                                rows.append(.assistantMathProse(id: "\(key)-m\(sIdx)", text: p, rawCopyText: nil, timestampLabel: nil))
                            case .codeBlock(let lang, let code):
                                rows.append(.assistantCodeBlock(id: "\(key)-c\(sIdx)", language: lang, code: code))
                            case .mermaid(let src):
                                rows.append(.assistantMermaid(id: "\(key)-mm\(sIdx)", source: src))
                            case .table(let headers, let trows):
                                rows.append(.assistantTable(id: "\(key)-t\(sIdx)", headers: headers, rows: trows))
                            }
                        }
                    default:
                        break
                    }
                }

                let nextIsUserOrEnd: Bool = {
                    if mLocal + 1 >= messages.count { return true }
                    for k in (mLocal + 1)..<messages.count {
                        let m = messages[k]
                        if m.role == "user" {
                            let hasHumanText = m.blocks.contains { b in
                                if case .text(let s) = b { return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                                return false
                            }
                            if hasHumanText { return true }
                        } else if m.role == "assistant" {
                            return false
                        }
                    }
                    return true
                }()

                if nextIsUserOrEnd, let lp = lastProseRowIdx, !allAssistantText.isEmpty {
                    let ts = formatRelativeTimestamp(msg.timestamp)
                    switch rows[lp] {
                    case .assistantProse(let id, let txt, _, _, let st):
                        rows[lp] = .assistantProse(id: id, text: txt, rawCopyText: allAssistantText, timestampLabel: ts, isStreaming: st)
                    case .assistantMathProse(let id, let txt, _, _):
                        rows[lp] = .assistantMathProse(id: id, text: txt, rawCopyText: allAssistantText, timestampLabel: ts)
                    default:
                        break
                    }
                }
            }
        }

        if !closing {
            flushActivityGroup()
            flushWrapUp(latest: false)
            return rows
        }
        if streaming.isEmpty {
            flushActivityGroup()
            flushWrapUp(latest: true)
        } else {
            for sb in streaming {
                if sb.blockType == "thinking" && !sb.text.isEmpty {
                    pendingSteps.append(ActivityStep(id: "stream-\(sb.blockIndex)", kind: .thinking(text: sb.text)))
                } else if sb.blockType == "tool_use" {
                    pendingSteps.append(ActivityStep(
                        id: sb.toolId ?? "stream-tool-\(sb.blockIndex)",
                        kind: .tool(ToolStep(
                            name: sb.toolName ?? "Tool",
                            summary: "Running\u{2026}",
                            detail: sb.text,
                            oldStr: nil,
                            newStr: nil,
                            added: 0,
                            removed: 0,
                            result: nil,
                            isError: false,
                            isSubagent: false,
                            filePath: nil
                        ))
                    ))
                } else if sb.blockType == "text" && !sb.text.isEmpty {
                    flushActivityGroup(streaming: false)
                    rows.append(contentsOf: streamTextRows(sb))
                }
            }
            flushActivityGroup(streaming: true)
        }

        return rows
    }

    /// The rows of a streaming text block, always the last rows `buildRows` emits for it.
    static func streamTextRows(_ sb: StreamingBlockSnapshot) -> [FeedRowItem] {
        let segments = MarkdownRenderer.splitSegments(sb.text, remember: false)
        return segments.enumerated().map { sIdx, seg in
            let isLast = sIdx == segments.count - 1
            switch seg {
            case .prose(let p):
                return .assistantProse(id: "stream-\(sb.blockIndex)-p\(sIdx)", text: p, rawCopyText: nil, timestampLabel: nil, isStreaming: isLast)
            case .mathProse(let p):
                return .assistantProse(id: "stream-\(sb.blockIndex)-mp\(sIdx)", text: p, rawCopyText: nil, timestampLabel: nil, isStreaming: isLast)
            case .codeBlock(let lang, let code):
                return .assistantCodeBlock(id: "stream-\(sb.blockIndex)-c\(sIdx)", language: lang, code: code)
            case .mermaid(let src):
                return .assistantMermaid(id: "stream-\(sb.blockIndex)-mm\(sIdx)", source: src)
            case .table(let headers, let trows):
                return .assistantTable(id: "stream-\(sb.blockIndex)-t\(sIdx)", headers: headers, rows: trows)
            }
        }
    }

    private static func parsePlanChecklist(input: JSONValue) -> [PlanChecklistItem]? {
        let arrVal = input["todos"] ?? input["items"] ?? input["steps"]
        guard case .array(let arr) = arrVal else { return nil }
        var out: [PlanChecklistItem] = []
        for entry in arr {
            let content = entry["content"]?.stringValue
                ?? entry["title"]?.stringValue
                ?? entry["subject"]?.stringValue
                ?? ""
            guard !content.isEmpty else { continue }
            let rawStatus = entry["status"]?.stringValue ?? "pending"
            let st: PlanChecklistItem.Status
            switch rawStatus {
            case "completed", "done": st = .completed
            case "in_progress", "active": st = .inProgress
            default: st = .pending
            }
            out.append(PlanChecklistItem(content: content, status: st))
        }
        return out
    }

    // Formatters are made once: building one per call was a third of a feed rebuild.
    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f
    }()
    private static let monthDay: DateFormatter = {
        let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("MMMd"); return f
    }()
    private static let monthDayYear: DateFormatter = {
        let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("MMMdyyyy"); return f
    }()
    private static let timeOnly: DateFormatter = {
        let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = .none; return f
    }()

    /// A record's timestamp never changes, so each string is parsed once (ISO8601DateFormatter is
    /// slow, and every rebuild asks for every assistant message).
    private static var timestampMemo: [String: Date?] = [:]
    private static func parsedTimestamp(_ raw: String) -> Date? {
        if let hit = timestampMemo[raw] { return hit }
        let d = isoFractional.date(from: raw) ?? isoPlain.date(from: raw)
        if timestampMemo.count > 20_000 { timestampMemo.removeAll() }
        timestampMemo[raw] = .some(d)
        return d
    }

    private static func formatRelativeTimestamp(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        guard let date = parsedTimestamp(raw) else { return nil }
        return relativeLabel(date)
    }

    /// The app's one relative date format (message timestamps, search results).
    static func relativeLabel(_ date: Date) -> String {
        // Claude.app (`ion/c10f0af0c` CLe, `ion/shared-22` Gm): under a minute "Just now", under a day
        // "{duration} ago" in narrow units ("5m", "2h 10m"), then "today|yesterday at {time}" or
        // "{date} at {time}" (the year only when it differs).
        let sec = Int(Date().timeIntervalSince(date))
        if sec < 60 { return "Just now" }
        if sec < 86400 {
            let mins = sec / 60
            let h = mins / 60, m = mins % 60
            let d = [h > 0 ? "\(h)h" : nil, m > 0 ? "\(m)m" : nil].compactMap { $0 }.joined(separator: " ")
            return "\(d) ago"
        }
        let cal = Calendar.current
        let t = timeOnly.string(from: date)
        if cal.isDateInToday(date) { return "today at \(t)" }
        if cal.isDateInYesterday(date) { return "yesterday at \(t)" }
        let df = cal.isDate(date, equalTo: Date(), toGranularity: .year) ? monthDay : monthDayYear
        return "\(df.string(from: date)) at \(t)"
    }

    /// Summary row text of a run (`ToolRunSummary`), or "Thought process" for thinking alone.
    private static func activityHeadline(steps: [ActivityStep], streaming: Bool) -> String {
        let tools = steps.compactMap { step -> ToolStep? in
            if case .tool(let t) = step.kind { return t }
            return nil
        }
        return ToolRunSummary.headline(tools) ?? (streaming ? "Thinking\u{2026}" : "Thought process")
    }

    private static func summarizeTool(name: String, input: JSONValue) -> (String, String, String?, String?) {
        switch name {
        case "Bash":
            let cmd = input["command"]?.stringValue ?? ""
            let desc = input["description"]?.stringValue
            return (desc ?? String(cmd.prefix(84)), "$ \(cmd)", nil, nil)
        case "Read":
            let path = input["file_path"]?.stringValue ?? ""
            return (URL(fileURLWithPath: path).lastPathComponent, path, nil, nil)
        case "Edit", "MultiEdit":
            let path = input["file_path"]?.stringValue ?? ""
            return (URL(fileURLWithPath: path).lastPathComponent, path, input["old_string"]?.stringValue, input["new_string"]?.stringValue)
        case "Write":
            let path = input["file_path"]?.stringValue ?? ""
            return (URL(fileURLWithPath: path).lastPathComponent, path, nil, String((input["content"]?.stringValue ?? "").prefix(20_000)))
        case "Grep":
            let pat = input["pattern"]?.stringValue ?? ""
            return ("\"\(pat)\"", input.prettyPrinted(), nil, nil)
        case "Glob":
            return (input["pattern"]?.stringValue ?? "", input.prettyPrinted(), nil, nil)
        case "Agent", "Task":
            let desc = input["description"]?.stringValue ?? input["subagent_type"]?.stringValue ?? "Subagent"
            return (desc, input["prompt"]?.stringValue ?? input.prettyPrinted(), nil, nil)
        default:
            let pretty = input.prettyPrinted()
            let first = pretty.components(separatedBy: "\n").prefix(2).joined(separator: " ")
            return (String(first.prefix(70)), pretty, nil, nil)
        }
    }
}

/// Rows are a function of the transcript, not of the window: building them walks every message
/// and block of the session, and `MainWindowView.body` re-runs on every sidebar-drag or window
/// resize tick. The cache keeps the last result and rebuilds only when the transcript really
/// changed. The fingerprint is O(1) (counts and the last message / streaming block), because the
/// transcript only grows at the end: new messages append, a streamed assistant message extends
/// its last block list, a tool result arrives as a new message, a reload swaps ids.
@MainActor
final class FeedRowsCache {
    static let shared = FeedRowsCache()
    private var key: Key?
    /// Text lengths of the streaming blocks before the last one, as of `cached`.
    private var streamBefore: [Int] = []
    private var cached: (rows: [FeedRowItem], userTurnRowIndices: [Int]) = ([], [])
    var lastRowId: String? { cached.rows.last?.id }
    /// Test hook (CLAUDE_NATIVE_TEST_NO_ROWS_CACHE=1) to measure the cost without the cache.
    private let disabled = ProcessInfo.processInfo.environment["CLAUDE_NATIVE_TEST_NO_ROWS_CACHE"] == "1"

    private struct Key: Equatable {
        var tabId: String
        var messageCount: Int
        var lastId: String
        var lastBlocks: Int
        var lastTextLength: Int
        var streamCount: Int
        var streamLength: Int
        var viewMode: TranscriptViewMode
    }

    func rows(tabId: String, messages: [TranscriptMessage], streaming: [StreamingBlockSnapshot], viewMode: TranscriptViewMode) -> (rows: [FeedRowItem], userTurnRowIndices: [Int]) {
        let last = messages.last
        let key = Key(
            tabId: tabId,
            messageCount: messages.count,
            lastId: last?.id ?? "",
            lastBlocks: last?.blocks.count ?? 0,
            lastTextLength: last?.blocks.reduce(0) { n, b in
                if case .text(let t) = b { return n + t.utf8.count }
                if case .toolResult(_, let c, _) = b { return n + c.utf8.count }
                return n
            } ?? 0,
            streamCount: streaming.count,
            streamLength: streaming.reduce(0) { $0 + $1.text.utf8.count },
            viewMode: viewMode
        )
        if !disabled, key == self.key { return cached }
        // A token only grows the last text block: everything before its rows is unchanged, so
        // only that block's rows are rebuilt (buildRows emits them last; see streamTextRows).
        if !disabled, var k = self.key, let sb = streaming.last, sb.blockType == "text", !sb.text.isEmpty {
            k.streamLength = key.streamLength
            let tag = "stream-\(sb.blockIndex)-"
            let isBlockRow = { (r: FeedRowItem) -> Bool in r.id.split(separator: "-", maxSplits: 1).last?.hasPrefix(tag) ?? false }
            let n = cached.rows.reversed().prefix(while: isBlockRow).count
            let before = streaming.dropLast().map(\.text.utf8.count)
            if k == key, n > 0, before == streamBefore {
                let rows = Array(cached.rows.dropLast(n)) + FeedBuilder.streamTextRows(sb)
                self.key = key
                cached = (rows, cached.userTurnRowIndices)
                streamBefore = before
                return cached
            }
        }
        let rows = disabled ? FeedBuilder.buildRows(messages: messages, streaming: streaming, viewMode: viewMode)
                            : incremental(tabId: tabId, messages: messages, streaming: streaming, viewMode: viewMode)
        let turns = rows.enumerated().compactMap { $0.element.isUserTurn ? $0.offset : nil }
        streamBefore = streaming.dropLast().map(\.text.utf8.count)
        self.key = key
        cached = (rows, turns)
        return cached
    }

    /// The rows of every finished turn, built once: a tool call, a result or a status in the open turn
    /// rebuilt all 1500 messages' rows (16 % of the main thread per event, sample 2026-12-04). Only
    /// the turn that is open now is rebuilt; the turns before it are kept while they are the same
    /// messages (count, last id, block count).
    private struct Prefix: Equatable {
        var tabId: String
        var viewMode: TranscriptViewMode
        var count: Int
        var lastId: String
        var blocks: Int
    }
    private var prefix: (key: Prefix, rows: [FeedRowItem])?

    func incremental(tabId: String, messages: [TranscriptMessage], streaming: [StreamingBlockSnapshot], viewMode: TranscriptViewMode) -> [FeedRowItem] {
        var b = messages.count - 1
        while b > 0, !FeedBuilder.isTurnStart(messages[b]) { b -= 1 }
        guard b > 0 else { return FeedBuilder.buildRows(messages: messages, streaming: streaming, viewMode: viewMode) }
        let key = Prefix(tabId: tabId, viewMode: viewMode, count: b, lastId: messages[b - 1].id,
                         blocks: messages[..<b].reduce(0) { $0 + $1.blocks.count })
        let head: [FeedRowItem]
        if let p = prefix, p.key == key { head = p.rows } else {
            head = FeedBuilder.buildRows(messages: Array(messages[..<b]), streaming: [], viewMode: viewMode, closing: false)
            prefix = (key, head)
        }
        return head + FeedBuilder.buildRows(messages: Array(messages[b...]), streaming: streaming, viewMode: viewMode, indexBase: b)
    }
}

/// Test probe (tools/ax/t.sh rowcost): builds each row of `rows` off screen at `width` and times
/// building plus sizing, per row kind. Measures what one row costs the first time it scrolls in.
@MainActor
enum FeedRowProbe {
    static func cost(rows: [FeedRowItem], width: CGFloat, isDark: Bool) -> String {
        var byKind: [String: (n: Int, ms: Double, max: Double)] = [:]
        for item in rows {
            let kind = String(item.stableId.prefix { $0 != "-" })
            let t0 = CFAbsoluteTimeGetCurrent()
            let host = NSHostingView(rootView: FeedRowView(
                item: item, tabId: "probe", isLastRow: false, turnRunning: false, isDark: isDark, isExpanded: false,
                thinkingOpenByDefault: false, openSteps: [], onToggleExpand: {}, onToggleStep: { _ in },
                onSelectionSettled: { _ in }, onFork: nil, onRewind: nil, onTogglePin: nil, onSendPrompt: nil,
                onOpenArtifact: nil, onQuote: nil, onOpenLightbox: nil).frame(width: width))
            host.frame = NSRect(x: 0, y: 0, width: width, height: 10) // zoom:raw
            let h = host.fittingSize.height
            host.frame.size.height = h
            host.layoutSubtreeIfNeeded()
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            var e = byKind[kind] ?? (0, 0, 0)
            e.n += 1; e.ms += ms; e.max = max(e.max, ms)
            byKind[kind] = e
        }
        let total = byKind.values.reduce(0) { $0 + $1.ms }
        return String(format: "ok rows=%d total=%.0f ms\n", rows.count, total) + byKind.sorted { $0.value.ms > $1.value.ms }
            .map { String(format: "%@ n=%d avg=%.1f max=%.1f sum=%.0f", $0.key, $0.value.n, $0.value.ms / Double($0.value.n), $0.value.max, $0.value.ms) }
            .joined(separator: "\n")
    }
}

/// Lightweight in-memory LRU cache so animated sidebar/window resizes never re-parse Markdown or highlight code.
@MainActor
final class RenderedTextCache {
    static let shared = RenderedTextCache()
    private var proseNSCache: [String: NSAttributedString] = [:]
    private var codeCache: [String: AttributedString] = [:]

    func prose(key rawKey: String, text: String, isDark: Bool, isStreaming: Bool) -> NSAttributedString {
        let key = "\(UIZoom.factor)|\(rawKey)"  // fonts inside depend on the zoom
        if !isStreaming, let hit = proseNSCache[key] { return hit }
        let ns = Self.renderAnswer(text, isDark: isDark, isStreaming: isStreaming)
        if !isStreaming {
            if proseNSCache.count > 600 { proseNSCache.removeAll(keepingCapacity: true) }
            proseNSCache[key] = ns
        }
        return ns
    }

    /// An answer's prose as the feed draws it (a growing one ends with the dot). Pure, so the AppKit
    /// feed's native prose rows render it off the main thread with the very same code.
    nonisolated static func renderAnswer(_ text: String, isDark: Bool, isStreaming: Bool) -> NSAttributedString {
        let ns = NSMutableAttributedString(attributedString: MarkdownRenderer.renderProse(text, isDark: isDark))
        if isStreaming {
            ns.append(NSAttributedString(string: " \u{25CF}", attributes: [
                .foregroundColor: ClaudeTheme.accentNS,
                .font: NSFont.systemFont(ofSize: 10.z)
            ]))
        }
        return ns
    }

    /// Thinking is markdown in the step body's inherited typography: `text-body text-secondary`.
    /// Drawn by the same text view as answers, so quote bars, rules and code boxes match.
    func thinking(key rawKey: String, text: String, isDark: Bool, isStreaming: Bool) -> NSAttributedString {
        let key = "\(UIZoom.factor)|th|\(isDark)|\(rawKey)"
        if !isStreaming, let hit = proseNSCache[key] { return hit }
        let ns = MarkdownRenderer.renderProse(text, isDark: isDark, fontSize: ClaudeType.body.size, color: ClaudeTheme.textSecondaryNS)
        if !isStreaming {
            if proseNSCache.count > 600 { proseNSCache.removeAll(keepingCapacity: true) }
            proseNSCache[key] = ns
        }
        return ns
    }

    func code(key rawKey: String, code: String, language: String, isDark: Bool) -> AttributedString {
        let key = "\(UIZoom.factor)|\(rawKey)"
        if let hit = codeCache[key] { return hit }
        let ns = SyntaxHighlighter.highlight(code: code, language: language, isDark: isDark, font: MarkdownRenderer.codeFont)
        let attr = (try? AttributedString(ns, including: \.appKit)) ?? AttributedString(code)
        if codeCache.count > 300 { codeCache.removeAll(keepingCapacity: true) }
        codeCache[key] = attr
        return attr
    }
}

/// Why the feed has its own two layouts (2026-12-03, measured on the owner's 240 MB session, 300
/// rows, tools/ax/t.sh bench / sbench / scrollbench): a window resize cost 17 ms median and 31 ms
/// p95, a sidebar drag p95 25-28 ms, although the column width often stayed 740. The profile was
/// SwiftUI's `explicitAlignment` and `sizeThatFits` walking every built row:
/// `.frame(maxWidth: .infinity)` centred the column by asking it for its alignment guides, and a
/// stack answers that by asking each child, down through every row. `FeedColumn` places the
/// column by arithmetic and `FeedBarrier` answers alignment queries for a row without descending
/// into it (a `Layout` returns nil by default). After: resize 13 ms median, 15 p95; sidebar 6.6
/// median, 14 p95.
///
/// Rejected the same day, measured: a windowed feed in the style of Claude.app's TanStack
/// virtualizer (only on-screen rows exist, heights cached per width, anchor-corrected scroll).
/// Rows here are expensive to build (each prose block is an NSTextView with TextKit layout) and
/// SwiftUI cannot reuse a built row the way NSTableView reuses cells, so building rows on every
/// scroll cost more than LazyVStack keeping them: scroll 12 ms median vs 0.2, resize 35 vs 13,
/// memory 250 MB vs 169. A windowed feed pays off only with cell reuse (NSTableView or
/// NSCollectionView with reusable text views).
///
/// The transcript feed: a SwiftUI LazyVStack.
struct MessageListView: View {
    let tabId: String
    let rows: [FeedRowItem]
    let viewMode: TranscriptViewMode
    let scrollToBottomTrigger: Int
    let scrollToRowRequest: (row: Int, nonce: Int)?
    /// History search: scroll to the row of this record and flash it (SearchReveal).
    var revealRequest: (uuid: String, nonce: Int)? = nil
    @Binding var showJumpToBottom: Bool
    /// Index of the row at the top of the view (the chapter rail's active mark).
    let readingPos: FeedReadingPosition
    var onFork: (() -> Void)? = nil
    var onRewind: ((String) -> Void)? = nil
    var onTogglePin: (() -> Void)? = nil
    var onSendPrompt: ((String) -> Void)? = nil
    var onOpenArtifact: ((String) -> Void)? = nil
    var onQuote: ((String, String?) -> Void)? = nil
    var onAskSideChat: ((String) -> Void)? = nil
    /// "Dictate a reply" on a selection: quote it, then dictate into the composer.
    var onDictateReply: (() -> Void)? = nil
    var onOpenLightbox: ((LightboxState) -> Void)? = nil
    var onOpenSessionLink: ((String) -> Void)? = nil
    /// Older messages exist on disk; `onReachTop` asks for the next page when the top shows.
    var hasOlder: Bool = false
    /// The turn is running: a `TurnStatus` row closes the feed ("Working…" + timer).
    var tail = FeedTail()
    var onReachTop: (() -> Void)? = nil
    /// The rows with the live streaming text, read by the AppKit engine on every token without a
    /// SwiftUI pass (StreamText).
    var liveRows: (() -> [FeedRowItem])? = nil
    /// Passed to rows hosted outside this view's hierarchy (the AppKit feed); not observed here.
    var appState: AppState? = nil

    @Environment(\.colorScheme) private var colorScheme
    /// Which rows and steps the reader opened: a plain box, not SwiftUI state, so an open or close
    /// in the AppKit feed goes straight to the engine and no SwiftUI pass runs over the window (it
    /// was most of the toggle frame). The classic feed re-renders through `toggleTick`.
    @State private var toggles = FeedToggles()
    @State private var toggleTick = 0
    /// The message being edited is drawn by the hosted bubble (its editor), the others natively.
    @ObservedObject private var edit = EditController.shared
    @State private var selection: TextSelectionInfo?
    @State private var anchorId: String?
    @State private var topRowId: String?
    @State private var atEnd = true
    @State private var userAway = false
    @State private var lastWidthChange = Date.distantPast
    @State private var mouseMonitor: Any?
    /// Asks FeedScrollKeeper to go to the end and follow it (a session opened, the jump button).
    @State private var endAsk = 0
    /// True from the moment an older page is asked for until it is laid out: the feed then keeps
    /// its distance from the end while the content grows above, which is the reading place.
    @State private var pagingOlder = false
    /// True for a moment after an older page went in, while its layout settles (FeedScrollKeeper).
    @State private var keepingInsert = false
    @State private var pageAsk = 0
    /// The row flashed after a search jump.
    @State private var flashId: String?
    /// The last scroll offset, in a plain box so recording it on every frame updates no view.
    @State private var lastOffset = OffsetBox()
    /// The newest rows for closures that live in hosted rows longer than one render (the lightbox gallery).
    @State private var rowsBox = RowsBox()
    @ObservedObject private var freeze = FeedFreeze.shared
    @ObservedObject private var bench = FeedBench.shared
    @AppStorage(TranscriptWidth.defaultsKey, store: Prefs.store) private var widthChoice = TranscriptWidth.narrow.rawValue

    private var isDark: Bool { colorScheme == .dark }

    @ViewBuilder
    private func feedRow(_ item: FeedRowItem) -> some View {
        rowView(item)
        .modifier(FeedBarrier())
        .modifier(BenchProbe(id: item.stableId))
        .background { SearchFlash(on: flashId == item.stableId) }
        .id(item.stableId)
    }

    /// The reader opens or closes a row. The AppKit feed animates the row itself (one layout, then
    /// Core Animation); SwiftUI content jumps to its end state so it is measured once. The classic
    /// feed animates in SwiftUI.
    private func toggleRow(_ id: String, opening: Bool, _ change: () -> Void) {
        if bench.engine == .appkit, let e = toggles.engine {
            FeedMotion.pending[id] = opening
            change()
            e.refreshNow()
        } else {
            withAnimation(ClaudeMotion.reveal) { change(); toggleTick &+= 1 }
        }
    }

    private func rowView(_ item: FeedRowItem) -> FeedRowView {
        FeedRowView(
            item: item,
            tabId: tabId,
            isLastRow: item.id == rows.last?.id,
            turnRunning: tail.working,
            isDark: isDark,
            isExpanded: toggles.expanded.contains(item.stableId) || (viewMode == .thinking && isThinkingOnly(item)),
            thinkingOpenByDefault: viewMode == .thinking || viewMode == .verbose,
            openSteps: toggles.steps,
            onToggleExpand: {
                toggleRow(item.stableId, opening: !toggles.expanded.contains(item.stableId)) {
                    if toggles.expanded.contains(item.stableId) {
                        toggles.expanded.remove(item.stableId)
                    } else {
                        toggles.expanded.insert(item.stableId)
                    }
                }
            },
            onToggleStep: { id in
                toggleRow(item.stableId, opening: !toggles.steps.contains(id)) {
                    if toggles.steps.contains(id) { toggles.steps.remove(id) } else { toggles.steps.insert(id) }
                }
            },
            onSelectionSettled: { selection = $0 },
            onFork: onFork,
            onRewind: onRewind,
            onTogglePin: onTogglePin,
            onSendPrompt: onSendPrompt,
            onOpenArtifact: onOpenArtifact,
            onQuote: onQuote,
            onOpenLightbox: onOpenLightbox.map { open in { [rowsBox] item in open(LightboxGallery.state(rowsBox.rows, opening: item)) } }
        )
    }

    /// Scroll to the row that holds the requested record and flash it. The lazy stack estimates the
    /// heights of rows it has not laid out, so the jump is repeated while the layout settles; a
    /// request whose row is not in the loaded rows (yet) is retried, then left for the next one.
    private func revealRow(_ proxy: ScrollViewProxy, attempt: Int) {
        guard let req = revealRequest, req.nonce > SearchReveal.shared.consumed else { return }
        let delays = [0.15, 0.4, 0.9]
        guard let row = rows.first(where: { $0.stableId.contains(req.uuid) }) else {
            if attempt < delays.count - 1 {
                DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt]) { revealRow(proxy, attempt: attempt + 1) }
            }
            return
        }
        userAway = true
        let id = row.stableId
        for (i, d) in delays.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + d) {
                topRowId = id
                proxy.scrollTo(id, anchor: .center)
                if i == delays.count - 1 {
                    SearchReveal.shared.consume(req.nonce)
                    withAnimation(ClaudeMotion.snap) { flashId = id }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                        withAnimation(ClaudeMotion.reveal) { if flashId == id { flashId = nil } }
                    }
                }
            }
        }
    }

    private func askOlderPage() {
        guard !pagingOlder else { return }
        pagingOlder = true
        pageAsk &+= 1
        let ask = pageAsk
        onReachTop?()
        // No page came (failed read): let the next scroll ask again.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { if pageAsk == ask, !keepingInsert { pagingOlder = false } }
    }

    var body: some View {
        let _ = FeedBench.note(rows)
        let _ = { rowsBox.rows = rows }()
        let _ = toggleTick
        Group {
            if bench.engine == .appkit { appKitFeed } else { swiftUIFeed }
        }
        .onChange(of: selection) { _, sel in showSelectionPill(sel) }
        .onAppear {
            // A press anywhere else dismisses the pill (a press on a prose block re-settles it).
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
                if selection != nil, event.window !== SelectionPillPanel.shared.window,
                   !(event.window?.contentView?.hitTest(event.locationInWindow) is SelectionTextView) {
                    selection = nil
                }
                return event
            }
        }
        .onDisappear {
            if let m = mouseMonitor { NSEvent.removeMonitor(m) }
            mouseMonitor = nil
            SelectionPillPanel.shared.hide()
        }
        .environment(\.openURL, OpenURLAction { url in
            let raw = url.absoluteString
            let scheme = url.scheme?.lowercased() ?? ""
            if raw.hasPrefix("#") || raw.contains("local_") || scheme == "claude" || scheme == "session" {
                onOpenSessionLink?(raw)
                return .handled
            }
            if ["http", "https", "mailto", "file"].contains(scheme) {
                NSWorkspace.shared.open(url)
                return .handled
            }
            onOpenSessionLink?(raw)
            return .handled
        })
    }

    /// Links in rows: session links open in the app, web and file links in their apps.
    private var feedOpenURL: OpenURLAction {
        OpenURLAction { url in
            let raw = url.absoluteString
            let scheme = url.scheme?.lowercased() ?? ""
            if raw.hasPrefix("#") || raw.contains("local_") || scheme == "claude" || scheme == "session" {
                onOpenSessionLink?(raw)
                return .handled
            }
            if ["http", "https", "mailto", "file"].contains(scheme) {
                NSWorkspace.shared.open(url)
                return .handled
            }
            onOpenSessionLink?(raw)
            return .handled
        }
    }

    private func backgroundToolId(for item: FeedRowItem) -> String? {
        let lastId = FeedRowsCache.shared.lastRowId ?? rows.last?.id
        guard tail.working, item.id == lastId,
              case .activityGroup(_, _, let steps, _, false) = item,
              let last = steps.last, case .tool(let t) = last.kind,
              t.category == .bash, t.result == nil else { return nil }
        return last.id
    }

    /// What a row depends on besides its item; a change draws and measures it again.
    private func rowVariant(_ item: FeedRowItem) -> Int {
        var h = Hasher()
        h.combine(isDark)
        h.combine(toggles.expanded.contains(item.stableId) || (viewMode == .thinking && isThinkingOnly(item)))
        h.combine(viewMode == .thinking || viewMode == .verbose)
        h.combine(flashId == item.stableId)
        if case .userMessage(let mid, _, _) = item { h.combine(edit.editing?.messageId == mid) }
        if case .activityGroup(_, _, let steps, _, _) = item {
            h.combine(backgroundToolId(for: item))
            for st in steps where toggles.steps.contains(st.id) { h.combine(st.id) }
        }
        if case .subagentCard = item { h.combine(toggles.steps.contains(item.stableId)) }
        if case .wrapUpCard(_, _, _, _, true) = item { h.combine(tail.working) }
        return h.finalize()
    }

    private var tailKey: Int {
        var h = Hasher()
        h.combine(tail.working)
        h.combine(tail.compactingSince)
        h.combine(tail.sessionId)
        for q in tail.queued { h.combine(q.id) }
        return h.finalize()
    }

    /// The AppKit feed (AppKitFeed.swift): the same rows, hosted by an engine that owns the scroll
    /// position and measures every row before placing it.
    private var appKitFeed: some View {
        let state = appState
        let open = feedOpenURL
        return AppKitFeedView(
            rows: rows,
            liveRows: liveRows,
            hosting: AppKitRowHosting(
                content: { item in
                    let row = feedRow(item).environment(\.openURL, open)
                    return state.map { AnyView(row.environment($0)) } ?? AnyView(row)
                },
                variant: rowVariant,
                tail: {
                    let t = VStack(alignment: .leading, spacing: 6.z) {
                        ForEach(tail.queued) { QueuedMessageRow(tabId: tabId, message: $0) }
                        if tail.working || tail.compactingSince != nil { TurnStatusRow(compactingSince: tail.compactingSince).padding(.top, 6.z) }
                    else if let st = appState, let sid = tail.sessionId { BackgroundStatusLine(store: st.bgTasks, sessionId: sid).padding(.top, 6.z) }
                        Color.clear.frame(height: 12.z)
                    }
                    return state.map { AnyView(t.environment($0)) } ?? AnyView(t)
                }(),
                tailKey: tailKey,
                native: { item in
                    guard FeedBench.nativeProse else { return nil }
                    switch item {
                    case .assistantProse(_, let text, let raw, _, let streaming):
                        guard FeedBench.nativeProseText else { return nil }
                        return .prose(FeedProseSpec(
                            source: FeedProseSource(text: text, isDark: isDark, streaming: streaming),
                            bar: raw != nil && !streaming ? rowView(item).nativeBar() : nil
                        ))
                    case .activityGroup(_, let headline, let steps, let paths, let streaming):
                        // Only runs with inline image thumbnails stay hosted; streaming runs and
                        // the active last run (with optional RunInBackgroundButton) stay native.
                        let open = toggles.expanded.contains(item.stableId) || (viewMode == .thinking && isThinkingOnly(item))
                        guard paths.isEmpty else { return nil }
                        let bgToolId = backgroundToolId(for: item)
                        var cells: [FeedActivityCell]?
                        if open {
                            let thinkingOpen = viewMode == .thinking || viewMode == .verbose
                            let anyOpen = steps.contains { st in
                                var byDefault = false
                                if case .thinking = st.kind { byDefault = thinkingOpen }
                                return byDefault != toggles.steps.contains(st.id)
                            }
                            if anyOpen, !FeedBench.nativeSteps { return nil }
                            if steps.count == 1, case .thinking(let text) = steps[0].kind {
                                if anyOpen || streaming { return nil }
                                // A lone thought opens as its text (ThoughtPanel), under the same header.
                                let sid = item.stableId
                                return .prose(FeedProseSpec(
                                    source: FeedProseSource(text: text, isDark: isDark, streaming: false, style: .thought),
                                    bar: FeedBar(items: [.copy(label: "Copy as quote", text: { ThinkingBody.quote(text) })], reveal: .user),
                                    header: FeedActivitySpec(headline: headline, toggle: {
                                        toggleRow(sid, opening: false) { toggles.expanded.remove(sid) }
                                    }, open: true)))
                            }
                            cells = steps.map { st in
                                var byDefault = false
                                if case .thinking = st.kind { byDefault = thinkingOpen }
                                let body = byDefault != toggles.steps.contains(st.id) ? FeedStepBody.of(st, isDark: isDark) : nil
                                switch st.kind {
                                case .thinking: return FeedActivityCell(id: st.id, label: "Thought process", failed: false, diff: nil, body: body)
                                case .tool(let t):
                                    return FeedActivityCell(id: st.id, label: ToolRunSummary.stepLabel(t), failed: t.isError && t.category != .bash,
                                                            diff: t.added > 0 || t.removed > 0 ? "+\(t.added) -\(t.removed)" : nil, body: body)
                                }
                            }
                        }
                        let sid = item.stableId
                        return .activity(FeedActivitySpec(headline: headline, toggle: {
                            toggleRow(sid, opening: !open) { if open { toggles.expanded.remove(sid) } else { toggles.expanded.insert(sid) } }
                        }, cells: cells, toggleStep: { id in
                            toggleRow(sid, opening: !toggles.steps.contains(id)) {
                                if toggles.steps.contains(id) { toggles.steps.remove(id) } else { toggles.steps.insert(id) }
                            }
                        }, streaming: streaming, background: bgToolId.map { .init(tabId: tabId, toolUseId: $0) }, state: state))
                    case .assistantCodeBlock(let id, let language, let code):
                        return .block(.code(FeedCodeBlock(id: id, language: language, code: code, isDark: isDark)))
                    case .assistantTable(let id, let headers, let trows):
                        return .block(.table(FeedTableBlock(id: id, headers: headers, rows: trows, isDark: isDark)))
                    case .planChecklist(let id, let title, let items):
                        return .block(.plan(FeedPlanBlock(id: id, title: title, items: items, isDark: isDark)))
                    case .userMessage(let mid, let prompt, let images):
                        // The plain bubble (one text part, nothing attached, not being edited) is
                        // drawn natively; images, attachments, quotes and the editor stay hosted.
                        guard FeedBench.nativeProseText, images.isEmpty, prompt.attachments.isEmpty, prompt.parts.count == 1,
                              prompt.parts[0].kind == .text, edit.editing?.messageId != mid else { return nil }
                        let m = UserTextMetrics.current()
                        return .prose(FeedProseSpec(
                            source: FeedProseSource(text: prompt.parts[0].text, isDark: isDark, streaming: false, style: .user,
                                                    pitch: m.pitch, first: m.first),
                            bar: UserBubbleActions.bar(prompt: prompt, messageId: mid, state: state,
                                                       onFork: onFork, onRewind: onRewind.map { cb in { cb(mid) } })
                        ))
                    default:
                        return nil
                    }
                },
                onSettle: { selection = $0 },
                openURL: { open($0) }
            ),
            column: bench.columnOverride ?? (TranscriptWidth(rawValue: widthChoice) ?? .narrow).measure,
            held: freeze.heldWidth,
            toggles: toggles,
            onReachTop: hasOlder ? { askOlderPage() } : nil,
            endNonce: scrollToBottomTrigger &+ endAsk,
            rowRequest: scrollToRowRequest,
            reveal: revealRequest,
            callbacks: AppKitFeedCallbacks(
                // Deferred a turn: the engine reports from inside updateNSView (a session opened, rows
                // changed), and state written during a view update is dropped (the jump button stayed
                // after switching from a scrolled session).
                atEnd: { end in
                    DispatchQueue.main.async {
                        if showJumpToBottom == end { showJumpToBottom = !end }
                        if end { readingPos.set(rows.count); userAway = false }
                    }
                },
                topRow: { i in DispatchQueue.main.async { readingPos.set(i) } },
                scrolled: { if selection != nil { selection = nil } },
                revealed: { _, nonce in
                    DispatchQueue.main.async {
                        SearchReveal.shared.consume(nonce)
                    }
                }
            )
        )
        .overlay(alignment: .top) {
            if pagingOlder { ProgressView().controlSize(.small).padding(.top, 10.z) }
        }
        .onReceive(bench.toggle) { id in
            // Test hook "steps:<row id>": the run opened with every step open.
            if id.hasPrefix("steps:") {
                let rid = String(id.dropFirst(6))
                guard let row = rows.first(where: { $0.stableId == rid }), case .activityGroup(_, _, let steps, _, _) = row else { return }
                toggleRow(rid, opening: true) { toggles.expanded.insert(rid); for st in steps { toggles.steps.insert(st.id) } }
                return
            }
            toggleRow(id, opening: !toggles.expanded.contains(id)) { if toggles.expanded.contains(id) { toggles.expanded.remove(id) } else { toggles.expanded.insert(id) } }
        }
        // A page of older messages arrived.
        .onChange(of: rows.first?.stableId) { _, _ in pagingOlder = false }
        .onChange(of: scrollToBottomTrigger) { _, _ in showJumpToBottom = false }
    }

    private var swiftUIFeed: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 6.z) {
                    ForEach(rows) { item in feedRow(item) }

                    ForEach(tail.queued) { QueuedMessageRow(tabId: tabId, message: $0) }
                    if tail.working || tail.compactingSince != nil { TurnStatusRow(compactingSince: tail.compactingSince).padding(.top, 6.z) }
                    else if let st = appState, let sid = tail.sessionId { BackgroundStatusLine(store: st.bgTasks, sessionId: sid).padding(.top, 6.z) }

                    Color.clear
                        .frame(height: 12.z)
                        .id("__feed_bottom__")
                }
                // On the LazyVStack itself: on the column wrapper below, the rows stop being scroll
                // targets and `topRowId` stays nil (the reading place was lost on re-wraps and pages).
                .scrollTargetLayout()
                .padding(.top, 14.z)
                .padding(.bottom, 12.z)
                .parity("feed.column")
                .modifier(FeedColumn(measure: bench.columnOverride ?? (TranscriptWidth(rawValue: widthChoice) ?? .narrow).measure, held: freeze.heldWidth))
                .coordinateSpace(.named("feedDoc"))
                .background(FeedScrollKeeper(inserting: keepingInsert, toEnd: endAsk, release: revealRequest?.nonce ?? 0))
            }
            .scrollPosition(id: $topRowId, anchor: .top)
            // A chat opens at its end. SwiftUI's own initial anchor; the onAppear jump below alone
            // raced the first layout and often left the view at the top.
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            // The loader sits over the feed, not in it: a row in the feed would itself become the
            // top row that scrollPosition keeps in place, holding the view at the very top while
            // the older page goes in above the row being read.
            .overlay(alignment: .top) {
                if pagingOlder {
                    ProgressView().controlSize(.small).padding(.top, 10.z)
                }
            }
            .onReceive(bench.toggle) { id in
                toggleRow(id, opening: !toggles.expanded.contains(id)) { if toggles.expanded.contains(id) { toggles.expanded.remove(id) } else { toggles.expanded.insert(id) } }
            }
            .onChange(of: topRowId) { _, id in
                // The row at the top is the reading position; it is not updated while the width is
                // changing, because then the position moves only as a side effect of re-wrapping.
                if Date().timeIntervalSince(lastWidthChange) > 0.3, let id, id != "__feed_bottom__" { anchorId = id }
                if let id, !atEnd { readingPos.set(rows.firstIndex(where: { $0.stableId == id }) ?? rows.count) }
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.width } action: { old, new in
                guard old != new, old > 0, freeze.heldWidth == nil else { return }
                lastWidthChange = Date()
                // Width changes (sidebar drag, window resize, panels) re-wrap every row and change the
                // content height. At the end FeedScrollKeeper keeps it there; elsewhere the row that
                // was at the top stays where it was.
                if !atEnd, let id = anchorId {
                    proxy.scrollTo(id, anchor: .top)
                }
            }
            .onScrollGeometryChange(for: Bool.self) { $0.contentSize.height - $0.containerSize.height - $0.contentOffset.y < 40.z } action: { _, end in
                // At the end the last chapter is the active one, whatever row scrollPosition reports.
                atEnd = end
                if showJumpToBottom == end { showJumpToBottom = !end }
                if end { readingPos.set(rows.count); userAway = false }
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { old, new in
                if selection != nil { selection = nil }
                // The previous page loads when the reader scrolls up to within a screen of the top.
                // Only a scroll towards the top counts, so opening a session (laid out from the top,
                // then moved to the bottom) loads nothing extra.
                lastOffset.y = new
                if new < old - 1 { userAway = true }   // the reader scrolled up: the tail must not pull them down
                if hasOlder, new < old, new < 800.z { askOlderPage() }
            }
            .onChange(of: rows.first?.stableId) { _, _ in
                // The page is in: FeedScrollKeeper holds the rows being read still while its layout
                // settles (the first passes use estimated heights, then real ones).
                guard pagingOlder else { return }
                keepingInsert = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    keepingInsert = false
                    pagingOlder = false
                    // Still at the top (the reader kept scrolling up while the page went in): the
                    // next page now, since a view resting at offset 0 sends no further scroll.
                    if hasOlder, lastOffset.y < 800.z { askOlderPage() }
                }
            }
            .onChange(of: rows.isEmpty) { _, empty in
                // A session's rows arrived (open, switch, reload): start at the end and follow it.
                guard !empty else { return }
                endAsk &+= 1
                // Through the scrollPosition binding itself: it owns the position while it holds a
                // row id, so a ScrollViewReader jump was undone. The end spacer at the top anchor
                // clamps to the end of the feed.
                DispatchQueue.main.async {
                    topRowId = "__feed_bottom__"
                    readingPos.set(rows.count)
                    proxy.scrollTo("__feed_bottom__", anchor: .bottom)
                }
            }
            // New rows, a growing reply, the tail rows: FeedScrollKeeper follows the end while it shows.
            .onChange(of: scrollToBottomTrigger) { _, _ in
                topRowId = "__feed_bottom__"
                proxy.scrollTo("__feed_bottom__", anchor: .bottom)
                endAsk &+= 1
                showJumpToBottom = false
            }
            .modifier(RevealHook(nonce: revealRequest?.nonce ?? 0) { revealRow(proxy, attempt: 0) })
            .onChange(of: scrollToRowRequest?.nonce ?? 0) { _, _ in
                if let req = scrollToRowRequest, req.row >= 0 && req.row < rows.count {
                    withAnimation(ClaudeMotion.reveal) {
                        proxy.scrollTo(rows[req.row].stableId, anchor: .top)
                    }
                }
            }
        }
    }

    /// The selection toolbar, in a child panel above the selection (SelectionPillPanel says why).
    private func showSelectionPill(_ sel: TextSelectionInfo?) {
        guard let sel, let win = NSApp.window(withWindowNumber: sel.windowNumber) else {
            SelectionPillPanel.shared.hide()
            return
        }
        SelectionPillPanel.shared.show(
            SelectionPillView(
                onAskSideChat: {
                    onAskSideChat?(sel.text)
                    selection = nil
                },
                onQuote: {
                    onQuote?(sel.text, nil)
                    selection = nil
                },
                onDictate: onDictateReply.map { dictate in
                    {
                        onQuote?(sel.text, nil)
                        selection = nil
                        dictate()
                    }
                }
            ),
            over: sel.rect, in: win
        )
    }

    private func isThinkingOnly(_ item: FeedRowItem) -> Bool {
        guard case .activityGroup(_, _, let steps, _, _) = item else { return false }
        return !steps.isEmpty && steps.allSatisfy {
            if case .thinking = $0.kind { return true }
            return false
        }
    }
}

private struct FeedRowView: View {
    let item: FeedRowItem
    let tabId: String
    let isLastRow: Bool
    /// A turn is running: the newest wrap-up box waits until it settles.
    let turnRunning: Bool
    let isDark: Bool
    let isExpanded: Bool
    let thinkingOpenByDefault: Bool
    let openSteps: Set<String>
    let onToggleExpand: () -> Void
    let onToggleStep: (String) -> Void
    let onSelectionSettled: (TextSelectionInfo?) -> Void
    let onFork: (() -> Void)?
    let onRewind: ((String) -> Void)?
    let onTogglePin: (() -> Void)?
    let onSendPrompt: ((String) -> Void)?
    let onOpenArtifact: ((String) -> Void)?
    let onQuote: ((String, String?) -> Void)?
    let onOpenLightbox: ((LightboxImageItem) -> Void)?

    @State private var hovering = false

    /// The bar under the last block of an answer (the AppKit feed draws the text itself and hosts
    /// only this).
    /// The answer's action bar for the AppKit feed: the same buttons, in `assistantActionBar`'s order.
    func nativeBar() -> FeedBar? {
        guard case .assistantProse(_, _, let raw, let ts, let streaming) = item, let raw, !streaming else { return nil }
        var items: [FeedBar.Item] = [.copy(label: "Copy message", text: { raw })]
        if let onFork { items.append(.button(glyph: .gitFork, fallback: "arrow.triangle.branch", label: "Fork session", run: onFork)) }
        if let onQuote { items.append(.button(glyph: .quote, fallback: "quote.opening", label: "Quote in chat", run: { onQuote(raw, nil) })) }
        if let onTogglePin { items.append(.button(glyph: .pin, fallback: "pin", label: "Pin session", run: onTogglePin)) }
        if let ts, !ts.isEmpty { items.append(.time(ts)) }
        return FeedBar(items: items, reveal: .answer)
    }

    var body: some View {
        switch item {
        case .userMessage(let mid, let prompt, let images):
            UserBubbleView(prompt: prompt, images: images, isDark: isDark, onOpenLightbox: onOpenLightbox, onFork: onFork,
                           onRewind: onRewind.map { cb in { cb(mid) } }, messageId: mid)

        case .notice(_, _, let notice):
            NoticeRowView(notice: notice, isOpen: isExpanded, onToggle: onToggleExpand)

        case .hostCard(_, let card):
            HostCardView(card: card)

        case .unreadLine:
            UnreadLineView()

        case .planChecklist(_, let title, let items):
            // Todo list `$f` + mark `Hn` (`ion/cb6930dae`, `ion/c3a6295ec`): `ul flex flex-col text-body gap-xs py-xs`,
            // `li flex items-start gap-2`. Marks: completed = Check, in progress = DotsCircle, pending =
            // Placeholder; text primary only while in progress, completed is struck through.
            VStack(alignment: .leading, spacing: 0) {
                if let title, !title.isEmpty {
                    Text(title)
                        .font(.claude(.body))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .padding(.bottom, DT.L.cdsPadXs)
                }
                VStack(alignment: .leading, spacing: DT.L.cdsGapXs) {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, step in
                        HStack(alignment: .top, spacing: 8.z) {
                            ClaudeIcon(glyph: planGlyph(step.status), px: 16, fallback: planIcon(step.status))
                                .foregroundStyle(step.status == .inProgress ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
                                .frame(width: DT.L.cdsPadLg, height: ClaudeType.body.lineHeight)
                            Text(step.content)
                                .font(.claude(.body))
                                .strikethrough(step.status == .completed)
                                .foregroundStyle(step.status == .inProgress ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
                                .textSelection(.enabled)
                            Spacer(minLength: 0)
                        }
                    }
                }
                .padding(.vertical, DT.L.cdsPadXs)
            }
            .padding(.horizontal, DT.L.cdsPadMd)
            .padding(.vertical, DT.L.cdsPadSm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(RoundedRectangle(cornerRadius: DT.L.radiusCard, style: .continuous).strokeBorder(DT.C.cdsBorder, lineWidth: 1))
            .padding(.vertical, 6.z)

        case .assistantProse(let id, let text, let rawCopyText, let tsLabel, let isStreaming):
            VStack(alignment: .leading, spacing: 5.z) {
                let cacheKey = "\(id)-\(isDark ? "d" : "l")-\(text.count)"
                SelectableProse(
                    text: RenderedTextCache.shared.prose(key: cacheKey, text: text, isDark: isDark, isStreaming: isStreaming),
                    onSettle: onSelectionSettled
                )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4.z)   // --cds-assistant-message-text-inset

                if let copyStr = rawCopyText, !isStreaming {
                    assistantActionBar(copyStr: copyStr, tsLabel: tsLabel, includePin: true)
                }
            }
            .padding(.vertical, 3.z)
            .contentShape(Rectangle())
            .claudeOnHover { hovering = $0 }

        case .assistantMathProse(let id, let text, let rawCopyText, let tsLabel):
            VStack(alignment: .leading, spacing: 5.z) {
                InlineMathProseView(id: id, text: text, isDark: isDark)

                if let copyStr = rawCopyText {
                    assistantActionBar(copyStr: copyStr, tsLabel: tsLabel, includePin: false)
                }
            }
            .padding(.vertical, 3.z)
            .claudeOnHover { hovering = $0 }

        case .assistantMermaid(let id, let source):
            InlineMermaidCardView(id: id, source: source, isDark: isDark)

        case .inlineWidget(let id, let title, let widgetCode):
            InlineWidgetCardView(
                id: id,
                title: title,
                widgetCode: widgetCode,
                isDark: isDark,
                onSendPrompt: onSendPrompt
            )

        case .sentFiles(_, let caption, let paths):
            SentFilesView(caption: caption, paths: paths,
                          onOpenImage: { path, origin in
                              onOpenLightbox?(LightboxImageItem(id: path, title: URL(fileURLWithPath: path).lastPathComponent,
                                                                source: .file(path), origin: origin))
                          },
                          onOpenFile: { onOpenArtifact?($0) })

        case .artifactCard(_, let title, let description, let filePath, let icon):
            InlineArtifactCardView(
                title: title,
                subtitle: description,
                filePath: filePath,
                icon: icon,
                onOpen: { onOpenArtifact?(filePath) }
            )

        case .sessionProposal(_, let p):
            SessionProposalCard(proposal: p, tabId: tabId)

        case .wrapUpCard(let id, let ask, let recap, let actions, let latest):
            if latest {
                // The turn box shows once the turn has settled (Claude.app hides it while responding).
                if !turnRunning {
                    WrapUpBoxView(id: id, ask: ask, recap: recap, actions: actions,
                                  onSend: { onSendPrompt?($0) })
                }
            } else {
                WrapUpSettledRow(ask: ask, recap: recap, actions: actions)
            }

        case .assistantCodeBlock(let id, let language, let code):
            // Header: language label, "Copy code" icon button revealed with the block's hover
            // (`Av`/`Ov` in ion/c19e90103: Copy -> Check, "Copied").
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(language.isEmpty ? "code" : language)
                        .font(.claude(.caption, weight: .medium, mono: true))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                    Spacer()
                    ClaudeCopyButton(label: "Copy code", visible: hovering) { code }
                }
                .padding(.leading, 12.z)
                .padding(.trailing, 4.z)
                .frame(height: 32.z)
                .background(Color(nsColor: ClaudeTheme.bgCodeHeaderNS))

                ScrollView(.horizontal, showsIndicators: true) {
                    let cacheKey = "\(id)-\(isDark ? "d" : "l")-\(code.count)"
                    Text(RenderedTextCache.shared.code(key: cacheKey, code: code, language: language, isDark: isDark))
                        .lineSpacing(ClaudeType.code.lineSpacing)
                        .textSelection(.enabled)
                        .padding(12.z)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .background(ClaudeTheme.bgCode)
            .clipShape(RoundedRectangle(cornerRadius: 10.z))
            .overlay(RoundedRectangle(cornerRadius: 10.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
            .padding(.vertical, 6.z)
            .claudeOnHover { hovering = $0 }

        case .assistantTable(_, let headers, let trows):
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 14.z) {
                    ForEach(Array(headers.enumerated()), id: \.offset) { _, h in
                        Text(TableCellText.inline(h))
                            .font(.claude(.body, weight: .semibold))
                            .foregroundStyle(ClaudeTheme.textPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.vertical, 9.z)
                .padding(.horizontal, 2.z)

                Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)

                ForEach(Array(trows.enumerated()), id: \.offset) { rIdx, cells in
                    HStack(alignment: .top, spacing: 14.z) {
                        ForEach(Array(cells.enumerated()), id: \.offset) { _, c in
                            Text(TableCellText.inline(c))
                                .font(.claude(.body))
                                .foregroundStyle(ClaudeTheme.textBody)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.vertical, 10.z)
                    .padding(.horizontal, 2.z)

                    if rIdx < trows.count - 1 {
                        Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)
                    }
                }
            }
            .padding(.vertical, 6.z)

        case .chapterMarker(_, let title):
            HStack(spacing: 12.z) {
                Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)
                Text(title)
                    .font(.claude(.caption, weight: .medium))
                    .foregroundStyle(ClaudeTheme.textSecondary.opacity(0.8))
                    .lineLimit(1)
                Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)
            }
            .padding(.vertical, 10.z)

        case .subagentCard(let cardId, let desc, let sType, let sModel, let isBg, let prompt, let result, let isError, let bgStatus):
            VStack(alignment: .leading, spacing: 0) {
                Button(action: onToggleExpand) {
                    HStack(spacing: 9.z) {
                        ClaudeSymbol("cpu", px: 14)
                            .font(.claude(.footnote, weight: .medium))
                            .foregroundStyle(isError ? ClaudeTheme.danger : ClaudeTheme.planAccent)
                            .frame(width: 24.z, height: 24.z)
                            .background((isError ? ClaudeTheme.danger : ClaudeTheme.planAccent).opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 6.z))

                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6.z) {
                                Text(desc)
                                    .font(.claude(.body, weight: .medium))
                                    .foregroundStyle(ClaudeTheme.textPrimary)
                                    .lineLimit(1)
                                Text(sType)
                                    .font(.claude(.caption, mono: true))
                                    .foregroundStyle(ClaudeTheme.textSecondary)
                                    .padding(.horizontal, 5.z)
                                    .padding(.vertical, 1.5.z)
                                    .background(ClaudeTheme.bgHover)
                                    .clipShape(Capsule())
                                if let m = sModel, !m.isEmpty {
                                    Text(m)
                                        .font(.claude(.caption, mono: true))
                                        .foregroundStyle(ClaudeTheme.accent)
                                }
                                if isBg {
                                    Text("bg")
                                        .font(.claude(.micro, mono: true))
                                        .foregroundStyle(ClaudeTheme.textSecondary)
                                }
                            }
                            SubagentStatusLabel(tabId: tabId, toolUseId: cardId, isBackground: isBg,
                                                ended: bgStatus, result: result, isError: isError)
                        }

                        Spacer()
                        ClaudeSymbol(isExpanded ? "chevron.down" : "chevron.right", px: 12)
                            .font(.claude(.caption, weight: .medium))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                    }
                    .padding(.horizontal, 12.z)
                    .padding(.vertical, 9.z)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.claudeGhost)
                .overlay(alignment: .trailing) {
                    if result == nil { RunInBackgroundButton(tabId: tabId, toolUseId: cardId).padding(.trailing, 36.z) }
                }

                if isExpanded {
                    Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)
                    VStack(alignment: .leading, spacing: 8.z) {
                        if !prompt.isEmpty {
                            Text("PROMPT")
                                .font(.claude(.micro, weight: .semibold, mono: true))
                                .foregroundStyle(ClaudeTheme.textSecondary)
                            ClaudeClampedScroll(maxHeight: ClaudeClamp.input) {
                                Text(String(prompt.prefix(20_000)))
                                    .font(.claude(.footnote))
                                    .foregroundStyle(ClaudeTheme.textBody)
                                    .textSelection(.enabled)
                            }
                        }
                        if let res = result, !res.isEmpty {
                            Text("RESULT")
                                .font(.claude(.micro, weight: .semibold, mono: true))
                                .foregroundStyle(isError ? ClaudeTheme.danger : ClaudeTheme.textSecondary)
                                .padding(.top, 4.z)
                            ClaudeClampedScroll(maxHeight: ClaudeClamp.output) {
                                Text(String(res.prefix(20_000)))
                                    .font(.claude(.code, mono: true))
                                    .foregroundStyle(isError ? ClaudeTheme.danger : ClaudeTheme.textSecondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .padding(12.z)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ClaudeTheme.bgCode.opacity(0.65))
                }
            }
            .background(ClaudeTheme.bgSurface.opacity(0.55))
            .clipShape(RoundedRectangle(cornerRadius: 10.z))
            .overlay(RoundedRectangle(cornerRadius: 10.z).stroke(isError ? ClaudeTheme.danger.opacity(0.4) : ClaudeTheme.borderSubtle, lineWidth: 1))
            .padding(.vertical, 4.z)

        case .activityGroup(_, let headline, let steps, let imagePaths, let isStreaming):
            VStack(alignment: .leading, spacing: 6.z) {
                HStack(spacing: 8.z) {
                    Button(action: onToggleExpand) {
                        HStack(spacing: 6.z) {
                            if isStreaming {
                                Text("⁘")
                                    .font(.claude(.body, weight: .bold))
                                    .foregroundStyle(ClaudeTheme.accent)
                            }
                            Text(headline)
                                .font(.claude(.body, weight: .regular))
                                .foregroundStyle(
                                    isStreaming
                                        ? ClaudeTheme.textPrimary.opacity(0.84)
                                        : ClaudeTheme.textSecondary.opacity(0.88)
                                )
                                .lineLimit(1)
                            ClaudeSymbol(isExpanded ? "chevron.down" : "chevron.right", px: 12)
                                .font(.claude(.micro, weight: .medium))
                                .foregroundStyle(ClaudeTheme.textSecondary.opacity(0.55))
                        }
                        .padding(.vertical, 3.z)
                        .padding(.leading, 2.z)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.claudeGhost)

                    Spacer(minLength: 8.z)

                    if isLastRow, !isStreaming, let last = steps.last, case .tool(let t) = last.kind,
                       t.category == .bash, t.result == nil {
                        RunInBackgroundButton(tabId: tabId, toolUseId: last.id)
                    }

                    // 1:1 Claude.app inline miniature screenshot thumbnails next to "Ran N commands, read foo.png ›"!
                    if !imagePaths.isEmpty {
                        HStack(spacing: 5.z) {
                            ForEach(imagePaths, id: \.self) { imgPath in
                                do {
                                    LightboxThumb(open: { origin in
                                        onOpenLightbox?(LightboxImageItem(
                                            id: imgPath,
                                            title: URL(fileURLWithPath: imgPath).lastPathComponent,
                                            source: .file(imgPath),
                                            origin: origin
                                        ))
                                    }) {
                                        ThumbnailImage(source: .file(imgPath), width: 34.z, height: 22.z)
                                            .clipShape(RoundedRectangle(cornerRadius: 4.z))
                                            .overlay(RoundedRectangle(cornerRadius: 4.z).stroke(ClaudeTheme.borderMedium, lineWidth: 1))
                                    }
                                    .buttonStyle(.claudeGhost)
                                    .claudeTooltip("Preview \(URL(fileURLWithPath: imgPath).lastPathComponent)")
                                }
                            }
                        }
                    }
                }

                if isExpanded, steps.count == 1, case .thinking(let text) = steps[0].kind {
                    ThoughtPanel(text: text, streaming: isStreaming, isDark: isDark)
                        .padding(.leading, 4.z)
                        .padding(.top, DT.L.cdsPadXs)
                        .padding(.bottom, 6.z)
                } else if isExpanded {
                    // Opened run: one divided card, a cell per step (`flex-col divide-y rounded-card`).
                    ToolRunCard(
                        steps: steps,
                        streaming: isStreaming,
                        isDark: isDark,
                        thinkingOpenByDefault: thinkingOpenByDefault,
                        openSteps: openSteps,
                        onToggleStep: onToggleStep
                    )
                    .padding(.leading, 4.z)
                    .padding(.top, DT.L.cdsPadXs)
                    .padding(.bottom, 6.z)
                }
            }
            .padding(.vertical, 2.z)
        }
    }

    /// Message action bar (`HX`): copy, quote, fork, pin and the relative time.
    private func assistantActionBar(copyStr: String, tsLabel: String?, includePin: Bool) -> some View {
        HStack(spacing: 2.z) {
            ClaudeCopyButton(label: "Copy message", compact: true, visible: true) { copyStr }
            // Order of `HX` (`ion/ce461fba7`): copy, fork, reply, pin, then the time.
            if let onFork {
                MessageActionButton(glyph: .gitFork, fallback: "arrow.triangle.branch", label: "Fork session", action: onFork)
            }
            if let onQuote {
                MessageActionButton(glyph: .quote, fallback: "quote.opening", label: "Quote in chat") { onQuote(copyStr, nil) }
            }
            if includePin, let onTogglePin {
                MessageActionButton(glyph: .pin, fallback: "pin", label: "Pin session", action: onTogglePin)
            }
            if let ts = tsLabel, !ts.isEmpty {
                Text(ts)
                    .font(.claude(.caption))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .padding(.leading, DT.L.cdsPadSm)
            }
            Spacer()
        }
        .opacity(hovering ? 1.0 : 0.0)
        .animation(ClaudeMotion.messageActions(visible: hovering), value: hovering)
        .padding(.leading, 2.z)
    }

    private func planGlyph(_ status: PlanChecklistItem.Status) -> CI {
        switch status {
        case .completed: return .check
        case .inProgress: return .dotsCircle
        case .pending: return .placeholder
        }
    }

    private func planIcon(_ status: PlanChecklistItem.Status) -> String {
        switch status {
        case .completed: return "checkmark"
        case .inProgress: return "ellipsis.circle"
        case .pending: return "circle.dashed"
        }
    }
}

/// Settings > Appearance > "Transcript width" (`ion/cd19fedd2` `transcriptWidth`: Narrow s / Medium m /
/// Wide l, default s, stored per device). The CSS measures are `[data-transcript-width=s|m|l]
/// {--transcript-measure:768px|960px|1280px}` in `ion/c6a992d55`.
enum TranscriptWidth: String, CaseIterable, Identifiable {
    case narrow = "s", medium = "m", wide = "l"
    static let defaultsKey = "transcriptWidth"
    var id: String { rawValue }
    var label: String { self == .narrow ? "Narrow" : self == .medium ? "Medium" : "Wide" }
    var measure: CGFloat { (self == .narrow ? 768 : self == .medium ? 960 : 1280).z }
    static var current: TranscriptWidth { TranscriptWidth(rawValue: Prefs.store.string(forKey: defaultsKey) ?? "") ?? .narrow }
}

/// Places the column by arithmetic: centred, at most `measure`, with Claude.app's `--chat-gutter`
/// on each side: clamp(16px, (100cqw - measure - 16px) * .4 + 16px, 32px) (`ion/c360a9e1c`).
/// While a drag holds the width (FeedFreeze), the column keeps it: centred when it fits, else
/// from the left gutter with the overflow clipped by the scroll view until the hand stops.
private struct FeedColumn: ViewModifier {
    let measure: CGFloat
    let held: CGFloat?
    func body(content: Content) -> some View { FeedColumnLayout(measure: measure, held: held) { content } }
}

private struct FeedColumnLayout: Layout {
    let measure: CGFloat
    let held: CGFloat?
    private func gutter(_ total: CGFloat) -> CGFloat { min(32.z, max(16.z, (total - measure - 16.z) * 0.4 + 16.z)) }
    private func columnWidth(_ total: CGFloat) -> CGFloat {
        if let held { return held }
        let w = max(0, min(measure, total - 2 * gutter(total)))
        MainActor.assumeIsolated { FeedFreeze.shared.lastWidth = w }
        return w
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let total = proposal.width ?? (measure + 64.z)
        let h = child.sizeThatFits(ProposedViewSize(width: columnWidth(total), height: proposal.height)).height
        return CGSize(width: total, height: h)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let w = columnWidth(bounds.width)
        let g = gutter(bounds.width)
        let x = bounds.width >= w + 2 * g ? (bounds.width - w) / 2 : min(g, (bounds.width - w) / 2)
        child.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY), anchor: .topLeading,
                    proposal: ProposedViewSize(width: w, height: bounds.height))
    }
}

/// Passes size through unchanged; alignment queries stop here instead of walking into the row.
private struct FeedBarrier: ViewModifier {
    func body(content: Content) -> some View { FeedBarrierLayout { content } }
}

private struct FeedBarrierLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(proposal) ?? .zero
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}


/// Keeps the feed in place at the AppKit level, in the same layout pass that changes it.
///
/// Two jobs, both by adjusting the clip view's offset when the document or the viewport changes
/// size, so nothing on screen jumps and SwiftUI's lazy estimates do not leak into the position:
///
/// - Older page going in (`inserting`). Why (2026-12-03, measured on a 1862-message session):
///   SwiftUI's LazyVStack left the view at the very top after rows were inserted above.
///   `scrollPosition(id:)`, `ScrollViewReader.scrollTo` with the old top row, and
///   `defaultScrollAnchor(.bottom, for: .sizeChanges)` each failed (stayed at the top or bounced
///   back), and one hand-made offset after the insert landed off because heights of rows not built
///   yet are estimates that change during the next layouts. So while a page goes in, every growth
///   of the document is added to the offset, and the content under the viewport does not move.
/// - Following the end. Why (2026-12-04): a streaming reply grows the last row without changing the
///   row count, and `scrollPosition(id:)` holds the top row, so the end slid away below the reader
///   ("the screen lifts me up"); jumps queued with `scrollTo` after each new row landed short on
///   estimated heights and pulled a reader who had scrolled up back down. Now: when the viewport
///   rested at the end before a change (more text, a new row, an image laid out, the composer
///   growing, a re-wrap), it rests at the end after it. A reader who scrolls away is left alone
///   until they come back to the end.
@MainActor final class OffsetBox { var y: CGFloat = 0 }
@MainActor final class RowsBox { var rows: [FeedRowItem] = [] }
@MainActor final class FeedToggles {
    var expanded: Set<String> = []
    var steps: Set<String> = []
    weak var engine: AppKitFeedEngine?
}

struct FeedScrollKeeper: NSViewRepresentable {
    /// The test copy hands wheel events straight to the scroll view (no event monitor sees them);
    /// it passes them here first so the feed reads them as the reader's.
    @MainActor static func testWheel(_ e: NSEvent, to sv: NSScrollView) { live.allObjects.forEach { $0.wheel(e, target: sv) } }
    @MainActor private static let live = NSHashTable<Coordinator>.weakObjects()
    /// The feed's scroll view in a window (FeedBench).
    @MainActor static var activeScrollView: NSScrollView? { live.allObjects.compactMap(\.sv).first { $0.window != nil } }
    let inserting: Bool
    /// Changes when the feed is asked to go to its end (session opened, the jump button).
    let toEnd: Int
    /// Changes when the feed jumps away from the end on its own (a search result).
    var release = 0
    @MainActor final class Coordinator {
        var inserting = false
        var toEnd = 0
        var lastHeight: CGFloat = 0
        var release = 0
        /// The viewport rests at the end of the document.
        var pinned = true
        var adjusting = false
        var tokens: [NSObjectProtocol] = []
        var monitor: Any?
        weak var doc: NSView?
        weak var sv: NSScrollView?
        func detach() {
            tokens.forEach(NotificationCenter.default.removeObserver)
            tokens = []
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        /// The reader's own wheel or trackpad: moving towards older messages lets go of the end.
        /// Decided from the event, not from offsets, because lazy rows change the document's
        /// height in the middle of a scroll and an offset alone cannot tell the reader from layout.
        func wheel(_ e: NSEvent, target: NSScrollView? = nil) {
            guard let sv else { return }
            if let target { guard target === sv else { return } }
            else { guard e.window === sv.window, sv.bounds.contains(sv.convert(e.locationInWindow, from: nil)) else { return } }
            if e.scrollingDeltaY > 0 { pinned = false }
            // Towards the end: once the scroll lands there, follow it (checked after the scroll
            // view has moved, the monitor sees the event first).
            else if e.scrollingDeltaY < 0 { DispatchQueue.main.async { [weak self] in self?.landed() } }
        }
        func landed() { if !inserting, atEnd() { pinned = true }
        }

        func set(_ y: CGFloat) {
            guard let sv, let doc else { return }
            let clip = sv.contentView
            let maxY = max(0, doc.frame.height - clip.bounds.height)
            let target = min(max(0, y), maxY)
            guard abs(clip.bounds.origin.y - target) > 0.5 else { return }
            adjusting = true
            clip.setBoundsOrigin(NSPoint(x: clip.bounds.origin.x, y: target))
            sv.reflectScrolledClipView(clip)
            adjusting = false
        }
        func toBottom() { set(.greatestFiniteMagnitude) }
        func atEnd() -> Bool {
            guard let sv, let doc else { return true }
            let clip = sv.contentView
            return clip.bounds.maxY >= doc.frame.height - 2
        }
        /// The document grew or shrank by `grow` (flipped: content above the old end moves down).
        func documentChanged() {
            guard let doc else { return }
            let h = doc.frame.height
            let grow = h - lastHeight
            lastHeight = h
            guard grow != 0 else { return }
            if inserting, let sv {
                set(sv.contentView.bounds.origin.y + (doc.isFlipped ? grow : 0))
            } else if pinned {
                toBottom()
            }
        }
        func scrolled() {
            guard !adjusting, !inserting else { return }
            // Following, and something other than the reader moved the view off the end (SwiftUI
            // holding its top row while the streamed reply turns into the finished message): back.
            if pinned { if !atEnd() { toBottom() }; return }
            if let doc, doc.frame.height == lastHeight, atEnd() { pinned = true }
        }
        func attach(_ sv: NSScrollView) {
            guard let doc = sv.documentView, doc !== self.doc else { return }
            tokens.forEach(NotificationCenter.default.removeObserver)
            self.sv = sv
            self.doc = doc
            lastHeight = doc.frame.height
            doc.postsFrameChangedNotifications = true
            sv.contentView.postsBoundsChangedNotifications = true
            sv.contentView.postsFrameChangedNotifications = true
            let nc = NotificationCenter.default
            tokens = [
                nc.addObserver(forName: NSView.frameDidChangeNotification, object: doc, queue: nil) { [weak self] _ in
                    MainActor.assumeIsolated { self?.documentChanged() }
                },
                // The viewport itself changed height (window, composer, a docked card): keep the end.
                nc.addObserver(forName: NSView.frameDidChangeNotification, object: sv.contentView, queue: nil) { [weak self] _ in
                    MainActor.assumeIsolated { if let self, self.pinned, !self.inserting { self.toBottom() } }
                },
                // A scroll that reaches the end follows it again. Letting go is only the reader's
                // doing (the wheel below, a scroller drag or trackpad gesture here, a search jump
                // through `release`): SwiftUI moves the offset by itself too (holding the top row
                // when a streamed reply is replaced by the finished message), and an offset alone
                // cannot tell the two apart.
                nc.addObserver(forName: NSView.boundsDidChangeNotification, object: sv.contentView, queue: nil) { [weak self] _ in
                    MainActor.assumeIsolated { self?.scrolled() }
                },
                // A scroller drag (wheel and trackpad scrolls start live scrolls too; `wheel` reads
                // their direction).
                nc.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: sv, queue: nil) { [weak self] _ in
                    MainActor.assumeIsolated {
                        if let t = NSApp.currentEvent?.type, t == .leftMouseDown || t == .leftMouseDragged { self?.pinned = false }
                    }
                },
                nc.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: sv, queue: nil) { [weak self] _ in
                    MainActor.assumeIsolated { self?.landed() }
                },
            ]
            FeedScrollKeeper.live.add(self)
            if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
                    self?.wheel(e)
                    return e
                }
            }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }
    static func dismantleNSView(_ v: NSView, coordinator: Coordinator) { coordinator.detach() }
    func updateNSView(_ v: NSView, context: Context) {
        let c = context.coordinator
        // Taken now, in the update that inserts the rows, before their layout grows the document.
        if inserting, !c.inserting, let doc = c.doc { c.lastHeight = doc.frame.height }
        c.inserting = inserting
        let wantsEnd = toEnd != c.toEnd
        c.toEnd = toEnd
        if wantsEnd { c.pinned = true }
        if release != c.release { c.release = release; c.pinned = false }
        DispatchQueue.main.async {
            guard let sv = v.enclosingScrollView else { return }
            c.attach(sv)
            if wantsEnd { c.pinned = true; c.toBottom() }
        }
    }
}


/// The `TurnStatus` row at the tail of a running turn (`ion/c1c1ec7b9`): a small four-dot mark in the
/// accent colour, "Working…" in `text-body text-secondary`, and the elapsed time (narrow units,
/// "1m 3s") once it passes 2 s. The timer starts when the row appears.
private struct TurnStatusRow: View {
    var compactingSince: Date? = nil
    @State private var shown = Date()
    private var since: Date { compactingSince ?? shown }
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 8.z) {
            VStack(spacing: 2.z) {
                ForEach(0..<2, id: \.self) { r in
                    HStack(spacing: 2.z) {
                        ForEach(0..<2, id: \.self) { c in
                            Circle().fill(ClaudeTheme.accent).frame(width: 3.z, height: 3.z)
                                .opacity(pulse == ((r + c) % 2 == 0) ? 1 : 0.3)
                        }
                    }
                }
            }
            TimelineView(.periodic(from: since, by: 1)) { ctx in
                let secs = Int(ctx.date.timeIntervalSince(since))
                Text(Self.line(secs: secs, compacting: compactingSince != nil))
                    .font(.claude(.body))
                    .foregroundStyle(ClaudeTheme.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 4.z)
        .padding(.vertical, DT.L.cdsPadSm)
        .onAppear { withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) { pulse = true } }
    }

    /// "Compacting session..." with its wait text ("Usually 1-2 minutes" after 5 s, "Longer than usual" after
    /// 180 s) and the timer from 2 s (`ion/c1c1ec7b9`); otherwise "Working...".
    static func line(secs: Int, compacting: Bool) -> String {
        var parts = [compacting ? "Compacting session\u{2026}" : "Working\u{2026}"]
        if compacting, secs >= 5 { parts.append(secs >= 180 ? "Longer than usual" : "Usually 1\u{2013}2 minutes") }
        if secs >= 2 { parts.append(narrow(secs)) }
        return parts.joined(separator: " \u{00B7} ")
    }

    static func narrow(_ s: Int) -> String {
        s < 60 ? "\(s)s" : s < 3600 ? "\(s / 60)m \(s % 60)s" : "\(s / 3600)h \(s % 3600 / 60)m"
    }
}


/// GFM table cells hold inline markdown (code spans, emphasis, links) as Claude.app renders it;
/// plain `Text(String)` showed the backticks and asterisks. Parsed once per cell string.
@MainActor enum TableCellText {
    private static var memo: [String: AttributedString] = [:]
    static func inline(_ s: String) -> AttributedString {
        if let hit = memo[s] { return hit }
        let a = (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
        if memo.count > 4_000 { memo.removeAll() }
        memo[s] = a
        return a
    }
}

/// The brief highlight behind the row a search jump landed on.
private struct SearchFlash: View {
    let on: Bool
    var body: some View {
        RoundedRectangle(cornerRadius: DT.L.cdsRadius)
            .fill(ClaudeTheme.accent.opacity(0.18))
            .opacity(on ? 1 : 0)
    }
}

/// Runs the search jump when the feed appears with a request pending and when a new one comes.
private struct RevealHook: ViewModifier {
    let nonce: Int
    let go: () -> Void
    func body(content: Content) -> some View {
        content.onAppear(perform: go).onChange(of: nonce) { _, _ in go() }
    }
}

/// FeedBench: a SwiftUI row reports its frame in the feed document while the bench is on.
private struct BenchProbe: ViewModifier {
    let id: String
    func body(content: Content) -> some View {
        if FeedBench.active, FeedBench.probing {
            content.onGeometryChange(for: CGRect.self) { $0.frame(in: .named("feedDoc")) } action: { f in
                MainActor.assumeIsolated { FeedBench.shared.docFrames[id] = f }
            }
            // Rows the lazy stack let go keep their last frame: only live rows count.
            .onAppear { FeedBench.shared.live.insert(id) }
            .onDisappear { FeedBench.shared.live.remove(id) }
        } else {
            content
        }
    }
}
