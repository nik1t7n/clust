//! The Terminal panel's shells, kept by clauded rather than by the app window.
//!
//! Why here (docs/perf/host-mcp.md, "Terminal"): Claude.app's terminal tools (run_in_terminal,
//! open_terminal_tab, read_terminal, list_terminal_tabs, stop_terminal_tab) start dev servers and
//! watchers that must outlive the turn. A shell owned by a SwiftUI view died with the view, and
//! every install (`app/update-app.sh` quits Clust) would have killed the user's running servers.
//! clauded outlives the app, so the shells live here; the app's panel is a view of them (events
//! `terminal` output/tabs, op `terminal` input/open/stop) and the session's tools act on the same
//! tabs the user sees.
//!
//! Each tab is a login shell on its own pty (controlling terminal, so Ctrl-C reaches the program
//! in front and `tcgetpgrp` says whether a command is running). The screen is kept as plain text
//! lines: escape sequences are dropped, a carriage return rewrites the line, backspace erases.

use std::collections::{HashMap, VecDeque};
use std::io::Read;
use std::os::fd::{FromRawFd, RawFd};
use std::os::unix::process::CommandExt;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use anyhow::{anyhow, Result};
use serde_json::{json, Value};

use crate::protocol::DaemonEvent;
use crate::session_mgr::SessionManager;

const MAX_LINES: usize = 5000;
/// A line without a newline (a progress bar, a `cat` of a file with none) is cut here.
const MAX_LINE: usize = 4096;
/// Shells a session's tools may keep open at once; the user's own tabs are not counted.
const MAX_AGENT_TABS: usize = 16;
/// Exited tabs kept per session (their last screen stays readable); older ones are dropped.
const MAX_EXITED: usize = 8;

static MGR: OnceLock<Arc<SessionManager>> = OnceLock::new();
static TABS: OnceLock<Mutex<HashMap<String, Vec<Arc<Tab>>>>> = OnceLock::new();
static NEXT: AtomicU64 = AtomicU64::new(1);

pub fn init(mgr: Arc<SessionManager>) {
    let _ = MGR.set(mgr);
}

fn tabs() -> &'static Mutex<HashMap<String, Vec<Arc<Tab>>>> {
    TABS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn emit(ev: DaemonEvent) {
    if let Some(m) = MGR.get() {
        m.emit_event(ev);
    }
}

pub struct Tab {
    pub id: String,
    pub title: Mutex<String>,
    pub cwd: String,
    pub by_agent: bool,
    master: RawFd,
    pid: i32,
    screen: Mutex<Screen>,
    user_typed: AtomicBool,
    exited: AtomicBool,
    output_seq: AtomicU64,
    started: Instant,
    /// Last running state the app was told (0 unknown, 1 idle, 2 running).
    shown_running: std::sync::atomic::AtomicU8,
}

#[derive(Default)]
struct Screen {
    lines: VecDeque<String>,
    cur: String,
    pending_cr: bool,
    esc: Esc,
}

#[derive(Default, PartialEq)]
enum Esc {
    #[default]
    None,
    Start,
    Csi,
    Osc,
    OscEsc,
}

impl Screen {
    /// Feeds raw output; returns the printable text it added (for the live view).
    fn feed(&mut self, data: &str) -> String {
        let mut added = String::new();
        for c in data.chars() {
            match self.esc {
                Esc::Start => {
                    self.esc = match c {
                        '[' => Esc::Csi,
                        ']' => Esc::Osc,
                        _ => Esc::None,
                    };
                    continue;
                }
                Esc::Csi => {
                    if ('@'..='~').contains(&c) {
                        self.esc = Esc::None;
                    }
                    continue;
                }
                Esc::Osc => {
                    if c == '\u{7}' {
                        self.esc = Esc::None;
                    } else if c == '\u{1b}' {
                        self.esc = Esc::OscEsc;
                    }
                    continue;
                }
                Esc::OscEsc => {
                    self.esc = Esc::None;
                    continue;
                }
                Esc::None => {}
            }
            if self.pending_cr && c != '\n' {
                self.cur.clear();
                added.push('\r');
            }
            self.pending_cr = false;
            match c {
                '\u{1b}' => self.esc = Esc::Start,
                '\r' => self.pending_cr = true,
                '\n' => {
                    let line = std::mem::take(&mut self.cur);
                    self.lines.push_back(line);
                    if self.lines.len() > MAX_LINES {
                        self.lines.pop_front();
                    }
                    added.push('\n');
                }
                '\u{8}' => {
                    self.cur.pop();
                    added.push('\u{8}');
                }
                c if (c as u32) < 0x20 && c != '\t' => {}
                c => {
                    if self.cur.len() >= MAX_LINE {
                        let line = std::mem::take(&mut self.cur);
                        self.lines.push_back(line);
                        if self.lines.len() > MAX_LINES {
                            self.lines.pop_front();
                        }
                    }
                    self.cur.push(c);
                    added.push(c);
                }
            }
        }
        added
    }

    fn tail(&self, n: usize) -> Vec<String> {
        let mut all: Vec<String> = self.lines.iter().cloned().collect();
        if !self.cur.is_empty() {
            all.push(self.cur.clone());
        }
        while all.last().is_some_and(|l| l.trim().is_empty()) {
            all.pop();
        }
        let start = all.len().saturating_sub(n);
        all[start..].to_vec()
    }
}

impl Tab {
    /// Whether a program other than the shell is in front: the pty's foreground process group is
    /// not the shell's. None when the pty cannot say.
    pub fn running(&self) -> Option<bool> {
        if self.exited.load(Ordering::SeqCst) {
            return Some(false);
        }
        let pg = unsafe { libc::tcgetpgrp(self.master) };
        if pg <= 0 {
            return None;
        }
        Some(pg != self.pid)
    }

    fn info(&self) -> Value {
        json!({
            "tab_id": self.id,
            "title": *self.title.lock().unwrap(),
            "cwd": self.cwd,
            "running": self.running(),
            "exited": self.exited.load(Ordering::SeqCst),
            "opened_by_agent": self.by_agent,
            "user_typed": self.user_typed.load(Ordering::SeqCst),
        })
    }

    fn write(&self, data: &[u8]) -> Result<()> {
        if self.exited.load(Ordering::SeqCst) {
            return Err(anyhow!("tab {} has exited", self.id));
        }
        let mut off = 0;
        while off < data.len() {
            // A program that stopped reading its input fills the pty: give up after a few seconds
            // instead of blocking this thread for good.
            let mut pfd = libc::pollfd { fd: self.master, events: libc::POLLOUT, revents: 0 };
            if unsafe { libc::poll(&mut pfd, 1, 5000) } <= 0 {
                return Err(anyhow!("tab {} does not take input (the program in it is not reading)", self.id));
            }
            let chunk = (data.len() - off).min(512);
            let n = unsafe { libc::write(self.master, data[off..].as_ptr() as *const _, chunk) };
            if n > 0 {
                off += n as usize;
            } else {
                let e = std::io::Error::last_os_error();
                if e.kind() == std::io::ErrorKind::Interrupted || e.kind() == std::io::ErrorKind::WouldBlock {
                    std::thread::sleep(Duration::from_millis(2));
                    continue;
                }
                return Err(anyhow!("write to tab {}: {}", self.id, e));
            }
        }
        Ok(())
    }

    fn close(&self) {
        if !self.exited.swap(true, Ordering::SeqCst) {
            unsafe {
                libc::kill(-self.pid, libc::SIGHUP);
                libc::kill(self.pid, libc::SIGHUP);
            }
        }
    }

    pub fn screen_lines(&self, n: usize) -> Vec<String> {
        self.screen.lock().unwrap().tail(n)
    }
}

impl Drop for Tab {
    /// The pty is closed only when nothing holds the tab any more, so no call can reach a closed
    /// (and maybe reused) descriptor number.
    fn drop(&mut self) {
        unsafe { libc::close(self.master) };
    }
}

/// The key a session's events go under now (its real id once a new session reported it).
fn current_key(session: &str) -> String {
    if session.starts_with("tab-") {
        crate::session_mgr::bound_session(session).unwrap_or_else(|| session.to_string())
    } else {
        session.to_string()
    }
}

/// A session was archived or deleted: its shells end and its tabs go.
pub fn close_session(session: &str) {
    let key = canonical(session);
    let gone = tabs().lock().unwrap().remove(&key).unwrap_or_default();
    if gone.is_empty() {
        return;
    }
    for t in &gone {
        t.close();
    }
    tabs_event(&key, None);
}

/// The key tabs are kept under: the session's real id once a new session got one.
fn canonical(session: &str) -> String {
    let real = if session.starts_with("tab-") {
        crate::session_mgr::bound_session(session).unwrap_or_else(|| session.to_string())
    } else {
        session.to_string()
    };
    let mut m = tabs().lock().unwrap();
    let moved: Vec<String> = m
        .keys()
        .filter(|k| k.as_str() != real && k.starts_with("tab-") && crate::session_mgr::bound_session(k).as_deref() == Some(real.as_str()))
        .cloned()
        .collect();
    for k in moved {
        if let Some(v) = m.remove(&k) {
            m.entry(real.clone()).or_default().extend(v);
        }
    }
    real
}

pub fn list(session: &str) -> Vec<Arc<Tab>> {
    let key = canonical(session);
    tabs().lock().unwrap().get(&key).cloned().unwrap_or_default()
}

fn find(session: &str, tab_id: Option<&str>) -> Result<Arc<Tab>> {
    let all = list(session);
    match tab_id.map(str::trim).filter(|t| !t.is_empty() && *t != "0") {
        None => all
            .iter()
            .find(|t| !t.by_agent && !t.exited.load(Ordering::SeqCst))
            .or_else(|| all.iter().find(|t| !t.exited.load(Ordering::SeqCst)))
            .or(all.first())
            .cloned()
            .ok_or_else(|| anyhow!("The Terminal panel has no open tab for this session.")),
        Some(id) => all
            .iter()
            .find(|t| t.id == id)
            .cloned()
            .ok_or_else(|| anyhow!("No terminal tab {} in this session (list_terminal_tabs lists them).", id)),
    }
}

fn tabs_event(session: &str, show: Option<String>) {
    let key = canonical(session);
    let infos: Vec<Value> = list(&key).iter().map(|t| t.info()).collect();
    emit(DaemonEvent::Terminal { session_id: key, tab_id: None, data: None, tabs: Some(json!(infos)), show });
}

pub(crate) fn user_shell() -> String {
    unsafe {
        let pw = libc::getpwuid(libc::getuid());
        if !pw.is_null() && !(*pw).pw_shell.is_null() {
            let s = std::ffi::CStr::from_ptr((*pw).pw_shell).to_string_lossy().to_string();
            if !s.is_empty() {
                return s;
            }
        }
    }
    std::env::var("SHELL").unwrap_or_else(|_| "/bin/zsh".into())
}

fn expand(cwd: &str) -> String {
    let home = dirs::home_dir().map(|h| h.to_string_lossy().to_string()).unwrap_or_default();
    if cwd == "~" {
        home
    } else if let Some(r) = cwd.strip_prefix("~/") {
        format!("{}/{}", home, r)
    } else {
        cwd.to_string()
    }
}

/// Opens a tab running the user's login shell in `cwd`.
pub fn open(session: &str, cwd: &str, title: Option<&str>, by_agent: bool, show: bool) -> Result<Arc<Tab>> {
    let key = canonical(session);
    let cwd = expand(cwd);
    if !std::path::Path::new(&cwd).is_dir() {
        return Err(anyhow!("{} is not a directory", cwd));
    }
    {
        let mut m = tabs().lock().unwrap();
        let v = m.entry(key.clone()).or_default();
        if by_agent && v.iter().filter(|t| t.by_agent && !t.exited.load(Ordering::SeqCst)).count() >= MAX_AGENT_TABS {
            return Err(anyhow!(
                "This session already has {} terminal tabs open; close finished ones with stop_terminal_tab {{tab_id, close: true}} first.",
                MAX_AGENT_TABS
            ));
        }
        // Exited tabs keep their last screen for read_terminal; only the newest few are kept.
        let exited: Vec<String> = v.iter().filter(|t| t.exited.load(Ordering::SeqCst)).map(|t| t.id.clone()).collect();
        if exited.len() > MAX_EXITED {
            let drop: Vec<String> = exited[..exited.len() - MAX_EXITED].to_vec();
            v.retain(|t| !drop.contains(&t.id));
        }
    }
    let mut master: libc::c_int = -1;
    let mut slave: libc::c_int = -1;
    let mut ws = libc::winsize { ws_row: 40, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0 };
    if unsafe { libc::openpty(&mut master, &mut slave, std::ptr::null_mut(), std::ptr::null_mut(), &mut ws) } != 0 {
        return Err(anyhow!("could not allocate a pty: {}", std::io::Error::last_os_error()));
    }
    unsafe { libc::fcntl(master, libc::F_SETFD, libc::FD_CLOEXEC) };
    let shell = user_shell();
    let mut cmd = std::process::Command::new(&shell);
    cmd.arg("-l").current_dir(&cwd);
    cmd.env("TERM", "xterm-256color").env("COLORTERM", "truecolor").env("CLICOLOR", "1");
    for k in ["CLAUDECODE", "CLUST_SESSION_ID", "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_ENTRYPOINT"] {
        cmd.env_remove(k);
    }
    let dup = |fd: RawFd| unsafe { std::process::Stdio::from_raw_fd(libc::dup(fd)) };
    cmd.stdin(dup(slave)).stdout(dup(slave)).stderr(dup(slave));
    unsafe {
        cmd.pre_exec(move || {
            if libc::setsid() < 0 {
                return Err(std::io::Error::last_os_error());
            }
            if libc::ioctl(0, libc::TIOCSCTTY as _, 0) < 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let child = cmd.spawn();
    unsafe { libc::close(slave) };
    let child = match child {
        Ok(c) => c,
        Err(e) => {
            unsafe { libc::close(master) };
            return Err(anyhow!("could not start {}: {}", shell, e));
        }
    };
    let pid = child.id() as i32;
    let n = NEXT.fetch_add(1, Ordering::SeqCst);
    let base = std::path::Path::new(&shell).file_name().map(|s| s.to_string_lossy().to_string()).unwrap_or_else(|| "shell".into());
    let tab = Arc::new(Tab {
        id: n.to_string(),
        title: Mutex::new(title.map(str::to_string).filter(|t| !t.trim().is_empty()).unwrap_or(base)),
        cwd: cwd.clone(),
        by_agent,
        master,
        pid,
        screen: Mutex::new(Screen::default()),
        user_typed: AtomicBool::new(false),
        exited: AtomicBool::new(false),
        output_seq: AtomicU64::new(0),
        started: Instant::now(),
        shown_running: std::sync::atomic::AtomicU8::new(0),
    });
    tabs().lock().unwrap().entry(key.clone()).or_default().push(tab.clone());

    // Reader: one thread per tab, blocking reads until the shell's side closes.
    let t = tab.clone();
    let sess = key.clone();
    std::thread::Builder::new()
        .name(format!("pty-{}", t.id))
        .spawn(move || {
            let mut f = unsafe { std::fs::File::from_raw_fd(libc::dup(t.master)) };
            let mut buf = vec![0u8; 16384];
            let mut carry: Vec<u8> = vec![];
            loop {
                match f.read(&mut buf) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => {
                        carry.extend_from_slice(&buf[..n]);
                        // Keep an incomplete UTF-8 tail for the next read.
                        let valid = match std::str::from_utf8(&carry) {
                            Ok(_) => carry.len(),
                            Err(e) if e.error_len().is_none() => e.valid_up_to(),
                            Err(_) => carry.len(),
                        };
                        let text = String::from_utf8_lossy(&carry[..valid]).to_string();
                        carry.drain(..valid);
                        let added = t.screen.lock().unwrap().feed(&text);
                        t.output_seq.fetch_add(1, Ordering::SeqCst);
                        if !added.is_empty() {
                            emit(DaemonEvent::Terminal { session_id: current_key(&sess), tab_id: Some(t.id.clone()), data: Some(added), tabs: None, show: None });
                        }
                        // A command started or ended (output comes with both): the tab's dot follows.
                        let now = match t.running() { Some(true) => 2, Some(false) => 1, None => 0 };
                        if t.shown_running.swap(now, Ordering::SeqCst) != now {
                            tabs_event(&sess, None);
                        }
                    }
                }
            }
            t.exited.store(true, Ordering::SeqCst);
            let mut child = child;
            let _ = child.wait();
            tabs_event(&sess, None);
        })
        .ok();
    tabs_event(&key, if show { Some(tab.id.clone()) } else { None });
    Ok(tab)
}

/// Waits until the shell has printed its first prompt and nothing runs in front of it (the
/// startup files are done), up to `limit`.
fn wait_ready(tab: &Tab, limit: Duration) {
    let t0 = Instant::now();
    let mut quiet_since: Option<(u64, Instant)> = None;
    while t0.elapsed() < limit && !tab.exited.load(Ordering::SeqCst) {
        let seq = tab.output_seq.load(Ordering::SeqCst);
        if seq > 0 && tab.running() == Some(false) {
            match quiet_since {
                Some((s, at)) if s == seq && at.elapsed() >= Duration::from_millis(150) => return,
                Some((s, _)) if s == seq => {}
                _ => quiet_since = Some((seq, Instant::now())),
            }
        }
        std::thread::sleep(Duration::from_millis(30));
    }
}

fn wait_output(tab: &Tab, ms: u64) {
    if ms == 0 {
        return;
    }
    let start = tab.output_seq.load(Ordering::SeqCst);
    let t0 = Instant::now();
    let limit = Duration::from_millis(ms.min(60_000));
    // New output, then a short quiet spell so a burst is read whole.
    while t0.elapsed() < limit && !tab.exited.load(Ordering::SeqCst) {
        if tab.output_seq.load(Ordering::SeqCst) != start {
            let mut last = tab.output_seq.load(Ordering::SeqCst);
            let mut quiet = Instant::now();
            while t0.elapsed() < limit {
                std::thread::sleep(Duration::from_millis(40));
                let now = tab.output_seq.load(Ordering::SeqCst);
                if now != last {
                    last = now;
                    quiet = Instant::now();
                } else if quiet.elapsed() >= Duration::from_millis(250) {
                    return;
                }
            }
            return;
        }
        std::thread::sleep(Duration::from_millis(30));
    }
}

fn state_word(t: &Tab) -> &'static str {
    if t.exited.load(Ordering::SeqCst) {
        "exited"
    } else {
        match t.running() {
            Some(true) => "running",
            Some(false) => "idle",
            None => "unknown",
        }
    }
}

/// The `terminal` op: what the app's panel and the session's tools ask for.
pub async fn handle(session: &str, action: &str, args: &Value) -> Result<Value> {
    let session = session.to_string();
    let action = action.to_string();
    let args = args.clone();
    tokio::task::spawn_blocking(move || handle_blocking(&session, &action, &args)).await?
}

fn handle_blocking(session: &str, action: &str, args: &Value) -> Result<Value> {
    let s = |k: &str| args.get(k).and_then(|v| v.as_str()).map(str::to_string);
    match action {
        "list" => {
            let infos: Vec<Value> = list(session).iter().map(|t| t.info()).collect();
            Ok(json!({"tabs": infos}))
        }
        "open" => {
            let cwd = s("cwd").filter(|c| !c.trim().is_empty()).ok_or_else(|| anyhow!("cwd is required"))?;
            let by_agent = args.get("by_agent").and_then(|v| v.as_bool()).unwrap_or(false);
            let show = args.get("show").and_then(|v| v.as_bool()).unwrap_or(!by_agent);
            let tab = open(session, &cwd, s("title").as_deref(), by_agent, show)?;
            if let Some(command) = s("command").filter(|c| !c.trim().is_empty()) {
                wait_ready(&tab, Duration::from_secs(20));
                let line = command.lines().next().unwrap_or("").to_string();
                tab.write(format!("{}\r", line).as_bytes())?;
                if let Some(t) = s("title").filter(|t| !t.trim().is_empty()) {
                    *tab.title.lock().unwrap() = t;
                } else {
                    *tab.title.lock().unwrap() = line.chars().take(40).collect();
                }
                tabs_event(session, None);
            }
            Ok(json!({"tab_id": tab.id, "cwd": tab.cwd}))
        }
        "input" => {
            let tab = find(session, s("tab_id").as_deref())?;
            let data = s("data").unwrap_or_default();
            if args.get("user").and_then(|v| v.as_bool()).unwrap_or(false) {
                tab.user_typed.store(true, Ordering::SeqCst);
            }
            tab.write(data.as_bytes())?;
            Ok(json!({}))
        }
        "resize" => {
            let tab = find(session, s("tab_id").as_deref())?;
            if tab.exited.load(Ordering::SeqCst) {
                return Ok(json!({}));
            }
            let rows = args.get("rows").and_then(|v| v.as_u64()).unwrap_or(40).clamp(5, 500) as u16;
            let cols = args.get("cols").and_then(|v| v.as_u64()).unwrap_or(120).clamp(20, 1000) as u16;
            let ws = libc::winsize { ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0 };
            unsafe { libc::ioctl(tab.master, libc::TIOCSWINSZ, &ws) };
            Ok(json!({}))
        }
        "read" => {
            let tab = find(session, s("tab_id").as_deref())?;
            wait_output(&tab, args.get("wait_ms").and_then(|v| v.as_u64()).unwrap_or(0));
            let n = args.get("lines").and_then(|v| v.as_u64()).unwrap_or(200).clamp(1, 1000) as usize;
            let lines = tab.screen_lines(n);
            Ok(json!({"tab_id": tab.id, "title": *tab.title.lock().unwrap(), "state": state_word(&tab), "lines": lines}))
        }
        "snapshot" => {
            // The app's panel on open: every tab with its recent screen.
            let infos: Vec<Value> = list(session)
                .iter()
                .map(|t| {
                    let mut i = t.info();
                    i["lines"] = json!(t.screen_lines(MAX_LINES));
                    let cur = t.screen.lock().unwrap().cur.clone();
                    i["partial"] = json!(cur);
                    i
                })
                .collect();
            Ok(json!({"tabs": infos}))
        }
        "stop" => {
            let id = s("tab_id").ok_or_else(|| anyhow!("tab_id is required"))?;
            let tab = find(session, Some(&id))?;
            let agent_call = args.get("agent").and_then(|v| v.as_bool()).unwrap_or(false);
            if agent_call && (!tab.by_agent || tab.user_typed.load(Ordering::SeqCst)) {
                return Err(anyhow!(
                    "Tab {} is not one this session opened without the user typing in it; only the user stops or closes it.",
                    id
                ));
            }
            let close = args.get("close").and_then(|v| v.as_bool()).unwrap_or(false);
            if close {
                tab.close();
                let key = canonical(session);
                if let Some(v) = tabs().lock().unwrap().get_mut(&key) {
                    v.retain(|t| t.id != tab.id);
                }
                tabs_event(session, None);
                return Ok(json!({"tab_id": tab.id, "state": "closed", "lines": tab.screen_lines(20)}));
            }
            tab.write(b"\x03")?;
            let t0 = Instant::now();
            while t0.elapsed() < Duration::from_millis(1500) && tab.running() == Some(true) {
                std::thread::sleep(Duration::from_millis(50));
            }
            std::thread::sleep(Duration::from_millis(150));
            Ok(json!({"tab_id": tab.id, "state": state_word(&tab), "lines": tab.screen_lines(20)}))
        }
        "close_all" => {
            let key = canonical(session);
            let gone = tabs().lock().unwrap().remove(&key).unwrap_or_default();
            for t in &gone {
                t.close();
            }
            tabs_event(session, None);
            Ok(json!({"closed": gone.len()}))
        }
        other => Err(anyhow!("unknown terminal action {}", other)),
    }
}

#[allow(dead_code)]
pub fn age(t: &Tab) -> Duration {
    t.started.elapsed()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn screen_text() {
        let mut s = Screen::default();
        s.feed("\u{1b}[1;32mok\u{1b}[0m done\r\n");
        s.feed("50%\r75%\r100%\n");
        s.feed("abc\u{8}d\u{1b}]0;title\u{7}!");
        assert_eq!(s.tail(10), vec!["ok done", "100%", "abd!"]);
        let mut long = Screen::default();
        long.feed(&"x".repeat(MAX_LINE * 3));
        assert!(long.cur.len() <= MAX_LINE && long.lines.len() == 2);
    }

    #[test]
    fn shell_round_trip() {
        let dir = std::env::temp_dir();
        let tab = open("test-session", &dir.to_string_lossy(), Some("t"), true, false).unwrap();
        wait_ready(&tab, Duration::from_secs(20));
        tab.write(b"echo clust-$((40+2))\r").unwrap();
        wait_output(&tab, 3000);
        let t0 = Instant::now();
        while t0.elapsed() < Duration::from_secs(5) && !tab.screen_lines(50).iter().any(|l| l.contains("clust-42")) {
            std::thread::sleep(Duration::from_millis(50));
        }
        assert!(tab.screen_lines(50).iter().any(|l| l.trim() == "clust-42"), "{:?}", tab.screen_lines(50));
        tab.write(b"sleep 5\r").unwrap();
        std::thread::sleep(Duration::from_millis(400));
        assert_eq!(tab.running(), Some(true));
        tab.write(b"\x03").unwrap();
        std::thread::sleep(Duration::from_millis(400));
        assert_eq!(tab.running(), Some(false));
        tab.close();
    }
}
