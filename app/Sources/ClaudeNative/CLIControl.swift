import Foundation

/// One entry point for every CLI control command Claude.app uses (`CC`, generated from
/// Claude.app's bundle by tools/re/gen_control.py).
///
/// Path: app -> clauded (`op: control`) -> the session's live `claude` process, or, when the
/// session has no live process, a short probe process that resumes it and answers. The answer
/// is the CLI's `response` object; a CLI error comes back as a thrown `CLIError`.
///
/// Why one generic call and not 62 hand-written ones: Claude.app adds and renames commands
/// often. With the generated enum a removed command stops compiling, and a body key the
/// current Claude.app does not use is reported (thrown in test mode, logged otherwise), so a
/// rename after an update is visible at once instead of the CLI ignoring a field.
struct CLIError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

extension AppState {
    /// Send `cmd` with `body` to the CLI of `session` (or a probe in `cwd`) and wait for the answer.
    /// Commands that call the model (side question, title) need a longer `timeout`.
    func cli(_ cmd: CC, session: String?, cwd: String? = nil, body: [String: Any] = [:],
             timeout: Double = 20) async throws -> JSONValue {
        let k = cmd.keys
        if !k.open {
            let unknown = Set(body.keys).subtracting(k.required + k.optional)
            if !unknown.isEmpty {
                let msg = "\(cmd.rawValue): keys \(unknown.sorted()) are not in Claude.app's call (rerun tools/re/update.sh?)"
                if TestHooks.enabled { throw CLIError(message: msg) }
                NSLog("[CLIControl] %@", msg)
            }
        }
        nonisolated(unsafe) var req: [String: Any] = [
            "op": "control", "subtype": cmd.rawValue, "body": body,
            "timeout_secs": Int(timeout.rounded(.up)),
        ]
        if let session { req["session_id"] = session }
        if let cwd { req["cwd"] = cwd }
        do {
            return try await client.request(req, as: JSONValue.self, timeoutSeconds: timeout + 5)
        } catch {
            throw CLIError(message: (error as NSError).localizedDescription)
        }
    }

    /// `cli` for fire-and-forget callers: nil instead of an error.
    @discardableResult
    func cliTry(_ cmd: CC, session: String?, cwd: String? = nil, body: [String: Any] = [:],
                timeout: Double = 20) async -> JSONValue? {
        try? await cli(cmd, session: session, cwd: cwd, body: body, timeout: timeout)
    }
}
