//! Who writes which session: the Claude Code session registry (`~/.claude/sessions/<pid>.json`).
//!
//! Every interactive `claude` process (Claude.app's Code tab, a terminal, clauded's own workers)
//! writes `<pid>.json` with its session id, status (busy/idle), host and Remote Control bridge,
//! and removes it on exit. Claude.app reads the same files (`CliLivenessRegistry`) before it lets
//! a session be imported or renamed. clauded reads them so that one session never has two
//! writers: it does not start a second process on a session another app holds, it yields its
//! own process when another app takes the session, and it takes a session over (ends the other
//! idle process cleanly) only when the person sends from Clust. See docs/perf/session-sync.md.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::time::{Duration, Instant};

/// A live process outside clauded that holds a session.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Holder {
    pub pid: u32,
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    /// "busy" while a turn runs, "idle" between turns.
    pub busy: bool,
    /// "claude_app" (Claude.app's Code tab), "terminal" (an interactive `claude`) or "other".
    pub app: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bridge_session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
}

fn home() -> PathBuf {
    dirs::home_dir().unwrap_or_else(|| PathBuf::from("/tmp"))
}

fn sessions_dir() -> PathBuf {
    std::env::var_os("CLAUDE_CONFIG_DIR").map(PathBuf::from).unwrap_or_else(|| home().join(".claude")).join("sessions")
}

pub fn alive(pid: u32) -> bool {
    if pid == 0 {
        return false;
    }
    // SAFETY: signal 0 only checks that the process exists.
    let r = unsafe { libc::kill(pid as i32, 0) };
    if !(r == 0 || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)) {
        return false;
    }
    // An exited process its parent has not reaped yet (a zombie) holds nothing; the kernel has no
    // BSD info for it any more. Registry entries are all this user's, so the info is readable.
    bsd_info(pid).is_some_and(|i| i.pbi_status != 5 /* SZOMB */)
}

fn bsd_info(pid: u32) -> Option<libc::proc_bsdinfo> {
    // SAFETY: proc_pidinfo fills a proc_bsdinfo of the size we pass.
    unsafe {
        let mut info: libc::proc_bsdinfo = std::mem::zeroed();
        let size = std::mem::size_of::<libc::proc_bsdinfo>() as i32;
        let n = libc::proc_pidinfo(pid as i32, libc::PROC_PIDTBSDINFO, 0, &mut info as *mut _ as *mut libc::c_void, size);
        (n == size).then_some(info)
    }
}

fn parent(pid: u32) -> Option<u32> {
    bsd_info(pid).map(|i| i.pbi_ppid)
}

/// The process is clauded's own (a worker, a probe, or anything a worker started).
pub fn is_ours(pid: u32) -> bool {
    let me = std::process::id();
    let mut p = pid;
    for _ in 0..6 {
        match parent(p) {
            Some(pp) if pp == me => return true,
            Some(pp) if pp > 1 => p = pp,
            _ => return false,
        }
    }
    false
}

fn parse(v: &Value) -> Option<Holder> {
    let pid = v["pid"].as_u64()? as u32;
    let session_id = v["sessionId"].as_str()?.to_string();
    let host = v["hostSessionId"].as_str().map(String::from);
    let entry = v["entrypoint"].as_str().unwrap_or("");
    let app = if host.is_some() {
        "claude_app"
    } else if entry == "cli" || entry.is_empty() {
        "terminal"
    } else {
        "other"
    };
    Some(Holder {
        pid,
        session_id,
        cwd: v["cwd"].as_str().map(String::from),
        busy: v["status"].as_str() == Some("busy"),
        app: app.to_string(),
        host_session_id: host,
        bridge_session_id: v["bridgeSessionId"].as_str().map(String::from),
        name: v["name"].as_str().map(String::from),
    })
}

/// Every live session process that is not clauded's, by session id (the newest process wins
/// when a session somehow has two).
pub fn snapshot() -> HashMap<String, Holder> {
    let mut out: HashMap<String, Holder> = HashMap::new();
    let Ok(rd) = std::fs::read_dir(sessions_dir()) else { return out };
    for e in rd.flatten() {
        let name = e.file_name();
        let name = name.to_string_lossy();
        let Some(stem) = name.strip_suffix(".json") else { continue };
        if stem.parse::<u32>().is_err() {
            continue;
        }
        let Ok(text) = std::fs::read_to_string(e.path()) else { continue };
        let Ok(v) = serde_json::from_str::<Value>(&text) else { continue };
        let Some(h) = parse(&v) else { continue };
        if !alive(h.pid) || is_ours(h.pid) {
            continue;
        }
        match out.get(&h.session_id) {
            Some(prev) if prev.pid > h.pid => {}
            _ => {
                out.insert(h.session_id.clone(), h);
            }
        }
    }
    out
}

pub fn holder_of(session_id: &str) -> Option<Holder> {
    snapshot().remove(session_id)
}

/// Ends another app's process on this session the way a clean quit does: SIGINT makes the CLI
/// flush its transcript and exit with code 0, which Claude.app treats as a completed run (no error,
/// no respawn until the person writes there again). Waits until the process is gone.
pub async fn stop_holder(h: &Holder, wait: Duration) -> bool {
    // SAFETY: plain signal to a pid we just read from the registry and checked alive.
    unsafe { libc::kill(h.pid as i32, libc::SIGINT) };
    let t0 = Instant::now();
    while t0.elapsed() < wait {
        if !alive(h.pid) {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    !alive(h.pid)
}

/// The holder is doing work even if it is between turns: a background shell command or Monitor
/// (a shell below its process) or a subagent writing its transcript right now. Ending such a
/// process would end that work, so it is waited for like a turn.
pub fn working(h: &Holder) -> bool {
    h.busy || has_shell_below(h.pid) || recent_subagent_writes(h)
}

/// A Bash tool command or Monitor of the holder's CLI: the CLI runs each one as its own direct
/// child, a shell given the command with `-c`. Other shells are not its work: an MCP server
/// started from a shell script, an `ssh` a tool left open, or a shell an MCP server spawns.
fn has_shell_below(root: u32) -> bool {
    // SAFETY: proc_listallpids fills at most `cap` pids into the buffer we own.
    let pids: Vec<i32> = unsafe {
        let cap = 8192usize;
        let mut buf = vec![0i32; cap];
        let n = libc::proc_listallpids(buf.as_mut_ptr() as *mut libc::c_void, (cap * 4) as i32);
        if n <= 0 {
            return false;
        }
        buf.truncate(n as usize);
        buf
    };
    pids.iter().map(|&p| p as u32).filter(|&p| parent(p) == Some(root)).any(|p| is_shell(p) && runs_command(p))
}

const SHELLS: &[&str] = &["sh", "bash", "zsh", "dash", "ksh", "fish", "tcsh", "csh"];

fn is_shell(pid: u32) -> bool {
    let mut buf = [0u8; 64];
    // SAFETY: proc_name writes at most buf.len() bytes.
    let n = unsafe { libc::proc_name(pid as i32, buf.as_mut_ptr() as *mut libc::c_void, buf.len() as u32) };
    if n <= 0 {
        return false;
    }
    let name = String::from_utf8_lossy(&buf[..n as usize]);
    SHELLS.contains(&name.trim_start_matches('-'))
}

/// The shell was given a command string (`-c`, also combined as `-lc`), as the CLI runs its tools.
fn runs_command(pid: u32) -> bool {
    proc_argv(pid).map_or(false, |argv| argv.iter().skip(1).take(3).any(|a| a.starts_with('-') && !a.starts_with("--") && a.contains('c')))
}

/// A process's arguments (`KERN_PROCARGS2`: argc, the executable path, padding, then argv).
fn proc_argv(pid: u32) -> Option<Vec<String>> {
    let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid as i32];
    let mut size: libc::size_t = 0;
    // SAFETY: the first call only asks for the size; the second fills a buffer of that size.
    unsafe {
        if libc::sysctl(mib.as_mut_ptr(), 3, std::ptr::null_mut(), &mut size, std::ptr::null_mut(), 0) != 0 || size < 4 {
            return None;
        }
        let mut buf = vec![0u8; size];
        if libc::sysctl(mib.as_mut_ptr(), 3, buf.as_mut_ptr() as *mut libc::c_void, &mut size, std::ptr::null_mut(), 0) != 0 {
            return None;
        }
        buf.truncate(size);
        let argc = i32::from_ne_bytes(buf[..4].try_into().ok()?) as usize;
        let rest = &buf[4..];
        let exe_end = rest.iter().position(|&b| b == 0)?;
        let mut i = exe_end;
        while i < rest.len() && rest[i] == 0 {
            i += 1;
        }
        let argv: Vec<String> = rest[i..].split(|&b| b == 0).take(argc).map(|s| String::from_utf8_lossy(s).into_owned()).collect();
        Some(argv)
    }
}

fn recent_subagent_writes(h: &Holder) -> bool {
    let Some(t) = find_transcript(&h.session_id) else { return false };
    let dir = t.with_extension("").join("subagents");
    let Ok(rd) = std::fs::read_dir(dir) else { return false };
    rd.flatten().filter_map(|e| e.metadata().ok()?.modified().ok()).any(|m| m.elapsed().map_or(false, |d| d < Duration::from_secs(90)))
}

pub fn label(app: &str) -> &'static str {
    match app {
        "claude_app" => "Claude.app",
        "terminal" => "a terminal",
        _ => "another app",
    }
}

// ---- Remote Control: bridge ids per session and the on/off choice ----

fn store_path(name: &str) -> PathBuf {
    home().join(".claude-native").join(name)
}

fn read_json(name: &str) -> Value {
    std::fs::read_to_string(store_path(name)).ok().and_then(|s| serde_json::from_str(&s).ok()).unwrap_or(json!({}))
}

fn write_json(name: &str, v: &Value) {
    let p = store_path(name);
    if let Some(d) = p.parent() {
        let _ = std::fs::create_dir_all(d);
    }
    let tmp = p.with_extension("tmp");
    if std::fs::write(&tmp, serde_json::to_vec_pretty(v).unwrap_or_default()).is_ok() {
        let _ = std::fs::rename(tmp, p);
    }
}

/// The claude.ai session the phone sees for this local session (`session_…` or `cse_…`, the CLI
/// accepts both for `reattach_session_id`), so every process that resumes it, Claude.app's or
/// clauded's, reattaches the same remote session instead of opening a new one.
pub fn bridge_for(session_id: &str) -> Option<String> {
    read_json("bridges.json")[session_id].as_str().map(String::from)
}

pub fn remember_bridges(pairs: &[(String, String)]) {
    if pairs.is_empty() {
        return;
    }
    let mut v = read_json("bridges.json");
    let mut changed = false;
    for (sid, b) in pairs {
        // Ids differ only by prefix between the registry and the control response.
        let same = v[sid].as_str().map(|old| old.rsplit('_').next() == b.rsplit('_').next()).unwrap_or(false);
        if !same {
            v[sid] = json!(b);
            changed = true;
        }
    }
    if changed {
        write_json("bridges.json", &v);
    }
}

/// Remote Control is on for every session unless turned off for it (Claude.app's default).
pub fn rc_enabled(session_id: Option<&str>) -> bool {
    let v = read_json("remote-control.json");
    let default_on = v["default"].as_bool().unwrap_or(true);
    match session_id {
        Some(sid) => v["sessions"][sid].as_bool().unwrap_or(default_on),
        None => default_on,
    }
}

pub fn set_rc(session_id: &str, on: bool) {
    let mut v = read_json("remote-control.json");
    if !v["sessions"].is_object() {
        v["sessions"] = json!({});
    }
    v["sessions"][session_id] = json!(on);
    write_json("remote-control.json", &v);
}

/// Sessions whose transcript size we last saw, to tell the app when another app wrote to one.
#[derive(Default)]
pub struct TailState {
    paths: HashMap<String, PathBuf>,
    sizes: HashMap<String, u64>,
}

impl TailState {
    /// Session ids (of `held`) whose transcript grew since the last call.
    pub fn grown(&mut self, held: &HashSet<String>) -> Vec<String> {
        self.sizes.retain(|k, _| held.contains(k));
        self.paths.retain(|k, _| held.contains(k));
        let mut out = Vec::new();
        for sid in held {
            if !self.paths.contains_key(sid) {
                if let Some(p) = find_transcript(sid) {
                    self.paths.insert(sid.clone(), p);
                }
            }
            let Some(p) = self.paths.get(sid) else { continue };
            let size = std::fs::metadata(p).map(|m| m.len()).unwrap_or(0);
            match self.sizes.insert(sid.clone(), size) {
                Some(old) if old != size => out.push(sid.clone()),
                _ => {}
            }
        }
        out
    }
}

fn find_transcript(sid: &str) -> Option<PathBuf> {
    let root = std::env::var_os("CLAUDE_CONFIG_DIR").map(PathBuf::from).unwrap_or_else(|| home().join(".claude")).join("projects");
    let file = format!("{}.jsonl", sid);
    std::fs::read_dir(root).ok()?.flatten().map(|d| d.path().join(&file)).find(|p| p.is_file())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_tool_shell_is_work_and_others_are_not() {
        let me = std::process::id();
        let mut tool = std::process::Command::new("/bin/sh").args(["-c", "/bin/sleep 5; true"]).spawn().unwrap();
        let script = std::env::temp_dir().join(format!("reg-test-{}.sh", me));
        std::fs::write(&script, "/bin/sleep 5\n").unwrap();
        let mut server = std::process::Command::new("/bin/sh").arg(&script).spawn().unwrap();
        std::thread::sleep(Duration::from_millis(200));
        assert!(has_shell_below(me), "a `sh -c` child is a tool command");
        assert!(is_shell(tool.id()) && runs_command(tool.id()));
        assert!(is_shell(server.id()) && !runs_command(server.id()), "a shell running a script (an MCP server) is not work");
        for c in [&mut tool, &mut server] {
            c.kill().ok();
            c.wait().ok();
        }
        std::fs::remove_file(&script).ok();
    }

    #[test]
    fn parses_claude_app_entry() {
        let v = json!({"pid": 39445, "sessionId": "b3f3", "cwd": "/x", "entrypoint": "claude-desktop",
            "hostSessionId": "local_1", "status": "busy", "bridgeSessionId": "session_01A", "name": "CLUST"});
        let h = parse(&v).unwrap();
        assert_eq!(h.app, "claude_app");
        assert!(h.busy);
        assert_eq!(h.bridge_session_id.as_deref(), Some("session_01A"));
    }

    #[test]
    fn parses_terminal_entry() {
        let v = json!({"pid": 1, "sessionId": "s", "entrypoint": "cli", "status": "idle"});
        let h = parse(&v).unwrap();
        assert_eq!(h.app, "terminal");
        assert!(!h.busy);
    }

    #[test]
    fn zombie_is_not_alive() {
        let mut child = std::process::Command::new("/usr/bin/true").spawn().unwrap();
        std::thread::sleep(std::time::Duration::from_millis(300));
        assert!(!alive(child.id()), "an exited, unreaped child holds nothing");
        let _ = child.wait();
    }

    #[test]
    fn own_process_is_ours_and_alive() {
        let child = std::process::Command::new("/bin/sleep").arg("2").spawn().unwrap();
        assert!(is_ours(child.id()));
        assert!(alive(child.id()));
        assert!(!is_ours(1));
    }
}
