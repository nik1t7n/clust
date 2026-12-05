import Foundation

/// Test-copy-only stand-in for the daemon's history search (docs/SEARCH.md), so the search UI can
/// be exercised before, and independently of, the real index.
///
/// It is inert in every normal run: it needs BOTH `CLAUDE_NATIVE_TEST_WINDOW=1` (only
/// `tools/ax/t.sh start` sets it, see TestHooks) AND `CLAUDE_NATIVE_TEST_SEARCH_FIXTURE=<json>`
/// (see `t.sh searchfx`). The owner's app has neither, so `active` is false and `request` never
/// reaches this file's code paths.
///
/// What it does when active:
/// - `search` / `search_status` that the real daemon refuses as an unknown op are answered from the
///   fixture (a list of text units); words match by substring, `mode` auto adds the units whose
///   `also` phrase matches (stands for "meaning"), after a delay, to show the merge.
/// - `get_transcript` with `around_uuid` is emulated on top of a full tail read, with the contract's
///   semantics (30 messages before the record to the end, `has_more` for older ones), since a
///   daemon without the feature ignores the field.
/// - `CLAUDE_NATIVE_TEST_SEARCH_SEMANTIC=on|off|unavailable` sets the `semantic` state reported.
enum SearchMock {
    static let fixturePath: String? = {
        let p = ProcessInfo.processInfo.environment["CLAUDE_NATIVE_TEST_SEARCH_FIXTURE"]
        return (p?.isEmpty == false) ? p : nil
    }()
    static let active: Bool = TestHooks.enabled && fixturePath != nil

    private static let semanticState = ProcessInfo.processInfo.environment["CLAUDE_NATIVE_TEST_SEARCH_SEMANTIC"] ?? "on"

    private struct Unit {
        var sessionId, projectId, uuid, role, title, project, text, also: String
        var ts: Int64
        var subagent, archived: Bool
    }

    private static let units: [Unit] = {
        guard let p = fixturePath, let d = try? Data(contentsOf: URL(fileURLWithPath: p)),
              let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let arr = root["units"] as? [[String: Any]] else { return [] }
        return arr.map {
            Unit(sessionId: $0["session_id"] as? String ?? "", projectId: $0["project_id"] as? String ?? "",
                 uuid: $0["message_uuid"] as? String ?? "", role: $0["role"] as? String ?? "user",
                 title: $0["session_title"] as? String ?? "", project: $0["project_name"] as? String ?? "",
                 text: $0["text"] as? String ?? "", also: $0["also"] as? String ?? "",
                 ts: ($0["ts_ms"] as? NSNumber)?.int64Value ?? 0,
                 subagent: $0["subagent"] as? Bool ?? false, archived: $0["archived"] as? Bool ?? false)
        }
    }()

    // MARK: around_uuid

    static func intercept<T: Decodable>(_ client: DaemonClient, _ payload: [String: Any], as type: T.Type) async throws -> T? {
        guard payload["op"] as? String == "get_transcript", let around = payload["around_uuid"] as? String,
              T.self == AppState.TranscriptResp.self else { return nil }
        let page = 300   // AppState.transcriptPage
        var p = payload
        p["around_uuid"] = nil
        p["tail_limit"] = 100_000
        let full = try await client.requestReal(p, as: AppState.TranscriptResp.self)
        guard let idx = full.messages.firstIndex(where: { $0.id == around }) else {
            return AppState.TranscriptResp(messages: Array(full.messages.suffix(page)),
                                           has_more: full.messages.count > page) as? T
        }
        let from = max(0, idx - 30)
        return AppState.TranscriptResp(messages: Array(full.messages[from...]), has_more: from > 0) as? T
    }

    // MARK: search

    /// A daemon without the op answers `{"id":"","ok":false,"error":"...unknown variant..."}`: no id
    /// to match, so the request itself only ends by timeout. The first search therefore probes the
    /// real daemon with a short timeout; when it does not answer, the mock serves every search from
    /// then on. A daemon that has `search` answers the probe and the mock is never used.
    private static let realLacksSearch = LockedFlag()

    static func fallback<T: Decodable>(_ client: DaemonClient, _ payload: [String: Any], as type: T.Type) async -> T? {
        guard let op = payload["op"] as? String, op == "search" || op == "search_status" else { return nil }
        if !realLacksSearch.value {
            if let real = try? await client.requestReal(payload, as: type, timeoutSeconds: 1.5) { return real }
            realLacksSearch.set()
        }
        let reply: [String: Any]
        if op == "search_status" {
            reply = ["units": units.count, "vectors": units.count, "pending_index": 0, "pending_vectors": 0,
                     "semantic": semanticState, "building": false, "last_error": NSNull()]
        } else {
            reply = await search(payload)
        }
        guard let d = try? JSONSerialization.data(withJSONObject: reply) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
        func set() { lock.lock(); flag = true; lock.unlock() }
    }

    private static func search(_ p: [String: Any]) async -> [String: Any] {
        let t0 = CFAbsoluteTimeGetCurrent()
        let query = (p["query"] as? String ?? "").lowercased()
        let tokens = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let mode = p["mode"] as? String ?? "auto"
        let f = p["filter"] as? [String: Any] ?? [:]
        let projects = f["project_ids"] as? [String] ?? []
        let sessions = f["session_ids"] as? [String] ?? []
        let roles = f["roles"] as? [String] ?? []
        let after = (f["after_ms"] as? NSNumber)?.int64Value
        let before = (f["before_ms"] as? NSNumber)?.int64Value
        let archived = f["include_archived"] as? Bool ?? false
        let subs = f["include_subagents"] as? Bool ?? false
        let limit = p["limit"] as? Int ?? 30
        let grouped = p["group_by_session"] as? Bool ?? true
        let meaning = mode != "words" && semanticState == "on"
        if mode == "auto" && semanticState == "on" { try? await Task.sleep(nanoseconds: 700_000_000) }

        var hits: [(unit: Unit, score: Double, meaning: Bool)] = []
        for u in units where !tokens.isEmpty {
            guard (projects.isEmpty || projects.contains(u.projectId)), (sessions.isEmpty || sessions.contains(u.sessionId)),
                  (roles.isEmpty || roles.contains(u.role)), after.map({ u.ts >= $0 }) ?? true,
                  before.map({ u.ts < $0 }) ?? true, archived || !u.archived, subs || !u.subagent else { continue }
            let low = u.text.lowercased()
            let word = tokens.allSatisfy { low.contains($0) }
            let sense = meaning && !word && !u.also.isEmpty && tokens.contains(where: { u.also.lowercased().contains($0) })
            if word { hits.append((u, 2 + (u.role == "user" ? 0.5 : 0), false)) }
            else if sense { hits.append((u, 1, true)) }
        }
        hits.sort { $0.score != $1.score ? $0.score > $1.score : $0.unit.ts > $1.unit.ts }
        var out: [(Unit, Double, Bool)] = []
        if grouped {
            var order: [String] = [], per: [String: [(Unit, Double, Bool)]] = [:]
            for h in hits {
                if per[h.unit.sessionId] == nil { order.append(h.unit.sessionId) }
                if (per[h.unit.sessionId]?.count ?? 0) < 3 { per[h.unit.sessionId, default: []].append((h.unit, h.score, h.meaning)) }
            }
            for s in order { out += per[s] ?? [] }
        } else { out = hits.map { ($0.unit, $0.score, $0.meaning) } }
        let shown = out.prefix(limit).map { hit($0.0, tokens: tokens, score: $0.1, meaning: $0.2) }
        return ["hits": shown, "took_ms": Int((CFAbsoluteTimeGetCurrent() - t0) * 1000),
                "semantic": mode == "words" ? "skipped" : semanticState, "total_estimate": hits.count]
    }

    private static func hit(_ u: Unit, tokens: [String], score: Double, meaning: Bool) -> [String: Any] {
        // A window of the text around the first match; highlights are (start, length) in unicode scalars.
        let scalars = Array(u.text.unicodeScalars)
        let low = Array(u.text.lowercased().unicodeScalars)
        func find(_ t: String, from: Int = 0) -> Int? {
            let n = Array(t.unicodeScalars)
            guard !n.isEmpty, low.count == scalars.count, low.count >= n.count else { return nil }
            var i = from
            while i + n.count <= low.count { if Array(low[i..<i + n.count]) == n { return i }; i += 1 }
            return nil
        }
        let first = tokens.compactMap { find($0) }.min() ?? 0
        let start = max(0, first - 60)
        let end = min(scalars.count, start + 240)
        var snippet = ""
        snippet.unicodeScalars.append(contentsOf: scalars[start..<end])
        var hl: [[Int]] = []
        for t in tokens {
            var at = start
            while let i = find(t, from: at), i < end {
                let len = min(t.unicodeScalars.count, end - i)
                hl.append([i - start, len]); at = i + max(len, 1)
            }
        }
        return ["session_id": u.sessionId, "project_id": u.projectId, "message_uuid": u.uuid, "role": u.role, "ts_ms": u.ts,
                "subagent": u.subagent, "chunk": 0, "session_title": u.title, "project_name": u.project,
                "snippet": snippet, "highlights": hl, "score": score, "sources": [meaning ? "meaning" : "words"]]
    }
}
