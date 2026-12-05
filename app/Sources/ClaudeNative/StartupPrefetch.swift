import Foundation

/// Answers the first screen needs, asked while SwiftUI is still building the window.
///
/// Measured 2026-12-03 (test copy, warm): the window appears about 200 ms after launch, and the
/// daemon chain behind it (connect 16 ms, session list 45 ms, newest transcript 90 ms) used to
/// start only then, because the main thread is busy until the scene exists. Connecting and asking
/// now begin in `AppState.init` on a background task; `refreshInitialState` picks the answers up
/// when the main thread is free. A session that is not asked for in time is simply requested the
/// usual way, so nothing depends on this working.
struct StartupAnswers: Sendable {
    let info: Task<DaemonInfo?, Never>
    let sessions: Task<StartupSessions?, Never>
    let active: Task<StartupActive?, Never>
}

struct StartupSessions: Decodable, Sendable {
    let projects: [ProjectSummary]
    let sessions: [SessionSummary]
    let sidebar: SidebarModel?
}

struct StartupActive: Decodable, Sendable {
    let sessions: [ActiveSessionState]
}

/// Thread-safe hand-over between the background start-up task and the main actor.
final class StartupBox: @unchecked Sendable {
    static let shared = StartupBox()
    private let lock = NSLock()
    private var answers: StartupAnswers?
    private var transcripts: [String: (at: Date, task: Task<AppState.TranscriptResp, Error>)] = [:]

    func put(_ a: StartupAnswers) { lock.lock(); answers = a; lock.unlock() }

    /// Once: the first refresh uses it, later refreshes ask afresh.
    func take() -> StartupAnswers? { lock.lock(); defer { lock.unlock() }; let a = answers; answers = nil; return a }

    func putTranscript(_ sessionId: String, _ task: Task<AppState.TranscriptResp, Error>) {
        lock.lock(); transcripts[sessionId] = (Date(), task); lock.unlock()
    }

    /// A transcript asked for at start-up, if it is still fresh (a live session keeps growing, so
    /// an old answer is not reused).
    func takeTranscript(_ sessionId: String) -> Task<AppState.TranscriptResp, Error>? {
        lock.lock(); defer { lock.unlock() }
        guard let e = transcripts.removeValue(forKey: sessionId), Date().timeIntervalSince(e.at) < 5 else { return nil }
        return e.task
    }
}

extension AppState {
    /// Runs off the main actor from `init`: connect, then ask the three first-screen questions
    /// together and the transcript the app will open first (running sessions, else the newest).
    nonisolated func bootConnect() async {
        do {
            try await client.connectOrLaunchDaemon(notify: false)
        } catch {
            await MainActor.run { self.isConnected = false; self.connectionError = error.localizedDescription }
            return
        }
        BootClock.mark("connected")
        let client = self.client
        let info = Task<DaemonInfo?, Never> { try? await client.request(["op": "get_info"], as: DaemonInfo.self) }
        let active = Task<StartupActive?, Never> { try? await client.request(["op": "list_active_sessions"], as: StartupActive.self) }
        let sessions = Task<StartupSessions?, Never> {
            try? await client.request(["op": "list_sessions", "limit": 300, "include_archived": false], as: StartupSessions.self)
        }
        StartupBox.shared.put(StartupAnswers(info: info, sessions: sessions, active: active))
        // The transcript the first screen shows: asked as soon as its id is known.
        let live = await active.value?.sessions ?? []
        if !live.isEmpty {
            for a in live { Self.prefetchTranscript(client, projectId: a.projectId, sessionId: a.sessionId) }
        } else if let first = await sessions.value?.sessions.first {
            Self.prefetchTranscript(client, projectId: first.projectId, sessionId: first.sessionId)
        }
        await MainActor.run { self.isConnected = true; self.connectionError = nil }
        await self.refreshInitialState()
        // Reopened by the updater: back to the session it was started from.
        if let sid = await UpdateRelaunch.sessionToOpen {
            await MainActor.run {
                if let s = self.sessions.first(where: { $0.sessionId == sid }) { self.openSession(s) }
            }
        }
    }

    nonisolated private static func prefetchTranscript(_ client: DaemonClient, projectId: String, sessionId: String) {
        StartupBox.shared.putTranscript(sessionId, Task.detached {
            try await client.request([
                "op": "get_transcript", "project_id": projectId, "session_id": sessionId, "tail_limit": AppState.transcriptPage
            ], as: AppState.TranscriptResp.self)
        })
    }
}
