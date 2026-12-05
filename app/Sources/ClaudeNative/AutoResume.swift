import AppKit
import SwiftUI

/// A daemon-persisted scheduled auto-resume ("night autopilot").
struct ScheduledResume: Codable, Equatable, Sendable, Identifiable {
    let sessionId: String
    let projectId: String
    let cwd: String
    let resumeAtMs: Int64
    let prompt: String
    let model: String?
    let effort: String?
    let permissionMode: String?
    let fastMode: Bool?
    let armedAtMs: Int64
    let reason: String?

    var id: String { sessionId }
    var resumeDate: Date { Date(timeIntervalSince1970: Double(resumeAtMs) / 1000.0) }

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case projectId = "project_id"
        case cwd
        case resumeAtMs = "resume_at_ms"
        case prompt, model, effort
        case permissionMode = "permission_mode"
        case fastMode = "fast_mode"
        case armedAtMs = "armed_at_ms"
        case reason
    }
}

struct RateLimitNotice: Equatable, Sendable {
    let sessionId: String
    let resetsAt: Date?
    let limitType: String?
    let detectedAt: Date
}

/// Separate observable store for auto-resume state so countdown ticks and schedule updates never
/// invalidate the chat feed or composer view hierarchy.
@MainActor @Observable
final class AutoResumeStore {
    static let shared = AutoResumeStore()
    static let defaultPrompt = "Continue where you left off."
    /// Small safety buffer past Anthropic's reported `resetsAt` so the quota window is open.
    static let resetBufferSeconds: TimeInterval = 15

    var schedules: [String: ScheduledResume] = [:]
    /// Granular set observed by `SidebarListController` so only armed membership changes redraw rows.
    var armedSessionIds: Set<String> = []
    /// Sessions that received a structured `status == "rejected"` rate-limit event.
    var rateLimits: [String: RateLimitNotice] = [:]
    /// Session currently showing the inline schedule / prompt editor above the composer.
    var editingSessionId: String? = nil

    func applyList(_ list: [ScheduledResume]) {
        var next: [String: ScheduledResume] = [:]
        for item in list { next[item.sessionId] = item }
        schedules = next
        let ids = Set(next.keys)
        if armedSessionIds != ids { armedSessionIds = ids }
    }

    func applyUpdate(sessionId: String, status: String, schedule: ScheduledResume?) {
        if status == "armed", let schedule {
            schedules[sessionId] = schedule
            rateLimits.removeValue(forKey: sessionId)
            if editingSessionId == sessionId { editingSessionId = nil }
        } else {
            schedules.removeValue(forKey: sessionId)
        }
        let ids = Set(schedules.keys)
        if armedSessionIds != ids { armedSessionIds = ids }
    }

    func recordRateLimit(sessionId: String, info: JSONValue, fallbackResetsAt: Date?) {
        guard !sessionId.isEmpty, !sessionId.hasPrefix("tab-") else { return }
        let status = info["status"]?.stringValue
        guard status == "rejected" else { return }
        let reset = Self.extractResetDate(from: info) ?? fallbackResetsAt
        let kind = info["rateLimitType"]?.stringValue
        rateLimits[sessionId] = RateLimitNotice(
            sessionId: sessionId,
            resetsAt: reset,
            limitType: kind,
            detectedAt: Date()
        )
    }

    func clearRateLimit(sessionId: String) {
        rateLimits.removeValue(forKey: sessionId)
    }

    private static func numberValue(_ v: JSONValue?) -> Double? {
        if case .number(let n)? = v { return n }
        return nil
    }

    static func extractResetDate(from info: JSONValue) -> Date? {
        if let n = numberValue(info["resetsAt"]) {
            let secs = n > 1e12 ? n / 1000.0 : n
            return Date(timeIntervalSince1970: secs)
        }
        if case .object(let windows)? = info["unifiedWindows"] {
            var best: (util: Double, date: Date)?
            for (_, w) in windows {
                guard let n = numberValue(w["resetsAt"]) else { continue }
                let secs = n > 1e12 ? n / 1000.0 : n
                let u = numberValue(w["utilization"]) ?? 0
                if best == nil || u > best!.util {
                    best = (u, Date(timeIntervalSince1970: secs))
                }
            }
            return best?.date
        }
        return nil
    }

    nonisolated static func formatTargetTime(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        if Calendar.current.isDateInToday(d) {
            f.dateFormat = "h:mm a"
            return f.string(from: d)
        }
        f.dateFormat = "EEE h:mm a"
        return f.string(from: d)
    }

    nonisolated static func formatCountdown(to target: Date, now: Date = Date()) -> String {
        let secs = target.timeIntervalSince(now)
        if secs <= 0 { return "now" }
        if secs < 60 { return "in \(Int(ceil(secs)))s" }
        let mins = Int(ceil(secs / 60.0))
        if mins < 60 { return "in \(mins)m" }
        let hrs = mins / 60
        let rem = mins % 60
        return rem == 0 ? "in \(hrs)h" : "in \(hrs)h \(rem)m"
    }
}

// MARK: - AppState RPCs & Slash Command

extension AppState {
    private struct ListScheduledResumesResp: Decodable {
        let schedules: [ScheduledResume]
    }
    private struct ScheduleResumeResp: Decodable {
        let schedule: ScheduledResume
    }

    /// Best known upcoming reset timestamp from plan usage (preferring the 5-hour session window
    /// or the highest-utilization window with a future reset date).
    func nextKnownResetDate(for sessionId: String? = nil) -> Date? {
        let now = Date()
        if let sid = sessionId, let notice = AutoResumeStore.shared.rateLimits[sid]?.resetsAt, notice > now {
            return notice
        }
        if let limits = planUsage?.limits {
            if let session = limits.first(where: { $0.kind == "session" }),
               let r = session.resetsAt, r > now {
                return r
            }
            if let top = planUsage?.top?.resetsAt, top > now {
                return top
            }
            if let any = limits.compactMap(\.resetsAt).filter({ $0 > now }).min() {
                return any
            }
        }
        return nil
    }

    func refreshScheduledResumes() async {
        if let resp = try? await client.request(["op": "list_scheduled_resumes"], as: ListScheduledResumesResp.self) {
            AutoResumeStore.shared.applyList(resp.schedules)
        }
    }

    func armAutoResume(
        sessionId: String,
        projectId: String,
        cwd: String,
        resumeAt: Date,
        prompt: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        permissionMode: String? = nil,
        fastMode: Bool? = nil,
        reason: String? = nil
    ) {
        guard !sessionId.isEmpty, !sessionId.hasPrefix("tab-") else { return }
        let cleanPrompt = (prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let finalPrompt = cleanPrompt.isEmpty ? AutoResumeStore.defaultPrompt : cleanPrompt
        let resumeAtMs = Int64((resumeAt.timeIntervalSince1970 * 1000.0).rounded())

        var req: [String: Any] = [
            "op": "schedule_resume",
            "session_id": sessionId,
            "project_id": projectId,
            "cwd": cwd,
            "resume_at_ms": resumeAtMs,
            "prompt": finalPrompt
        ]
        if let model, !model.isEmpty { req["model"] = model }
        if let effort, !effort.isEmpty { req["effort"] = effort }
        if let permissionMode, !permissionMode.isEmpty { req["permission_mode"] = permissionMode }
        if let fastMode { req["fast_mode"] = fastMode }
        if let reason, !reason.isEmpty { req["reason"] = reason }

        Task {
            do {
                let resp = try await client.request(req, as: ScheduleResumeResp.self)
                AutoResumeStore.shared.applyUpdate(sessionId: sessionId, status: "armed", schedule: resp.schedule)
            } catch {
                if let idx = tabs.firstIndex(where: { $0.sessionId == sessionId }) {
                    tabs[idx].errorBanner = error.localizedDescription
                }
            }
        }
    }

    func armAutoResumeForTab(_ tab: OpenTab, resumeAt: Date? = nil, prompt: String? = nil, reason: String? = nil) {
        guard let sid = tab.sessionId, !sid.isEmpty, !sid.hasPrefix("tab-") else {
            if let idx = tabs.firstIndex(where: { $0.id == tab.id }) {
                tabs[idx].errorBanner = "Send a message first before scheduling auto-resume."
            }
            return
        }
        let target: Date?
        if let resumeAt {
            target = resumeAt
        } else if let reset = nextKnownResetDate(for: sid) {
            target = reset.addingTimeInterval(AutoResumeStore.resetBufferSeconds)
        } else {
            target = nil
        }
        guard let target else {
            AutoResumeStore.shared.editingSessionId = sid
            return
        }
        armAutoResume(
            sessionId: sid,
            projectId: tab.projectId,
            cwd: tab.cwd,
            resumeAt: target,
            prompt: prompt,
            model: tab.model,
            effort: tab.effort,
            permissionMode: tab.permissionMode,
            fastMode: tab.fastMode,
            reason: reason ?? AutoResumeStore.shared.rateLimits[sid]?.limitType ?? "reset"
        )
    }

    func armAutoResumeForSession(_ session: SessionSummary, resumeAt: Date? = nil, prompt: String? = nil) {
        let target = resumeAt ?? nextKnownResetDate(for: session.sessionId)?.addingTimeInterval(AutoResumeStore.resetBufferSeconds)
        guard let target else {
            openSession(session)
            AutoResumeStore.shared.editingSessionId = session.sessionId
            return
        }
        armAutoResume(
            sessionId: session.sessionId,
            projectId: session.projectId,
            cwd: session.cwd,
            resumeAt: target,
            prompt: prompt,
            model: session.model,
            effort: session.effort,
            permissionMode: session.permissionMode,
            reason: "reset"
        )
    }

    private struct CancelResumeResp: Decodable {
        let cancelled: Bool
    }

    func cancelAutoResume(sessionId: String) {
        guard !sessionId.isEmpty else { return }
        Task {
            do {
                _ = try await client.request([
                    "op": "cancel_scheduled_resume",
                    "session_id": sessionId
                ], as: CancelResumeResp.self)
                AutoResumeStore.shared.applyUpdate(sessionId: sessionId, status: "cancelled", schedule: nil)
            } catch {
                if let idx = tabs.firstIndex(where: { $0.sessionId == sessionId }) {
                    tabs[idx].errorBanner = error.localizedDescription
                }
            }
        }
    }

    func runAutoResumeNow(tabId: String) {
        guard let tab = tabs.first(where: { $0.id == tabId }),
              let sid = tab.sessionId,
              let schedule = AutoResumeStore.shared.schedules[sid] else { return }
        cancelAutoResume(sessionId: sid)
        sendQuickPrompt(schedule.prompt)
    }

    func handleScheduledResumeUpdate(sessionId: String, status: String, schedule: ScheduledResume?, error: String?) {
        AutoResumeStore.shared.applyUpdate(sessionId: sessionId, status: status, schedule: schedule)
        let title = tabs.first(where: { $0.sessionId == sessionId })?.title
            ?? sessions.first(where: { $0.sessionId == sessionId })?.title
            ?? "Session"
        switch status {
        case "fired":
            if let idx = tabs.firstIndex(where: { $0.sessionId == sessionId }) {
                tabs[idx].errorBanner = nil
            }
            sendLocalNotification(
                title: "Auto-resume started · \(title)",
                body: "Resuming session after limit reset"
            )
            Task { await refreshSessionsList() }
        case "failed":
            let msg = error ?? "Could not auto-resume session"
            if let idx = tabs.firstIndex(where: { $0.sessionId == sessionId }) {
                tabs[idx].errorBanner = "Auto-resume failed: \(msg)"
            }
            sendLocalNotification(
                title: "Auto-resume failed · \(title)",
                body: msg
            )
        default:
            break
        }
    }

    /// Host slash command: `/auto-resume [cancel|off|+15m|+2h] [prompt]`
    func hostAutoResume(tabIndex idx: Int, arg: String) {
        guard idx < tabs.count else { return }
        let tab = tabs[idx]
        guard let sid = tab.sessionId, !sid.isEmpty, !sid.hasPrefix("tab-") else {
            tabs[idx].errorBanner = "Send a message first before scheduling auto-resume."
            return
        }
        let trimmed = arg.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower == "cancel" || lower == "off" || lower == "stop" {
            cancelAutoResume(sessionId: sid)
            AutoResumeStore.shared.editingSessionId = nil
            return
        }
        if trimmed.isEmpty {
            if AutoResumeStore.shared.schedules[sid] != nil {
                AutoResumeStore.shared.editingSessionId = sid
            } else {
                armAutoResumeForTab(tab)
            }
            return
        }
        // Optional leading relative offset: `+10s`, `+15m`, `+2h` followed by optional custom prompt.
        let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        if let first = parts.first, first.hasPrefix("+"), first.count >= 3,
           let unit = first.last, ["s", "m", "h"].contains(unit),
           let num = Double(first.dropFirst().dropLast()), num > 0 {
            let mult: TimeInterval = unit == "h" ? 3600 : (unit == "m" ? 60 : 1)
            let prompt = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : nil
            armAutoResumeForTab(tab, resumeAt: Date().addingTimeInterval(num * mult), prompt: prompt, reason: "manual")
            return
        }
        armAutoResumeForTab(tab, prompt: trimmed, reason: "reset")
    }
}

// MARK: - Bottom Dock Views

struct AutoResumeDockView: View {
    @Environment(AppState.self) var state
    let tab: OpenTab
    private var store = AutoResumeStore.shared

    init(tab: OpenTab) {
        self.tab = tab
    }

    var body: some View {
        if let sid = tab.sessionId, !sid.isEmpty, !sid.hasPrefix("tab-") {
            if let schedule = store.schedules[sid] {
                AutoResumeArmedCard(tab: tab, schedule: schedule, editing: store.editingSessionId == sid)
            } else if store.editingSessionId == sid {
                AutoResumeEditorCard(tab: tab, existing: nil)
            } else if let notice = effectiveRateLimitNotice(for: sid) {
                AutoResumePromptBanner(tab: tab, notice: notice)
            }
        }
    }

    private func effectiveRateLimitNotice(for sid: String) -> RateLimitNotice? {
        if let live = store.rateLimits[sid] {
            return live
        }
        // Also surface on an existing session whose last recorded error category is `rate_limit`
        // when we have a future reset timestamp and the user hasn't dismissed it.
        if let summary = state.sessions.first(where: { $0.sessionId == sid }),
           summary.dot == "error",
           summary.errorCategory == "rate_limit",
           let reset = state.nextKnownResetDate(for: sid),
           !DismissedRateLimits.shared.ids.contains(sid) {
            return RateLimitNotice(sessionId: sid, resetsAt: reset, limitType: "five_hour", detectedAt: Date())
        }
        return nil
    }
}

@MainActor @Observable
private final class DismissedRateLimits {
    static let shared = DismissedRateLimits()
    var ids: Set<String> = []
}

private struct AutoResumePromptBanner: View {
    @Environment(AppState.self) var state
    let tab: OpenTab
    let notice: RateLimitNotice

    var body: some View {
        let reset = notice.resetsAt ?? state.nextKnownResetDate(for: notice.sessionId)
        HStack(spacing: 8.z) {
            ClaudeIcon(glyph: .usageGaugeHigh, px: 16, fallback: "gauge.with.dots.needle.100percent")
                .foregroundStyle(ClaudeTheme.danger)
            Text(reset.map { "Limit reached \u{00B7} resets at \(AutoResumeStore.formatTargetTime($0))" } ?? "Limit reached")
                .font(.claude(.footnote, weight: .medium))
                .foregroundStyle(ClaudeTheme.textPrimary)
                .lineLimit(1)
            Spacer(minLength: 8.z)
            Button(action: {
                let target = reset?.addingTimeInterval(AutoResumeStore.resetBufferSeconds)
                state.armAutoResumeForTab(tab, resumeAt: target, reason: notice.limitType ?? "rate_limit")
            }) {
                HStack(spacing: 5.z) {
                    ClaudeIcon(glyph: .clock, px: 14, fallback: "clock")
                    Text("Resume after reset")
                        .font(.claude(.caption, weight: .medium))
                }
                .foregroundStyle(DT.C.cdsOnAccent)
                .padding(.horizontal, 10.z)
                .padding(.vertical, 5.z)
                .background(DT.C.cdsFillAccent)
                .clipShape(RoundedRectangle(cornerRadius: 7.z))
            }
            .buttonStyle(.plain)

            Button("Dismiss") {
                AutoResumeStore.shared.clearRateLimit(sessionId: notice.sessionId)
                DismissedRateLimits.shared.ids.insert(notice.sessionId)
            }
            .buttonStyle(.claudeGhost)
            .font(.claude(.caption, weight: .medium))
            .foregroundStyle(ClaudeTheme.textSecondary)
        }
        .padding(.horizontal, 12.z)
        .padding(.vertical, 8.z)
        .background(DT.C.cdsBgDanger)
        .clipShape(RoundedRectangle(cornerRadius: 10.z))
        .overlay(RoundedRectangle(cornerRadius: 10.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
    }
}

private struct AutoResumeArmedCard: View {
    @Environment(AppState.self) var state
    let tab: OpenTab
    let schedule: ScheduledResume
    let editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8.z) {
            HStack(spacing: 8.z) {
                ClaudeIcon(glyph: .clock, px: 16, fallback: "clock")
                    .foregroundStyle(DT.C.cdsTextAccent)

                Text("Auto-resume at \(AutoResumeStore.formatTargetTime(schedule.resumeDate))")
                    .font(.claude(.footnote, weight: .medium))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                    .lineLimit(1)

                TimelineView(.periodic(from: .now, by: schedule.resumeDate.timeIntervalSinceNow < 90 ? 1 : 15)) { ctx in
                    Text(AutoResumeStore.formatCountdown(to: schedule.resumeDate, now: ctx.date))
                        .font(.claude(.caption, mono: true))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }

                Text("\u{00B7} Awake")
                    .font(.claude(.caption))
                    .foregroundStyle(DT.C.cdsTextSuccess)

                Spacer(minLength: 8.z)

                Button(editing ? "Close" : "Edit") {
                    AutoResumeStore.shared.editingSessionId = editing ? nil : schedule.sessionId
                }
                .buttonStyle(.claudeGhost)
                .font(.claude(.caption, weight: .medium))
                .foregroundStyle(ClaudeTheme.textSecondary)

                Button("Run now") {
                    state.runAutoResumeNow(tabId: tab.id)
                }
                .buttonStyle(.claudeGhost)
                .font(.claude(.caption, weight: .medium))
                .foregroundStyle(DT.C.cdsTextAccent)

                Button("Cancel") {
                    state.cancelAutoResume(sessionId: schedule.sessionId)
                    if editing { AutoResumeStore.shared.editingSessionId = nil }
                }
                .buttonStyle(.claudeGhost)
                .font(.claude(.caption, weight: .medium))
                .foregroundStyle(ClaudeTheme.textSecondary)
            }

            if !editing && schedule.prompt != AutoResumeStore.defaultPrompt {
                Text(schedule.prompt)
                    .font(.claude(.caption))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .lineLimit(1)
            }

            if editing {
                AutoResumeEditorFields(tab: tab, existing: schedule)
            }
        }
        .padding(.horizontal, 12.z)
        .padding(.vertical, 8.z)
        .background(ClaudeTheme.bgSurface)
        .clipShape(RoundedRectangle(cornerRadius: 10.z))
        .overlay(RoundedRectangle(cornerRadius: 10.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
    }
}

private struct AutoResumeEditorCard: View {
    let tab: OpenTab
    let existing: ScheduledResume?

    var body: some View {
        VStack(alignment: .leading, spacing: 8.z) {
            HStack(spacing: 8.z) {
                ClaudeIcon(glyph: .clock, px: 16, fallback: "clock")
                    .foregroundStyle(DT.C.cdsTextAccent)
                Text("Schedule auto-resume")
                    .font(.claude(.footnote, weight: .medium))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                Spacer()
                Button("Cancel") {
                    AutoResumeStore.shared.editingSessionId = nil
                }
                .buttonStyle(.claudeGhost)
                .font(.claude(.caption, weight: .medium))
                .foregroundStyle(ClaudeTheme.textSecondary)
            }
            AutoResumeEditorFields(tab: tab, existing: existing)
        }
        .padding(.horizontal, 12.z)
        .padding(.vertical, 8.z)
        .background(ClaudeTheme.bgSurface)
        .clipShape(RoundedRectangle(cornerRadius: 10.z))
        .overlay(RoundedRectangle(cornerRadius: 10.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
    }
}

private struct AutoResumeEditorFields: View {
    @Environment(AppState.self) var state
    let tab: OpenTab
    let existing: ScheduledResume?

    @State private var promptDraft: String = ""
    @State private var selectedTarget: Date = Date().addingTimeInterval(3600)
    @State private var initialized = false

    private enum Preset: Hashable {
        case reset(Date)
        case minutes(Int)

        var label: String {
            switch self {
            case .reset(let d): return "Reset (\(AutoResumeStore.formatTargetTime(d)))"
            case .minutes(let m): return m >= 60 ? "+\(m / 60)h" : "+\(m)m"
            }
        }
    }

    var body: some View {
        let reset = state.nextKnownResetDate(for: tab.sessionId)
        let presets: [Preset] = (reset.map { [Preset.reset($0)] } ?? []) + [.minutes(15), .minutes(60), .minutes(300)]

        VStack(alignment: .leading, spacing: 6.z) {
            HStack(spacing: 6.z) {
                ForEach(presets, id: \.self) { p in
                    Button(p.label) {
                        switch p {
                        case .reset(let d): selectedTarget = d.addingTimeInterval(AutoResumeStore.resetBufferSeconds)
                        case .minutes(let m): selectedTarget = Date().addingTimeInterval(TimeInterval(m * 60))
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.claude(.caption, weight: .medium))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                    .padding(.horizontal, 8.z)
                    .padding(.vertical, 4.z)
                    .background(DT.C.cdsFillGhostHover)
                    .clipShape(RoundedRectangle(cornerRadius: 6.z))
                    .overlay(RoundedRectangle(cornerRadius: 6.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
                }
                Spacer()
                Text(AutoResumeStore.formatTargetTime(selectedTarget))
                    .font(.claude(.caption, mono: true))
                    .foregroundStyle(ClaudeTheme.textSecondary)
            }

            HStack(spacing: 8.z) {
                TextField(AutoResumeStore.defaultPrompt, text: $promptDraft)
                    .textFieldStyle(.plain)
                    .font(.claude(.footnote))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                    .padding(.horizontal, 8.z)
                    .padding(.vertical, 5.z)
                    .background(ClaudeTheme.bgCanvas)
                    .clipShape(RoundedRectangle(cornerRadius: 6.z))
                    .overlay(RoundedRectangle(cornerRadius: 6.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
                    .onSubmit { save() }

                Button(existing == nil ? "Arm" : "Save") { save() }
                    .buttonStyle(.plain)
                    .font(.claude(.caption, weight: .medium))
                    .foregroundStyle(DT.C.cdsOnAccent)
                    .padding(.horizontal, 10.z)
                    .padding(.vertical, 5.z)
                    .background(DT.C.cdsFillAccent)
                    .clipShape(RoundedRectangle(cornerRadius: 6.z))
            }
        }
        .onAppear {
            guard !initialized else { return }
            initialized = true
            promptDraft = existing?.prompt ?? AutoResumeStore.defaultPrompt
            if let existing {
                selectedTarget = existing.resumeDate
            } else if let reset {
                selectedTarget = reset.addingTimeInterval(AutoResumeStore.resetBufferSeconds)
            } else {
                selectedTarget = Date().addingTimeInterval(3600)
            }
        }
    }

    private func save() {
        state.armAutoResumeForTab(tab, resumeAt: selectedTarget, prompt: promptDraft, reason: existing?.reason ?? "manual")
    }
}
