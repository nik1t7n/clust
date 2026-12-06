import AppKit
import SwiftUI

/// Session titles and export, from Claude.app's flows (docs/re/08-rewind-side-titles.md):
/// - auto title: clauded titles a new session after its first turn (`SessionManager::auto_title`)
///   and sends `session_title`; a title the user set meanwhile is kept;
/// - rename: the header title edits inline; the new title goes to the app's metadata and, for a
///   live session, to the CLI with `rename_session {title, source: "host", session_id}`;
/// - export: `export_conversation` answers `{default_filename, text}`, saved to Downloads.

extension AppState {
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

