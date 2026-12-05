import Foundation

// MARK: - Tree

/// Builds the flat list of sidebar items (section headers and rows) from the session list and
/// the daemon's sidebar model. Pure and generic: no section names, no per-project rules.
///
/// Rules, all taken from Claude.app (docs/re/04 sections 1.4 to 1.10):
///   - blocks follow the ascending `order` of the model's sections; `routines` and sections with
///     `shown == false` are hidden, Pinned has no header;
///   - a session is top level unless its nesting parent is in the list and it is neither
///     filed apart nor pinned; children never carry their own section;
///   - a top-level session goes to Pinned if its key is in `pinned`, else to the section it is
///     assigned to, else to Recents (the `sessions` section);
///   - rows of a section follow `order[sectionId]` when the user dragged, else recency
///     (a family sorts by its newest member); Pinned follows `pinned`.
enum SidebarTree {
    struct Node {
        let session: SessionSummary
        let depth: Int
        let childCount: Int
        let collapsed: Bool
        let inPinned: Bool
        /// Section the row is listed in (drag to reorder writes this section's order)
        let sectionId: String
        /// What a folded family hides (Claude.app `$L`/`rR`: "2 need input", "1 failed"...)
        let hidden: HiddenSummary
    }

    /// Counts of hidden nested sessions by state, like Claude.app's `hiddenWaiting`,
    /// `hiddenFailed`, `hiddenUnread` and `hiddenWorking` strings (ion/shared-47 `rR`).
    struct HiddenSummary: Equatable {
        var total = 0, waiting = 0, failed = 0, unread = 0, working = 0

        /// The tooltip of the fold chevron, `iR` in Claude.app: "Show nested sessions, 2 need input".
        var showLabel: String {
            let news = [
                waiting > 0 ? (waiting == 1 ? "1 needs input" : "\(waiting) need input") : nil,
                failed > 0 ? "\(failed) failed" : nil,
                unread > 0 ? "\(unread) unread" : nil,
                working > 0 ? "\(working) working" : nil,
            ].compactMap { $0 }
            return news.isEmpty ? "Show nested sessions" : "Show nested sessions, " + news.joined(separator: ", ")
        }
    }

    enum Content {
        case header(SidebarSection)
        /// Sub-header of a grouped section (Today, a folder, "Needs input"...)
        case groupHeader(String)
        case row(Node)
    }

    struct Item: Identifiable {
        let id: String
        let title: String
        let content: Content
    }

    enum RowState { case failed, waiting, working, unread, idle }

    /// The state a nested session is in for the hidden-children summary (same precedence as the
    /// row's own status dot).
    static func state(of s: SessionSummary) -> RowState {
        if s.dot == "error" { return .failed }
        if s.hasPendingPermission || s.dot == "awaiting" { return .waiting }
        if s.status == .running || s.status == .starting { return .working }
        if s.dot == "ready" { return .unread }
        return .idle
    }

    struct RowGroup {
        let key: String
        let label: String?
        let rows: [SessionSummary]
    }

    /// Splits already ordered rows into groups. `by` is the section's `groupBy` in Claude.app's
    /// words: "date" (Today, Yesterday, a day, Older; ion/index `SJn`), "status" (blocked,
    /// working, done; ion/index `_Yn`), "folder" (one group per project, newest first).
    static func groups(_ rows: [SessionSummary], by: String, best: (SessionSummary) -> Int64,
                       now: Date = Date()) -> [RowGroup] {
        switch by {
        case "date":
            let cal = Calendar.current
            let today = cal.startOfDay(for: now)
            var buckets: [Int: [SessionSummary]] = [:]
            for s in rows {
                let day = cal.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(best(s))))
                let n = cal.dateComponents([.day], from: day, to: today).day ?? 0
                buckets[max(0, min(n, 7)), default: []].append(s)
            }
            let f = DateFormatter()
            f.setLocalizedDateFormatFromTemplate("MMMd")
            return buckets.keys.sorted().map { n in
                let label: String
                switch n {
                case 0: label = "Today"
                case 1: label = "Yesterday"
                case 7: label = "Older"
                default: label = f.string(from: cal.date(byAdding: .day, value: -n, to: today) ?? today)
                }
                return RowGroup(key: "d\(n)", label: label, rows: buckets[n] ?? [])
            }
        case "status":
            let order: [(String, String)] = [("waiting", "Needs input"), ("working", "Working"), ("idle", "Idle")]
            var buckets: [String: [SessionSummary]] = [:]
            for s in rows {
                let st = state(of: s)
                let k = (st == .failed || st == .waiting) ? "waiting" : (st == .working ? "working" : "idle")
                buckets[k, default: []].append(s)
            }
            return order.compactMap { k, label in
                buckets[k].map { RowGroup(key: k, label: label, rows: $0) }
            }
        case "folder":
            var buckets: [String: [SessionSummary]] = [:]
            var newest: [String: Int64] = [:]
            for s in rows {
                buckets[s.projectName, default: []].append(s)
                newest[s.projectName] = max(newest[s.projectName] ?? 0, best(s))
            }
            return buckets.keys.sorted { (newest[$0] ?? 0) > (newest[$1] ?? 0) }.map {
                RowGroup(key: "f-\($0)", label: $0, rows: buckets[$0] ?? [])
            }
        default:
            return [RowGroup(key: "all", label: nil, rows: rows)]
        }
    }

    static func items(sessions: [SessionSummary], model: SidebarModel) -> [Item] {
        let byCli = Dictionary(sessions.map { ($0.sessionId, $0) }, uniquingKeysWith: { a, _ in a })
        let pinnedSet = Set(model.pinned)
        let filed = Set(model.filedApart)
        let collapsedFamilies = Set(model.collapsedFamilies)

        func parent(of s: SessionSummary) -> SessionSummary? {
            guard let pid = s.nestParentSessionId, pid != s.sessionId, let p = byCli[pid],
                  !filed.contains(s.key), !pinnedSet.contains(s.key) else { return nil }
            return p
        }
        var children: [String: [SessionSummary]] = [:]
        for s in sessions {
            if let p = parent(of: s) { children[p.sessionId, default: []].append(s) }
        }
        var bestCache: [String: Int64] = [:]
        func best(_ s: SessionSummary, _ seen: Set<String> = []) -> Int64 {
            if let c = bestCache[s.sessionId] { return c }
            var b = s.updatedAt
            for c in children[s.sessionId] ?? [] where !seen.contains(c.sessionId) {
                b = max(b, best(c, seen.union([s.sessionId])))
            }
            bestCache[s.sessionId] = b
            return b
        }
        func byRecency(_ a: SessionSummary, _ b: SessionSummary) -> Bool { best(a) > best(b) }

        var topLevel = sessions.filter { parent(of: $0) == nil }
        // Sessions caught in a parent cycle would vanish; they stay reachable as top level.
        var reachable = Set<String>()
        func mark(_ s: SessionSummary) {
            guard reachable.insert(s.sessionId).inserted else { return }
            for c in children[s.sessionId] ?? [] { mark(c) }
        }
        topLevel.forEach(mark)
        topLevel += sessions.filter { !reachable.contains($0.sessionId) }

        let sectionIds = Set(model.sections.map(\.id))
        var placed: [String: [SessionSummary]] = [:]
        let recentsId = model.sections.first(where: { $0.kind == "sessions" })?.id ?? "sessions"
        let pinnedId = model.sections.first(where: { $0.kind == "pinned" })?.id ?? "pinned"
        for s in topLevel {
            if pinnedSet.contains(s.key) { placed[pinnedId, default: []].append(s) }
            else if let sec = model.assignments[s.key], sectionIds.contains(sec) { placed[sec, default: []].append(s) }
            else { placed[recentsId, default: []].append(s) }
        }

        func ordered(_ rows: [SessionSummary], section: SidebarSection) -> [SessionSummary] {
            if section.kind == "pinned" {
                let idx = Dictionary(model.pinned.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
                return rows.sorted { (idx[$0.key] ?? .max) < (idx[$1.key] ?? .max) }
            }
            var sorted = rows.sorted(by: byRecency)
            let userOrder = model.order[section.id].map { !$0.isEmpty } ?? false
            if !userOrder && section.sortBy == "alpha" {
                sorted = rows.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            } else if !userOrder && section.sortBy == "created" {
                sorted = rows.sorted { ($0.createdAt ?? 0) > ($1.createdAt ?? 0) }
            } else if let order = model.order[section.id], !order.isEmpty {
                let idx = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
                sorted = rows.sorted {
                    switch (idx[$0.key], idx[$1.key]) {
                    case let (a?, b?): return a < b
                    case (_?, nil): return true
                    case (nil, _?): return false
                    default: return byRecency($0, $1)
                    }
                }
            }
            return section.ascending && !userOrder ? sorted.reversed() : sorted
        }

        func hiddenSummary(of s: SessionSummary, seen: Set<String>) -> HiddenSummary {
            var h = HiddenSummary()
            func walk(_ x: SessionSummary, _ seen: Set<String>) {
                for c in children[x.sessionId] ?? [] where !seen.contains(c.sessionId) {
                    h.total += 1
                    switch SidebarTree.state(of: c) {
                    case .failed: h.failed += 1
                    case .waiting: h.waiting += 1
                    case .working: h.working += 1
                    case .unread: h.unread += 1
                    case .idle: break
                    }
                    walk(c, seen.union([x.sessionId]))
                }
            }
            walk(s, seen.union([s.sessionId]))
            return h
        }

        var out: [Item] = []
        func emit(_ s: SessionSummary, depth: Int, inPinned: Bool, sectionId: String, seen: Set<String>) {
            let kids = (children[s.sessionId] ?? []).filter { !seen.contains($0.sessionId) }.sorted(by: byRecency)
            let folded = collapsedFamilies.contains(s.key)
            out.append(Item(id: "row-\(s.key)-\(inPinned)", title: "", content: .row(
                Node(session: s, depth: depth, childCount: kids.count, collapsed: folded, inPinned: inPinned,
                     sectionId: sectionId,
                     hidden: folded && !kids.isEmpty ? hiddenSummary(of: s, seen: seen) : HiddenSummary()))))
            if !folded && depth < 4 {
                for c in kids { emit(c, depth: depth + 1, inPinned: inPinned, sectionId: sectionId, seen: seen.union([s.sessionId])) }
            }
        }

        /// Rows of a section, split into the section's `groupBy` groups (Claude.app: date, status,
        /// folder; anything else is a flat list). Rows keep the section's own order inside a group.
        func emitRows(_ rows: [SessionSummary], section: SidebarSection) {
            let groups = SidebarTree.groups(rows, by: section.groupBy, best: { best($0) })
            for g in groups {
                if let label = g.label {
                    out.append(Item(id: "grp-\(section.id)-\(g.key)", title: label, content: .groupHeader(label)))
                }
                for s in g.rows { emit(s, depth: 0, inPinned: false, sectionId: section.id, seen: []) }
            }
        }

        for section in model.sections where section.shown && section.kind != "routines" {
            let rows = ordered(placed[section.id] ?? [], section: section)
            switch section.kind {
            case "pinned":
                for s in rows { emit(s, depth: 0, inPinned: true, sectionId: section.id, seen: []) }
            case "sessions":
                if rows.isEmpty { continue }
                out.append(Item(id: "hdr-\(section.id)", title: "Recents", content: .header(section)))
                if !section.collapsed { emitRows(rows, section: section) }
            default:
                out.append(Item(id: "hdr-\(section.id)", title: section.name, content: .header(section)))
                if !section.collapsed { emitRows(rows, section: section) }
            }
        }
        return out
    }
}
