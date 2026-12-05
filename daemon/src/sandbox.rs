//! Test daemon sandbox: a daemon whose socket lives under /tmp may read everything, but may
//! change only sessions and folders under /tmp.
//!
//! Why (2026-12-03): test copies of the app list the owner's real sessions from
//! ~/.claude/projects. Two test agents in a row ran `open <tmp folder>`, which left the owner's
//! active session in front, then typed and sent a test prompt into that real session; the CLI
//! ran it on the owner's subscription. A rule in the testing guide was not enough, so the
//! daemon itself refuses: every request that sends a prompt, changes a session, runs a command
//! or edits the sidebar must name a session or folder that lives under /tmp. Reads (listing,
//! transcripts, `get_*` / `list_*` controls) stay open so tests still see real data.

use crate::protocol::ClientRequest;
use crate::session_mgr::SessionManager;
use std::path::Path;
use std::sync::OnceLock;

static ON: OnceLock<bool> = OnceLock::new();

pub fn init(socket: &Path) {
    let forced = std::env::var("CLAUDE_NATIVE_SANDBOX").map(|v| v == "1").unwrap_or(false);
    let on = forced || is_tmp(&socket.to_string_lossy());
    let _ = ON.set(on);
    // Start from a copy of the owner's title and archive overrides so the test sidebar shows
    // the same names; later writes go to the copy only.
    let own = crate::indexer::ui_state_path();
    if on && !own.exists() {
        if let Some(home) = dirs::home_dir() {
            let _ = std::fs::copy(home.join(".claude-native/ui-state.json"), own);
        }
    }
}

pub fn on() -> bool {
    *ON.get().unwrap_or(&false)
}

#[cfg(test)]
pub fn is_tmp_path(path: &str) -> bool {
    is_tmp(path)
}

fn is_tmp(path: &str) -> bool {
    ["/tmp/", "/private/tmp/"].iter().any(|p| path.starts_with(p))
}

/// Claude Code stores a session as ~/.claude/projects/<cwd with "/" as "-">/<id>.jsonl.
fn project_is_tmp(project_id: &str) -> bool {
    project_id.starts_with("-tmp-") || project_id.starts_with("-private-tmp-")
}

/// Controls that only read state. Everything else (send, rewind, rename, stop, MCP toggles,
/// settings writes, model calls) needs a test session.
pub fn read_only(subtype: &str) -> bool {
    subtype.starts_with("get_") || subtype.starts_with("list_") || subtype == "mcp_status"
}

/// Is `session_id` a test session: its live worker runs in /tmp, or its transcript file sits
/// in a /tmp project. A session that exists nowhere yet is not one.
async fn session_is_test(mgr: &SessionManager, session_id: &str) -> bool {
    if let Some(cwd) = mgr.session_cwd(session_id).await {
        return is_tmp(&cwd);
    }
    let file = format!("{}.jsonl", session_id);
    let Ok(dirs) = std::fs::read_dir(crate::indexer::claude_projects_dir()) else { return false };
    for d in dirs.flatten() {
        if d.path().join(&file).exists() {
            return project_is_tmp(&d.file_name().to_string_lossy());
        }
    }
    false
}

/// Why the request is refused, or None when it may run.
pub async fn refusal(req: &ClientRequest, mgr: &SessionManager) -> Option<String> {
    if !on() {
        return None;
    }
    let deny = |what: &str| Some(format!("sandbox: test daemon refuses {} outside /tmp", what));
    match req {
        ClientRequest::SendMessage { session_id, cwd, .. } => {
            if !is_tmp(cwd) {
                return deny("a message");
            }
            if let Some(sid) = session_id.as_deref().filter(|s| !s.starts_with("tab-")) {
                if !session_is_test(mgr, sid).await {
                    return deny("a message to this session");
                }
            }
            None
        }
        ClientRequest::Control { session_id, cwd, subtype, .. } => {
            if read_only(subtype) {
                return None;
            }
            match session_id.as_deref().filter(|s| !s.starts_with("tab-")) {
                Some(sid) if !session_is_test(mgr, sid).await => deny(subtype),
                Some(_) => None,
                None if cwd.as_deref().map(is_tmp).unwrap_or(false) => None,
                None => deny(subtype),
            }
        }
        ClientRequest::ScheduleResume { session_id, cwd, .. } => {
            if !is_tmp(cwd) {
                return deny("scheduling a resume");
            }
            if !session_is_test(mgr, session_id).await {
                return deny("scheduling a resume for this session");
            }
            None
        }
        ClientRequest::UndoRewind { session_id, .. }
        | ClientRequest::Interrupt { session_id, .. }
        | ClientRequest::RespondPermission { session_id, .. }
        | ClientRequest::SetModel { session_id, .. }
        | ClientRequest::SetPermissionMode { session_id, .. }
        | ClientRequest::UpdateSessionMeta { session_id, .. }
        | ClientRequest::DeleteSession { session_id, .. }
        | ClientRequest::CancelScheduledResume { session_id, .. } => {
            if session_is_test(mgr, session_id).await { None } else { deny("a change to this session") }
        }
        ClientRequest::RunShell { cwd, .. } => if is_tmp(cwd) { None } else { deny("a shell command") },
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn paths() {
        assert!(is_tmp("/private/tmp/clust-a"));
        assert!(is_tmp("/tmp/x"));
        assert!(!is_tmp("/Users/me/Projects/x"));
        assert!(!is_tmp("/private/tmpx/y"));
        assert!(project_is_tmp("-private-tmp-clust-a"));
        assert!(!project_is_tmp("-Users-me-Library-Application-Support-Claude-scratch"));
        assert!(read_only("get_context_usage") && read_only("mcp_status"));
        assert!(!read_only("rewind_files") && !read_only("mcp_toggle"));
    }
}
