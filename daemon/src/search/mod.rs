//! History search (docs/SEARCH.md): orchestration of the lexical index (this lane), the
//! semantic index (other lane), fusion and the shape of an answer.

#![allow(dead_code)]

pub mod analyze;
pub mod cli;
pub mod extract;
pub mod fusion;
pub mod layout;
pub mod lexical;
pub mod mcp;
pub mod semantic;
pub mod events;
pub mod snippet;
pub mod sources;
pub mod syntax;
pub mod types;

use std::collections::{HashMap, HashSet, VecDeque};


use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock, RwLock};
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use extract::{extract_line, FileCtx};
use lexical::{Cand, Lexical};
use semantic::SemanticIndex;
use types::{Agent, DocMeta, Filter, Hit, Role, SemanticState, Source, Unit};

/// Bump with `lexical::FORMAT_VERSION` or the extraction rules: a cache of another version is dropped.
const LAYOUT_VERSION: u32 = 2;

// ---------------------------------------------------------------------------------------------
// Global handle (the daemon starts one service; handlers reach it here)
// ---------------------------------------------------------------------------------------------

static SERVICE: OnceLock<Arc<SearchService>> = OnceLock::new();
static SOCKET: OnceLock<PathBuf> = OnceLock::new();

pub fn service() -> Option<&'static Arc<SearchService>> {
    SERVICE.get()
}

/// Remembers the daemon's socket (the MCP server and `claude` spawn arguments need it).
pub fn set_socket(p: PathBuf) {
    let _ = SOCKET.set(p);
}

pub fn socket_path() -> Option<&'static PathBuf> {
    SOCKET.get()
}

/// Starts the index under `<state_dir>/index` in the background. Never blocks: opening, the
/// first scan and the full build all happen on their own threads.
pub fn start(state_dir: &Path) {
    let dir = state_dir.join("index");
    std::thread::Builder::new()
        .name("search-start".into())
        .spawn(move || {
            background_qos();
            // The index allows one writer. Another clauded on the same state folder (one being
            // replaced by an update, or one left over) holds it until it exits, so a failed open
            // is retried rather than leaving this daemon without search for its whole life
            // (2026-12-06: a leftover daemon kept the lock and Cmd+K found nothing for hours).
            let mut wait = std::time::Duration::from_secs(1);
            loop {
                match SearchService::open(&dir, true) {
                    Ok(svc) => {
                        if SERVICE.set(svc.clone()).is_ok() {
                            svc.run_forever();
                        }
                        return;
                    }
                    Err(e) => {
                        tracing::error!("search index failed to open, retrying in {:?}: {:#}", wait, e);
                        std::thread::sleep(wait);
                        wait = (wait * 2).min(std::time::Duration::from_secs(30));
                    }
                }
            }
        })
        .ok();
}

/// Hands freed heap pages back to the OS (the build leaves hundreds of MB in the allocator).
pub fn release_memory() {
    #[cfg(target_os = "macos")]
    unsafe {
        extern "C" {
            fn malloc_zone_pressure_relief(zone: *mut libc::c_void, goal: libc::size_t) -> libc::size_t;
        }
        malloc_zone_pressure_relief(std::ptr::null_mut(), 0);
    }
}

/// Lowers the scheduling class of the calling thread (and of the threads it creates) so a build
/// never competes with the app or a running chat.
pub fn background_qos() {
    #[cfg(target_os = "macos")]
    unsafe {
        libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_UTILITY, 0);
    }
}

// ---------------------------------------------------------------------------------------------
// Request and answer
// ---------------------------------------------------------------------------------------------

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
pub struct SearchParams {
    pub query: String,
    #[serde(default)]
    pub filter: Filter,
    #[serde(default)]
    pub mode: Option<String>,
    #[serde(default)]
    pub limit: Option<usize>,
    #[serde(default)]
    pub group_by_session: Option<bool>,
    #[serde(default)]
    pub semantic_timeout_ms: Option<u64>,
    /// Search the query exactly as typed (no wrong-layout correction).
    #[serde(default)]
    pub exact: Option<bool>,
    /// Ranking knobs for tools/search/eval.py (min_frac, w_words, w_tri, w_sem, user_boost).
    #[serde(default)]
    pub tune: Option<HashMap<String, f32>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SearchAnswer {
    pub hits: Vec<Hit>,
    pub took_ms: u64,
    pub semantic: SemanticState,
    pub total_estimate: usize,
    /// The query actually searched when it was retyped from the wrong keyboard layout.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub corrected_query: Option<String>,
    /// The word lists came from the previous answer to the same query (meaning was added).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub words_cached: bool,
}

#[derive(Debug, Clone, Default)]
pub struct Status {
    pub building: bool,
    pub files_total: usize,
    pub files_done: usize,
    pub last_error: Option<String>,
}

// ---------------------------------------------------------------------------------------------
// Sessions: titles, projects, archive state (from the app's own indexer)
// ---------------------------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct SessionInfo {
    pub title: String,
    pub project_id: String,
    pub project_name: String,
    pub archived: bool,
}

#[derive(Debug, Default)]
pub struct SessionDir {
    pub sessions: HashMap<String, SessionInfo>,
    /// (project_id, name, cwd)
    pub projects: Vec<(String, String, String)>,
    pub archived: Arc<HashSet<String>>,
}

impl SessionDir {
    fn load() -> SessionDir {
        let Ok((projects, sessions, _)) = crate::indexer::scan_all_sessions(&HashMap::new(), true) else {
            return SessionDir::default();
        };
        let mut archived = HashSet::new();
        let mut map = HashMap::new();
        for s in sessions {
            if s.is_archived {
                archived.insert(s.session_id.clone());
            }
            map.insert(
                s.session_id,
                SessionInfo { title: s.title, project_id: s.project_id, project_name: s.project_name, archived: s.is_archived },
            );
        }
        SessionDir {
            sessions: map,
            projects: projects.into_iter().map(|p| (p.project_id, p.name, p.cwd)).collect(),
            archived: Arc::new(archived),
        }
    }

    /// Sessions of the other agents: titled by their first typed message (`titles`), projects by
    /// the folder they ran in; Codex's own archive is archived here too.
    fn add_others(&mut self, files: &[FileEntry], titles: &HashMap<String, String>) {
        let mut archived: HashSet<String> = (*self.archived).clone();
        for e in files.iter().filter(|e| e.agent != Agent::Claude) {
            let Some(sid) = sources::main_session_of(&e.rel) else { continue };
            let cwd = e.cwd.clone().unwrap_or_else(|| fallback_cwd(&e.project_id));
            if !self.projects.iter().any(|(id, _, _)| id == &e.project_id) {
                let name = cwd.trim_end_matches('/').rsplit('/').next().unwrap_or(&e.project_id).to_string();
                self.projects.push((e.project_id.clone(), name, cwd.clone()));
            }
            let project_name = self.projects.iter().find(|(id, _, _)| id == &e.project_id).map(|(_, n, _)| n.clone()).unwrap_or_default();
            let is_archived = e.rel.starts_with("codex/archived_sessions/");
            if is_archived {
                archived.insert(sid.clone());
            }
            let title = titles.get(&sid).map(|t| title_of(t)).unwrap_or_else(|| project_name.clone());
            self.sessions.insert(sid, SessionInfo { title, project_id: e.project_id.clone(), project_name, archived: is_archived });
        }
        self.archived = Arc::new(archived);
    }

    /// Project ids for what the caller typed: an id, a folder path, or a folder name.
    pub fn resolve_projects(&self, wanted: &[String]) -> Vec<String> {
        let mut out = Vec::new();
        for w in wanted {
            let wl = w.to_lowercase();
            let enc = crate::indexer::encode_project_id(w.trim_end_matches('/'));
            let exact: Vec<&String> = self
                .projects
                .iter()
                .filter(|(id, name, cwd)| id == w || *id == enc || cwd.trim_end_matches('/') == w.trim_end_matches('/') || name.to_lowercase() == wl)
                .map(|(id, _, _)| id)
                .collect();
            // a typed name need not be whole: `in:meridian` finds `meridian-studio`
            let found: Vec<&String> = if exact.is_empty() {
                self.projects.iter().filter(|(_, name, _)| name.to_lowercase().contains(&wl)).map(|(id, _, _)| id).collect()
            } else {
                exact
            };
            for id in found {
                if !out.contains(id) {
                    out.push(id.clone());
                }
            }
            if !out.iter().any(|_| true) && self.projects.is_empty() {
                out.push(w.clone());
            }
        }
        out
    }

    /// Full session ids for ids or id prefixes.
    pub fn resolve_sessions(&self, wanted: &[String]) -> Vec<String> {
        let mut out = Vec::new();
        for w in wanted {
            if self.sessions.contains_key(w) {
                out.push(w.clone());
            } else if w.len() >= 4 {
                out.extend(self.sessions.keys().filter(|k| k.starts_with(w.as_str())).cloned());
            }
        }
        out
    }

    fn info(&self, session_id: &str, project_id: &str) -> (String, String) {
        match self.sessions.get(session_id) {
            Some(i) => (i.title.clone(), i.project_name.clone()),
            None => {
                let name = self
                    .projects
                    .iter()
                    .find(|(id, _, _)| id == project_id)
                    .map(|(_, n, _)| n.clone())
                    .unwrap_or_else(|| project_id.rsplit('-').next().unwrap_or(project_id).to_string());
                (name.clone(), name)
            }
        }
    }
}

/// A title from a first message: its first line, cut short.
fn title_of(text: &str) -> String {
    let line = text.lines().map(str::trim).find(|l| !l.is_empty()).unwrap_or("");
    match line.char_indices().nth(80) {
        Some((i, _)) => format!("{}...", &line[..i]),
        None => line.to_string(),
    }
}

/// `-Users-me-x` -> `/Users/me/x` (a guess, only when the log never names its folder).
fn fallback_cwd(project_id: &str) -> String {
    project_id.strip_prefix('-').map(|r| format!("/{}", r.replace('-', "/"))).unwrap_or_else(|| project_id.to_string())
}

// ---------------------------------------------------------------------------------------------
// Files and offsets
// ---------------------------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
struct FileState {
    /// Bytes indexed (end of the last complete line).
    offset: u64,
    /// Size seen when the file was last read.
    size: u64,
    ino: u64,
}

#[derive(Debug, Clone)]
struct FileEntry {
    agent: Agent,
    /// zstd-compressed log (Codex archives): read whole, never appended to.
    compressed: bool,
    /// The folder the session ran in, when the log says it only once (Codex).
    cwd: Option<String>,
    rel: String,
    path: PathBuf,
    project_id: String,
    session_id: String,
    subagent_file: bool,
    size: u64,
    ino: u64,
    mtime_ms: i64,
}

fn walk(root: &Path) -> Vec<FileEntry> {
    let mut out = Vec::new();
    let Ok(projects) = std::fs::read_dir(root) else { return out };
    for p in projects.flatten() {
        let pname = p.file_name().to_string_lossy().to_string();
        if pname.starts_with('.') || !p.path().is_dir() {
            continue;
        }
        let Ok(entries) = std::fs::read_dir(p.path()) else { continue };
        for e in entries.flatten() {
            let path = e.path();
            let fname = e.file_name().to_string_lossy().to_string();
            let Ok(md) = e.metadata() else { continue };
            if md.is_file() && fname.ends_with(".jsonl") {
                let session = fname.trim_end_matches(".jsonl").to_string();
                out.push(entry(&pname, &session, format!("{}/{}", pname, fname), path, false, &md));
            } else if md.is_dir() {
                let sub = path.join("subagents");
                let Ok(subs) = std::fs::read_dir(&sub) else { continue };
                for s in subs.flatten() {
                    let sf = s.file_name().to_string_lossy().to_string();
                    if !sf.ends_with(".jsonl") {
                        continue;
                    }
                    let Ok(smd) = s.metadata() else { continue };
                    out.push(entry(&pname, &fname, format!("{}/{}/subagents/{}", pname, fname, sf), s.path(), true, &smd));
                }
            }
        }
    }
    out
}

fn entry(project: &str, session: &str, rel: String, path: PathBuf, sub: bool, md: &std::fs::Metadata) -> FileEntry {
    FileEntry {
        agent: Agent::Claude,
        compressed: false,
        cwd: None,
        rel,
        path,
        project_id: project.to_string(),
        session_id: session.to_string(),
        subagent_file: sub,
        size: md.len(),
        ino: md.ino(),
        mtime_ms: md.mtime() * 1000,
    }
}

#[derive(Default)]
struct Files {
    committed: HashMap<String, FileState>,
    pending: HashMap<String, FileState>,
    last_save: Option<Instant>,
}

// ---------------------------------------------------------------------------------------------
// The service
// ---------------------------------------------------------------------------------------------

pub struct SearchService {
    root: PathBuf,
    dir: PathBuf,
    lex: Arc<Lexical>,
    sem: Option<Arc<SemanticIndex>>,
    /// Structured events for SQL (writable daemon only).
    events: Option<Arc<events::EventStore>>,
    files: Mutex<Files>,
    /// Held while a batch is added and its offset noted, and while committing, so the saved
    /// offsets never run ahead of or behind what is in the index.
    commit_lock: Mutex<()>,
    status: Mutex<Status>,
    sessions: RwLock<Option<(Arc<SessionDir>, Instant)>>,
    /// Files modified in the last 10 minutes at the last walk: polled every 250 ms.
    hot: Mutex<Vec<FileEntry>>,
    /// Session files of the other agents at the last walk (for their titles and projects).
    others: Mutex<Vec<FileEntry>>,
    writable: bool,
    /// Bumped at every commit: cached word results of an older index are not reused.
    gen: AtomicU64,
    /// Recent word and trigram lists by query and filter, so turning meaning on for a query
    /// only adds the meaning list instead of searching the words again.
    lex_cache: Mutex<VecDeque<(String, u64, Instant, Arc<LexLists>)>>,
}

impl SearchService {
    /// Opens (or creates) the index. A cache of another layout version is deleted first.
    pub fn open(dir: &Path, writable: bool) -> Result<Arc<Self>> {
        let ver_file = dir.join("VERSION");
        let want = format!("{}.{}", LAYOUT_VERSION, lexical::FORMAT_VERSION);
        if writable {
            let have = std::fs::read_to_string(&ver_file).unwrap_or_default();
            if dir.exists() && have.trim() != want {
                // Only the word index and its offsets go: the vectors are keyed by unit and text
                // (a unit whose text is unchanged keeps its vector, nothing is embedded twice) and
                // the event table carries its own version.
                tracing::info!("search index layout changed ({:?} -> {}), rebuilding the word index", have.trim(), want);
                let _ = std::fs::remove_dir_all(dir.join("lex"));
                let _ = std::fs::remove_file(dir.join("offsets.json"));
            }
            std::fs::create_dir_all(dir)?;
            std::fs::write(&ver_file, &want)?;
        }
        let lex = Lexical::open(&dir.join("lex"), writable).context("open lexical index")?;
        let sem = if writable { SemanticIndex::open(dir.join("semantic")).ok() } else { None };
        // CLAUDED_EVENTS=0 turns the event table off (a switch for measuring and for trouble)
        let events = if writable && std::env::var("CLAUDED_EVENTS").map_or(true, |v| v != "0") {
            match events::EventStore::open(&dir.join("events")) {
                Ok(e) => Some(Arc::new(e)),
                Err(e) => {
                    tracing::warn!("event table unavailable: {:#}", e);
                    None
                }
            }
        } else {
            None
        };
        let committed: HashMap<String, FileState> = std::fs::read(dir.join("offsets.json"))
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default();
        // offsets without an index (or the reverse) cannot be trusted
        let committed = if lex.num_docs() == 0 && !committed.is_empty() { HashMap::new() } else { committed };
        Ok(Arc::new(Self {
            root: crate::indexer::claude_projects_dir(),
            dir: dir.to_path_buf(),
            lex,
            sem,
            events,
            files: Mutex::new(Files { committed, ..Default::default() }),
            commit_lock: Mutex::new(()),
            status: Mutex::new(Status::default()),
            sessions: RwLock::new(None),
            hot: Mutex::new(Vec::new()),
            others: Mutex::new(Vec::new()),
            writable,
            gen: AtomicU64::new(0),
            lex_cache: Mutex::new(VecDeque::new()),
        }))
    }

    // ---- indexing ----------------------------------------------------------------------

    /// Queues every embeddable unit of the index that the vector store lacks (the store skips
    /// what it already holds with the same text). The embedding queue lives in memory, so
    /// without this a restart, a crash or a store format change would leave units unembedded
    /// for good; the index is the source of truth and the vectors are derived from it.
    fn reconcile_vectors(&self) {
        let Some(sem) = &self.sem else { return };
        if sem.state() == SemanticState::Off {
            return;
        }
        let t0 = Instant::now();
        let before = sem.stats().pending;
        self.lex.for_each_unit(Role::embedded, 4096, |units| sem.enqueue(&units));
        let queued = sem.stats().pending.saturating_sub(before);
        if queued > 0 {
            tracing::info!(queued, secs = t0.elapsed().as_secs_f32(), "vectors reconciled with the index");
        }
    }

    /// Initial sync, then follows the transcripts forever. Runs on its own thread.
    fn run_forever(self: Arc<Self>) {
        // never compete with the app's own start
        std::thread::sleep(Duration::from_millis(1500));
        let t0 = Instant::now();
        match self.sync(true) {
            Ok(n) if n > 0 => tracing::info!(files = n, secs = t0.elapsed().as_secs_f32(), units = self.lex.num_docs(), "search index synced"),
            Ok(_) => {}
            Err(e) => self.fail(e),
        }
        self.reconcile_vectors();
        let svc = self.clone();
        std::thread::Builder::new()
            .name("search-sessions".into())
            .spawn(move || {
                background_qos();
                loop {
                    svc.refresh_sessions();
                    std::thread::sleep(Duration::from_secs(30));
                }
            })
            .ok();
        // Follow the transcripts: a 250 ms poll of recently modified files (appended lines), a
        // check of directory timestamps every 500 ms (new and deleted files, new subagent
        // files), and a full walk every 10 s as the safety net. Idle cost is a few stats.
        let mut last_full = Instant::now();
        let mut last_dirs = Instant::now();
        let mut stamps: HashMap<PathBuf, std::time::SystemTime> = HashMap::new();
        loop {
            std::thread::sleep(Duration::from_millis(250));
            let hot: Vec<FileEntry> = self.hot.lock().unwrap().clone();
            let mut changed = false;
            for h in &hot {
                let Ok(md) = std::fs::metadata(&h.path) else { continue };
                let st = self.state_of(&h.rel);
                if st.map_or(true, |s| s.size != md.len() || s.ino != md.ino()) {
                    let mut e = h.clone();
                    e.size = md.len();
                    e.ino = md.ino();
                    e.mtime_ms = md.mtime() * 1000;
                    match self.index_file(&e) {
                        Ok(_) => changed = true,
                        Err(err) => self.fail(err),
                    }
                    self.index_events(&e);
                }
            }
            if changed {
                if let Err(e) = self.commit_and_persist() {
                    self.fail(e);
                }
            }
            if last_dirs.elapsed() >= Duration::from_millis(500) {
                last_dirs = Instant::now();
                let mut dirs: Vec<PathBuf> = std::fs::read_dir(&self.root)
                    .map(|r| r.flatten().map(|e| e.path()).collect())
                    .unwrap_or_default();
                dirs.extend(sources::watch_dirs());
                for h in hot.iter().filter(|h| h.agent == Agent::Claude) {
                    let proj = self.root.join(&h.project_id);
                    let sess = proj.join(&h.session_id);
                    dirs.push(sess.clone());
                    dirs.push(sess.join("subagents"));
                }
                let mut moved = false;
                for d in dirs {
                    let m = std::fs::metadata(&d).and_then(|m| m.modified()).ok();
                    match (m, stamps.get(&d)) {
                        (Some(m), Some(old)) if m == *old => {}
                        (Some(m), _) => {
                            stamps.insert(d, m);
                            moved = true;
                        }
                        (None, Some(_)) => {
                            stamps.remove(&d);
                            moved = true;
                        }
                        _ => {}
                    }
                }
                if moved || last_full.elapsed() >= Duration::from_secs(10) {
                    last_full = Instant::now();
                    if let Err(e) = self.sync(false) {
                        self.fail(e);
                    }
                }
            }
        }
    }

    fn fail(&self, e: anyhow::Error) {
        tracing::warn!("search index: {:#}", e);
        self.status.lock().unwrap().last_error = Some(format!("{:#}", e));
    }

    fn state_of(&self, rel: &str) -> Option<FileState> {
        let f = self.files.lock().unwrap();
        f.pending.get(rel).or_else(|| f.committed.get(rel)).cloned()
    }

    /// One pass: indexes new and changed files, removes vanished ones. `initial` allows the big
    /// parallel build. Returns how many files were processed.
    fn sync(self: &Arc<Self>, initial: bool) -> Result<usize> {
        let mut files = walk(&self.root);
        let others = sources::walk_others();
        *self.others.lock().unwrap() = others.clone();
        files.extend(others);
        let all = files.clone();
        {
            let now = chrono::Utc::now().timestamp_millis();
            *self.hot.lock().unwrap() = files.iter().filter(|e| now - e.mtime_ms < 600_000).cloned().collect();
        }
        let present: HashSet<&str> = files.iter().map(|f| f.rel.as_str()).collect();
        let gone: Vec<String> = {
            let f = self.files.lock().unwrap();
            f.committed.keys().chain(f.pending.keys()).filter(|k| !present.contains(k.as_str())).cloned().collect::<HashSet<_>>().into_iter().collect()
        };
        let mut removed_sessions: HashSet<String> = HashSet::new();
        for rel in &gone {
            self.lex.delete_src(rel);
            if let Some(ev) = &self.events {
                ev.remove(rel);
            }
            // a main session file takes its vectors with it
            if let Some(sid) = sources::vectors_session_of(rel) {
                if let Some(sem) = &self.sem {
                    sem.remove_session(&sid);
                    removed_sessions.insert(sid);
                }
            }
            let mut f = self.files.lock().unwrap();
            f.committed.remove(rel);
            f.pending.remove(rel);
        }
        let mut todo: Vec<(u64, FileEntry)> = Vec::new();
        for e in files {
            let st = self.state_of(&e.rel);
            if st.map_or(true, |s| s.size != e.size || s.ino != e.ino) {
                let remaining = e.size.saturating_sub(self.state_of(&e.rel).map_or(0, |s| s.offset));
                todo.push((remaining, e));
            }
        }
        if todo.is_empty() && gone.is_empty() {
            self.sync_events(&all);
            return Ok(0);
        }
        let bytes: u64 = todo.iter().map(|(r, _)| *r).sum();
        todo.sort_by(|a, b| b.0.cmp(&a.0));
        let todo: Vec<FileEntry> = todo.into_iter().map(|(_, e)| e).collect();
        let n = todo.len();
        let big = self.writable && (initial && bytes > 64 << 20);
        if big {
            self.build_parallel(todo)?;
        } else {
            for e in &todo {
                if let Err(err) = self.index_file(e) {
                    self.fail(err);
                }
            }
        }
        self.commit_and_persist()?;
        // after the word index, so a first build makes search usable before the table fills
        self.sync_events(&all);
        Ok(n)
    }

    /// The full build: extraction on several threads feeding a multi-threaded Tantivy writer,
    /// committed every 20 s so results appear while it runs.
    pub fn events(&self) -> Option<Arc<events::EventStore>> {
        self.events.clone()
    }

    fn index_events(&self, e: &FileEntry) {
        if let Some(ev) = &self.events {
            if ev.needs(e) {
                if let Err(err) = ev.index_file(e) {
                    self.fail(err);
                }
            }
        }
    }

    /// The event table follows the same files with its own offsets, so it fills on its own
    /// (first run, or after a layout change) without touching the word index. A big fill runs
    /// on two background threads; DuckDB appends are serialised by its writer lock anyway.
    fn sync_events(&self, files: &[FileEntry]) {
        let Some(ev) = &self.events else { return };
        let todo: Vec<&FileEntry> = files.iter().filter(|e| ev.needs(e)).collect();
        if todo.is_empty() {
            return;
        }
        let t0 = Instant::now();
        let next = AtomicUsize::new(0);
        let workers = if todo.len() > 50 { 2 } else { 1 };
        std::thread::scope(|scope| {
            for _ in 0..workers {
                scope.spawn(|| {
                    background_qos();
                    while let Some(e) = todo.get(next.fetch_add(1, Ordering::Relaxed)) {
                        if let Err(err) = ev.index_file(e) {
                            self.fail(err);
                        }
                    }
                });
            }
        });
        ev.checkpoint();
        if todo.len() > 50 {
            release_memory();
            tracing::info!(files = todo.len(), rows = ev.rows(), secs = t0.elapsed().as_secs_f32(), "event table filled");
        }
    }

    fn build_parallel(self: &Arc<Self>, todo: Vec<FileEntry>) -> Result<()> {
        {
            let mut s = self.status.lock().unwrap();
            s.building = true;
            s.files_total = todo.len();
            s.files_done = 0;
        }
        let cores = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4);
        let extractors = (cores / 2).clamp(2, 6);
        self.lex.set_writer(3, 256 << 20)?;
        let next = AtomicUsize::new(0);
        let done = AtomicBool::new(false);
        std::thread::scope(|scope| {
            let todo = &todo;
            let (next, done) = (&next, &done);
            let committer = scope.spawn(move || {
                background_qos();
                let mut last = Instant::now();
                while !done.load(Ordering::Relaxed) {
                    std::thread::sleep(Duration::from_millis(500));
                    if last.elapsed() >= Duration::from_secs(20) {
                        if let Err(e) = self.commit_and_persist() {
                            self.fail(e);
                        }
                        last = Instant::now();
                    }
                }
            });
            let mut workers = Vec::new();
            for _ in 0..extractors {
                workers.push(scope.spawn(move || {
                    background_qos();
                    loop {
                        let i = next.fetch_add(1, Ordering::Relaxed);
                        let Some(e) = todo.get(i) else { break };
                        if let Err(err) = self.index_file(e) {
                            self.fail(err);
                        }
                        self.status.lock().unwrap().files_done += 1;
                    }
                }));
            }
            for w in workers {
                let _ = w.join();
            }
            done.store(true, Ordering::Relaxed);
            let _ = committer.join();
        });
        self.commit_and_persist()?;
        self.lex.set_writer(1, 48 << 20)?;
        release_memory();
        self.status.lock().unwrap().building = false;
        Ok(())
    }

    /// Indexes what was appended to a file (or all of it when it is new or was replaced).
    fn index_file(&self, e: &FileEntry) -> Result<usize> {
        let prev = self.state_of(&e.rel);
        let mut start = 0u64;
        match &prev {
            Some(p) if !e.compressed && p.ino == e.ino && e.size >= p.offset => start = p.offset,
            Some(_) => {
                // replaced or truncated: forget what this file contributed
                let _g = self.commit_lock.lock().unwrap();
                self.lex.delete_src(&e.rel);
                if sources::vectors_session_of(&e.rel).is_some() {
                    if let Some(s) = &self.sem {
                        s.remove_session(&e.session_id);
                    }
                }
            }
            None => {}
        }
        let mut recs = sources::Records::open(e, start)?;
        let ctx = FileCtx {
            agent: e.agent,
            session_id: e.session_id.clone(),
            project_id: e.project_id.clone(),
            subagent_file: e.subagent_file,
            fallback_ts_ms: e.mtime_ms,
        };
        let mut lines: Vec<Vec<u8>> = Vec::new();
        let mut consumed = start;
        let mut units: Vec<Unit> = Vec::new();
        let mut total = 0usize;
        // stops at the end, or at a line still being written
        while let Some((_, after)) = recs.next(&mut lines)? {
            consumed = after;
            for l in lines.drain(..) {
                extract_line(&l, &ctx, &mut units);
            }
            if units.len() >= 2048 {
                total += units.len();
                self.flush(e, &mut units, FileState { offset: consumed, size: e.size, ino: e.ino })?;
            }
        }
        total += units.len();
        self.flush(e, &mut units, FileState { offset: consumed, size: e.size, ino: e.ino })?;
        Ok(total)
    }

    fn flush(&self, e: &FileEntry, units: &mut Vec<Unit>, st: FileState) -> Result<()> {
        let _g = self.commit_lock.lock().unwrap();
        if !units.is_empty() {
            self.lex.add(&e.rel, units)?;
            if let Some(s) = &self.sem {
                s.enqueue(units);
            }
            units.clear();
        }
        self.files.lock().unwrap().pending.insert(e.rel.clone(), st);
        Ok(())
    }

    fn commit_and_persist(&self) -> Result<()> {
        let _g = self.commit_lock.lock().unwrap();
        self.lex.commit()?;
        self.gen.fetch_add(1, Ordering::Relaxed);
        let mut f = self.files.lock().unwrap();
        let pend: Vec<(String, FileState)> = f.pending.drain().collect();
        let dirty = !pend.is_empty();
        for (k, v) in pend {
            f.committed.insert(k, v);
        }
        if dirty || f.last_save.is_none() {
            if f.last_save.map_or(true, |t| t.elapsed() > Duration::from_secs(3)) {
                let tmp = self.dir.join("offsets.json.tmp");
                std::fs::write(&tmp, serde_json::to_vec(&f.committed)?)?;
                std::fs::rename(&tmp, self.dir.join("offsets.json"))?;
                f.last_save = Some(Instant::now());
            }
        }
        Ok(())
    }

    // ---- sessions ----------------------------------------------------------------------

    pub fn refresh_sessions(&self) {
        let mut d = SessionDir::load();
        let others = self.others.lock().unwrap().clone();
        if !others.is_empty() {
            let titles = self.events.as_ref().map(|e| e.first_user_texts()).unwrap_or_default();
            d.add_others(&others, &titles);
        }
        let d = Arc::new(d);
        if let Some(ev) = &self.events {
            ev.set_sessions(&d);
        }
        *self.sessions.write().unwrap() = Some((d, Instant::now()));
    }

    /// The session directory; loaded on first use (blocking once), refreshed in the background.
    pub fn session_dir(&self) -> Arc<SessionDir> {
        if let Some((d, _)) = self.sessions.read().unwrap().as_ref() {
            return d.clone();
        }
        self.refresh_sessions();
        self.sessions.read().unwrap().as_ref().map(|(d, _)| d.clone()).unwrap_or_default()
    }

    // ---- status ------------------------------------------------------------------------

    pub fn status(&self) -> Value {
        let st = self.status.lock().unwrap().clone();
        let (vectors, pending_vectors, sem_state, sem_err) = match &self.sem {
            Some(s) => {
                let x = s.stats();
                (x.vectors, x.pending, s.state(), x.last_error)
            }
            None => (0, 0, SemanticState::Off, None),
        };
        json!({
            "units": self.lex.num_docs(),
            "events": self.events.as_ref().map_or(0, |e| e.rows()),
            // main session files (`<project>/<session>.jsonl`), not subagent transcripts
            "sessions": self.files.lock().unwrap().committed.keys().filter_map(|k| sources::main_session_of(k)).collect::<HashSet<_>>().len(),
            "vectors": vectors,
            "pending_index": st.files_total.saturating_sub(st.files_done),
            "pending_vectors": pending_vectors,
            "semantic": sem_state,
            "building": st.building,
            "last_error": st.last_error.or(sem_err),
        })
    }

    // ---- search ------------------------------------------------------------------------

    pub async fn search(self: &Arc<Self>, p: SearchParams) -> Result<SearchAnswer> {
        let t0 = Instant::now();
        let me = self.clone();
        let dirs = tokio::task::spawn_blocking(move || me.session_dir()).await?;
        // operators in the query narrow the filter the caller set (chips, flags)
        let parsed = syntax::parse(&p.query);
        let mut filter = p.filter.clone();
        if !parsed.projects.is_empty() {
            filter.project_ids = narrow(&filter.project_ids, dirs.resolve_projects(&parsed.projects));
            if filter.project_ids.is_empty() {
                return Ok(empty_answer(t0, SemanticState::Skipped));
            }
        }
        let mut wanted_sessions = parsed.sessions.clone();
        for t in &parsed.titles {
            let tl = t.to_lowercase();
            wanted_sessions.extend(dirs.sessions.iter().filter(|(_, i)| i.title.to_lowercase().contains(&tl)).map(|(id, _)| id.clone()));
            if wanted_sessions.is_empty() {
                return Ok(empty_answer(t0, SemanticState::Skipped));
            }
        }
        if !wanted_sessions.is_empty() {
            let resolved = dirs.resolve_sessions(&wanted_sessions);
            filter.session_ids = narrow(&dirs.resolve_sessions(&filter.session_ids), resolved);
            if filter.session_ids.is_empty() {
                return Ok(empty_answer(t0, SemanticState::Skipped));
            }
        }
        if !parsed.agents.is_empty() {
            filter.agents = narrow(&filter.agents, parsed.agents.clone());
            if filter.agents.is_empty() {
                return Ok(empty_answer(t0, SemanticState::Skipped));
            }
        }
        if !parsed.roles.is_empty() {
            filter.roles = narrow(&filter.roles, parsed.roles.clone());
            if filter.roles.is_empty() {
                return Ok(empty_answer(t0, SemanticState::Skipped));
            }
        }
        filter.after_ms = filter.after_ms.max(parsed.after_ms);
        filter.before_ms = match (filter.before_ms, parsed.before_ms) {
            (Some(a), Some(b)) => Some(a.min(b)),
            (a, b) => a.or(b),
        };
        filter.include_archived |= parsed.archived;
        filter.include_subagents |= parsed.subagents;
        if !filter.project_ids.is_empty() {
            filter.project_ids = dirs.resolve_projects(&filter.project_ids);
            if filter.project_ids.is_empty() {
                return Ok(empty_answer(t0, SemanticState::Skipped));
            }
        }
        if !filter.session_ids.is_empty() {
            filter.session_ids = dirs.resolve_sessions(&filter.session_ids);
            if filter.session_ids.is_empty() {
                return Ok(empty_answer(t0, SemanticState::Skipped));
            }
        }
        let limit = p.limit.unwrap_or(30).clamp(1, 200);
        // Words by default; meaning only when asked for (mode "auto" adds it, "meaning" alone).
        let mode = p.mode.as_deref().unwrap_or("words").to_string();
        let typed = parsed.free.trim().to_string();
        if typed.is_empty() && parsed.phrases.is_empty() {
            return Ok(empty_answer(t0, SemanticState::Skipped));
        }
        let corrected_query = if p.exact.unwrap_or(false) || typed.is_empty() {
            None
        } else {
            let lex = self.lex.clone();
            layout::correct(&typed, &move |t: &str| lex.term_df(t))
        };
        let query = corrected_query.clone().unwrap_or(typed);
        let mut parsed = parsed;
        parsed.free = query.clone();
        let parsed = Arc::new(parsed);
        let exclude: Arc<HashSet<String>> =
            if filter.include_archived { Arc::new(HashSet::new()) } else { dirs.archived.clone() };
        // phrases and exclusions are checked on the text after retrieval: fetch deeper
        let k = if parsed.needs_check() { (limit * 20).max(400) } else { (limit * 4).max(100) };

        // lexical lists (blocking work) and the semantic list (network) run together
        let tune = |name: &str, default: f32| p.tune.as_ref().and_then(|t| t.get(name).copied()).unwrap_or(default);
        let min_frac = tune("min_frac", lexical::MIN_FRAC);
        let want_lex = mode != "meaning";
        let cache_key = format!(
            "{:?}\u{1}{}\u{1}{min_frac}\u{1}{k}\u{1}{}",
            parsed,
            serde_json::to_string(&filter).unwrap_or_default(),
            exclude.len()
        );
        let cached = if want_lex { self.cached_lex(&cache_key) } else { None };
        let words_cached = cached.is_some();
        let lex_fut = {
            let (me, q, f, ex, key) = (self.clone(), parsed.clone(), filter.clone(), exclude.clone(), cache_key.clone());
            tokio::task::spawn_blocking(move || -> Arc<LexLists> {
                if let Some(c) = cached {
                    return c;
                }
                if !want_lex {
                    return Arc::new(LexLists::default());
                }
                let gen = me.gen.load(Ordering::Relaxed);
                let lists = Arc::new(me.lexical_lists(&q, min_frac, &f, &ex, k));
                me.remember_lex(key, gen, lists.clone());
                lists
            })
        };
        let sem_fut = async {
            if mode == "words" {
                return (Vec::new(), SemanticState::Skipped);
            }
            match &self.sem {
                None => (Vec::new(), SemanticState::Off),
                Some(s) => {
                    let ex = exclude.clone();
                    let ok = move |m: &DocMeta| !ex.contains(&m.session_id);
                    let timeout = Duration::from_millis(p.semantic_timeout_ms.unwrap_or(2500));
                    s.search(&parsed.meaning_text(), &filter, k, timeout, &ok).await
                }
            }
        };
        let (lex_res, (sem_hits, sem_state)) = tokio::join!(lex_fut, sem_fut);
        let lists = lex_res?;

        // fuse
        let mut by_key: HashMap<String, Cand> = HashMap::new();
        let mut rank_lists: Vec<(Source, f32, Vec<String>)> = Vec::new();
        // How the query is meant decides whom to trust: one or two pieces ("salev_daily_v1",
        // "TigerBeetle") are looked up as typed, a sentence describes a topic in its own words.
        // `t` goes 0 -> 1 from SHORT_PIECES to LONG_PIECES whitespace-separated pieces.
        let pieces = query.split_whitespace().count() as f32;
        let t = ((pieces - SHORT_PIECES) / (LONG_PIECES - SHORT_PIECES)).clamp(0.0, 1.0);
        let lerp = |a: f32, b: f32| a + (b - a) * t;
        let w_sem = lerp(tune("sem_short", W_SEM_SHORT), tune("sem_long", W_SEM_LONG));
        let w_tri = lerp(tune("tri_short", W_TRI_SHORT), tune("tri_long", W_TRI_LONG));
        for (src, w, cands) in [
            (Source::Words, tune("w_words", W_WORDS), &lists.words),
            (Source::Trigram, w_tri, &lists.tri),
        ] {
            let mut keys = Vec::with_capacity(cands.len());
            for c in cands {
                let key = c.meta.key();
                keys.push(key.clone());
                by_key.entry(key).or_insert_with(|| c.clone());
            }
            rank_lists.push((src, w, keys));
        }
        let mut sem_metas: HashMap<String, DocMeta> = HashMap::new();
        {
            let mut keys = Vec::with_capacity(sem_hits.len());
            for (m, _) in &sem_hits {
                let key = m.key();
                keys.push(key.clone());
                sem_metas.insert(key, m.clone());
            }
            rank_lists.push((Source::Meaning, w_sem, keys));
        }
        let fused = fusion::rrf(&rank_lists);
        let total_estimate = fused.len();
        // meaning-only hits: find their units in the index
        let missing: Vec<&DocMeta> = fused.iter().filter(|(k, _, _)| !by_key.contains_key(k)).filter_map(|(k, _, _)| sem_metas.get(k)).collect();
        if !missing.is_empty() {
            let found = self.lex.lookup(&missing);
            for (m, c) in missing.iter().zip(found) {
                if let Some(c) = c {
                    by_key.insert(m.key(), c);
                }
            }
        }

        // user boost, recency as tie breaker only
        let user_boost = tune("user_boost", USER_BOOST);
        let (mut tmin, mut tmax) = (i64::MAX, i64::MIN);
        for (k, _, _) in &fused {
            if let Some(c) = by_key.get(k) {
                tmin = tmin.min(c.meta.ts_ms);
                tmax = tmax.max(c.meta.ts_ms);
            }
        }
        let span = (tmax - tmin).max(1) as f32;
        let mut ranked: Vec<(String, f32, Vec<Source>)> = fused
            .into_iter()
            .filter(|(k, _, _)| by_key.contains_key(k))
            .map(|(k, s, src)| {
                let c = &by_key[&k];
                let boost = if c.meta.role == Role::User { user_boost } else { 1.0 };
                let recency = RECENCY_EPS * (c.meta.ts_ms - tmin) as f32 / span;
                (k, s * boost + recency, src)
            })
            .collect();
        ranked.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal));
        // quoted phrases must be in the text, excluded words and phrases must not
        if parsed.needs_check() {
            let check = TextCheck::new(&parsed);
            let want = limit * 6;
            let mut kept = 0usize;
            ranked.retain(|(k, _, _)| {
                if kept >= want {
                    return false;
                }
                let ok = self.lex.text(by_key[k].addr).map_or(false, |t| check.accepts(&t));
                kept += ok as usize;
                ok
            });
        }
        // one hit per message: the best of its chunks
        {
            let mut seen: HashSet<(String, String, u8)> = HashSet::new();
            ranked.retain(|(k, _, _)| {
                let m = &by_key[k].meta;
                seen.insert((m.session_id.clone(), m.message_uuid.clone(), m.role as u8))
            });
        }

        // group by session: sessions by their best hit, each followed by up to 2 more
        let chosen: Vec<(String, f32, Vec<Source>)> = if p.group_by_session.unwrap_or(true) {
            let mut order: Vec<String> = Vec::new();
            let mut groups: HashMap<String, Vec<usize>> = HashMap::new();
            for (i, (k, _, _)) in ranked.iter().enumerate() {
                let sid = by_key[k].meta.session_id.clone();
                let g = groups.entry(sid.clone()).or_default();
                if g.is_empty() {
                    order.push(sid);
                }
                if g.len() < MAX_PER_SESSION {
                    g.push(i);
                }
            }
            order.iter().flat_map(|s| groups[s].iter().map(|i| ranked[*i].clone())).take(limit).collect()
        } else {
            ranked.into_iter().take(limit).collect()
        };

        // materialize
        // quoted phrases are marked only where they occur whole; free words wherever they occur
        let qterms: HashSet<String> = analyze::analyze_words(&parsed.free).into_iter().map(|t| t.term).collect();
        let needles: Vec<snippet::Needle> = if parsed.phrases.is_empty() {
            vec![snippet::Needle::anywhere(&query)]
        } else {
            parsed.phrases.iter().map(|p| snippet::Needle::phrase(p)).collect()
        };
        let mut hits = Vec::with_capacity(chosen.len());
        for (k, score, sources) in chosen {
            let c = &by_key[&k];
            let text = self.lex.text(c.addr).unwrap_or_default();
            let (snip, highlights) = snippet::make(&text, &qterms, &needles);
            let (title, project_name) = dirs.info(&c.meta.session_id, &c.meta.project_id);
            hits.push(Hit {
                meta: c.meta.clone(),
                session_title: title,
                project_name,
                snippet: snip,
                highlights,
                score,
                sources,
            });
        }
        Ok(SearchAnswer { hits, took_ms: t0.elapsed().as_millis() as u64, semantic: sem_state, total_estimate, corrected_query, words_cached })
    }

    fn cached_lex(&self, key: &str) -> Option<Arc<LexLists>> {
        let gen = self.gen.load(Ordering::Relaxed);
        let c = self.lex_cache.lock().unwrap();
        c.iter()
            .find(|(k, g, at, _)| k == key && *g == gen && at.elapsed() < LEX_CACHE_TTL)
            .map(|(_, _, _, l)| l.clone())
    }

    fn remember_lex(&self, key: String, gen: u64, lists: Arc<LexLists>) {
        let mut c = self.lex_cache.lock().unwrap();
        c.retain(|(k, _, _, _)| k != &key);
        c.push_front((key, gen, Instant::now(), lists));
        c.truncate(LEX_CACHE_LEN);
    }

    fn lexical_lists(&self, q: &syntax::Parsed, min_frac: f32, f: &Filter, ex: &HashSet<String>, k: usize) -> LexLists {
        let terms = |t: &str| -> Vec<String> { analyze::analyze_words(t).into_iter().map(|w| w.term).collect() };
        let free = terms(&q.free);
        let must: Vec<String> = q.phrases.iter().flat_map(|p| terms(p)).collect();
        let must_not: Vec<String> = q.not_words.iter().flat_map(|w| terms(w)).collect();
        // trigrams come from the free text; with phrases only, from the phrases
        let gram_src = if q.free.trim().is_empty() { q.phrases.join(" ") } else { q.free.clone() };
        let grams = analyze::trigrams(&gram_src);
        LexLists {
            words: self.lex.words_search(&free, &must, &must_not, min_frac, f, ex, k),
            tri: if grams.is_empty() { Vec::new() } else { self.lex.tri_search(&grams, f, ex, k) },
        }
    }
}

#[derive(Default)]
struct LexLists {
    words: Vec<Cand>,
    tri: Vec<Cand>,
}

/// How many recent word results are kept, and for how long, for "add meaning" on the same query.
const LEX_CACHE_LEN: usize = 64;
const LEX_CACHE_TTL: Duration = Duration::from_secs(300);
/// Fusion weights of the three ranked lists. Meaning and trigram weights slide with the number
/// of pieces in the query (see `search`); chosen on two gold sets that pull opposite ways
/// (paraphrased questions and exact identifiers, docs/SEARCH.md "Fusion weights").
const W_WORDS: f32 = 1.0;
const W_SEM_SHORT: f32 = 0.25;
const W_SEM_LONG: f32 = 10.0;
const W_TRI_SHORT: f32 = 1.0;
const W_TRI_LONG: f32 = 0.0;
const SHORT_PIECES: f32 = 2.0;
const LONG_PIECES: f32 = 5.0;
/// Role boost of fusion: a typed message beats the same score from a reply.
const USER_BOOST: f32 = 1.06;
/// Largest recency contribution; smaller than the gap between neighbouring ranks.
const RECENCY_EPS: f32 = 2.0e-5;
const MAX_PER_SESSION: usize = 3;

/// `current` narrowed by `wanted`: `wanted` when nothing was set, else what both allow.
fn narrow<T: PartialEq + Clone>(current: &[T], wanted: Vec<T>) -> Vec<T> {
    if current.is_empty() {
        wanted
    } else {
        wanted.into_iter().filter(|w| current.contains(w)).collect()
    }
}

/// Checks a unit's text against quoted phrases and exclusions, on folded text (case, `ё`,
/// whitespace runs) so a phrase matches however it was wrapped or capitalised.
struct TextCheck {
    phrases: Vec<String>,
    not_phrases: Vec<String>,
    not_terms: HashSet<String>,
}

impl TextCheck {
    fn new(p: &syntax::Parsed) -> Self {
        let fold = |s: &str| -> String { snippet::fold_query(s).into_iter().collect() };
        TextCheck {
            phrases: p.phrases.iter().map(|x| fold(x)).filter(|x| !x.is_empty()).collect(),
            not_phrases: p.not_phrases.iter().map(|x| fold(x)).filter(|x| !x.is_empty()).collect(),
            not_terms: p.not_words.iter().flat_map(|w| analyze::analyze_words(w)).map(|t| t.term).collect(),
        }
    }

    fn accepts(&self, text: &str) -> bool {
        let folded: String = snippet::fold_query(text).into_iter().collect();
        self.phrases.iter().all(|p| contains_words(&folded, p))
            && !self.not_phrases.iter().any(|p| contains_words(&folded, p))
            && (self.not_terms.is_empty() || !analyze::analyze_words(text).iter().any(|t| self.not_terms.contains(&t.term)))
    }
}

/// `needle` occurs in `hay` as whole words: a phrase "мне плохо" is not found inside
/// "мне плохой", the way search engines read quotes.
fn contains_words(hay: &str, needle: &str) -> bool {
    let word = |c: Option<char>| c.map_or(false, char::is_alphanumeric);
    let (first, last) = (needle.chars().next(), needle.chars().last());
    hay.match_indices(needle).any(|(i, m)| {
        (!word(first) || !word(hay[..i].chars().last())) && (!word(last) || !word(hay[i + m.len()..].chars().next()))
    })
}

fn empty_answer(t0: Instant, sem: SemanticState) -> SearchAnswer {
    SearchAnswer { hits: Vec::new(), took_ms: t0.elapsed().as_millis() as u64, semantic: sem, total_estimate: 0, corrected_query: None, words_cached: false }
}

/// Opens the index of `state_dir` for reading only (no daemon needed): the CLI fallback.
pub fn open_readonly(state_dir: &Path) -> Result<Arc<SearchService>> {
    SearchService::open(&state_dir.join("index"), false)
}

#[cfg(test)]
mod tests {
    use super::contains_words;

    #[test]
    fn phrase_is_whole_words() {
        assert!(contains_words("ну мне плохо.", "мне плохо"));
        assert!(!contains_words("ну мне плохой день", "мне плохо"));
        assert!(!contains_words("взамне плохо", "мне плохо"));
        assert!(contains_words("path a.b/c here", "a.b/c"));
    }
}
