import AppKit
import Combine
import Foundation

/// Keeps running sessions in step with what is on disk: skills, plugins and output styles.
///
/// Claude.app pushes `reload_skills` / `reload_plugins` / `reload_output_styles` to a live CLI when
/// its own stores change (main `index.chunk-DR6-VtTC.js`, `nw()` for skills and the output style
/// pick for styles). The clone has no store of its own, the folders are the source, so it looks at
/// them when something could have changed them: the app comes to the front (an editor or a
/// terminal ran in between) and a turn ends (Claude may have written a skill). No timers.
@MainActor
final class HostWatch {
    static let shared = HostWatch()

    private enum Kind: String, CaseIterable { case skills, plugins, outputStyles }
    private var seen: [String: String] = [:]
    private var started = false
    private var inFlight = false

    func start(_ state: AppState) {
        guard !started else { return }
        started = true
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak state] _ in
            guard let state else { return }
            Task { @MainActor in HostWatch.shared.check(state) }
        }
        check(state)
        // Thinking summaries cost tokens, so the CLI is asked for them only while the transcript
        // view shows thinking (main `oy()`: `set_max_thinking_tokens(null, summarized|omitted)`).
        // clauded keeps the choice: it tells every live process, also those without a tab, and
        // passes it as `--thinking-display` to processes it starts later.
        watchViewMode(state, last: state.transcriptViewMode)
    }

    /// Re-armed after every change (Observation fires once per registration).
    private func watchViewMode(_ state: AppState, last: TranscriptViewMode) {
        withObservationTracking { _ = state.transcriptViewMode } onChange: { [weak state] in
            Task { @MainActor in
                guard let state else { return }
                let mode = state.transcriptViewMode
                HostWatch.shared.watchViewMode(state, last: mode)
                if mode != last { HostWatch.shared.reportThinkingDisplay(state) }
            }
        }
    }

    /// Sent on every connection to clauded too (a restarted daemon starts without it).
    func reportThinkingDisplay(_ state: AppState) {
        let display = (state.transcriptViewMode == .thinking || state.transcriptViewMode == .verbose) ? "summarized" : "omitted"
        let client = state.client
        Task { _ = try? await client.request(["op": "set_thinking_display", "display": display], as: JSONValue.self) }
    }

    func check(_ state: AppState) {
        guard !inFlight else { return }
        let live = state.tabs.filter { $0.sessionId != nil && $0.status != .hibernated }
        let cwds = Array(Set(live.map(\.cwd)))
        inFlight = true
        Task.detached(priority: .utility) {
            let sigs = HostWatch.signatures(cwds: cwds)
            await MainActor.run {
                self.inFlight = false
                self.apply(sigs, state: state)
            }
        }
    }

    private func apply(_ sigs: [String: String], state: AppState) {
        var changed: [Kind] = []
        for (key, sig) in sigs {
            defer { seen[key] = sig }
            // The first look only records the baseline; nothing changed yet.
            guard let old = seen[key], old != sig, let kind = Kind(rawValue: key.split(separator: "|").first.map(String.init) ?? "")
            else { continue }
            if !changed.contains(kind) { changed.append(kind) }
        }
        guard !changed.isEmpty else { return }
        for tab in state.tabs where tab.sessionId != nil && tab.status != .hibernated && tab.status != .running {
            for kind in changed {
                let cmd: CC = kind == .skills ? .reloadSkills : kind == .plugins ? .reloadPlugins : .reloadOutputStyles
                Task { _ = await state.cliTry(cmd, session: tab.sessionId, cwd: tab.cwd) }
            }
        }
    }

    /// One signature per (kind, cwd): how many entries and the newest modification time under the
    /// folders that feed that kind, two levels deep (`skills/<name>/SKILL.md`).
    nonisolated private static func signatures(cwds: [String]) -> [String: String] {
        let home = NSHomeDirectory() + "/.claude"
        func sig(_ roots: [String]) -> String {
            var count = 0
            var newest: TimeInterval = 0
            let fm = FileManager.default
            for r in roots {
                guard let top = try? fm.contentsOfDirectory(atPath: r) else {
                    if let a = try? fm.attributesOfItem(atPath: r), let m = a[.modificationDate] as? Date {
                        count += 1; newest = max(newest, m.timeIntervalSince1970)
                    }
                    continue
                }
                for name in top {
                    let p = r + "/" + name
                    count += 1
                    if let a = try? fm.attributesOfItem(atPath: p), let m = a[.modificationDate] as? Date {
                        newest = max(newest, m.timeIntervalSince1970)
                    }
                    if let sub = try? fm.contentsOfDirectory(atPath: p) {
                        for s in sub {
                            count += 1
                            if let a = try? fm.attributesOfItem(atPath: p + "/" + s), let m = a[.modificationDate] as? Date {
                                newest = max(newest, m.timeIntervalSince1970)
                            }
                        }
                    }
                }
            }
            return "\(count):\(newest)"
        }
        var out: [String: String] = [:]
        out["skills|"] = sig([home + "/skills", home + "/commands"])
        out["outputStyles|"] = sig([home + "/output-styles"])
        out["plugins|"] = sig([home + "/plugins/installed_plugins.json"])
        for c in cwds {
            out["skills|" + c] = sig([c + "/.claude/skills", c + "/.claude/commands"])
            out["outputStyles|" + c] = sig([c + "/.claude/output-styles"])
        }
        return out
    }
}
