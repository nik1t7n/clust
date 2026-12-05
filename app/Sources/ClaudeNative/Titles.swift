import AppKit
import SwiftUI

/// Session titles and export, from Claude.app's flows (docs/re/08-rewind-side-titles.md):
/// - auto title: after the first reply to a new session, `generate_session_title` on the opening
///   message (at most 2000 characters, `persist: false`); applied unless the user renamed meanwhile;
/// - rename: the header title edits inline; the new title goes to the app's metadata and, for a
///   live session, to the CLI with `rename_session {title, source: "host", session_id}`;
/// - export: `export_conversation` answers `{default_filename, text}`, saved to Downloads.

@MainActor
final class TitleStore {
    static let shared = TitleStore()
    /// Opening message of sessions whose title is still the provisional one, by tab id (before the
    /// session id is known) or session id.
    private var opening: [String: String] = [:]
    /// Sessions the user named by hand: never auto-titled.
    private var userNamed: Set<String> = []

    func noteOpening(key: String, text: String) { opening[key] = text }
    func rebind(from old: String, to new: String) {
        if let t = opening.removeValue(forKey: old) { opening[new] = t }
    }
    func take(key: String) -> String? { opening.removeValue(forKey: key) }
    func markUserNamed(_ id: String) { userNamed.insert(id); opening[id] = nil }
    func isUserNamed(_ id: String) -> Bool { userNamed.contains(id) }
}

extension AppState {
    /// Called when a new session's first message is sent.
    func noteOpeningMessage(tabId: String, text: String) {
        TitleStore.shared.noteOpening(key: tabId, text: text)
    }

    /// Called after a turn finished without error: title the session once.
    func autoTitleIfWanted(tabId: String) {
        guard let tab = tabs.first(where: { $0.id == tabId }), let sid = tab.sessionId,
              let first = TitleStore.shared.take(key: sid) ?? TitleStore.shared.take(key: tabId) else { return }
        if TitleStore.shared.isUserNamed(sid) { return }
        let description = String(first.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2000))
        guard !description.isEmpty else { return }
        let projectId = tab.projectId
        Task {
            guard let v = await cliTry(.generateSessionTitle, session: sid, cwd: tab.cwd,
                                       body: ["description": description, "persist": false], timeout: 30),
                  let raw = v["title"]?.stringValue else { return }
            let title = Self.cleanTitle(raw)
            guard !title.isEmpty, !TitleStore.shared.isUserNamed(sid) else { return }
            updateMeta(sessionId: sid, projectId: projectId, title: title)
            syncTitleToCLI(sessionId: sid, title: title)
        }
    }

    /// One line, whitespace collapsed, at most 200 characters.
    static func cleanTitle(_ s: String) -> String {
        let collapsed = s.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        return String(collapsed.prefix(200)).trimmingCharacters(in: .whitespaces)
    }

    /// Claude.app only renames a session that has a live engine; a probe process for a title would
    /// cost more than it gives.
    func syncTitleToCLI(sessionId: String, title: String) {
        guard let tab = tabs.first(where: { $0.sessionId == sessionId }),
              tab.pid != nil, tab.status != .hibernated else { return }
        Task { await cliTry(.renameSession, session: sessionId, body: ["title": title, "source": "host", "session_id": sessionId]) }
    }

    /// Header rename: start editing the title of the active session in place.
    func startInlineRename() {
        guard let tab = activeTab, let sid = tab.sessionId else { return }
        startRename(sessionId: sid, projectId: tab.projectId, currentTitle: tab.title)
    }

    func exportActiveConversation() {
        guard let tab = activeTab, let sid = tab.sessionId else {
            ToastCenter.shared.show("Export isn\u{2019}t available for this session.", error: true)
            return
        }
        Task {
            guard let v = try? await cli(.exportConversation, session: sid, cwd: tab.cwd, timeout: 30),
                  let text = v["text"]?.stringValue else {
                ToastCenter.shared.show("Failed to export session. You can try again.", error: true)
                return
            }
            let name = v["default_filename"]?.stringValue ?? "session-\(sid).txt"
            let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory() + "/Downloads")
            let url = dir.appendingPathComponent((name as NSString).lastPathComponent)
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                ToastCenter.shared.show("Session exported to \(url.path)")
            } catch {
                ToastCenter.shared.show("Failed to export session. You can try again.", error: true)
            }
        }
    }


    static func isUserPrompt(_ m: TranscriptMessage) -> Bool {
        m.role == "user" && !m.blocks.contains { if case .toolResult = $0 { return true }; return false }
    }
}

