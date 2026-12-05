import AppKit
import SwiftUI

// History search, app side (docs/SEARCH.md is the contract).
//
//   Cmd+K "Messages" scope   MessageSearchModel + MessageSearchPane (a pane of the quick switcher)
//   Enter / click            AppState.openSession(_, around:) -> SearchReveal -> MessageListView
//   Cmd+F in a session       SessionFindModel + SessionFindBar
//
// Why two requests per query: the words answer is back in milliseconds, the meaning answer needs an
// embedding call (1.3-1.7 s), so the pane shows the words answer at once and replaces it, keeping the
// selection, when the `auto` answer arrives. A stale request is dropped by a generation counter and
// cancelled before it is sent. Filters are sent as the RPC Filter; nothing is parsed out of the text.

// MARK: Wire shapes (lenient: a missing field is its empty value)

extension Int: EmptyDefault { static var empty: Int { 0 } }
extension Int64: EmptyDefault { static var empty: Int64 { 0 } }

struct SearchHit: Codable, Identifiable, Equatable, Sendable {
    @Missing var sessionId: String = ""
    @Missing var projectId: String = ""
    @Missing var messageUuid: String = ""
    @Missing var role: String = ""
    @Missing var tsMs: Int64 = 0
    @Missing var chunk: Int = 0
    @Missing var sessionTitle: String = ""
    @Missing var projectName: String = ""
    @Missing var snippet: String = ""
    /// (start, length) pairs in Unicode scalars of `snippet`.
    @Missing var highlights: [[Int]] = []
    @Missing var sources: [String] = []
    var id: String { "\(sessionId)/\(messageUuid)/\(chunk)" }
    var date: Date { Date(timeIntervalSince1970: TimeInterval(tsMs) / 1000) }

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id", projectId = "project_id", messageUuid = "message_uuid", role
        case tsMs = "ts_ms", chunk, sessionTitle = "session_title", projectName = "project_name"
        case snippet, highlights, sources
    }
}

struct SearchReply: Decodable, Sendable {
    @Missing var hits: [SearchHit] = []
    @Missing var tookMs: Int = 0
    /// on | off | unavailable | skipped
    @Missing var semantic: String = ""
    @Missing var totalEstimate: Int = 0
    /// The query actually searched when it was retyped from the wrong keyboard layout.
    @Missing var correctedQuery: String = ""
    enum CodingKeys: String, CodingKey {
        case hits, tookMs = "took_ms", semantic, totalEstimate = "total_estimate", correctedQuery = "corrected_query"
    }
}

struct SearchStatus: Decodable, Sendable {
    @Missing var semantic: String = ""
    @Missing var building: Bool = false
    @Missing var sessions: Int = 0
    var lastError: String?
    enum CodingKeys: String, CodingKey { case semantic, building, sessions, lastError = "last_error" }
}

/// The RPC `filter`, built from chips only.
struct SearchFilterSpec {
    var projectIds: [String] = []
    var sessionIds: [String] = []
    var roles: [String] = []
    var after: Date?
    var before: Date?
    var includeArchived = false
    var includeSubagents = false

    var json: [String: Any] {
        var f: [String: Any] = ["project_ids": projectIds, "session_ids": sessionIds, "roles": roles,
                                "include_archived": includeArchived, "include_subagents": includeSubagents]
        if let after { f["after_ms"] = Int64(after.timeIntervalSince1970 * 1000) }
        if let before { f["before_ms"] = Int64(before.timeIntervalSince1970 * 1000) }
        return f
    }
}

enum SearchRPC {
    static func request(query: String, filter: SearchFilterSpec, mode: String, limit: Int, grouped: Bool,
                        semanticTimeoutMs: Int? = nil, exact: Bool = false) -> [String: Any] {
        var r: [String: Any] = ["op": "search", "query": query, "filter": filter.json, "mode": mode,
                                "limit": limit, "group_by_session": grouped, "exact": exact]
        if let semanticTimeoutMs { r["semantic_timeout_ms"] = semanticTimeoutMs }
        return r
    }
}

// MARK: Reveal: open at a message

/// "Scroll the feed of this session to this record and flash it." The feed consumes a request once
/// it has found the row, so coming back to the tab later does not flash again.
@MainActor
final class SearchReveal: ObservableObject {
    static let shared = SearchReveal()
    struct Request: Equatable {
        let sessionId: String
        let uuid: String
        let query: String?
        let terms: [String]
        let snippet: String?
        let nonce: Int
    }
    @Published private(set) var request: Request?
    private(set) var consumed = 0
    private var nonce = 0

    func ask(sessionId: String, uuid: String, query: String? = nil, terms: [String] = [], snippet: String? = nil) {
        nonce += 1
        request = Request(sessionId: sessionId, uuid: uuid, query: query, terms: terms, snippet: snippet, nonce: nonce)
    }
    func consume(_ nonce: Int) { consumed = max(consumed, nonce) }
}

extension AppState {
    /// Open the session of a hit at its message. The sidebar list holds only the newest sessions,
    /// so a hit in an older or archived one is looked up in its project first. False only when
    /// there is nothing to look up.
    @discardableResult
    func openHit(sessionId: String, projectId: String = "", uuid: String, query: String? = nil, terms: [String] = [], snippet: String? = nil) -> Bool {
        if let s = sessions.first(where: { $0.sessionId == sessionId }) {
            openSession(s, around: uuid, query: query, terms: terms, snippet: snippet)
            return true
        }
        guard !projectId.isEmpty else { return false }
        struct Resp: Decodable { let sessions: [SessionSummary] }
        let client = self.client
        Task { @MainActor in
            guard let resp = try? await client.request([
                "op": "list_sessions", "project_id": projectId, "include_archived": true, "limit": 100_000,
            ], as: Resp.self), let s = resp.sessions.first(where: { $0.sessionId == sessionId }) else { return }
            self.openSession(s, around: uuid, query: query, terms: terms, snippet: snippet)
        }
        return true
    }
}

// MARK: Highlighted snippet

enum SearchSnippet {
    /// Exact matched substrings highlighted by the search engine (handles inflections, layout fixes,
    /// and semantic matches where the transcript words differ from the raw query).
    static func matchedTerms(_ hit: SearchHit) -> [String] {
        let flat = hit.snippet.replacingOccurrences(of: "\n", with: " ")
        let scalars = flat.unicodeScalars
        var out: [String] = []
        var seen: Set<String> = []
        for pair in hit.highlights where pair.count == 2 {
            let (s, l) = (pair[0], pair[1])
            guard s >= 0, l > 0, s + l <= scalars.count else { continue }
            let lo = scalars.index(scalars.startIndex, offsetBy: s)
            let hi = scalars.index(lo, offsetBy: l)
            let word = String(flat[lo..<hi]).trimmingCharacters(in: .whitespacesAndNewlines)
            let key = word.lowercased()
            if !word.isEmpty, seen.insert(key).inserted { out.append(word) }
        }
        return out
    }

    /// The snippet with its highlight ranges (Unicode scalar offsets, per the contract) marked.
    static func attributed(_ hit: SearchHit) -> AttributedString {
        var a = AttributedString(hit.snippet.replacingOccurrences(of: "\n", with: " "))
        // A newline became a space one-for-one, so scalar offsets still hold.
        let text = String(a.characters)
        let scalars = text.unicodeScalars
        for pair in hit.highlights where pair.count == 2 {
            let (s, l) = (pair[0], pair[1])
            guard s >= 0, l > 0, s + l <= scalars.count else { continue }
            let lo = scalars.index(scalars.startIndex, offsetBy: s)
            let hi = scalars.index(lo, offsetBy: l)
            guard let r = Range<AttributedString.Index>(lo..<hi, in: a) else { continue }
            a[r].foregroundColor = ClaudeTheme.textPrimary
            a[r].backgroundColor = ClaudeTheme.accent.opacity(0.28)
        }
        return a
    }
}

// MARK: Messages scope model

@MainActor
final class MessageSearchModel: ObservableObject {
    enum ProjectChoice: Equatable { case any, current, picked(String) }
    enum DateChoice: String, CaseIterable { case any = "Any time", today = "Today", week = "7 days", month = "30 days", custom = "Custom range" }

    struct Group: Identifiable {
        let id: String
        let title: String
        let project: String
        let date: Date
        let hits: [SearchHit]
    }

    @Published var groups: [Group] = []
    @Published var selectedId: String?
    @Published var semantic = ""          // on | off | unavailable | skipped | "" (unknown)
    @Published var lastError: String?
    @Published var searched = false       // a query has been answered at least once
    @Published var indexedSessions = 0    // from search_status: every session on disk, not the loaded list
    /// What was searched instead of the typed query (wrong keyboard layout); "" when as typed.
    @Published var corrected = ""
    /// Search the typed query as is: set by "search instead for", reset by the next edit.
    @Published var exact = false

    @Published var project: ProjectChoice = .any { didSet { refilter() } }
    @Published var date: DateChoice = .any { didSet { refilter() } }
    @Published var from = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date() { didSet { refilter() } }
    @Published var to = Date() { didSet { refilter() } }
    @Published var roles: Set<String> = [] { didSet { refilter() } }
    @Published var subagents = false { didSet { refilter() } }
    @Published var archived = false { didSet { refilter() } }
    /// Meaning search: off by default. Turning it on keeps the word results on screen and only
    /// adds the meaning ones (the daemon reuses its word lists); turning it off restores the
    /// word answer at once.
    @Published var meaning = false { didSet { if meaning != oldValue { meaningChanged() } } }
    /// The last words-only answer and what it answered (query, filter, exact), to restore it.
    private var lastWords: (key: String, reply: SearchReply)?

    weak var state: AppState?
    private(set) var query = ""
    private var task: Task<Void, Never>?
    private var generation = 0
    private var statusLoaded = false

    var flat: [SearchHit] { groups.flatMap(\.hits) }

    func filter(currentProject: String?) -> SearchFilterSpec {
        var f = SearchFilterSpec()
        switch project {
        case .any: break
        case .current: f.projectIds = currentProject.map { [$0] } ?? []
        case .picked(let id): f.projectIds = [id]
        }
        let cal = Calendar.current
        switch date {
        case .any: break
        case .today: f.after = cal.startOfDay(for: Date())
        case .week: f.after = cal.date(byAdding: .day, value: -7, to: Date())
        case .month: f.after = cal.date(byAdding: .day, value: -30, to: Date())
        case .custom:
            f.after = cal.startOfDay(for: min(from, to))
            f.before = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: max(from, to)))
        }
        f.roles = ["user", "assistant", "tool"].filter { roles.contains($0) }
        f.includeSubagents = subagents
        f.includeArchived = archived
        return f
    }

    private static func answerKey(_ q: String, _ f: SearchFilterSpec, _ exact: Bool) -> String {
        let data = try? JSONSerialization.data(withJSONObject: f.json, options: [.sortedKeys])
        return q + "\u{1}" + (data.map { String(decoding: $0, as: UTF8.self) } ?? "") + "\u{1}\(exact)"
    }

    private func meaningChanged() {
        guard let state, !query.isEmpty else { return }
        let filter = filter(currentProject: state.activeTab?.projectId)
        let key = Self.answerKey(query, filter, exact)
        guard let words = lastWords, words.key == key else { setQuery(query, exact: exact); return }
        task?.cancel()
        generation += 1
        let gen = generation
        if !meaning {
            apply(words.reply, gen: gen, final: true)
            return
        }
        // Only the meaning part is new: the word results stay on screen meanwhile.
        let (q, exact, client) = (query, self.exact, state.client)
        task = Task { [weak self] in
            if let r = try? await client.request(SearchRPC.request(query: q, filter: filter, mode: "auto", limit: 30, grouped: true,
                                                                   semanticTimeoutMs: 2500, exact: exact), as: SearchReply.self, timeoutSeconds: 10),
               !Task.isCancelled {
                self?.apply(r, gen: gen, final: true)
            }
        }
    }

    private func refilter() { if searched || !query.isEmpty { setQuery(query, exact: exact) } }

    /// Index size and meaning state, for the footer before any query.
    func loadStatus() {
        guard let client = state?.client else { return }
        Task { [weak self] in
            guard let st = try? await client.request(["op": "search_status"], as: SearchStatus.self) else { return }
            self?.semantic = st.semantic
            self?.lastError = st.lastError
            self?.indexedSessions = st.sessions
            self?.statusLoaded = true
        }
    }

    func setQuery(_ q: String, exact: Bool = false) {
        query = q.trimmingCharacters(in: .whitespacesAndNewlines)
        self.exact = exact
        task?.cancel()
        generation += 1
        let gen = generation
        guard let state else { return }
        if query.isEmpty {
            groups = []; selectedId = nil; searched = false
            return
        }
        let q = query
        let exact = self.exact
        let filter = filter(currentProject: state.activeTab?.projectId)
        let client = state.client
        let status = statusLoaded
        statusLoaded = true
        task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)   // debounce
            if Task.isCancelled { return }
            if !status, let st = try? await client.request(["op": "search_status"], as: SearchStatus.self),
               !Task.isCancelled, let self, gen == self.generation {
                self.semantic = st.semantic
                self.lastError = st.lastError
                self.indexedSessions = st.sessions
            }
            // 1. words: the instant answer.
            do {
                let r = try await client.request(SearchRPC.request(query: q, filter: filter, mode: "words", limit: 30, grouped: true, exact: exact),
                                                 as: SearchReply.self, timeoutSeconds: 10)
                if Task.isCancelled { return }
                self?.lastWords = (Self.answerKey(q, filter, exact), r)
                self?.apply(r, gen: gen, final: false)
            } catch {
                if Task.isCancelled { return }
                self?.fail(error, gen: gen)
                return
            }
            // 2. meaning, only when asked for: merged in, replaces the list when it arrives.
            guard self?.meaning == true, self?.semantic != "off" else { return }
            if let r = try? await client.request(SearchRPC.request(query: q, filter: filter, mode: "auto", limit: 30, grouped: true,
                                                                   semanticTimeoutMs: 2500, exact: exact), as: SearchReply.self, timeoutSeconds: 10),
               !Task.isCancelled {
                self?.apply(r, gen: gen, final: true)
            }
        }
    }

    private func fail(_ error: Error, gen: Int) {
        guard gen == generation else { return }
        groups = []; searched = true
        lastError = error.localizedDescription
    }

    private func apply(_ r: SearchReply, gen: Int, final: Bool) {
        guard gen == generation else { return }
        var order: [String] = []
        var per: [String: [SearchHit]] = [:]
        for h in r.hits {
            if per[h.sessionId] == nil { order.append(h.sessionId) }
            if (per[h.sessionId]?.count ?? 0) < 3 { per[h.sessionId, default: []].append(h) }
        }
        let new = order.map { sid -> Group in
            let hs = per[sid] ?? []
            return Group(id: sid, title: hs.first?.sessionTitle ?? "", project: hs.first?.projectName ?? "",
                         date: hs.map(\.date).max() ?? Date(), hits: hs)
        }
        groups = new
        searched = true
        corrected = r.correctedQuery
        if r.semantic != "skipped" && !r.semantic.isEmpty { semantic = r.semantic }
        // The selection stays on the same hit when it survived; else the first one.
        let ids = new.flatMap(\.hits).map(\.id)
        if selectedId == nil || !ids.contains(selectedId!) { selectedId = ids.first }
    }

    func move(_ delta: Int) {
        let ids = flat.map(\.id)
        guard !ids.isEmpty else { return }
        let i = selectedId.flatMap { ids.firstIndex(of: $0) } ?? -1
        selectedId = ids[max(0, min(ids.count - 1, i + delta))]
    }

    func openSelected() -> Bool {
        guard let id = selectedId, let h = flat.first(where: { $0.id == id }) else { return false }
        return open(h)
    }

    func open(_ h: SearchHit) -> Bool {
        let q = corrected.isEmpty ? query : corrected
        return state?.openHit(
            sessionId: h.sessionId,
            projectId: h.projectId,
            uuid: h.messageUuid,
            query: q,
            terms: SearchSnippet.matchedTerms(h),
            snippet: h.snippet
        ) ?? false
    }

    /// The reason behind the "?" when meaning search is not in play; nil when it is on.
    var semanticNote: String? {
        guard meaning else { return nil }
        switch semantic {
        case "off": return "Meaning search is off: no embedding key is set, so results match words only."
        case "unavailable":
            return "Meaning search is unavailable right now" + (lastError.map { " (\($0))" } ?? "") + ", so results match words only."
        default: return nil
        }
    }
}

// MARK: Messages scope view

struct MessageSearchPane: View {
    @ObservedObject var model: MessageSearchModel
    @Environment(AppState.self) var state
    var onOpened: () -> Void
    @State private var showRange = false

    var body: some View {
        VStack(spacing: 0) {
            chips
            Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2.z) {
                        if !model.corrected.isEmpty { correctedRow }
                        ForEach(model.groups) { g in
                            groupHeader(g)
                            ForEach(g.hits) { h in hitRow(h) }
                        }
                        if model.groups.isEmpty && model.searched {
                            VStack(spacing: 10.z) {
                                Text("No messages found")
                                    .font(.claude(.body))
                                    .foregroundStyle(ClaudeTheme.textSecondary)
                                if !model.meaning && model.semantic != "off" {
                                    Button { model.meaning = true } label: {
                                        ChipLabel(text: "Search by meaning", active: false, chevron: false, icon: "sparkle")
                                    }
                                    .buttonStyle(.claudeGhost)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40.z)
                        }
                    }
                    .padding(.vertical, 6.z)
                }
                .onChange(of: model.selectedId) { _, id in
                    if let id { withAnimation(ClaudeMotion.snap) { proxy.scrollTo(id) } }
                }
            }
        }
        .onAppear { model.state = state }
    }

    // MARK: chips

    private var chips: some View {
        HStack(spacing: 6.z) {
            ChipPopover(label: projectLabel, active: model.project != .any) { close in
                optionRow("Any project", model.project == .any) { model.project = .any; close() }
                if state.activeTab != nil { optionRow("This project", model.project == .current) { model.project = .current; close() } }
                Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1).padding(.vertical, 3.z)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(state.projects.prefix(40)) { p in
                            optionRow(p.name, model.project == .picked(p.projectId)) { model.project = .picked(p.projectId); close() }
                        }
                    }
                }
                .frame(maxHeight: 220.z)
            }
            ChipPopover(label: model.date.rawValue, active: model.date != .any) { close in
                ForEach(MessageSearchModel.DateChoice.allCases, id: \.self) { d in
                    optionRow(d.rawValue, model.date == d) { model.date = d; if d != .custom { close() } }
                }
                if model.date == .custom {
                    VStack(alignment: .leading, spacing: 6.z) {
                        DatePicker("From", selection: $model.from, displayedComponents: .date)
                        DatePicker("To", selection: $model.to, displayedComponents: .date)
                    }
                    .font(.claude(.footnote))
                    .padding(.horizontal, 8.z)
                    .padding(.top, 6.z)
                }
            }
            ChipPopover(label: whoLabel, active: !model.roles.isEmpty) { _ in
                whoRow("Me", "user")
                whoRow("Claude", "assistant")
                whoRow("Tools", "tool")
            }
            Button { model.subagents.toggle() } label: { ChipLabel(text: "Subagents", active: model.subagents, chevron: false) }
                .buttonStyle(.claudeGhost)
            Button { model.archived.toggle() } label: { ChipLabel(text: "Archived", active: model.archived, chevron: false) }
                .buttonStyle(.claudeGhost)
            Spacer(minLength: 0)
            Button { model.meaning.toggle() } label: {
                ChipLabel(text: "Meaning", active: model.meaning, chevron: false, icon: "sparkle")
            }
            .buttonStyle(.claudeGhost)
            .keyboardShortcut("e", modifiers: .command)
            .claudeTooltip(model.meaning ? "Words and meaning (\u{2318}E for words only)" : "Also find messages about the same topic in other words (\u{2318}E)")
            let help = [model.semanticNote, Self.syntaxHelp].compactMap { $0 }.joined(separator: "\n\n")
            ClaudeSymbol("questionmark.circle", px: 14)
                .font(.claude(.footnote))
                .foregroundStyle(ClaudeTheme.textMuted)
                .claudeTooltip(help)
                .accessibilityLabel(help)
        }
        .padding(.horizontal, 14.z)
        .padding(.vertical, 8.z)
    }

    /// Google's "showing results for": the retyped query, and a way back to the typed one.
    private var correctedRow: some View {
        HStack(spacing: 4.z) {
            Text("Showing results for")
                .foregroundStyle(ClaudeTheme.textSecondary)
            Text(model.corrected)
                .foregroundStyle(ClaudeTheme.textPrimary)
            Spacer(minLength: 8.z)
            Button("Search for \u{201C}\(model.query)\u{201D}") { model.setQuery(model.query, exact: true) }
                .buttonStyle(.claudeGhost)
                .foregroundStyle(ClaudeTheme.textSecondary)
        }
        .font(.claude(.footnote))
        .lineLimit(1)
        .padding(.horizontal, 14.z)
        .padding(.vertical, 4.z)
    }

    private var projectLabel: String {
        switch model.project {
        case .any: return "Any project"
        case .current: return "This project"
        case .picked(let id): return state.projects.first(where: { $0.projectId == id })?.name ?? "Project"
        }
    }

    private var whoLabel: String {
        if model.roles.isEmpty { return "Anyone" }
        return [("user", "Me"), ("assistant", "Claude"), ("tool", "Tools")].filter { model.roles.contains($0.0) }.map(\.1).joined(separator: ", ")
    }

    private func whoRow(_ title: String, _ role: String) -> some View {
        optionRow(title, model.roles.contains(role)) {
            if model.roles.contains(role) { model.roles.remove(role) } else { model.roles.insert(role) }
        }
    }

    private func optionRow(_ title: String, _ checked: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8.z) {
                ClaudeSymbol("checkmark", px: 12)
                    .font(.claude(.caption, weight: .semibold))
                    .opacity(checked ? 1 : 0)
                    .frame(width: 12.z)
                Text(title)
                    .font(.claude(.footnote))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(ClaudeTheme.textPrimary)
            .padding(.horizontal, 8.z)
            .padding(.vertical, 5.z)
            .contentShape(Rectangle())
        }
        .buttonStyle(.claudeGhost)
    }

    // MARK: results

    private func groupHeader(_ g: MessageSearchModel.Group) -> some View {
        HStack(spacing: 6.z) {
            Text(g.title)
                .font(.claude(.body, weight: .medium))
                .foregroundStyle(ClaudeTheme.textPrimary)
                .lineLimit(1)
            Text("· \(g.project)")
                .font(.claude(.footnote))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .lineLimit(1)
            Spacer(minLength: 8.z)
            Text(FeedBuilder.relativeLabel(g.date))
                .font(.claude(.caption))
                .foregroundStyle(ClaudeTheme.textMuted)
                .lineLimit(1)
        }
        .padding(.horizontal, 14.z)
        .padding(.top, 8.z)
        .padding(.bottom, 2.z)
    }

    /// The query syntax the daemon reads (daemon/src/search/syntax.rs).
    static let syntaxHelp = """
    "exact phrase"  these words, in this order
    -word  -"phrase"  leave out
    project:name  title:text  session:id
    from:me  from:claude  from:tools
    after:2026-11-01  before:2026-12  on:2026-12-03  after:7d
    is:archived  is:subagent
    """

    private func hitRow(_ h: SearchHit) -> some View {
        MessageHitRow(hit: h, selected: model.selectedId == h.id) {
            model.selectedId = h.id
            if model.open(h) { onOpened() }
        }
        .id(h.id)
    }
}

/// One found message: who wrote it and the snippet with matches marked. `showSession` adds the
/// session title when the row stands outside its session group (the All tab).
struct MessageHitRow: View {
    let hit: SearchHit
    var selected = false
    var showSession = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 8.z) {
                ClaudeSymbol(Self.roleIcon(hit.role), px: 12)
                    .font(.claude(.caption))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .frame(width: 14.z)
                VStack(alignment: .leading, spacing: 1.z) {
                    if showSession {
                        Text("\(hit.sessionTitle) · \(hit.projectName)")
                            .font(.claude(.footnote, weight: .medium))
                            .foregroundStyle(ClaudeTheme.textPrimary)
                            .lineLimit(1)
                    }
                    Text(SearchSnippet.attributed(hit))
                        .font(.claude(.footnote))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 14.z)
            .padding(.vertical, 5.z)
            .background(RoundedRectangle(cornerRadius: DT.L.cdsRadius).fill(selected ? ClaudeTheme.bgHover : Color.clear))
            .padding(.horizontal, 6.z)
            .contentShape(Rectangle())
        }
        .buttonStyle(.claudeGhost)
    }

    static func roleIcon(_ role: String) -> String {
        switch role {
        case "user": return "person"
        case "assistant": return "sparkle"
        case "tool": return "wrench.and.screwdriver"
        default: return "doc.text"
        }
    }
}

// MARK: In-session find (Cmd+F)

/// Matches of the open session, from `search` with `session_ids` = this session and mode words, so
/// messages that are not loaded yet are found too. Jumping reuses the around_uuid path.
@MainActor
final class SessionFindModel: ObservableObject {
    static let shared = SessionFindModel()
    @Published var visible = false
    @Published var query = ""
    @Published private(set) var hits: [SearchHit] = []
    @Published private(set) var index = 0
    @Published private(set) var done = false
    @Published var focusNonce = 0
    private var task: Task<Void, Never>?
    private var generation = 0
    private(set) var sessionId: String?

    func open(for sessionId: String?) {
        guard sessionId != nil else { return }
        if self.sessionId != sessionId { hits = []; index = 0; done = false }
        self.sessionId = sessionId
        visible = true
        focusNonce += 1
    }

    func close() {
        visible = false
        task?.cancel()
        generation += 1
    }

    func run(state: AppState) {
        task?.cancel()
        generation += 1
        let gen = generation
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sid = sessionId, !q.isEmpty else { hits = []; index = 0; done = false; return }
        var f = SearchFilterSpec()
        f.sessionIds = [sid]
        f.roles = ["user", "assistant"]
        let client = state.client
        task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            if Task.isCancelled { return }
            let r = try? await client.request(SearchRPC.request(query: q, filter: f, mode: "words", limit: 500, grouped: false),
                                              as: SearchReply.self, timeoutSeconds: 10)
            guard !Task.isCancelled, let self, gen == self.generation else { return }
            // Document order, so "next" reads down the conversation.
            self.hits = (r?.hits ?? []).sorted { $0.tsMs != $1.tsMs ? $0.tsMs < $1.tsMs : $0.messageUuid < $1.messageUuid }
            self.done = true
            self.index = 0
            if !self.hits.isEmpty { self.jump(state: state) }
        }
    }

    func step(_ delta: Int, state: AppState) {
        guard !hits.isEmpty else { return }
        index = (index + delta + hits.count) % hits.count
        jump(state: state)
    }

    private func jump(state: AppState) {
        guard let sid = sessionId, hits.indices.contains(index) else { return }
        let hit = hits[index]
        state.openHit(
            sessionId: sid,
            projectId: hit.projectId,
            uuid: hit.messageUuid,
            query: query,
            terms: SearchSnippet.matchedTerms(hit),
            snippet: hit.snippet
        )
    }
}

struct SessionFindBar: View {
    @ObservedObject var model: SessionFindModel
    @Environment(AppState.self) var state
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8.z) {
            ClaudeSymbol("magnifyingglass", px: 14)
                .font(.claude(.footnote))
                .foregroundStyle(ClaudeTheme.textSecondary)
            TextField("Find in session", text: $model.query)
                .textFieldStyle(.plain)
                .font(.claude(.body))
                .frame(width: 180.z)
                .focused($focused)
                .onSubmit { model.step(NSEvent.modifierFlags.contains(.shift) ? -1 : 1, state: state) }
                .onKeyPress(.escape) { model.close(); return .handled }
                .onChange(of: model.query) { _, _ in model.run(state: state) }
            Text(countLabel)
                .font(.claude(.caption, mono: true))
                .foregroundStyle(ClaudeTheme.textMuted)
                .frame(minWidth: 52.z, alignment: .trailing)
            navButton("chevron.up", "Previous match") { model.step(-1, state: state) }
            navButton("chevron.down", "Next match") { model.step(1, state: state) }
            navButton("xmark", "Close") { model.close() }
        }
        .padding(.horizontal, 10.z)
        .padding(.vertical, 6.z)
        .background(RoundedRectangle(cornerRadius: DT.L.cdsRadius).fill(ClaudeTheme.bgSurface))
        .overlay(RoundedRectangle(cornerRadius: DT.L.cdsRadius).stroke(ClaudeTheme.borderMedium, lineWidth: 1))
        .shadow(color: .black.opacity(0.18), radius: 8.z, y: 2.z)
        .onAppear { focused = true }
        .onChange(of: model.focusNonce) { _, _ in focused = true }
        .onChange(of: state.activeSessionId) { _, new in
            if new != model.sessionId { model.close() }
        }
    }

    private var countLabel: String {
        if model.query.trimmingCharacters(in: .whitespaces).isEmpty { return "" }
        if model.hits.isEmpty { return model.done ? "0 of 0" : "" }
        return "\(model.index + 1) of \(model.hits.count)"
    }

    private func navButton(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ClaudeSymbol(icon, px: 12)
                .font(.claude(.caption, weight: .medium))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .frame(width: 20.z, height: 20.z)
                .contentShape(Rectangle())
        }
        .buttonStyle(.claudeGhost)
        .accessibilityLabel(label)
    }
}

private struct ChipLabel: View {
    let text: String
    let active: Bool
    let chevron: Bool
    var icon: String? = nil
    var body: some View {
        HStack(spacing: 3.z) {
            if let icon { ClaudeSymbol(icon, px: 12).font(.claude(.micro)) }
            Text(text).lineLimit(1)
            if chevron { ClaudeSymbol("chevron.down", px: 12).font(.claude(.micro)) }
        }
        .font(.claude(.caption, weight: active ? .semibold : .regular))
        .foregroundStyle(active ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
        .padding(.horizontal, 9.z)
        .padding(.vertical, 3.z)
        .background(Capsule().fill(active ? ClaudeTheme.bgHover : Color.clear))
        .overlay(Capsule().stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
        .contentShape(Capsule())
    }
}

/// A filter chip that opens a small list of options in a popover.
private struct ChipPopover<Content: View>: View {
    let label: String
    let active: Bool
    @ViewBuilder let content: (_ close: @escaping () -> Void) -> Content
    @State private var open = false

    var body: some View {
        Button { open.toggle() } label: { ChipLabel(text: label, active: active, chevron: true) }
            .buttonStyle(.claudeGhost)
            .popover(isPresented: $open, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 0) { content { open = false } }
                    .padding(6.z)
                    .frame(minWidth: 170.z)
                    .tooltipRoot()
            }
    }
}
