import AppKit
import SwiftUI

/// The "New" line of Claude.app: a wavy clay line with "New" in the middle, drawn above the first
/// reply that came while the session was not on screen.
///
/// Reverse engineered from Claude.app 18.21953.0 (`ion/assets/v1/c1c1ec7b9`):
/// - The line `MKe`: `div role=separator "flex select-none items-center gap-sm text-footnote
///   text-secondary"` = wave, "New" (`q1.label`, aria-label "New messages"), wave. The wave `cf`
///   (`c78058115`) is a 5 px tall span masked by a 12 x 5 tile `M0 2.5 Q3 0.5 6 2.5 T12 2.5`
///   (stroke 1) repeated along x, filled `bg-clay opacity-60`. Room around it (`aqe`): `mt-3 pb-7`.
/// - Where (`oqe`, `C4`): the scroll state saved when the reader leaves a session carries
///   `seenThrough` (the last thing it had). On return, the line goes above the first row after
///   that mark that has something new and is not the reader's own message; the mark is then
///   forgotten, so the next visit shows a line only if something came again.
///
/// Here the mark is the stable id of the last feed row when another session is shown or the app
/// quits; it is kept in Prefs (a session left yesterday still shows its line). The line of a visit
/// is decided when the session opens and stays for that visit.
@MainActor
final class UnreadLine {
    static let shared = UnreadLine()
    private static let key = "unreadSeenThrough"

    /// Session id -> stable id of the last row the reader had when they left it.
    private var marks: [String: String]
    /// The session on screen and the last row it showed.
    private var current: String?
    private var lastRow: [String: String] = [:]
    /// The row the line sits above for this visit ("" = no line this visit).
    private var visit: [String: String] = [:]
    /// The rows last shown (copy on write: no cost per update), for the test hook.
    private var shown: [FeedRowItem] = []

    private init() {
        marks = (Prefs.store.dictionary(forKey: Self.key) as? [String: String]) ?? [:]
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { UnreadLine.shared.leaveCurrent() }
        }
    }

    /// The feed rows of `session` with the "New" line in place. Called with every rows update of the
    /// session on screen; a different session than before means the reader left the previous one.
    func apply(_ rows: [FeedRowItem], session: String) -> [FeedRowItem] {
        if current != session {
            leaveCurrent()
            current = session
            visit[session] = lineRow(rows, after: marks.removeValue(forKey: session)) ?? ""
            save()
        }
        if let last = rows.last?.stableId { lastRow[session] = last }
        shown = rows
        guard let at = visit[session], !at.isEmpty, let i = rows.firstIndex(where: { $0.stableId == at }) else { return rows }
        var out = rows
        out.insert(.unreadLine(id: at), at: i)
        return out
    }

    private func lineRow(_ rows: [FeedRowItem], after mark: String?) -> String? {
        guard let mark, let seen = rows.firstIndex(where: { $0.stableId == mark }) else { return nil }
        return rows[(seen + 1)...].first(where: { if case .userMessage = $0 { return false }; return true })?.stableId
    }

    /// The reader left the session on screen (also the test hook `unread leave`).
    func leaveCurrent() {
        guard let c = current else { return }
        if let last = lastRow[c] { marks[c] = last }
        visit[c] = nil
        current = nil
        if marks.count > 500 { marks = Dictionary(uniqueKeysWithValues: marks.suffix(400).map { ($0.key, $0.value) }) }
        save()
    }

    /// Test hook `unread back <n>`: as if the reader had left this session `n` rows before its end;
    /// the next time it opens, the line goes there.
    func testBack(_ n: Int) -> String {
        guard let c = current, n > 0, n < shown.count else { return "err no session or n out of range" }
        marks[c] = shown[shown.count - 1 - n].stableId
        visit[c] = nil
        current = nil
        save()
        return "ok marked \(marks[c] ?? "")"
    }

    /// Test hook `unread where`: the session on screen and the row its line sits above.
    var testWhere: String { "session=\(current ?? "-") line=\(current.flatMap { visit[$0] } ?? "-")" }

    private func save() { Prefs.store.set(marks, forKey: Self.key) }
}

/// The line itself (`MKe`).
struct UnreadLineView: View {
    var body: some View {
        HStack(spacing: 8.z) {
            UnreadWave()
            Text("New")
                .font(.claude(.footnote))
                .foregroundStyle(ClaudeTheme.textSecondary)
            UnreadWave()
        }
        .padding(.top, 12.z)
        .padding(.bottom, 28.z)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("New messages")
    }
}

/// The wave (`cf`): the 12 x 5 tile `M0 2.5 Q3 0.5 6 2.5 T12 2.5`, stroke 1, repeated, clay at 60 %.
private struct UnreadWave: View {
    var body: some View {
        Canvas { ctx, size in
            let tile = 12.z, mid = size.height / 2, amp = 2.z
            var p = Path()
            p.move(to: CGPoint(x: 0, y: mid))
            var x: CGFloat = 0
            while x < size.width {
                p.addQuadCurve(to: CGPoint(x: x + tile / 2, y: mid), control: CGPoint(x: x + tile / 4, y: mid - amp))
                p.addQuadCurve(to: CGPoint(x: x + tile, y: mid), control: CGPoint(x: x + tile * 3 / 4, y: mid + amp))
                x += tile
            }
            ctx.stroke(p, with: .color(DT.C.cdsClay.opacity(0.6)), lineWidth: 1.z)
        }
        .frame(height: 5.z)
        .frame(maxWidth: .infinity)
    }
}
