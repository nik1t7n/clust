import AppKit

/// Quitting for an update (app/update-app.sh), so a new build can replace this one and reopen
/// where the owner was.
///
/// The updater sends SIGUSR1. A normal quit ends the sessions that are running (Claude.app does
/// the same: `end_session` with reason desktop_app_quit, then hibernate), which would cut the
/// very turn that started the update; a quit for an update leaves them running in clauded, which
/// outlives the app, and the new build attaches to them again. The new build is opened with
/// `--open-session <id>` and shows that session.
@MainActor enum UpdateRelaunch {
    /// True while quitting for an update: running sessions stay alive.
    static private(set) var keepSessions = false
    private static var source: DispatchSourceSignal?

    static func install() {
        signal(SIGUSR1, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        s.setEventHandler {
            MainActor.assumeIsolated {
                keepSessions = true
                NSApp.terminate(nil)
            }
        }
        s.resume()
        source = s
    }

    /// The session named by `--open-session <id>` at launch, if any.
    static var sessionToOpen: String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--open-session"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
}
