use crate::claude_proc::{
    parse_init_response, probe_claude_metadata, probe_control, ClaudeProcess, SpawnOptions,
};
use crate::indexer::{encode_project_id, parse_jsonl_record, task_notification_message};
use crate::protocol::{
    ActiveSessionState, DaemonEvent, DaemonInfo, ImageAttachment, PendingPermission,
    RemoteControlInfo, SessionRuntimeStatus, StreamingBlockSnapshot,
};
use crate::registry::{self, Holder};
use anyhow::{anyhow, Result};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::io::AsyncBufReadExt;
use tokio::sync::{broadcast, mpsc, Mutex, RwLock};

pub enum WorkerCommand {
    SendUser {
        session_id: String,
        text: String,
        images: Vec<ImageAttachment>,
        priority: Option<String>,
        message_uuid: Option<String>,
    },
    /// End the process only if it is still idle when the worker gets to this (the idle reaper).
    ReapIfIdle,
    Control {
        request_id: String,
        subtype: String,
        body: Value,
        reply: tokio::sync::oneshot::Sender<Value>,
    },
    Interrupt,
    SetModel(String),
    SetPermissionMode(String),
    RespondPermission {
        request_id: String,
        tool_use_id: String,
        behavior: String,
        updated_input: Option<Value>,
        updated_permissions: Option<Value>,
        message: Option<String>,
    },
    Shutdown,
}

struct WorkerState {
    session_id: String,
    project_id: String,
    cwd: String,
    status: SessionRuntimeStatus,
    pid: Option<u32>,
    model: Option<String>,
    permission_mode: Option<String>,
    /// Effort and fast mode the process runs with (spawn flags, then what a send brought it to).
    effort: Option<String>,
    fast_mode: Option<bool>,
    last_activity: Instant,
    cmd_tx: mpsc::UnboundedSender<WorkerCommand>,
    pending_permissions: HashMap<String, PendingPermission>,
    streaming_blocks: Vec<StreamingBlockSnapshot>,
    /// Background tasks (shells, subagents, monitors) the CLI reported started and not yet ended.
    /// A worker with live tasks is not hibernated: ending the process would kill them
    /// (Claude.app keeps such a session's CLI running too).
    running_tasks: std::collections::HashSet<String>,
    /// Remote Control of this process (None until it is asked for).
    rc: Option<RemoteControlInfo>,
    /// Another app took the session; the process is on its way out.
    yielding: bool,
    /// Tokens in the conversation's context after its last main-thread answer (input, cache
    /// read and cache write of that request); the boundary of a compaction resets it.
    context_tokens: u64,
    /// The first message of a session this process started new: titled once its first turn ends.
    opening: Option<String>,
    /// Told to shut down (hibernate, quit): a send waits until it is gone and starts a new process,
    /// instead of writing to one that is about to exit (the message was lost).
    closing: bool,
}

/// A message sent from Clust while another app was in the middle of a turn on that session: it
/// goes out (taking the session over) as soon as that app's process is idle or gone.
#[derive(Clone)]
struct QueuedSend {
    cwd: String,
    text: String,
    images: Vec<ImageAttachment>,
    model: Option<String>,
    effort: Option<String>,
    permission_mode: Option<String>,
    message_uuid: Option<String>,
    fast_mode: Option<bool>,
}

/// How long a process with Remote Control stays up between turns: Claude.app's warm lifecycle
/// (`[WarmLifecycle] Starting idle timeout ... 1800s`), so the phone can reach the session.
const RC_IDLE: Duration = Duration::from_secs(1800);

/// Idle compaction (Claude Code's `idleCompaction`, on unless settings say false): while a long
/// conversation sits idle, the CLI compacts it on its own, just before the prompt cache expires,
/// or applies a summary it wrote in the background when the person comes back ("Compacted using
/// a summary written while you were away"). Both happen inside the live process, so a worker
/// that holds a long conversation stays up past the usual idle timeout and the warm cap for as
/// long as the longest prompt cache lasts (one hour) plus a margin; once it compacted, its
/// context is small again and the usual rules apply.
///
/// Why (2026-12-05): Claude.app keeps every open session's CLI running, so its sessions got this;
/// Clust ended idle workers after 120 s, before the CLI could, so a long session came back
/// uncompacted and paid for its whole context again on a cold cache. Below this size a resume
/// is cheap and the process is not worth its memory (150-300 MB).
const IDLE_COMPACT_MIN_TOKENS: u64 = 100_000;
const IDLE_COMPACT_WINDOW: Duration = Duration::from_secs(65 * 60);

/// Settings of a session changed from outside its tab (another session's set_session_* tools),
/// kept in `session-settings.json` next to the daemon socket (`~/.claude-native` for the owner) so the session's next process starts with
/// them even when nothing in the app sends them.
#[derive(Debug, Clone, Default, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct SessionSettings {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub permission_mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fast_mode: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_style: Option<String>,
    /// Folders granted beyond the working directory (ccd_directory request_directory): passed as
    /// `--add-dir` on every spawn and applied live as `permissions.additionalDirectories`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub add_dirs: Option<Vec<String>>,
    /// When a value last changed (ms): against Claude.app's own record of the session, the newer
    /// one is what the session was last set to.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_ms: Option<i64>,
}

/// New sessions start under a temporary `tab-...` key until the CLI reports its id; callers that
/// only got the key (a session started by another session's tool) look the real id up here.
static BOUND: std::sync::Mutex<Vec<(String, String)>> = std::sync::Mutex::new(Vec::new());

fn remember_bound(key: &str, sid: &str) {
    if let Ok(mut b) = BOUND.lock() {
        b.push((key.to_string(), sid.to_string()));
        let n = b.len();
        if n > 200 {
            b.drain(..n - 200);
        }
    }
}

/// One send at a time per session key: the check for a warm worker and the insert of a new one
/// happen under it, so two sends to an idle session (a side note and a user message, two
/// children's notes) never start two CLI processes on one transcript.
fn send_gate(key: &str) -> Arc<Mutex<()>> {
    static GATES: std::sync::OnceLock<std::sync::Mutex<HashMap<String, Arc<Mutex<()>>>>> = std::sync::OnceLock::new();
    let mut m = GATES.get_or_init(|| std::sync::Mutex::new(HashMap::new())).lock().unwrap();
    if m.len() > 2000 {
        m.retain(|_, g| Arc::strong_count(g) > 1);
    }
    m.entry(key.to_string()).or_insert_with(|| Arc::new(Mutex::new(()))).clone()
}

/// The permission mode and model a session last ran with, from the end of its transcript.
///
/// Why: a session resumed by automation (a side-session note, a CI event, another session's
/// message) used to start with no mode or model, so the CLI took the user's defaults (here
/// `defaultMode: dontAsk` and the default model): a Manual Haiku session came back as a don't-ask
/// session on another model, while its tab still showed Manual and Haiku.
pub(crate) fn last_session_state(cwd: &str, sid: &str) -> (Option<String>, Option<String>) {
    use std::io::{Read, Seek, SeekFrom};
    let base = std::env::var_os("CLAUDE_CONFIG_DIR").map(PathBuf::from).unwrap_or_else(|| dirs::home_dir().unwrap_or_default().join(".claude"));
    let path = base.join("projects").join(crate::indexer::encode_project_id(cwd)).join(format!("{}.jsonl", sid));
    let Ok(mut f) = std::fs::File::open(&path) else { return (None, None) };
    let len = f.metadata().map(|m| m.len()).unwrap_or(0);
    let _ = f.seek(SeekFrom::Start(len.saturating_sub(512 * 1024)));
    let mut buf = String::new();
    let mut bytes = vec![];
    if f.read_to_end(&mut bytes).is_err() {
        return (None, None);
    }
    buf.push_str(&String::from_utf8_lossy(&bytes));
    let (mut mode, mut model) = (None, None);
    for line in buf.lines().rev() {
        if mode.is_some() && model.is_some() {
            break;
        }
        let Ok(v) = serde_json::from_str::<Value>(line) else { continue };
        if mode.is_none() {
            mode = v["permissionMode"].as_str().map(String::from);
        }
        if model.is_none() && v["type"] == "assistant" {
            model = v["message"]["model"].as_str().filter(|m| !m.starts_with('<')).map(String::from);
        }
    }
    (mode, model)
}

/// The folder a session is waiting to move to (change_directory); one move per session, the
/// latest request wins.
static PENDING_MOVES: std::sync::Mutex<Vec<(String, String)>> = std::sync::Mutex::new(Vec::new());

pub fn bound_session(key: &str) -> Option<String> {
    BOUND.lock().ok()?.iter().rev().find(|(k, _)| k == key).map(|(_, s)| s.clone())
}

fn settings_path() -> PathBuf {
    crate::sidebar::private_dir().join("session-settings.json")
}

/// Every session's stored settings, for the session list.
pub fn all_stored_settings() -> HashMap<String, SessionSettings> {
    crate::json_store::read(&settings_path())
        .into_iter()
        .filter_map(|(k, v)| serde_json::from_value(v).ok().map(|st| (k, st)))
        .collect()
}

pub fn stored_settings(session_id: &str) -> SessionSettings {
    crate::json_store::read(&settings_path())
        .get(session_id)
        .and_then(|v| serde_json::from_value(v.clone()).ok())
        .unwrap_or_default()
}

/// Merges `add` into the session's stored settings. Through json_store (2026-12-06 audit): the
/// old read-modify-write took an unreadable file for an empty one and saved that, erasing every
/// session's stored model, mode and granted folders; and each `clauded mcp` process held only its
/// own in-process lock.
fn store_settings(session_id: &str, add: &SessionSettings) -> SessionSettings {
    let res = crate::json_store::update(&settings_path(), |all| {
        let mut e: SessionSettings = all.get(session_id).and_then(|v| serde_json::from_value(v.clone()).ok()).unwrap_or_default();
        if add.model.is_some() { e.model = add.model.clone(); }
        if add.effort.is_some() { e.effort = add.effort.clone(); }
        if add.permission_mode.is_some() { e.permission_mode = add.permission_mode.clone(); }
        if add.fast_mode.is_some() { e.fast_mode = add.fast_mode; }
        if add.output_style.is_some() { e.output_style = add.output_style.clone(); }
        if let Some(d) = &add.add_dirs {
            let mut v = e.add_dirs.clone().unwrap_or_default();
            for x in d {
                if !v.contains(x) { v.push(x.clone()); }
            }
            e.add_dirs = Some(v);
        }
        let before: Option<SessionSettings> = all.get(session_id).and_then(|v| serde_json::from_value(v.clone()).ok());
        let mut cmp = e.clone();
        cmp.updated_ms = before.as_ref().and_then(|b| b.updated_ms);
        if before.as_ref() == Some(&cmp) {
            return Ok(e);
        }
        e.updated_ms = Some(chrono::Utc::now().timestamp_millis());
        all.insert(session_id.to_string(), serde_json::to_value(&e)?);
        Ok(e)
    });
    match res {
        Ok(e) => e,
        Err(err) => {
            tracing::warn!(error = %err, "session settings not stored");
            stored_settings(session_id)
        }
    }
}

pub struct SessionManager {
    claude_bin: PathBuf,
    idle_timeout: Duration,
    max_warm_workers: usize,
    workers: Arc<Mutex<HashMap<String, WorkerState>>>,
    info: Arc<RwLock<DaemonInfo>>,
    event_tx: broadcast::Sender<DaemonEvent>,
    queued: Arc<Mutex<HashMap<String, Vec<QueuedSend>>>>,
    holders: Arc<Mutex<HashMap<String, Holder>>>,
    /// Sessions on screen in the app (set_visible_sessions) and when it last said so. Their
    /// processes are never reaped, as Claude.app's WarmLifecycle never ends a visible tab's.
    visible: std::sync::Mutex<(std::collections::HashSet<String>, Instant)>,
    /// How processes return thinking, as the app's transcript view wants it (`--thinking-display`).
    thinking_display: std::sync::Mutex<Option<String>>,
}

/// How long the app's last report of what is on screen holds: it repeats it every two minutes,
/// so a report this old means the app is gone (crashed) and its tabs are reaped as hidden.
const VISIBLE_REPORT_TTL: Duration = Duration::from_secs(10 * 60);

impl SessionManager {
    fn meta_cache_path() -> PathBuf {
        dirs::home_dir()
            .unwrap_or_else(|| PathBuf::from("/tmp"))
            .join(".claude-native")
            .join("meta-cache.json")
    }

    pub fn new(claude_bin: PathBuf, idle_timeout_secs: u64, max_warm_workers: usize) -> Arc<Self> {
        let (event_tx, _) = broadcast::channel(1024);
        let mut info = std::fs::read_to_string(Self::meta_cache_path())
            .ok()
            .and_then(|s| serde_json::from_str::<DaemonInfo>(&s).ok())
            .unwrap_or_default();
        info.daemon_version = env!("CARGO_PKG_VERSION").to_string();
        info.claude_bin = claude_bin.to_string_lossy().to_string();
        info.daemon_pid = std::process::id();
        info.idle_timeout_secs = idle_timeout_secs;
        info.max_warm_workers = max_warm_workers;
        info.active_workers = 0;

        let mgr = Arc::new(Self {
            claude_bin: claude_bin.clone(),
            idle_timeout: Duration::from_secs(idle_timeout_secs),
            max_warm_workers,
            visible: std::sync::Mutex::new((Default::default(), Instant::now())),
            thinking_display: std::sync::Mutex::new(None),
            workers: Arc::new(Mutex::new(HashMap::new())),
            info: Arc::new(RwLock::new(info)),
            event_tx,
            queued: Arc::new(Mutex::new(HashMap::new())),
            holders: Arc::new(Mutex::new(HashMap::new())),
        });

        // Background metadata probe so UI gets models/skills immediately without keeping a worker alive
        let mgr_probe = mgr.clone();
        tokio::spawn(async move {
            match probe_claude_metadata(claude_bin).await {
                Ok(res) => {
                    let updated = {
                        let mut guard = mgr_probe.info.write().await;
                        guard.claude_version = res.claude_version;
                        guard.account_email = res.account_email;
                        guard.subscription_type = res.subscription_type;
                        guard.models = res.models;
                        guard.commands = res.commands;
                        guard.clone()
                    };
                    if let Ok(json_str) = serde_json::to_string(&updated) {
                        let p = Self::meta_cache_path();
                        if let Some(parent) = p.parent() {
                            let _ = std::fs::create_dir_all(parent);
                        }
                        let _ = std::fs::write(p, json_str);
                    }
                    tracing::info!(
                        version = ?updated.claude_version,
                        models = updated.models.len(),
                        commands = updated.commands.len(),
                        "Probed Claude Code metadata"
                    );
                    let _ = mgr_probe
                        .event_tx
                        .send(DaemonEvent::MetadataUpdated { info: updated });
                }
                Err(e) => {
                    tracing::warn!("Metadata probe failed (will populate on first turn): {}", e);
                }
            }
        });

        // Background idle hibernation reaper
        let mgr_reaper = mgr.clone();
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(15));
            loop {
                interval.tick().await;
                mgr_reaper.reap_idle_workers().await;
            }
        });

        // Who else holds which session: once a second, the registry the CLI keeps.
        let mgr_watch = mgr.clone();
        tokio::spawn(async move {
            let mut tail = registry::TailState::default();
            let mut interval = tokio::time::interval(Duration::from_millis(1000));
            loop {
                interval.tick().await;
                mgr_watch.watch_holders(&mut tail).await;
            }
        });

        mgr
    }

    pub fn subscribe(&self) -> broadcast::Receiver<DaemonEvent> {
        self.event_tx.subscribe()
    }

    pub fn emit_event(&self, event: DaemonEvent) {
        let _ = self.event_tx.send(event);
    }

    #[cfg(test)]
    pub fn new_for_test(claude_bin: PathBuf) -> Arc<Self> {
        let (event_tx, _) = broadcast::channel(64);
        Arc::new(Self {
            claude_bin,
            idle_timeout: Duration::from_secs(120),
            max_warm_workers: 2,
            visible: std::sync::Mutex::new((Default::default(), Instant::now())),
            thinking_display: std::sync::Mutex::new(None),
            workers: Arc::new(Mutex::new(HashMap::new())),
            info: Arc::new(RwLock::new(DaemonInfo::default())),
            event_tx,
            queued: Arc::new(Mutex::new(HashMap::new())),
            holders: Arc::new(Mutex::new(HashMap::new())),
        })
    }

    pub async fn get_info(&self) -> DaemonInfo {
        let active_workers = self.workers.lock().await.len();
        let mut info = self.info.read().await.clone();
        info.active_workers = active_workers;
        info
    }

    pub async fn status_map(&self) -> HashMap<String, (SessionRuntimeStatus, bool)> {
        let guard = self.workers.lock().await;
        guard
            .iter()
            .map(|(k, w)| (k.clone(), (w.status.clone(), !w.pending_permissions.is_empty())))
            .collect()
    }

    pub async fn list_active_sessions(&self) -> Vec<ActiveSessionState> {
        let visible = self.visible_now();
        let guard = self.workers.lock().await;
        guard
            .values()
            .map(|w| ActiveSessionState {
                session_id: w.session_id.clone(),
                project_id: w.project_id.clone(),
                cwd: w.cwd.clone(),
                status: w.status.clone(),
                pid: w.pid,
                model: w.model.clone(),
                permission_mode: w.permission_mode.clone(),
                pending_permissions: w.pending_permissions.values().cloned().collect(),
                streaming_blocks: w.streaming_blocks.clone(),
                remote_control: w.rc.clone(),
                background_tasks: w.running_tasks.len(),
                on_screen: visible.contains(&w.session_id),
            })
            .collect()
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn send_message(
        self: &Arc<Self>,
        session_id: Option<String>,
        client_tab_id: Option<String>,
        fork_session: bool,
        cwd: String,
        text: String,
        images: Vec<ImageAttachment>,
        model: Option<String>,
        effort: Option<String>,
        permission_mode: Option<String>,
        priority: Option<String>,
        message_uuid: Option<String>,
        fast_mode: Option<bool>,
        if_free: bool,
    ) -> Result<String> {
        // A process told to shut down is still in the map until it has exited (up to a few
        // seconds: SIGINT, transcript flush). A message for it waits and goes to a new one.
        if let Some(sid) = session_id.as_deref() {
            for _ in 0..160 {
                if !self.workers.lock().await.get(sid).is_some_and(|w| w.closing) {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        }
        // What another session set for this one fills what the caller left out (the app always
        // sends its tab's values, which the SessionSettings event already brought up to date).
        let (model, effort, permission_mode, fast_mode) = match session_id.as_deref() {
            Some(sid) if !sid.starts_with("tab-") => {
                let st = stored_settings(sid);
                let (model, permission_mode) = (model.or(st.model), permission_mode.or(st.permission_mode));
                // Still unknown (an automated send): what the session itself last ran with.
                let (model, permission_mode) = if (model.is_none() || permission_mode.is_none()) && !fork_session {
                    let (m, md) = last_session_state(&cwd, sid);
                    (model.or(md), permission_mode.or(m))
                } else {
                    (model, permission_mode)
                };
                (model, effort.or(st.effort), permission_mode, fast_mode.or(st.fast_mode))
            }
            _ => (model, effort, permission_mode, fast_mode),
        };
        // What the person sent with is what the session is set to now: kept, so a reopened tab and
        // the next process start from it (effort and fast mode were known only to the open tab, and
        // a restart brought back High and fast off). Automated sends change nothing.
        if let Some(sid) = session_id.as_deref().filter(|s| !s.starts_with("tab-") && !if_free && !fork_session) {
            store_settings(sid, &SessionSettings {
                model: model.clone(),
                effort: effort.clone(),
                permission_mode: permission_mode.clone(),
                fast_mode,
                ..Default::default()
            });
        }
        let key = if fork_session {
            client_tab_id
                .clone()
                .unwrap_or_else(|| format!("tab-{}", uuid::Uuid::new_v4()))
        } else {
            session_id
                .clone()
                .or_else(|| client_tab_id.clone())
                .unwrap_or_else(|| format!("tab-{}", uuid::Uuid::new_v4()))
        };

        // A message from the person (not an automated send) ends a run of side-session wake-ups.
        if !if_free {
            crate::side_notes::user_spoke(&key);
        }
        let gate = (!fork_session).then(|| send_gate(&key));
        let _sending = match &gate {
            Some(g) => Some(g.lock().await),
            None => None,
        };

        // Reuse existing warm worker if present (never reuse if forking)
        if !fork_session {
            let mut guard = self.workers.lock().await;
            // A process that is yielding to another app takes nothing new: the send below takes
            // the session back from that app.
            if let Some(w) = guard.get_mut(&key).filter(|w| !w.yielding) {
                // The person sends with the mode their tab shows: a process that runs another
                // (resumed by automation, or changed elsewhere) is brought to it first.
                if let Some(m) = permission_mode.as_ref().filter(|m| !if_free && w.permission_mode.as_ref() != Some(*m)) {
                    let _ = w.cmd_tx.send(WorkerCommand::SetPermissionMode(m.clone()));
                    w.permission_mode = Some(m.clone());
                }
                // Effort and fast mode the same way (the tab changes them on the live process, but a
                // tab reopened after an app restart, or another app, may have left it elsewhere).
                let mut flags = serde_json::Map::new();
                if let Some(e) = effort.as_ref().filter(|e| !if_free && !e.is_empty() && w.effort.as_ref() != Some(*e)) {
                    flags.insert("effortLevel".into(), json!(e));
                    w.effort = Some(e.clone());
                }
                if let Some(f) = fast_mode.filter(|f| !if_free && w.fast_mode != Some(*f)) {
                    flags.insert("fastMode".into(), json!(f));
                    w.fast_mode = Some(f);
                }
                if !flags.is_empty() {
                    let (reply, _) = tokio::sync::oneshot::channel();
                    let _ = w.cmd_tx.send(WorkerCommand::Control {
                        request_id: format!("ctl-{}", uuid::Uuid::new_v4()),
                        subtype: "apply_flag_settings".into(),
                        body: json!({"settings": Value::Object(flags)}),
                        reply,
                    });
                }
                w.status = SessionRuntimeStatus::Running;
                w.last_activity = Instant::now();
                w.streaming_blocks.clear();
                let real_sid = w.session_id.clone();
                let tx = w.cmd_tx.clone();
                let pid = w.pid;
                let w_model = w.model.clone();
                let w_pm = w.permission_mode.clone();
                drop(guard);

                if tx
                    .send(WorkerCommand::SendUser {
                        session_id: if real_sid.starts_with("tab-") {
                            String::new()
                        } else {
                            real_sid.clone()
                        },
                        text: text.clone(),
                        images: images.clone(),
                        priority: priority.clone(),
                        message_uuid: message_uuid.clone(),
                    })
                    .is_ok()
                {
                    let _ = self.event_tx.send(DaemonEvent::SessionStatus {
                        session_id: real_sid.clone(),
                        status: SessionRuntimeStatus::Running,
                        pid,
                        model: w_model,
                        permission_mode: w_pm,
                    });
                    return Ok(real_sid);
                }
                self.workers.lock().await.remove(&key);
            }
        }

        // One writer per session: another app's process on it is either waited for (busy), ended
        // cleanly (idle, the person sent from here) or left alone (automated sends).
        let mut reattach = None;
        if let Some(sid) = session_id.as_deref().filter(|s| !fork_session && !s.starts_with("tab-")) {
            if let Some(h) = registry::holder_of(sid) {
                let who = registry::label(&h.app);
                if if_free {
                    return Err(anyhow!("held elsewhere: {} has this session open", who));
                }
                if registry::working(&h) {
                    let n = {
                        let mut q = self.queued.lock().await;
                        let list = q.entry(sid.to_string()).or_default();
                        list.push(QueuedSend {
                            cwd: cwd.clone(),
                            text,
                            images,
                            model,
                            effort,
                            permission_mode,
                            message_uuid,
                            fast_mode,
                        });
                        list.len()
                    };
                    tracing::info!(session = %sid, holder = h.pid, "{} is mid-turn; the message waits for it", who);
                    let _ = self.event_tx.send(DaemonEvent::SessionHolder { session_id: sid.to_string(), holder: Some(h), queued: n });
                    return Ok(sid.to_string());
                }
                reattach = h.bridge_session_id.clone();
                self.release(&h, false).await?;
            }
        }
        self.spawn_worker(
            key,
            session_id,
            client_tab_id,
            fork_session,
            cwd,
            model,
            effort,
            permission_mode,
            fast_mode,
            Some((text, images, message_uuid)),
            reattach,
        )
        .await
    }

    /// Ends another app's process on a session so clauded can be its only writer.
    async fn release(&self, h: &Holder, force: bool) -> Result<()> {
        let who = registry::label(&h.app);
        tracing::info!(session = %h.session_id, pid = h.pid, force, "taking the session over from {}", who);
        let mut gone = registry::stop_holder(h, Duration::from_secs(if force { 6 } else { 10 })).await;
        if !gone && force {
            // SAFETY: plain signal to the pid that holds the session.
            unsafe { libc::kill(h.pid as i32, libc::SIGTERM) };
            for _ in 0..60 {
                if !registry::alive(h.pid) {
                    gone = true;
                    break;
                }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        }
        if !gone {
            return Err(anyhow!("{} did not let go of the session", who));
        }
        self.holders.lock().await.remove(&h.session_id);
        let _ = self.event_tx.send(DaemonEvent::SessionHolder { session_id: h.session_id.clone(), holder: None, queued: 0 });
        Ok(())
    }

    /// Takes a session from the app holding it (or wakes it) and keeps it live here without a
    /// message, so Remote Control and the next send reach this process.
    #[allow(clippy::too_many_arguments)]
    pub async fn take_over(
        self: &Arc<Self>,
        session_id: String,
        cwd: String,
        model: Option<String>,
        effort: Option<String>,
        permission_mode: Option<String>,
        fast_mode: Option<bool>,
        force: bool,
    ) -> Result<String> {
        if self.workers.lock().await.contains_key(&session_id) {
            return Ok(session_id);
        }
        let mut reattach = None;
        if let Some(h) = registry::holder_of(&session_id) {
            if registry::working(&h) && !force {
                return Err(anyhow!("busy: {} is in the middle of a turn or background work", registry::label(&h.app)));
            }
            reattach = h.bridge_session_id.clone();
            self.release(&h, force).await?;
        }
        let sid = self
            .spawn_worker(session_id.clone(), Some(session_id), None, false, cwd, model, effort, permission_mode, fast_mode, None, reattach)
            .await?;
        self.flush_queued(&sid).await;
        Ok(sid)
    }

    /// Messages that waited for another app's turn go out now (the first takes the session over).
    async fn flush_queued(self: &Arc<Self>, sid: &str) {
        let list = self.queued.lock().await.remove(sid).unwrap_or_default();
        for q in list {
            if let Err(e) = self
                .send_message(Some(sid.to_string()), None, false, q.cwd, q.text, q.images, q.model, q.effort, q.permission_mode, Some("next".into()), q.message_uuid, q.fast_mode, false)
                .await
            {
                let _ = self.event_tx.send(DaemonEvent::SessionError { session_id: sid.to_string(), message: format!("Could not send the waiting message: {}", e) });
            }
        }
    }

    pub async fn list_holders(&self) -> Value {
        let q = self.queued.lock().await;
        let rows: Vec<Value> = registry::snapshot()
            .into_values()
            .map(|h| {
                let n = q.get(&h.session_id).map_or(0, |l| l.len());
                json!({"session_id": h.session_id, "holder": h, "queued": n})
            })
            .collect();
        json!({ "holders": rows })
    }

    /// Once a second: tell the app who holds what, yield our process when another app opens the
    /// same session, send waiting messages when that app is done, and report transcript growth of
    /// sessions other apps write.
    async fn watch_holders(self: &Arc<Self>, tail: &mut registry::TailState) {
        let snap = tokio::task::spawn_blocking(registry::snapshot).await.unwrap_or_default();
        registry::remember_bridges(
            &snap.values().filter_map(|h| h.bridge_session_id.clone().map(|b| (h.session_id.clone(), b))).collect::<Vec<_>>(),
        );

        let changed: Vec<(String, Option<Holder>)> = {
            let mut last = self.holders.lock().await;
            let mut out = Vec::new();
            for (sid, h) in &snap {
                if last.get(sid) != Some(h) {
                    out.push((sid.clone(), Some(h.clone())));
                }
            }
            for sid in last.keys() {
                if !snap.contains_key(sid) {
                    out.push((sid.clone(), None));
                }
            }
            *last = snap.clone();
            out
        };
        if !changed.is_empty() {
            let q = self.queued.lock().await;
            for (sid, h) in changed {
                let n = q.get(&sid).map_or(0, |l| l.len());
                let _ = self.event_tx.send(DaemonEvent::SessionHolder { session_id: sid, holder: h, queued: n });
            }
        }

        // Another app opened a session we run: it wins (the person is there now). Ending our
        // process with SIGINT leaves the transcript whole; a turn of ours in flight stops.
        let yield_now: Vec<(String, mpsc::UnboundedSender<WorkerCommand>)> = {
            let mut guard = self.workers.lock().await;
            guard
                .iter_mut()
                // Another app merely opening the session (Claude.app starts a process for it) does
                // not cut a turn of ours short: we let go once that app starts a turn of its own or
                // ours is over, whichever comes first.
                // Background work of ours (shells, subagents, monitors) is never killed to yield:
                // the process stays until it is done.
                .filter(|(k, w)| {
                    !w.yielding
                        && w.running_tasks.is_empty()
                        && snap.get(k.as_str()).is_some_and(|h| {
                            h.busy || !matches!(w.status, SessionRuntimeStatus::Running | SessionRuntimeStatus::WaitingPermission | SessionRuntimeStatus::Starting)
                        })
                })
                .map(|(k, w)| {
                    w.yielding = true;
                    (k.clone(), w.cmd_tx.clone())
                })
                .collect()
        };
        for (sid, tx) in yield_now {
            let who = registry::label(&snap[&sid].app);
            tracing::info!(session = %sid, "{} opened this session; clauded lets go of it", who);
            let _ = tx.send(WorkerCommand::Shutdown);
        }

        let ready: Vec<String> = {
            let q = self.queued.lock().await;
            q.keys().filter(|sid| snap.get(*sid).map_or(true, |h| !registry::working(h))).cloned().collect()
        };
        for sid in ready {
            let mgr = self.clone();
            tokio::spawn(async move { mgr.flush_queued(&sid).await });
        }

        let held: std::collections::HashSet<String> = snap.keys().cloned().collect();
        for sid in tail.grown(&held) {
            let _ = self.event_tx.send(DaemonEvent::TranscriptChanged { session_id: sid });
        }
    }

    /// Starts a CLI process for a session (resumed, forked or new); with `first` it starts a turn.
    #[allow(clippy::too_many_arguments)]
    async fn spawn_worker(
        self: &Arc<Self>,
        key: String,
        session_id: Option<String>,
        client_tab_id: Option<String>,
        fork_session: bool,
        cwd: String,
        model: Option<String>,
        effort: Option<String>,
        permission_mode: Option<String>,
        fast_mode: Option<bool>,
        first: Option<(String, Vec<ImageAttachment>, Option<String>)>,
        reattach: Option<String>,
    ) -> Result<String> {
        let opts = SpawnOptions {
            claude_bin: crate::claude_proc::current_bin(&self.claude_bin),
            cwd: cwd.clone(),
            resume_session_id: session_id.clone(),
            fork_session,
            model: model.clone(),
            effort: effort.clone(),
            permission_mode: permission_mode.clone(),
            fast_mode,
            output_style: session_id.as_deref().and_then(|s| stored_settings(s).output_style),
            thinking_display: self.thinking_display.lock().unwrap().clone(),
            no_session_persistence: false,
            link_key: if fork_session { client_tab_id.clone().or(Some(key.clone())) } else { session_id.clone().or(client_tab_id.clone()).or(Some(key.clone())) },
        };

        let mut proc = ClaudeProcess::spawn(&opts)?;
        let pid = proc.pid;
        let project_id = encode_project_id(&cwd);

        // Kick off initialize + first user prompt right away
        let init_req_id = proc.send_initialize().await?;
        let prompt_sid = session_id.clone().unwrap_or_default();
        let status = if first.is_some() { SessionRuntimeStatus::Running } else { SessionRuntimeStatus::Idle };
        if let Some((text, images, message_uuid)) = &first {
            proc.send_user_message(&prompt_sid, text, images, None, message_uuid.as_deref()).await?;
        }
        // Remote Control, as Claude.app turns it on for each session it starts: the same claude.ai
        // session as before (whoever ran it last), kept when this process ends so the next one
        // (Claude.app's or ours) reattaches it and the phone stays in one conversation.
        let rc_sid = session_id.as_deref().filter(|_| !fork_session);
        let mut rc = None;
        // Test daemons (t.sh copies) never open Remote Control sessions on the owner's account.
        if !crate::sandbox::on() && registry::rc_enabled(rc_sid) {
            let mut body = json!({ "enabled": true, "keep_session_on_exit": true });
            if let Some(b) = reattach.or_else(|| rc_sid.and_then(registry::bridge_for)) {
                body["reattach_session_id"] = json!(b);
            }
            if proc.send_control(&format!("rc-on-{}", uuid::Uuid::new_v4()), "remote_control", &body).await.is_ok() {
                rc = Some(RemoteControlInfo { state: "connecting".into(), ..Default::default() });
            }
        }

        let (cmd_tx, mut cmd_rx) = mpsc::unbounded_channel::<WorkerCommand>();
        {
            let mut guard = self.workers.lock().await;
            guard.insert(
                key.clone(),
                WorkerState {
                    session_id: key.clone(),
                    project_id: project_id.clone(),
                    cwd: cwd.clone(),
                    status: status.clone(),
                    pid,
                    model: model.clone(),
                    permission_mode: permission_mode.clone(),
                    effort: effort.clone(),
                    fast_mode,
                    last_activity: Instant::now(),
                    cmd_tx,
                    pending_permissions: HashMap::new(),
                    streaming_blocks: Vec::new(),
                    running_tasks: std::collections::HashSet::new(),
                    rc,
                    yielding: false,
                context_tokens: 0,
                    closing: false,
                    opening: if session_id.is_none() && !fork_session { first.as_ref().map(|f| f.0.clone()).filter(|s| !s.trim().is_empty()) } else { None },
                },
            );
        }

        let _ = self.event_tx.send(DaemonEvent::SessionStatus {
            session_id: key.clone(),
            status,
            pid,
            model,
            permission_mode,
        });

        let mgr = self.clone();
        let initial_key = key.clone();
        let tab_bind_id = if session_id.is_none() || fork_session {
            client_tab_id.or_else(|| Some(initial_key.clone()))
        } else {
            None
        };

        tokio::spawn(async move {
            mgr.run_worker_loop(
                initial_key,
                tab_bind_id,
                project_id,
                cwd,
                init_req_id,
                proc,
                &mut cmd_rx,
            )
            .await;
        });

        Ok(key)
    }

    #[allow(clippy::too_many_arguments)]
    async fn run_worker_loop(
        self: Arc<Self>,
        mut current_key: String,
        mut pending_bind_tab_id: Option<String>,
        project_id: String,
        cwd: String,
        init_req_id: String,
        mut proc: ClaudeProcess,
        cmd_rx: &mut mpsc::UnboundedReceiver<WorkerCommand>,
    ) {
        let my_pid = proc.pid;
        // Bytes of the line being read. read_until keeps what it read when another branch of the
        // select wins (a command arrives mid-line) and continues on the next call, so the buffer
        // is emptied only once a whole line is taken. The old loop cleared it at the top of every
        // pass and dropped the head of a long line whenever a command came in while it was read:
        // a lost `result` left the tab running forever.
        let mut buf: Vec<u8> = Vec::with_capacity(64 * 1024);
        // The CLI ended on its own (EOF), not because the worker told it to.
        let mut exited_alone = false;
        let mut pending_ctl: HashMap<String, tokio::sync::oneshot::Sender<Value>> = HashMap::new();
        loop {
            tokio::select! {
                read_res = proc.stdout.read_until(b'\n', &mut buf) => {
                    match read_res {
                        Ok(0) => {
                            // EOF: claude exited
                            exited_alone = true;
                            break;
                        }
                        Ok(_) => {
                            let line = String::from_utf8_lossy(&buf).into_owned();
                            buf.clear();
                            let trimmed = line.trim();
                            if trimmed.is_empty() || !trimmed.starts_with('{') {
                                continue;
                            }
                            if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
                                if val.get("type").and_then(|v| v.as_str()) == Some("control_response") {
                                    let rid = val
                                        .get("response")
                                        .and_then(|r| r.get("request_id"))
                                        .and_then(|v| v.as_str())
                                        .unwrap_or("")
                                        .to_string();
                                    if let Some(tx) = pending_ctl.remove(&rid) {
                                        let _ = tx.send(val.get("response").cloned().unwrap_or(Value::Null));
                                        continue;
                                    }
                                }
                                self.handle_cli_event(
                                    &mut current_key,
                                    &mut pending_bind_tab_id,
                                    &project_id,
                                    &cwd,
                                    &init_req_id,
                                    val,
                                ).await;
                            }
                        }
                        Err(e) => {
                            tracing::error!(session = %current_key, "stdout read error: {}", e);
                            let _ = self.event_tx.send(DaemonEvent::SessionError {
                                session_id: current_key.clone(),
                                message: format!("Read error: {}", e),
                            });
                            break;
                        }
                    }
                }
                cmd = cmd_rx.recv() => {
                    match cmd {
                        Some(WorkerCommand::Control { request_id, subtype, body, reply }) => {
                            if proc.send_control(&request_id, &subtype, &body).await.is_ok() {
                                pending_ctl.insert(request_id, reply);
                            }
                        }
                        Some(WorkerCommand::SendUser { session_id, text, images, priority, message_uuid }) => {
                            if let Err(e) = proc
                                .send_user_message(&session_id, &text, &images, priority.as_deref(), message_uuid.as_deref())
                                .await
                            {
                                let _ = self.event_tx.send(DaemonEvent::SessionError {
                                    session_id: current_key.clone(),
                                    message: format!("Failed writing prompt: {}", e),
                                });
                                break;
                            }
                        }
                        Some(WorkerCommand::Interrupt) => {
                            let _ = proc.send_interrupt().await;
                        }
                        Some(WorkerCommand::SetModel(m)) => {
                            let _ = proc.send_set_model(&m).await;
                            let mut guard = self.workers.lock().await;
                            if let Some(w) = guard.get_mut(&current_key) {
                                w.model = Some(m.clone());
                            }
                        }
                        Some(WorkerCommand::SetPermissionMode(mode)) => {
                            let _ = proc.send_set_permission_mode(&mode).await;
                            let mut guard = self.workers.lock().await;
                            if let Some(w) = guard.get_mut(&current_key) {
                                w.permission_mode = Some(mode.clone());
                            }
                        }
                        Some(WorkerCommand::RespondPermission {
                            request_id,
                            tool_use_id,
                            behavior,
                            updated_input,
                            updated_permissions,
                            message,
                        }) => {
                            let _ = proc.send_permission_response(
                                &request_id,
                                &tool_use_id,
                                &behavior,
                                updated_input,
                                updated_permissions,
                                message,
                            ).await;
                            let mut guard = self.workers.lock().await;
                            if let Some(w) = guard.get_mut(&current_key) {
                                w.pending_permissions.remove(&request_id);
                                if w.pending_permissions.is_empty() {
                                    w.status = SessionRuntimeStatus::Running;
                                    let _ = self.event_tx.send(DaemonEvent::SessionStatus {
                                        session_id: current_key.clone(),
                                        status: SessionRuntimeStatus::Running,
                                        pid: w.pid,
                                        model: w.model.clone(),
                                        permission_mode: w.permission_mode.clone(),
                                    });
                                }
                            }
                            let _ = self.event_tx.send(DaemonEvent::PermissionResolved {
                                session_id: current_key.clone(),
                                request_id,
                            });
                        }
                        Some(WorkerCommand::ReapIfIdle) => {
                            // The reaper chose this process under the lock but sends after it: a
                            // send may have come in between and set it running. Checked again here,
                            // and the entry leaves the map under the same lock, so a later send
                            // starts a new process instead of writing to this one's closed queue.
                            let mut guard = self.workers.lock().await;
                            let still_idle = guard.get(&current_key).is_some_and(|w| {
                                w.pid == my_pid && w.status == SessionRuntimeStatus::Idle && w.running_tasks.is_empty()
                            });
                            if still_idle {
                                guard.remove(&current_key);
                                let _ = self.event_tx.send(DaemonEvent::SessionStatus {
                                    session_id: current_key.clone(),
                                    status: SessionRuntimeStatus::Hibernated,
                                    pid: None,
                                    model: None,
                                    permission_mode: None,
                                });
                                break;
                            }
                        }
                        Some(WorkerCommand::Shutdown) | None => {
                            break;
                        }
                    }
                }
            }
        }

        // A CLI that ended on its own has usually exited already: its status says how.
        let exit_status = if exited_alone {
            tokio::time::timeout(Duration::from_secs(3), proc.child.wait()).await.ok().and_then(|r| r.ok())
        } else {
            None
        };
        // End the process the way a clean quit does (SIGINT: transcript flushed, Remote Control
        // detached with its session kept), then make sure it is gone. Never signal a pid already
        // reaped above: it may belong to another process by now.
        if exit_status.is_none() {
            if let Some(pid) = proc.pid {
                // SAFETY: plain signal to our own child, still unreaped.
                unsafe { libc::kill(pid as i32, libc::SIGINT) };
                let _ = tokio::time::timeout(Duration::from_secs(3), proc.child.wait()).await;
            }
            let _ = proc.child.kill().await;
            let _ = proc.child.wait().await;
        }
        // Only our own entry: a new process of the same session (taken back right after a yield)
        // may already sit under this key.
        let removed = {
            let mut guard = self.workers.lock().await;
            if guard.get(&current_key).is_some_and(|w| w.pid == my_pid) {
                guard.remove(&current_key)
            } else {
                None
            }
        };
        let Some(gone) = removed else { return };
        if exited_alone {
            self.report_cli_exit(&current_key, &gone, exit_status, &proc.stderr_tail);
        }
        let _ = self.event_tx.send(DaemonEvent::SessionStatus {
            session_id: current_key,
            status: SessionRuntimeStatus::Hibernated,
            pid: None,
            model: None,
            permission_mode: None,
        });
    }

    /// The CLI ended without being told to (2026-12-06 audit): the tab only went to sleep, with no
    /// word of why, a pending permission card stayed up, and a side session that died mid-turn
    /// never woke the session that started it. Claude.app says "Claude Code process exited with
    /// code N" with the end of stderr; so does this, unless the CLI ended cleanly between turns.
    fn report_cli_exit(
        &self,
        key: &str,
        gone: &WorkerState,
        status: Option<std::process::ExitStatus>,
        stderr_tail: &std::sync::Mutex<std::collections::VecDeque<String>>,
    ) {
        let mid_turn = matches!(gone.status, SessionRuntimeStatus::Running | SessionRuntimeStatus::WaitingPermission);
        for request_id in gone.pending_permissions.keys() {
            let _ = self.event_tx.send(DaemonEvent::PermissionResolved { session_id: key.to_string(), request_id: request_id.clone() });
        }
        let clean = status.is_some_and(|s| s.success());
        if clean && !mid_turn {
            return;
        }
        let how = match status.and_then(|s| s.code()) {
            Some(code) => format!("exited with code {code}"),
            None => match status.and_then(|s| std::os::unix::process::ExitStatusExt::signal(&s)) {
                Some(sig) => format!("was killed by signal {sig}"),
                None => "exited".to_string(),
            },
        };
        let tail: Vec<String> = stderr_tail.lock().map(|t| t.iter().rev().take(8).rev().cloned().collect()).unwrap_or_default();
        let mut message = format!("Claude Code process {how}.");
        if !tail.is_empty() {
            message.push_str(&format!(" stderr: {}", tail.join("\n")));
        }
        tracing::warn!(session = %key, "{}", message);
        let _ = self.event_tx.send(DaemonEvent::SessionError { session_id: key.to_string(), message });
        if mid_turn {
            crate::side_notes::turn_ended(key.to_string(), None, false);
        }
    }

    async fn handle_cli_event(
        self: &Arc<Self>,
        current_key: &mut String,
        pending_bind_tab_id: &mut Option<String>,
        project_id: &str,
        cwd: &str,
        init_req_id: &str,
        val: Value,
    ) {
        // Bind brand-new session UUID as soon as Claude reports session_id
        if let Some(real_sid) = val.get("session_id").and_then(|v| v.as_str()) {
            if !real_sid.is_empty() && real_sid != current_key.as_str() {
                let old_key = current_key.clone();
                remember_bound(&old_key, real_sid);
                // Links made under the temporary key (who started this session) follow the id
                // now, before its first turn can end and look its parent up.
                crate::host_mcp::rekey_links(&old_key, real_sid);
                let first = {
                    let mut guard = self.workers.lock().await;
                    guard.remove(&old_key).map(|mut w| {
                        w.session_id = real_sid.to_string();
                        let st = SessionSettings {
                            model: w.model.clone(),
                            effort: w.effort.clone(),
                            permission_mode: w.permission_mode.clone(),
                            fast_mode: w.fast_mode,
                            ..Default::default()
                        };
                        guard.insert(real_sid.to_string(), w);
                        st
                    })
                };
                // A new session's settings, kept from its first send on (sends store them only
                // once the session has an id).
                if old_key.starts_with("tab-") {
                    if let Some(st) = first {
                        store_settings(real_sid, &st);
                    }
                }
                *current_key = real_sid.to_string();
                let bridge = self.workers.lock().await.get(real_sid).and_then(|w| w.rc.as_ref()?.bridge_session_id.clone());
                if let Some(b) = bridge {
                    registry::remember_bridges(&[(real_sid.to_string(), b)]);
                }
                if let Some(tab_id) = pending_bind_tab_id.take() {
                    let _ = self.event_tx.send(DaemonEvent::SessionBound {
                        client_tab_id: tab_id,
                        session_id: real_sid.to_string(),
                        project_id: project_id.to_string(),
                        cwd: cwd.to_string(),
                    });
                }
            }
        }

        let typ = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
        if typ == "assistant" {
            crate::side_notes::saw_message(current_key, &val);
        }
        // The model is generating, so a turn runs. A turn the CLI starts by itself (a queued
        // message after a result, a background task notification, a wakeup) sends no
        // send_message through us, so without this the session stayed idle while it worked:
        // no stop button, no Esc interrupt, no "Working" row.
        if typ == "stream_event" || (typ == "assistant" && val.get("parent_tool_use_id").map_or(true, |p| p.is_null())) {
            let mut guard = self.workers.lock().await;
            if let Some(w) = guard.get_mut(current_key.as_str()) {
                if w.status == SessionRuntimeStatus::Idle {
                    w.status = SessionRuntimeStatus::Running;
                    let _ = self.event_tx.send(DaemonEvent::SessionStatus {
                        session_id: current_key.clone(),
                        status: SessionRuntimeStatus::Running,
                        pid: w.pid,
                        model: w.model.clone(),
                        permission_mode: w.permission_mode.clone(),
                    });
                }
            }
        }
        match typ {
            "control_response" => {
                if let Some(resp) = val.get("response") {
                    let rid = resp.get("request_id").and_then(|v| v.as_str()).unwrap_or("");
                    if rid.starts_with("rc-on-") {
                        let info = if resp.get("subtype").and_then(|v| v.as_str()) == Some("error") {
                            RemoteControlInfo {
                                state: "error".into(),
                                error: resp.get("error").and_then(|v| v.as_str()).map(String::from),
                                ..Default::default()
                            }
                        } else {
                            let r = resp.get("response").cloned().unwrap_or(Value::Null);
                            RemoteControlInfo {
                                state: "connecting".into(),
                                url: r["session_url"].as_str().map(String::from),
                                bridge_session_id: r["bridge_session_id"].as_str().map(String::from),
                                error: None,
                            }
                        };
                        if let Some(b) = info.bridge_session_id.clone().filter(|_| !current_key.starts_with("tab-")) {
                            registry::remember_bridges(&[(current_key.clone(), b)]);
                        }
                        self.set_rc_info(current_key, |old| {
                            let mut n = info.clone();
                            // bridge_state may have arrived first.
                            if let Some(o) = old {
                                if o.state == "ready" || o.state == "connected" {
                                    n.state = o.state.clone();
                                }
                            }
                            n
                        })
                        .await;
                        return;
                    }
                    if rid == init_req_id {
                        if let Some(payload) = resp.get("response") {
                            let parsed = parse_init_response(payload);
                            let updated = {
                                let mut guard = self.info.write().await;
                                if parsed.claude_version.is_some() {
                                    guard.claude_version = parsed.claude_version;
                                }
                                if parsed.account_email.is_some() {
                                    guard.account_email = parsed.account_email;
                                }
                                if parsed.subscription_type.is_some() {
                                    guard.subscription_type = parsed.subscription_type;
                                }
                                if !parsed.models.is_empty() {
                                    guard.models = parsed.models;
                                }
                                if !parsed.commands.is_empty() {
                                    guard.commands = parsed.commands;
                                }
                                if parsed.fast_mode_state.is_some() {
                                    guard.fast_mode_state = parsed.fast_mode_state;
                                    guard.fast_mode_disabled_reason = parsed.fast_mode_disabled_reason;
                                }
                                guard.clone()
                            };
                            let _ = self
                                .event_tx
                                .send(DaemonEvent::MetadataUpdated { info: updated });
                        }
                    }
                }
            }
            "control_request" => {
                if let Some(req) = val.get("request") {
                    if req.get("subtype").and_then(|v| v.as_str()) == Some("can_use_tool") {
                        let request_id = val
                            .get("request_id")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string();
                        let perm = PendingPermission {
                            request_id: request_id.clone(),
                            tool_use_id: req
                                .get("tool_use_id")
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string(),
                            tool_name: req
                                .get("tool_name")
                                .and_then(|v| v.as_str())
                                .unwrap_or("Tool")
                                .to_string(),
                            input: req.get("input").cloned().unwrap_or(Value::Null),
                            title: req.get("title").and_then(|v| v.as_str()).map(String::from),
                            display_name: req
                                .get("display_name")
                                .and_then(|v| v.as_str())
                                .map(String::from),
                            description: req
                                .get("description")
                                .and_then(|v| v.as_str())
                                .map(String::from),
                            decision_reason: req
                                .get("decision_reason")
                                .and_then(|v| v.as_str())
                                .map(String::from),
                            permission_suggestions: req.get("permission_suggestions").cloned(),
                        };
                        {
                            let mut guard = self.workers.lock().await;
                            if let Some(w) = guard.get_mut(current_key.as_str()) {
                                w.status = SessionRuntimeStatus::WaitingPermission;
                                w.last_activity = Instant::now();
                                w.pending_permissions.insert(request_id, perm.clone());
                                let _ = self.event_tx.send(DaemonEvent::SessionStatus {
                                    session_id: current_key.clone(),
                                    status: SessionRuntimeStatus::WaitingPermission,
                                    pid: w.pid,
                                    model: w.model.clone(),
                                    permission_mode: w.permission_mode.clone(),
                                });
                            }
                        }
                        let _ = self.event_tx.send(DaemonEvent::PermissionRequest {
                            session_id: current_key.clone(),
                            request: perm,
                        });
                    }
                }
            }
            "control_cancel_request" => {
                // The CLI withdrew a request (answered from the phone through Remote Control, Esc,
                // the turn ended): its card goes, as in Claude.app's handleControlCancelRequest.
                // Before this the card stayed up and the session stayed "waiting" mid-turn.
                let request_id = val.get("request_id").and_then(|v| v.as_str()).unwrap_or("").to_string();
                let mut guard = self.workers.lock().await;
                if let Some(w) = guard.get_mut(current_key.as_str()) {
                    if w.pending_permissions.remove(&request_id).is_some() {
                        let _ = self.event_tx.send(DaemonEvent::PermissionResolved { session_id: current_key.clone(), request_id });
                        if w.pending_permissions.is_empty() && w.status == SessionRuntimeStatus::WaitingPermission {
                            w.status = SessionRuntimeStatus::Running;
                            let _ = self.event_tx.send(DaemonEvent::SessionStatus {
                                session_id: current_key.clone(),
                                status: SessionRuntimeStatus::Running,
                                pid: w.pid,
                                model: w.model.clone(),
                                permission_mode: w.permission_mode.clone(),
                            });
                        }
                    }
                }
            }
            "stream_event" => {
                let parent_tool_use_id = val
                    .get("parent_tool_use_id")
                    .and_then(|v| v.as_str())
                    .map(String::from);
                if let Some(ev) = val.get("event") {
                    let ev_type = ev.get("type").and_then(|v| v.as_str()).unwrap_or("");
                    match ev_type {
                        "content_block_start" => {
                            let idx = ev.get("index").and_then(|v| v.as_u64()).unwrap_or(0) as usize;
                            if let Some(cb) = ev.get("content_block") {
                                let btype = cb
                                    .get("type")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("text")
                                    .to_string();
                                let tool_id = cb.get("id").and_then(|v| v.as_str()).map(String::from);
                                let tool_name =
                                    cb.get("name").and_then(|v| v.as_str()).map(String::from);
                                {
                                    let mut guard = self.workers.lock().await;
                                    if let Some(w) = guard.get_mut(current_key.as_str()) {
                                        w.last_activity = Instant::now();
                                        w.streaming_blocks.push(StreamingBlockSnapshot {
                                            block_index: idx,
                                            block_type: btype.clone(),
                                            text: String::new(),
                                            tool_id: tool_id.clone(),
                                            tool_name: tool_name.clone(),
                                        });
                                    }
                                }
                                let _ = self.event_tx.send(DaemonEvent::ContentBlockStart {
                                    session_id: current_key.clone(),
                                    parent_tool_use_id,
                                    block_index: idx,
                                    block_type: btype,
                                    tool_id,
                                    tool_name,
                                });
                            }
                        }
                        "content_block_delta" => {
                            let idx = ev.get("index").and_then(|v| v.as_u64()).unwrap_or(0) as usize;
                            if let Some(delta) = ev.get("delta") {
                                let dtype = delta.get("type").and_then(|v| v.as_str()).unwrap_or("");
                                let (delta_kind, chunk) = match dtype {
                                    "text_delta" => (
                                        "text",
                                        delta.get("text").and_then(|v| v.as_str()).unwrap_or(""),
                                    ),
                                    "thinking_delta" => (
                                        "thinking",
                                        delta
                                            .get("thinking")
                                            .and_then(|v| v.as_str())
                                            .unwrap_or(""),
                                    ),
                                    "input_json_delta" => (
                                        "tool_input",
                                        delta
                                            .get("partial_json")
                                            .and_then(|v| v.as_str())
                                            .unwrap_or(""),
                                    ),
                                    _ => ("", ""),
                                };
                                if !delta_kind.is_empty() && !chunk.is_empty() {
                                    {
                                        let mut guard = self.workers.lock().await;
                                        if let Some(w) = guard.get_mut(current_key.as_str()) {
                                            w.last_activity = Instant::now();
                                            if let Some(sb) = w
                                                .streaming_blocks
                                                .iter_mut()
                                                .rev()
                                                .find(|b| b.block_index == idx)
                                            {
                                                sb.text.push_str(chunk);
                                            }
                                        }
                                    }
                                    let _ = self.event_tx.send(DaemonEvent::StreamDelta {
                                        session_id: current_key.clone(),
                                        parent_tool_use_id,
                                        delta_kind: delta_kind.to_string(),
                                        block_index: idx,
                                        text: chunk.to_string(),
                                    });
                                }
                            }
                        }
                        _ => {}
                    }
                }
            }
            "assistant" | "user" => {
                // Synthetic rate-limit assistant records carry structured quota info (`error: "rate_limit"`
                // or `apiError: "usage_limit_reached"` with `apiErrorParams.rate_limit_info` / `quotaLimits`).
                let is_rate_limit = val.get("error").and_then(|v| v.as_str()) == Some("rate_limit")
                    || val.get("apiError").and_then(|v| v.as_str()) == Some("usage_limit_reached");
                if is_rate_limit {
                    let info = val
                        .get("apiErrorParams")
                        .and_then(|p| p.get("rate_limit_info"))
                        .or_else(|| val.get("quotaLimits"))
                        .cloned()
                        .unwrap_or_else(|| json!({ "status": "rejected" }));
                    let _ = self.event_tx.send(DaemonEvent::RateLimit {
                        session_id: current_key.clone(),
                        info,
                    });
                }
                if let Some(msg) = parse_jsonl_record(&val) {
                    if msg.role == "assistant" {
                        let mut guard = self.workers.lock().await;
                        if let Some(w) = guard.get_mut(current_key.as_str()) {
                            w.last_activity = Instant::now();
                            if msg.parent_tool_use_id.is_none() {
                                w.streaming_blocks.clear();
                                let u = &val["message"]["usage"];
                                let ctx = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
                                    .iter()
                                    .map(|k| u[*k].as_u64().unwrap_or(0))
                                    .sum::<u64>();
                                if ctx > 0 {
                                    w.context_tokens = ctx;
                                }
                            }
                        }
                    }
                    let _ = self.event_tx.send(DaemonEvent::MessageComplete {
                        session_id: current_key.clone(),
                        message: msg,
                    });
                }
            }
            "system" => {
                let subtype = val.get("subtype").and_then(|v| v.as_str()).unwrap_or("");
                if subtype == "init" {
                    let model = val.get("model").and_then(|v| v.as_str()).map(String::from);
                    let pm = val
                        .get("permissionMode")
                        .and_then(|v| v.as_str())
                        .map(String::from);
                    let mut guard = self.workers.lock().await;
                    if let Some(w) = guard.get_mut(current_key.as_str()) {
                        if model.is_some() {
                            w.model = model.clone();
                        }
                        if pm.is_some() {
                            w.permission_mode = pm.clone();
                        }
                        let _ = self.event_tx.send(DaemonEvent::SessionStatus {
                            session_id: current_key.clone(),
                            status: w.status.clone(),
                            pid: w.pid,
                            model: w.model.clone(),
                            permission_mode: w.permission_mode.clone(),
                        });
                    }
                } else if matches!(
                    subtype,
                    "task_started" | "task_progress" | "task_updated" | "task_notification"
                ) {
                    if let Some(task_id) = val.get("task_id").and_then(|v| v.as_str()) {
                        let ended = match subtype {
                            "task_notification" => true,
                            "task_updated" => matches!(
                                val.get("patch").and_then(|p| p.get("status")).and_then(|v| v.as_str()),
                                Some("completed" | "failed" | "killed" | "stopped")
                            ),
                            _ => false,
                        };
                        let mut guard = self.workers.lock().await;
                        if let Some(w) = guard.get_mut(current_key.as_str()) {
                            if ended {
                                w.running_tasks.remove(task_id);
                            } else if subtype == "task_started" {
                                w.running_tasks.insert(task_id.to_string());
                            }
                        }
                    }
                    // The transcript's <task-notification> row, live (the CLI does not stream it).
                    // After the event, so the client already knows the task's kind for its wording.
                    let note = (subtype == "task_notification").then(|| task_notification_message(&val)).flatten();
                    let _ = self.event_tx.send(DaemonEvent::SubagentUpdate {
                        session_id: current_key.clone(),
                        subtype: subtype.to_string(),
                        payload: val,
                    });
                    if let Some(message) = note {
                        let _ = self.event_tx.send(DaemonEvent::MessageComplete { session_id: current_key.clone(), message });
                    }
                } else if subtype == "bridge_state" {
                    let state = val.get("state").and_then(|v| v.as_str()).unwrap_or("").to_string();
                    let err = val.get("error").and_then(|v| v.as_str()).map(String::from);
                    self.set_rc_info(current_key, |old| {
                        let mut n = old.cloned().unwrap_or_default();
                        n.state = state.clone();
                        if err.is_some() {
                            n.error = err.clone();
                        }
                        n
                    })
                    .await;
                } else if subtype == "status" || subtype == "compact_boundary" {
                    if subtype == "compact_boundary" {
                        let post = val["compact_metadata"]["post_tokens"].as_u64().or_else(|| val["compactMetadata"]["postTokens"].as_u64()).unwrap_or(0);
                        if let Some(w) = self.workers.lock().await.get_mut(current_key.as_str()) {
                            w.context_tokens = post;
                        }
                    }
                    // `{"type":"system","subtype":"status","status":"compacting"|null}` opens and closes the
                    // live "Compacting session..." row; the boundary record also ends it.
                    let compacting = subtype == "status"
                        && val.get("status").and_then(|v| v.as_str()) == Some("compacting");
                    let _ = self.event_tx.send(DaemonEvent::CompactStatus {
                        session_id: current_key.clone(),
                        compacting,
                    });
                }
            }
            "command_lifecycle" => {
                let command_uuid = val
                    .get("command_uuid")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let state = val.get("state").and_then(|v| v.as_str()).unwrap_or("").to_string();
                if !command_uuid.is_empty() {
                    let _ = self.event_tx.send(DaemonEvent::CommandLifecycle {
                        session_id: current_key.clone(),
                        command_uuid,
                        state,
                    });
                }
            }
            "rate_limit_event" => {
                if let Some(info) = val.get("rate_limit_info") {
                    let _ = self.event_tx.send(DaemonEvent::RateLimit {
                        session_id: current_key.clone(),
                        info: info.clone(),
                    });
                }
            }
            "result" => {
                let is_error = val
                    .get("is_error")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let duration_ms = val.get("duration_ms").and_then(|v| v.as_u64());
                let total_cost_usd = val.get("total_cost_usd").and_then(|v| v.as_f64());
                let result_text = val.get("result").and_then(|v| v.as_str()).map(String::from);

                let completed = !is_error && val.get("subtype").and_then(|v| v.as_str()).map_or(true, |t| t == "success");
                let mut opening = None;
                {
                    let mut guard = self.workers.lock().await;
                    if let Some(w) = guard.get_mut(current_key.as_str()) {
                        if completed {
                            opening = w.opening.take();
                        }
                        w.status = SessionRuntimeStatus::Idle;
                        w.last_activity = Instant::now();
                        w.streaming_blocks.clear();
                        let _ = self.event_tx.send(DaemonEvent::SessionStatus {
                            session_id: current_key.clone(),
                            status: SessionRuntimeStatus::Idle,
                            pid: w.pid,
                            model: w.model.clone(),
                            permission_mode: w.permission_mode.clone(),
                        });
                    }
                }

                if let Some(text) = opening {
                    tokio::spawn(self.clone().auto_title(current_key.clone(), project_id.to_string(), text));
                }
                crate::side_notes::turn_ended(current_key.clone(), result_text.clone(), completed);
                let _ = self.event_tx.send(DaemonEvent::TurnComplete {
                    session_id: current_key.clone(),
                    is_error,
                    duration_ms,
                    total_cost_usd,
                    result_text,
                });
            }
            _ => {}
        }
    }

    /// Claude.app's auto title: after the first turn of a new session ends, the CLI's
    /// `generate_session_title` on the opening message (at most 2000 characters, not persisted by
    /// the CLI), stored as the session's title and told to its process and the app. Done here and
    /// not in a tab, so a session whose tab closed early, or one another session started, is titled
    /// too. A title the user or start_session set in the meantime is kept.
    async fn auto_title(self: Arc<Self>, sid: String, project_id: String, opening: String) {
        let titled = |sid: &str| crate::indexer::load_ui_state().sessions.get(sid).and_then(|e| e.title.clone()).is_some();
        if sid.starts_with("tab-") || titled(&sid) {
            return;
        }
        let description: String = opening.trim().chars().take(2000).collect();
        let body = json!({"description": description, "persist": false});
        let Ok(v) = self.control(Some(sid.clone()), None, "generate_session_title".into(), body, 30).await else { return };
        let title: String = v["title"].as_str().unwrap_or("").split_whitespace().collect::<Vec<_>>().join(" ").chars().take(200).collect();
        if title.is_empty() || titled(&sid) {
            return;
        }
        let (s2, p2, t2) = (sid.clone(), project_id.clone(), title.clone());
        if tokio::task::spawn_blocking(move || crate::indexer::update_session_override(&s2, Some(&p2), Some(t2), None)).await.map_or(true, |r| r.is_err()) {
            return;
        }
        let _ = self.control(Some(sid.clone()), None, "rename_session".into(), json!({"title": title, "source": "host", "session_id": sid}), 20).await;
        let _ = self.event_tx.send(DaemonEvent::SessionTitle { session_id: sid, title });
    }

    fn rc_live(w: &WorkerState) -> bool {
        matches!(w.rc.as_ref().map(|r| r.state.as_str()), Some("connecting" | "ready" | "connected" | "reconnecting"))
    }

    async fn set_rc_info(&self, key: &str, f: impl FnOnce(Option<&RemoteControlInfo>) -> RemoteControlInfo) {
        let info = {
            let mut guard = self.workers.lock().await;
            let Some(w) = guard.get_mut(key) else { return };
            let n = f(w.rc.as_ref());
            w.rc = Some(n.clone());
            n
        };
        let _ = self.event_tx.send(DaemonEvent::RemoteControl { session_id: key.to_string(), info });
    }

    /// Remote Control on or off for a session: remembered, applied to the live process, and when
    /// turned on for a session nothing runs, a process is started so the phone reaches it.
    pub async fn set_remote_control(self: &Arc<Self>, session_id: String, enabled: bool, cwd: Option<String>) -> Result<Value> {
        registry::set_rc(&session_id, enabled);
        let live = self.workers.lock().await.contains_key(&session_id);
        if !live {
            if enabled && registry::holder_of(&session_id).is_none() {
                if let Some(cwd) = cwd {
                    self.take_over(session_id.clone(), cwd, None, None, None, None, false).await?;
                }
            }
            return Ok(json!({ "enabled": enabled }));
        }
        let mut body = json!({ "enabled": enabled });
        if enabled {
            body["keep_session_on_exit"] = json!(true);
            if let Some(b) = registry::bridge_for(&session_id) {
                body["reattach_session_id"] = json!(b);
            }
        }
        self.set_rc_info(&session_id, |_| RemoteControlInfo { state: if enabled { "connecting".into() } else { "off".into() }, ..Default::default() }).await;
        let r = self.control(Some(session_id.clone()), None, "remote_control".into(), body, 30).await;
        match &r {
            Ok(resp) if enabled => {
                let url = resp["session_url"].as_str().map(String::from);
                let bridge = resp["bridge_session_id"].as_str().map(String::from);
                if let Some(b) = &bridge {
                    registry::remember_bridges(&[(session_id.clone(), b.clone())]);
                }
                self.set_rc_info(&session_id, |old| RemoteControlInfo {
                    state: old.map(|o| o.state.clone()).filter(|s| s == "ready" || s == "connected").unwrap_or_else(|| "connecting".into()),
                    url,
                    bridge_session_id: bridge,
                    error: None,
                })
                .await;
            }
            Ok(_) => {}
            Err(e) => {
                let msg = e.to_string();
                self.set_rc_info(&session_id, |_| RemoteControlInfo { state: "error".into(), error: Some(msg), ..Default::default() }).await;
            }
        }
        r.map(|_| json!({ "enabled": enabled }))
    }

    /// Refuses edits of a transcript another app's process writes (delete, undo, title line), as
    /// Claude.app refuses its own (`liveOwnershipRefusal`): that process would write over them.
    pub fn refuse_if_held(&self, session_id: &str) -> Result<()> {
        match registry::holder_of(session_id) {
            Some(h) => Err(anyhow!("held elsewhere: {} has this session open; close it there or take it over first", registry::label(&h.app))),
            None => Ok(()),
        }
    }

    pub async fn interrupt(&self, session_id: &str) -> Result<()> {
        let guard = self.workers.lock().await;
        if let Some(w) = guard.get(session_id) {
            w.cmd_tx
                .send(WorkerCommand::Interrupt)
                .map_err(|_| anyhow!("worker closed"))?;
        }
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn respond_permission(
        &self,
        session_id: &str,
        request_id: String,
        tool_use_id: String,
        behavior: String,
        updated_input: Option<Value>,
        updated_permissions: Option<Value>,
        message: Option<String>,
    ) -> Result<()> {
        let guard = self.workers.lock().await;
        let w = guard
            .get(session_id)
            .ok_or_else(|| anyhow!("no active worker for session {}", session_id))?;
        w.cmd_tx
            .send(WorkerCommand::RespondPermission {
                request_id,
                tool_use_id,
                behavior,
                updated_input,
                updated_permissions,
                message,
            })
            .map_err(|_| anyhow!("worker closed"))?;
        Ok(())
    }

    pub async fn set_model(&self, session_id: &str, model: String) -> Result<()> {
        let guard = self.workers.lock().await;
        if let Some(w) = guard.get(session_id) {
            let _ = w.cmd_tx.send(WorkerCommand::SetModel(model));
        }
        Ok(())
    }

    /// Run a CLI control request: on the live worker when there is one, else on a probe process.
    pub async fn control(
        &self,
        session_id: Option<String>,
        cwd: Option<String>,
        subtype: String,
        body: Value,
        timeout_secs: u64,
    ) -> Result<Value> {
        let tx = {
            let guard = self.workers.lock().await;
            session_id.as_ref().and_then(|sid| guard.get(sid)).map(|w| w.cmd_tx.clone())
        };
        let payload = if let Some(tx) = tx {
            let (reply_tx, reply_rx) = tokio::sync::oneshot::channel();
            tx.send(WorkerCommand::Control {
                request_id: format!("ctl-{}", uuid::Uuid::new_v4()),
                subtype: subtype.clone(),
                body,
                reply: reply_tx,
            })
            .map_err(|_| anyhow!("worker closed"))?;
            tokio::time::timeout(Duration::from_secs(timeout_secs), reply_rx)
                .await
                .map_err(|_| anyhow!("timed out waiting for {}", subtype))?
                .map_err(|_| anyhow!("worker closed before answering {}", subtype))?
        } else {
            let cwd = cwd.unwrap_or_else(|| {
                dirs::home_dir()
                    .unwrap_or_else(|| PathBuf::from("/tmp"))
                    .to_string_lossy()
                    .to_string()
            });
            let resume = session_id.filter(|s| !s.starts_with("tab-"));
            if let Some(h) = resume.as_deref().and_then(registry::holder_of) {
                if !crate::sandbox::read_only(&subtype) {
                    return Err(anyhow!("held elsewhere: {} has this session open; take it over first", registry::label(&h.app)));
                }
            }
            return probe_control(crate::claude_proc::current_bin(&self.claude_bin), cwd, resume, &subtype, &body, timeout_secs).await;
        };
        if payload.get("subtype").and_then(|v| v.as_str()) == Some("error") {
            return Err(anyhow!(
                "{}",
                payload.get("error").and_then(|v| v.as_str()).unwrap_or("control error")
            ));
        }
        Ok(payload.get("response").cloned().unwrap_or(Value::Null))
    }

    /// The folder a live worker of `session_id` runs in.
    pub async fn session_cwd(&self, session_id: &str) -> Option<String> {
        self.workers.lock().await.get(session_id).map(|w| w.cwd.clone())
    }

    pub async fn set_permission_mode(&self, session_id: &str, mode: String) -> Result<()> {
        let guard = self.workers.lock().await;
        if let Some(w) = guard.get(session_id) {
            let _ = w.cmd_tx.send(WorkerCommand::SetPermissionMode(mode));
        }
        Ok(())
    }

    /// A settings change from the composer or another session: applied to the live process
    /// first, each control request awaited, so a value the CLI refuses comes back as an error and
    /// is not remembered; then stored for the session's next process, and the app is told so
    /// every tab shows it. A session with no live process only stores it.
    pub async fn set_session_settings(&self, session_id: &str, add: SessionSettings) -> Result<SessionSettings> {
        let live = self.workers.lock().await.contains_key(session_id);
        if live {
            if let Some(m) = &add.model {
                self.control(Some(session_id.to_string()), None, "set_model".into(), json!({"model": m}), 20).await?;
            }
            if let Some(m) = &add.permission_mode {
                self.control(Some(session_id.to_string()), None, "set_permission_mode".into(), json!({"mode": m}), 20).await?;
            }
            let mut flags = serde_json::Map::new();
            if let Some(e) = &add.effort { flags.insert("effortLevel".into(), json!(e)); }
            if let Some(f) = add.fast_mode { flags.insert("fastMode".into(), json!(f)); }
            if let Some(o) = &add.output_style { flags.insert("outputStyle".into(), json!(o)); }
            if let Some(d) = &add.add_dirs {
                let mut all = stored_settings(session_id).add_dirs.unwrap_or_default();
                for x in d { if !all.contains(x) { all.push(x.clone()); } }
                flags.insert("permissions".into(), json!({"additionalDirectories": all}));
            }
            if !flags.is_empty() {
                self.control(Some(session_id.to_string()), None, "apply_flag_settings".into(), json!({"settings": flags}), 20).await?;
            }
            let mut guard = self.workers.lock().await;
            if let Some(w) = guard.get_mut(session_id) {
                if add.model.is_some() { w.model = add.model.clone(); }
                if add.permission_mode.is_some() { w.permission_mode = add.permission_mode.clone(); }
                if add.effort.is_some() { w.effort = add.effort.clone(); }
                if add.fast_mode.is_some() { w.fast_mode = add.fast_mode; }
            }
        }
        let merged = store_settings(session_id, &add);
        let _ = self.event_tx.send(DaemonEvent::SessionSettings { session_id: session_id.to_string(), settings: add });
        Ok(merged)
    }

    /// Moves a session to another folder the way Claude.app's change_directory does: the CLI's own
    /// `set_cwd` (it relocates the transcript and re-inits in the new folder), sent once the session
    /// is idle, since the CLI refuses it during a turn. The user approved the folder (the tool's
    /// permission prompt, or a mode that does not ask), so the folder's trust is accepted with it.
    pub fn move_when_idle(self: &Arc<Self>, session_id: String, path: String) {
        {
            let mut p = PENDING_MOVES.lock().unwrap();
            if let Some(e) = p.iter_mut().find(|(s, _)| *s == session_id) {
                // A move is already waiting: it takes the newer folder.
                e.1 = path;
                return;
            }
            p.push((session_id.clone(), path));
        }
        let me = self.clone();
        tokio::spawn(async move {
            let t0 = Instant::now();
            let current = || PENDING_MOVES.lock().unwrap().iter().find(|(s, _)| *s == session_id).map(|(_, p)| p.clone());
            loop {
                let Some(path) = current() else { break };
                // set_cwd needs the session's own process; one that ended (stopped, archived,
                // deleted) is not resumed just to move it.
                if !me.workers.lock().await.contains_key(&session_id) {
                    let _ = me.event_tx.send(DaemonEvent::SessionMoved { session_id: session_id.clone(), cwd: String::new(), project_id: String::new(), error: Some("the session ended before it could move".into()) });
                    break;
                }
                let body = json!({"path": path, "trust_accepted": true, "trusted_directory": path});
                let r = me.control(Some(session_id.clone()), None, "set_cwd".into(), body.clone(), 30).await;
                match r {
                    Ok(v) if v["status"] == "rejected" && v["reason"] == "busy" && t0.elapsed() < Duration::from_secs(6 * 3600) => {
                        tokio::time::sleep(Duration::from_millis(700)).await;
                        continue;
                    }
                    Ok(v) if v["status"] == "rejected" || v["status"] == "needs_trust" || v["status"] == "error" => {
                        tracing::warn!(session = %session_id, response = %v, "set_cwd refused");
                        let _ = me.event_tx.send(DaemonEvent::SessionMoved { session_id: session_id.clone(), cwd: String::new(), project_id: String::new(), error: Some(v["message"].as_str().or(v["reason"].as_str()).unwrap_or("refused").to_string()) });
                    }
                    Ok(_) => {
                        let project_id = crate::indexer::encode_project_id(&path);
                        {
                            let mut guard = me.workers.lock().await;
                            if let Some(w) = guard.get_mut(&session_id) {
                                w.cwd = path.clone();
                                w.project_id = project_id.clone();
                            }
                        }
                        let _ = me.event_tx.send(DaemonEvent::SessionMoved { session_id: session_id.clone(), cwd: path.clone(), project_id, error: None });
                    }
                    Err(e) => {
                        tracing::warn!(session = %session_id, error = %e, "set_cwd failed");
                        let _ = me.event_tx.send(DaemonEvent::SessionMoved { session_id: session_id.clone(), cwd: String::new(), project_id: String::new(), error: Some(e.to_string()) });
                    }
                }
                // A newer folder asked for meanwhile is moved to next.
                if current().as_deref() != Some(path.as_str()) {
                    continue;
                }
                break;
            }
            PENDING_MOVES.lock().unwrap().retain(|(s, _)| *s != session_id);
        });
    }

    /// Whether the session's process is in a turn (or waiting on the user inside one).
    pub async fn is_busy(&self, session_id: &str) -> bool {
        let guard = self.workers.lock().await;
        guard.get(session_id).is_some_and(|w| {
            matches!(w.status, SessionRuntimeStatus::Running | SessionRuntimeStatus::WaitingPermission | SessionRuntimeStatus::Starting)
        })
    }

    /// Ends the session's process. Unless `force`, a process with background tasks or live Remote
    /// Control is kept (2026-12-06 audit: closing an idle tab killed its dev server or monitor,
    /// while the idle reaper already spared it).
    pub async fn hibernate(&self, session_id: &str, force: bool) -> Result<bool> {
        let mut guard = self.workers.lock().await;
        if let Some(w) = guard.get(session_id) {
            if !force && (!w.running_tasks.is_empty() || Self::rc_live(w)) {
                return Ok(false);
            }
            let _ = w.cmd_tx.send(WorkerCommand::Shutdown);
            if let Some(w) = guard.get_mut(session_id) {
                w.closing = true;
            }
            return Ok(true);
        }
        Ok(false)
    }

    /// Ends every process, all at once, and waits for them up to `limit`.
    pub async fn shutdown_all(&self, limit: Duration) {
        {
            let mut guard = self.workers.lock().await;
            for w in guard.values_mut() {
                let _ = w.cmd_tx.send(WorkerCommand::Shutdown);
                w.closing = true;
            }
        }
        let until = Instant::now() + limit;
        while Instant::now() < until && !self.workers.lock().await.is_empty() {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }

    /// Stop the session's process and wait until it is gone (a caller that is about to edit the
    /// transcript file must not race the CLI's own writes).
    pub async fn stop_and_wait(&self, session_id: &str) {
        let _ = self.hibernate(session_id, true).await;
        for _ in 0..100 {
            if !self.workers.lock().await.contains_key(session_id) {
                return;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }

    fn waits_for_idle_compaction(w: &WorkerState) -> bool {
        w.context_tokens >= IDLE_COMPACT_MIN_TOKENS && idle_compaction_on()
    }

    /// The sessions on screen now (the app's tabs and split panes), replacing the last report.
    /// The transcript view now shows thinking or not (Claude.app's view-open flip): every live
    /// process is told (`set_max_thinking_tokens` with only the display, so the budget stays), and
    /// processes started later get it as `--thinking-display`. Summaries cost tokens, so they are
    /// asked for only while they are shown.
    pub async fn set_thinking_display(&self, display: String) {
        {
            let mut cur = self.thinking_display.lock().unwrap();
            if cur.as_deref() == Some(display.as_str()) {
                return;
            }
            *cur = Some(display.clone());
        }
        let keys: Vec<String> = self.workers.lock().await.keys().cloned().collect();
        for k in keys {
            let r = self.control(Some(k.clone()), None, "set_max_thinking_tokens".into(), json!({"max_thinking_tokens": null, "thinking_display": display}), 15).await;
            if let Err(e) = r {
                tracing::debug!(session = %k, error = %e, "thinking display not applied");
            }
        }
    }

    pub fn set_visible(&self, ids: Vec<String>) {
        if let Ok(mut v) = self.visible.lock() {
            *v = (ids.into_iter().collect(), Instant::now());
        }
    }

    fn visible_now(&self) -> std::collections::HashSet<String> {
        match self.visible.lock() {
            Ok(v) if v.1.elapsed() < VISIBLE_REPORT_TTL => v.0.clone(),
            _ => Default::default(),
        }
    }

    async fn reap_idle_workers(&self) {
        let now = Instant::now();
        let mut to_shutdown: Vec<(String, mpsc::UnboundedSender<WorkerCommand>)> = Vec::new();
        let visible = self.visible_now();
        {
            let mut guard = self.workers.lock().await;
            // A session on screen keeps its process: hopping back to a tab paid a cold resume and
            // a cold prompt cache every time (2026-12-06 audit). Only hidden tabs are reaped.
            let guard_visible: Vec<String> = guard.keys().filter(|k| visible.contains(*k)).cloned().collect();
            for k in &guard_visible {
                if let Some(w) = guard.get_mut(k) {
                    if w.status == SessionRuntimeStatus::Idle {
                        w.last_activity = now;
                    }
                }
            }
            let guard = &*guard;
            // A process with Remote Control on is how the phone reaches the session: it stays up
            // as long as Claude.app keeps its own, outside the warm-worker cap.
            for (k, w) in guard.iter() {
                if w.status == SessionRuntimeStatus::Idle && w.running_tasks.is_empty() && Self::rc_live(w) && now.duration_since(w.last_activity) >= RC_IDLE {
                    to_shutdown.push((k.clone(), w.cmd_tx.clone()));
                }
            }
            // A long conversation waits for the CLI's idle compaction, outside the warm cap.
            for (k, w) in guard.iter() {
                if w.status == SessionRuntimeStatus::Idle && w.running_tasks.is_empty() && !Self::rc_live(w) && Self::waits_for_idle_compaction(w) && now.duration_since(w.last_activity) >= IDLE_COMPACT_WINDOW {
                    to_shutdown.push((k.clone(), w.cmd_tx.clone()));
                }
            }
            let mut idle_list: Vec<(&String, Instant, mpsc::UnboundedSender<WorkerCommand>)> = guard
                .iter()
                .filter(|(k, w)| !visible.contains(*k) && w.status == SessionRuntimeStatus::Idle && w.running_tasks.is_empty() && !Self::rc_live(w) && !Self::waits_for_idle_compaction(w))
                .map(|(k, w)| (k, w.last_activity, w.cmd_tx.clone()))
                .collect();

            // Oldest idle first
            idle_list.sort_by_key(|(_, ts, _)| *ts);

            let excess = idle_list.len().saturating_sub(self.max_warm_workers);
            for (idx, (sid, last, tx)) in idle_list.into_iter().enumerate() {
                if idx < excess || now.duration_since(last) >= self.idle_timeout {
                    to_shutdown.push((sid.clone(), tx));
                }
            }
        }

        for (sid, tx) in to_shutdown {
            tracing::info!(session = %sid, "Hibernating idle claude worker (reclaiming RAM)");
            let _ = tx.send(WorkerCommand::ReapIfIdle);
        }
    }
}

pub async fn list_project_files(cwd: &str, query: Option<&str>) -> Value {
    let q = query.unwrap_or("").to_lowercase();
    let cwd_owned = cwd.to_string();
    let files = tokio::task::spawn_blocking(move || {
        let output = std::process::Command::new("git")
            .args(["ls-files", "--cached", "--others", "--exclude-standard"])
            .current_dir(&cwd_owned)
            .output();
        if let Ok(out) = output {
            if out.status.success() {
                let s = String::from_utf8_lossy(&out.stdout);
                return s
                    .lines()
                    .filter(|l| q.is_empty() || l.to_lowercase().contains(&q))
                    .take(60)
                    .map(|s| s.to_string())
                    .collect::<Vec<_>>();
            }
        }
        // Fallback: shallow dir list
        let mut res = Vec::new();
        if let Ok(rd) = std::fs::read_dir(&cwd_owned) {
            for e in rd.flatten() {
                if let Some(name) = e.file_name().to_str() {
                    if !name.starts_with('.') && (q.is_empty() || name.to_lowercase().contains(&q)) {
                        res.push(name.to_string());
                    }
                }
                if res.len() >= 60 {
                    break;
                }
            }
        }
        res
    })
    .await
    .unwrap_or_default();
    json!({ "files": files })
}

pub async fn git_status_summary(cwd: &str) -> Value {
    let cwd_owned = cwd.to_string();
    tokio::task::spawn_blocking(move || {
        let branch = std::process::Command::new("git")
            .args(["rev-parse", "--abbrev-ref", "HEAD"])
            .current_dir(&cwd_owned)
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string());

        let dirty_count = std::process::Command::new("git")
            .args(["status", "--porcelain"])
            .current_dir(&cwd_owned)
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| {
                String::from_utf8_lossy(&o.stdout)
                    .lines()
                    .filter(|l| !l.trim().is_empty())
                    .count()
            })
            .unwrap_or(0);

        json!({
            "branch": branch,
            "dirty_count": dirty_count
        })
    })
    .await
    .unwrap_or_else(|_| json!({ "branch": null, "dirty_count": 0 }))
}

pub async fn git_diff_details(cwd: &str) -> Value {
    let cwd_owned = cwd.to_string();
    tokio::task::spawn_blocking(move || {
        let status_out = std::process::Command::new("git")
            .args(["status", "--porcelain"])
            .current_dir(&cwd_owned)
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).to_string())
            .unwrap_or_default();

        let files: Vec<Value> = status_out
            .lines()
            .filter(|l| l.len() >= 4)
            .take(80)
            .map(|l| {
                let st = l[..2].trim().to_string();
                let path = l[3..].trim().to_string();
                json!({ "status": st, "path": path })
            })
            .collect();

        let diff_unstaged = std::process::Command::new("git")
            .args(["diff", "--no-color"])
            .current_dir(&cwd_owned)
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).to_string())
            .unwrap_or_default();

        let diff_staged = std::process::Command::new("git")
            .args(["diff", "--cached", "--no-color"])
            .current_dir(&cwd_owned)
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).to_string())
            .unwrap_or_default();

        let mut combined = String::new();
        if !diff_staged.is_empty() {
            combined.push_str(&diff_staged);
        }
        if !diff_unstaged.is_empty() {
            if !combined.is_empty() {
                combined.push('\n');
            }
            combined.push_str(&diff_unstaged);
        }
        if combined.len() > 160_000 {
            let mut end = 160_000;
            while !combined.is_char_boundary(end) && end > 0 {
                end -= 1;
            }
            combined.truncate(end);
            combined.push_str("\n… [diff truncated]");
        }

        json!({
            "files": files,
            "diff": combined
        })
    })
    .await
    .unwrap_or_else(|_| json!({ "files": [], "diff": "" }))
}

pub async fn read_project_file(cwd: &str, rel_path: &str) -> Value {
    let cwd_owned = cwd.to_string();
    let rel_owned = rel_path.to_string();
    tokio::task::spawn_blocking(move || {
        let base = PathBuf::from(&cwd_owned);
        let full = if PathBuf::from(&rel_owned).is_absolute() {
            PathBuf::from(&rel_owned)
        } else {
            base.join(&rel_owned)
        };
        let Ok(bytes) = std::fs::read(&full) else {
            return json!({ "error": "Could not read file", "content": "" });
        };
        let truncated = bytes.len() > 120_000;
        let slice = if truncated { &bytes[..120_000] } else { &bytes[..] };
        let content = String::from_utf8_lossy(slice).to_string();
        json!({
            "path": full.to_string_lossy(),
            "content": content,
            "truncated": truncated
        })
    })
    .await
    .unwrap_or_else(|_| json!({ "error": "Failed", "content": "" }))
}

pub async fn run_shell_command(cwd: &str, command: &str) -> Value {
    let cwd_owned = cwd.to_string();
    let cmd_owned = command.to_string();
    tokio::task::spawn_blocking(move || {
        let out = std::process::Command::new("/bin/zsh")
            .args(["-lc", &cmd_owned])
            .current_dir(&cwd_owned)
            .output();
        match out {
            Ok(o) => {
                let stdout = String::from_utf8_lossy(&o.stdout).to_string();
                let stderr = String::from_utf8_lossy(&o.stderr).to_string();
                json!({
                    "exit_code": o.status.code().unwrap_or(-1),
                    "stdout": stdout.chars().take(40_000).collect::<String>(),
                    "stderr": stderr.chars().take(16_000).collect::<String>()
                })
            }
            Err(e) => json!({
                "exit_code": -1,
                "stdout": "",
                "stderr": e.to_string()
            }),
        }
    })
    .await
    .unwrap_or_else(|_| json!({ "exit_code": -1, "stdout": "", "stderr": "spawn error" }))
}

pub async fn get_environment_info(cwd: &str, project_id: &str) -> Value {
    let cwd_owned = cwd.to_string();
    let pid_owned = project_id.to_string();
    tokio::task::spawn_blocking(move || {
        let home = dirs::home_dir().unwrap_or_else(|| PathBuf::from("/"));

        // Instructions (project CLAUDE.md or global ~/.claude/CLAUDE.md)
        let proj_claude_md = PathBuf::from(&cwd_owned).join("CLAUDE.md");
        let global_claude_md = home.join(".claude/CLAUDE.md");
        let instructions_path = if proj_claude_md.exists() {
            Some(proj_claude_md)
        } else if global_claude_md.exists() {
            Some(global_claude_md)
        } else {
            None
        };
        let instructions_preview = instructions_path
            .as_ref()
            .and_then(|p| std::fs::read_to_string(p).ok())
            .map(|s| s.chars().take(3000).collect::<String>());

        // Memory (~/.claude/projects/<project_id>/memory/MEMORY.md)
        let mem_path = home
            .join(".claude/projects")
            .join(&pid_owned)
            .join("memory/MEMORY.md");
        let memory_exists = mem_path.exists();
        let memory_preview = if memory_exists {
            std::fs::read_to_string(&mem_path)
                .ok()
                .map(|s| s.chars().take(3000).collect::<String>())
        } else {
            None
        };

        // MCP Connectors from ~/.claude.json, ~/.claude/settings.json, <cwd>/.mcp.json
        let mut connectors: Vec<String> = Vec::new();
        for cfg_path in [
            home.join(".claude.json"),
            home.join(".claude/settings.json"),
            PathBuf::from(&cwd_owned).join(".mcp.json"),
            home.join("Library/Application Support/Claude/claude_desktop_config.json"),
        ] {
            if let Ok(txt) = std::fs::read_to_string(&cfg_path) {
                if let Ok(v) = serde_json::from_str::<Value>(&txt) {
                    if let Some(obj) = v.get("mcpServers").and_then(|m| m.as_object()) {
                        for k in obj.keys() {
                            if !connectors.contains(k) {
                                connectors.push(k.clone());
                            }
                        }
                    }
                }
            }
        }
        connectors.sort();

        json!({
            "instructions_path": instructions_path.map(|p| p.to_string_lossy().to_string()),
            "instructions_preview": instructions_preview,
            "memory_path": if memory_exists { Some(mem_path.to_string_lossy().to_string()) } else { None },
            "memory_preview": memory_preview,
            "connectors": connectors
        })
    })
    .await
    .unwrap_or_else(|_| json!({ "connectors": [] }))
}

/// Claude Code's `idleCompaction` setting (user, then project-independent; default on).
fn idle_compaction_on() -> bool {
    let base = std::env::var_os("CLAUDE_CONFIG_DIR").map(PathBuf::from).unwrap_or_else(|| dirs::home_dir().unwrap_or_default().join(".claude"));
    std::fs::read_to_string(base.join("settings.json"))
        .ok()
        .and_then(|t| serde_json::from_str::<Value>(&t).ok())
        .and_then(|v| v["idleCompaction"].as_bool())
        .unwrap_or(true)
}
