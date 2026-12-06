use crate::sidebar::{self, SidebarModel};
use crate::protocol::{
    ContentBlock, ProjectSummary, SessionRuntimeStatus, SessionSummary, TranscriptMessage,
};
use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::fs::{self, File, OpenOptions};
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::UNIX_EPOCH;

#[derive(Clone, Default)]
struct ProbedMeta {
    cwd: Option<String>,
    git_branch: Option<String>,
    model: Option<String>,
    /// The mode of the session's last prompt (the CLI stamps it on every user record).
    permission_mode: Option<String>,
    custom_title: Option<String>,
    summary: Option<String>,
    first_user_prompt: Option<String>,
    last_prompt: Option<String>,
    context_tokens: u64,
    has_real_message: bool,
    is_sidechain: bool,
    is_subprocess: bool,
}

#[derive(Clone, Default)]
struct DesktopSessionMeta {
    local_id: Option<String>,
    title: Option<String>,
    cwd: Option<String>,
    model: Option<String>,
    effort: Option<String>,
    permission_mode: Option<String>,
    is_archived: bool,
    parent_cli_session_id: Option<String>,
    last_activity_at: Option<i64>,
    /// Sidebar nesting parent as a Claude.app local session id (side session / hand-off),
    /// resolved to a CLI id in the second pass.
    nest_parent_local: Option<String>,
    nest_parent_cli: Option<String>,
    status_category: Option<String>,
    error_recent: bool,
    error_category: Option<String>,
    created_ms: Option<i64>,
    last_activity_ms: i64,
    pr_state: Option<String>,
    pr_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct UiSessionOverride {
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub archived: Option<bool>,
}

/// Title and archive overrides made in the clone. Pins, unread, sections and folds live in
/// the sidebar overlay (sidebar.rs), layered over Claude.app's own sidebar state.
#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct UiStateStore {
    #[serde(default)]
    pub sessions: HashMap<String, UiSessionOverride>,
}

/// Next to the daemon's socket, like the sidebar overlay: a test daemon renaming or archiving
/// a test session never writes the owner's file.
pub fn ui_state_path() -> PathBuf {
    crate::sidebar::private_dir().join("ui-state.json")
}

pub fn load_ui_state() -> UiStateStore {
    fs::read_to_string(ui_state_path())
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default()
}

pub fn save_ui_state(store: &UiStateStore) -> Result<()> {
    let p = ui_state_path();
    if let Some(parent) = p.parent() {
        fs::create_dir_all(parent)?;
    }
    fs::write(p, serde_json::to_string_pretty(store)?)?;
    Ok(())
}

pub fn update_session_override(
    session_id: &str,
    project_id: Option<&str>,
    title: Option<String>,
    archived: Option<bool>,
) -> Result<UiStateStore> {
    let mut store = load_ui_state();
    let entry = store.sessions.entry(session_id.to_string()).or_default();
    if let Some(t) = title.clone() {
        entry.title = Some(t.clone());
        // Also persist standard Claude Code custom-title line into the .jsonl file
        if let Some(pid) = project_id {
            let path = claude_projects_dir()
                .join(pid)
                .join(format!("{}.jsonl", session_id));
            if path.exists() {
                if let Ok(mut f) = OpenOptions::new().append(true).open(&path) {
                    let rec = json!({
                        "type": "custom-title",
                        "customTitle": t,
                        "sessionId": session_id
                    });
                    let _ = writeln!(f, "{}", rec);
                }
            }
        }
    }
    if let Some(a) = archived {
        entry.archived = Some(a);
    }
    save_ui_state(&store)?;
    Ok(store)
}

type ProbeCache = HashMap<PathBuf, (i64, u64, ProbedMeta)>;

fn probe_cache() -> &'static Mutex<ProbeCache> {
    static CACHE: OnceLock<Mutex<ProbeCache>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

pub fn claude_projects_dir() -> PathBuf {
    dirs::home_dir()
        .unwrap_or_else(|| PathBuf::from("/"))
        .join(".claude")
        .join("projects")
}

pub fn encode_project_id(cwd: &str) -> String {
    cwd.replace('/', "-")
}

fn fallback_cwd_from_project_id(project_id: &str) -> String {
    if let Some(rest) = project_id.strip_prefix('-') {
        format!("/{}", rest.replace('-', "/"))
    } else {
        project_id.to_string()
    }
}

fn short_project_name(cwd: &str) -> String {
    Path::new(cwd)
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(cwd)
        .to_string()
}

/// Read-only import of Claude Desktop's local_*.json session metadata
/// so titles, archived state, fork hierarchy, and saved model/effort/permissionMode match 1:1.
fn load_claude_desktop_metadata() -> HashMap<String, DesktopSessionMeta> {
    let mut out = HashMap::new();
    let Some(home) = dirs::home_dir() else {
        return out;
    };
    let root = home.join("Library/Application Support/Claude/claude-code-sessions");
    if !root.exists() {
        return out;
    }

    // First pass: collect local_id -> cli_session_id and raw records
    let mut local_to_cli: HashMap<String, String> = HashMap::new();
    let mut raw_records: Vec<(String, Option<String>, DesktopSessionMeta)> = Vec::new();

    fn walk_json(dir: &Path, files: &mut Vec<PathBuf>) {
        if let Ok(rd) = fs::read_dir(dir) {
            for e in rd.flatten() {
                let p = e.path();
                if p.is_dir() {
                    walk_json(&p, files);
                } else if p.extension().and_then(|s| s.to_str()) == Some("json")
                    && p.file_name()
                        .and_then(|s| s.to_str())
                        .map(|n| n.starts_with("local_"))
                        .unwrap_or(false)
                {
                    files.push(p);
                }
            }
        }
    }

    let mut files = Vec::new();
    walk_json(&root, &mut files);

    for p in files {
        let Ok(txt) = fs::read_to_string(&p) else {
            continue;
        };
        let Ok(v) = serde_json::from_str::<Value>(&txt) else {
            continue;
        };
        let local_id = v
            .get("sessionId")
            .and_then(|x| x.as_str())
            .map(String::from);
        let cli_id = v
            .get("cliSessionId")
            .and_then(|x| x.as_str())
            .or_else(|| v.get("lastAssistantCliSessionId").and_then(|x| x.as_str()))
            .map(String::from);

        let Some(cid) = cli_id else { continue };
        if let Some(lid) = local_id.clone() {
            local_to_cli.insert(lid, cid.clone());
        }

        let forked_from_local = v
            .get("forkedFromSessionId")
            .and_then(|x| x.as_str())
            .map(String::from);

        let title = v
            .get("title")
            .and_then(|x| x.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let cwd = v
            .get("originCwd")
            .and_then(|x| x.as_str())
            .or_else(|| v.get("cwd").and_then(|x| x.as_str()))
            .map(String::from);
        let model = v.get("model").and_then(|x| x.as_str()).map(String::from);
        let effort = v.get("effort").and_then(|x| x.as_str()).map(String::from);
        let permission_mode = v
            .get("permissionMode")
            .and_then(|x| x.as_str())
            .map(String::from);
        let is_archived = v
            .get("isArchived")
            .and_then(|x| x.as_bool())
            .unwrap_or(false);
        let last_activity_at = v
            .get("lastActivityAt")
            .and_then(|x| x.as_i64())
            .map(|ms| if ms > 10_000_000_000 { ms / 1000 } else { ms });

        // Nesting (sidebar family) per Claude.app: a manual `displayParentSessionId` wins
        // ("" = detached); otherwise a side session / hand-off nests under the session that
        // spawned it, unless it is a user fork. Detached sessions stay top level.
        let sf = v.get("spawnedFrom");
        let display_parent = v.get("displayParentSessionId").and_then(|x| x.as_str());
        let detached = v.get("lineageDetached").and_then(|x| x.as_bool()).unwrap_or(false)
            || v.get("detachedFromParentAt").and_then(|x| x.as_str()).map(|s| !s.is_empty()).unwrap_or(false);
        let nest_parent_local = if detached {
            None
        } else if let Some(dp) = display_parent {
            if dp.is_empty() { None } else { Some(dp.to_string()) }
        } else if sf.and_then(|f| f.get("sideSession")).and_then(|x| x.as_bool()).unwrap_or(false)
            && !sf.and_then(|f| f.get("userFork")).and_then(|x| x.as_bool()).unwrap_or(false)
        {
            sf.and_then(|f| f.get("sessionId")).and_then(|x| x.as_str()).map(String::from)
        } else {
            None
        };
        let status_category = v
            .get("postTurnSummary")
            .and_then(|p| p.get("status_category"))
            .and_then(|x| x.as_str())
            .map(String::from);
        let now_ms = chrono::Utc::now().timestamp_millis();
        let error_recent = v.get("error").map(|e| !e.is_null() && e != &Value::Bool(false)).unwrap_or(false)
            && v.get("errorAt").and_then(|x| x.as_i64()).map(|t| now_ms - t < 7 * 24 * 3600 * 1000).unwrap_or(true);
        let last_activity_ms = v.get("lastActivityAt").and_then(|x| x.as_i64()).unwrap_or(0);
        // PR glyph: most important state among the session's PRs (priority table of the
        // original: open < draft < merged < closed; review/conflict states need live data)
        let prs = v.get("prs").and_then(|x| x.as_array()).cloned().unwrap_or_default();
        let pr_rank = |st: &str| match st { "OPEN" => 2, "DRAFT" => 4, "MERGED" => 6, "CLOSED" => 7, _ => 8 };
        let pr_state = prs
            .iter()
            .filter_map(|p| p.get("state").and_then(|x| x.as_str()))
            .min_by_key(|st| pr_rank(st))
            .map(|st| st.to_lowercase());

        raw_records.push((
            cid,
            forked_from_local,
            DesktopSessionMeta {
                local_id,
                title,
                cwd,
                model,
                effort,
                permission_mode,
                is_archived,
                parent_cli_session_id: None,
                last_activity_at,
                nest_parent_local,
                nest_parent_cli: None,
                status_category,
                error_recent,
                created_ms: v.get("createdAt").and_then(|x| x.as_i64()),
                error_category: v.get("errorCategory").and_then(|x| x.as_str()).map(String::from),
                last_activity_ms,
                pr_state,
                pr_count: prs.len(),
            },
        ));
    }

    for (cid, forked_local, mut meta) in raw_records {
        if let Some(fl) = forked_local {
            if let Some(parent_cid) = local_to_cli.get(&fl) {
                if parent_cid != &cid {
                    meta.parent_cli_session_id = Some(parent_cid.clone());
                }
            }
        }
        if let Some(nl) = meta.nest_parent_local.clone() {
            if let Some(parent_cid) = local_to_cli.get(&nl) {
                if parent_cid != &cid {
                    meta.nest_parent_cli = Some(parent_cid.clone());
                }
            }
        }
        out.insert(cid, meta);
    }

    out
}

struct FileEntryTask {
    project_id: String,
    session_id: String,
    path: PathBuf,
    size_bytes: u64,
    mtime: i64,
}

pub fn scan_all_sessions(
    status_map: &HashMap<String, (SessionRuntimeStatus, bool)>,
    include_archived: bool,
) -> Result<(Vec<ProjectSummary>, Vec<SessionSummary>, SidebarModel)> {
    let root = claude_projects_dir();
    let ui_state = load_ui_state();
    let model = sidebar::load_model();
    if !root.exists() {
        return Ok((Vec::new(), Vec::new(), model));
    }

    let desktop_meta = load_claude_desktop_metadata();

    let mut tasks: Vec<FileEntryTask> = Vec::new();
    for entry in fs::read_dir(&root).with_context(|| format!("read_dir {:?}", root))? {
        let entry = match entry {
            Ok(e) => e,
            Err(_) => continue,
        };
        let proj_path = entry.path();
        if !proj_path.is_dir() {
            continue;
        }
        let project_id = match entry.file_name().to_str() {
            Some(s) if !s.starts_with('.') => s.to_string(),
            _ => continue,
        };
        let read_proj = match fs::read_dir(&proj_path) {
            Ok(r) => r,
            Err(_) => continue,
        };

        for file_entry in read_proj.flatten() {
            let path = file_entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("jsonl") {
                continue;
            }
            let session_id = match path.file_stem().and_then(|s| s.to_str()) {
                Some(s) if !s.is_empty() && !s.starts_with("agent-") => s.to_string(),
                _ => continue,
            };
            let meta = match file_entry.metadata() {
                Ok(m) => m,
                Err(_) => continue,
            };
            let size_bytes = meta.len();
            if size_bytes == 0 {
                continue;
            }
            let mtime = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_secs() as i64)
                .unwrap_or(0);

            tasks.push(FileEntryTask {
                project_id: project_id.clone(),
                session_id,
                path,
                size_bytes,
                mtime,
            });
        }
    }

    let mut cached_results: Vec<Option<ProbedMeta>> = vec![None; tasks.len()];
    let mut misses: Vec<usize> = Vec::new();
    {
        let cache = probe_cache().lock().unwrap();
        for (i, t) in tasks.iter().enumerate() {
            if let Some((cm, cs, meta)) = cache.get(&t.path) {
                if *cm == t.mtime && *cs == t.size_bytes {
                    cached_results[i] = Some(meta.clone());
                    continue;
                }
            }
            misses.push(i);
        }
    }

    if !misses.is_empty() {
        let threads = std::thread::available_parallelism()
            .map(|n| n.get().min(8))
            .unwrap_or(4);
        let chunk_size = (misses.len() + threads - 1) / threads;
        let mut probed_pairs: Vec<(usize, ProbedMeta)> = Vec::with_capacity(misses.len());

        std::thread::scope(|s| {
            let mut handles = Vec::new();
            for chunk in misses.chunks(chunk_size.max(1)) {
                let tasks_ref = &tasks;
                handles.push(s.spawn(move || {
                    chunk
                        .iter()
                        .map(|&idx| {
                            let t = &tasks_ref[idx];
                            (idx, probe_session_file(&t.path, t.size_bytes))
                        })
                        .collect::<Vec<_>>()
                }));
            }
            for h in handles {
                if let Ok(part) = h.join() {
                    probed_pairs.extend(part);
                }
            }
        });

        let mut cache = probe_cache().lock().unwrap();
        for (idx, meta) in probed_pairs {
            let t = &tasks[idx];
            cache.insert(t.path.clone(), (t.mtime, t.size_bytes, meta.clone()));
            cached_results[idx] = Some(meta);
        }
    }

    let mut proj_cwd_map: HashMap<String, String> = HashMap::new();
    for (t, meta_opt) in tasks.iter().zip(cached_results.iter()) {
        if let Some(meta) = meta_opt {
            if let Some(cwd) = &meta.cwd {
                if !cwd.contains("scratch-workspaces") {
                    proj_cwd_map
                        .entry(t.project_id.clone())
                        .or_insert_with(|| cwd.clone());
                }
            }
        }
    }

    // Count children per parent session
    let mut fork_counts: HashMap<String, usize> = HashMap::new();
    for dm in desktop_meta.values() {
        if let Some(pid) = &dm.parent_cli_session_id {
            *fork_counts.entry(pid.clone()).or_insert(0) += 1;
        }
    }

    // Sessions Clust started from another session (start_session, hand-off) nest under it, as
    // Claude.app nests its side sessions; Claude.app's own lineage (desktop_meta) comes first.
    let started_by = crate::host_mcp::started_by();
    // What Clust last sent each session with (session_mgr store_settings).
    let stored = crate::session_mgr::all_stored_settings();

    let mut sessions = Vec::with_capacity(tasks.len());
    let mut projects_map: HashMap<String, ProjectSummary> = HashMap::new();

    for (t, meta_opt) in tasks.into_iter().zip(cached_results.into_iter()) {
        let probed = meta_opt.unwrap_or_default();
        let dmeta = desktop_meta.get(&t.session_id);
        let ov = ui_state.sessions.get(&t.session_id);

        let is_archived = ov
            .and_then(|o| o.archived)
            .unwrap_or_else(|| dmeta.map(|d| d.is_archived).unwrap_or(false));
        if is_archived && !include_archived {
            continue;
        }

        let (status, has_pending_permission) = status_map
            .get(&t.session_id)
            .cloned()
            .unwrap_or((SessionRuntimeStatus::Hibernated, false));

        // Skip empty/stub/sidechain/programmatic-subprocess JSONL files that have no desktop metadata
        if dmeta.is_none()
            && ov.is_none()
            && status == SessionRuntimeStatus::Hibernated
            && (probed.is_sidechain || probed.is_subprocess || !probed.has_real_message)
        {
            continue;
        }

        let cwd = dmeta
            .and_then(|d| d.cwd.clone())
            .or(probed.cwd)
            .or_else(|| proj_cwd_map.get(&t.project_id).cloned())
            .unwrap_or_else(|| fallback_cwd_from_project_id(&t.project_id));

        let proj_short = short_project_name(&cwd);
        let title = ov
            .and_then(|o| o.title.clone())
            .or_else(|| dmeta.and_then(|d| d.title.clone()))
            .or(probed.custom_title)
            .or(probed.summary)
            .or(probed.first_user_prompt)
            .or(probed.last_prompt)
            .unwrap_or_else(|| proj_short.clone());

        let updated_at = dmeta
            .and_then(|d| d.last_activity_at)
            .map(|ts| ts.max(t.mtime))
            .unwrap_or(t.mtime);

        let proj_entry = projects_map
            .entry(t.project_id.clone())
            .or_insert_with(|| {
                let pcwd = proj_cwd_map
                    .get(&t.project_id)
                    .cloned()
                    .unwrap_or_else(|| cwd.clone());
                ProjectSummary {
                    project_id: t.project_id.clone(),
                    name: short_project_name(&pcwd),
                    cwd: pcwd,
                    session_count: 0,
                    last_updated: 0,
                }
            });
        proj_entry.session_count += 1;
        if updated_at > proj_entry.last_updated {
            proj_entry.last_updated = updated_at;
        }

        let fork_count = fork_counts.get(&t.session_id).copied().unwrap_or(0);

        // Sidebar identity: Claude.app keys everything by "code:<local session id>"
        let key = format!(
            "code:{}",
            dmeta.and_then(|d| d.local_id.as_deref()).unwrap_or(&t.session_id)
        );
        let is_pinned = model.pinned.contains(&key);
        let is_unread = model.unread.contains(&key);
        let section_name = model
            .assignments
            .get(&key)
            .and_then(|sid| model.sections.iter().find(|s| &s.id == sid))
            .map(|s| s.name.clone());
        // Status dot (Claude.app priority: error > awaiting > running > unread). Running is
        // live state and is added by the app. A needs-input/failed dot stays until the user
        // acknowledges it ("Mark as completed") after the last activity.
        let acked_after = model.acked.get(&key).map(|a| *a >= dmeta.map(|d| d.last_activity_ms).unwrap_or(0)).unwrap_or(false);
        let error_dot = dmeta.map(|d| d.error_recent).unwrap_or(false) && !acked_after;
        let dot = if error_dot {
            Some("error".to_string())
        } else if dmeta.and_then(|d| d.status_category.as_deref()) == Some("blocked") && !acked_after {
            Some("awaiting".to_string())
        } else if is_unread {
            Some("ready".to_string())
        } else {
            None
        };

        // Clust's record and Claude.app's: the newer one says what the session was last set to,
        // the other fills what it lacks; the transcript is the last resort.
        let st = stored.get(&t.session_id);
        let clust_newer = st.is_some_and(|st| st.updated_ms.unwrap_or(0) >= dmeta.map(|d| d.last_activity_ms).unwrap_or(0));
        let pick = |a: Option<String>, b: Option<String>| if clust_newer { a.or(b) } else { b.or(a) };
        let model = pick(st.and_then(|s| s.model.clone()), dmeta.and_then(|d| d.model.clone())).or(probed.model.clone());
        let effort = pick(st.and_then(|s| s.effort.clone()), dmeta.and_then(|d| d.effort.clone()));
        let permission_mode = pick(st.and_then(|s| s.permission_mode.clone()), dmeta.and_then(|d| d.permission_mode.clone()))
            .or_else(|| probed.permission_mode.clone());
        let fast_mode = st.and_then(|s| s.fast_mode);
        let nest_parent = dmeta
            .and_then(|d| d.nest_parent_cli.clone())
            .or_else(|| started_by.get(&t.session_id).filter(|p| **p != t.session_id).cloned());
        sessions.push(SessionSummary {
            session_id: t.session_id,
            local_session_id: dmeta.and_then(|d| d.local_id.clone()),
            project_id: t.project_id,
            project_name: short_project_name(&cwd),
            cwd,
            title: truncate_title(&title, 110),
            git_branch: probed.git_branch,
            model,
            effort,
            fast_mode,
            permission_mode,
            parent_session_id: dmeta.and_then(|d| d.parent_cli_session_id.clone()),
            section: section_name,
            is_pinned,
            is_unread,
            nest_parent_session_id: nest_parent,
            dot,
            created_at: dmeta.and_then(|d| d.created_ms),
            error_category: if error_dot { dmeta.and_then(|d| d.error_category.clone()) } else { None },
            pr_state: dmeta.and_then(|d| d.pr_state.clone()),
            pr_count: dmeta.map(|d| d.pr_count).unwrap_or(0),
            key: key.clone(),
            is_archived,
            fork_count,
            updated_at,
            size_bytes: t.size_bytes,
            context_tokens: probed.context_tokens,
            status,
            has_pending_permission,
        });
    }

    sessions.sort_by(|a, b| {
        b.is_pinned
            .cmp(&a.is_pinned)
            .then_with(|| b.updated_at.cmp(&a.updated_at))
    });
    let mut projects: Vec<ProjectSummary> = projects_map.into_values().collect();
    projects.sort_by(|a, b| b.last_updated.cmp(&a.last_updated));

    Ok((projects, sessions, model))
}

fn probe_session_file(path: &Path, size_bytes: u64) -> ProbedMeta {
    let mut out = ProbedMeta::default();
    let mut file = match File::open(path) {
        Ok(f) => f,
        Err(_) => return out,
    };

    const SLICE: usize = 48 * 1024;

    let head_len = (size_bytes as usize).min(SLICE);
    let mut head_buf = vec![0u8; head_len];
    if file.read_exact(&mut head_buf).is_ok() {
        let head_str = String::from_utf8_lossy(&head_buf);
        for line in head_str.lines() {
            extract_meta_from_line(line, &mut out, false);
        }
    }

    if size_bytes as usize > SLICE {
        let start = size_bytes.saturating_sub(SLICE as u64);
        if file.seek(SeekFrom::Start(start)).is_ok() {
            let mut tail_buf = Vec::with_capacity(SLICE);
            if file.read_to_end(&mut tail_buf).is_ok() {
                let tail_str = String::from_utf8_lossy(&tail_buf);
                for line in tail_str.lines().skip(1) {
                    extract_meta_from_line(line, &mut out, true);
                }
            }
        }
    }

    out
}

fn extract_meta_from_line(line: &str, out: &mut ProbedMeta, is_tail: bool) {
    let trimmed = line.trim();
    if !trimmed.starts_with('{') || !trimmed.ends_with('}') {
        return;
    }
    let val: Value = match serde_json::from_str(trimmed) {
        Ok(v) => v,
        Err(_) => return,
    };

    if let Some(cwd) = val.get("cwd").and_then(|v| v.as_str()) {
        if !cwd.is_empty() && (out.cwd.is_none() || is_tail) {
            out.cwd = Some(cwd.to_string());
        }
    }
    if let Some(branch) = val.get("gitBranch").and_then(|v| v.as_str()) {
        if !branch.is_empty() && branch != "HEAD" && (out.git_branch.is_none() || is_tail) {
            out.git_branch = Some(branch.to_string());
        }
    }

    if val.get("isSidechain").and_then(|v| v.as_bool()) == Some(true) {
        out.is_sidechain = true;
    }
    // Lines come in file order (head, then tail), so the last mode seen is the latest one.
    if let Some(m) = val.get("permissionMode").and_then(|v| v.as_str()).filter(|m| !m.is_empty()) {
        out.permission_mode = Some(m.to_string());
    }

    let typ = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
    match typ {
        "queue-operation" => {
            // Headless `claude -p` backend calls enqueue immediately before any human prompt
            if !is_tail && !out.has_real_message && out.custom_title.is_none() && out.summary.is_none() {
                out.is_subprocess = true;
            }
        }
        "derived-from" => {
            if let Some(arr) = val.get("sessions").and_then(|v| v.as_array()) {
                if arr
                    .iter()
                    .any(|s| s.get("via").and_then(|v| v.as_str()) == Some("subprocess"))
                {
                    out.is_subprocess = true;
                }
            }
        }
        "custom-title" => {
            if let Some(t) = val.get("customTitle").and_then(|v| v.as_str()) {
                if !t.trim().is_empty() {
                    out.custom_title = Some(t.trim().to_string());
                }
            }
        }
        "summary" => {
            if let Some(s) = val.get("summary").and_then(|v| v.as_str()) {
                if !s.trim().is_empty() {
                    out.summary = Some(s.trim().to_string());
                }
            }
        }
        "last-prompt" => {
            if let Some(p) = val.get("lastPrompt").and_then(|v| v.as_str()) {
                let clean = clean_prompt_preview(p);
                if !clean.is_empty() {
                    out.last_prompt = Some(clean);
                }
            }
        }
        "user" => {
            if let Some(clean) = extract_clean_user_prompt(&val) {
                out.has_real_message = true;
                if out.first_user_prompt.is_none() {
                    out.first_user_prompt = Some(clean);
                }
            }
        }
        "assistant" => {
            out.has_real_message = true;
            if let Some(msg) = val.get("message") {
                if let Some(m) = msg.get("model").and_then(|v| v.as_str()) {
                    if !m.is_empty() {
                        out.model = Some(m.to_string());
                    }
                }
                if let Some(u) = msg.get("usage") {
                    let inp = u.get("input_tokens").and_then(|v| v.as_u64()).unwrap_or(0);
                    let cr = u
                        .get("cache_read_input_tokens")
                        .and_then(|v| v.as_u64())
                        .unwrap_or(0);
                    let cc = u
                        .get("cache_creation_input_tokens")
                        .and_then(|v| v.as_u64())
                        .unwrap_or(0);
                    let total = inp + cr + cc;
                    if total > 0 {
                        out.context_tokens = total;
                    }
                }
            }
        }
        _ => {}
    }
}

fn extract_clean_user_prompt(val: &Value) -> Option<String> {
    let content = val.get("message")?.get("content")?;
    if let Some(s) = content.as_str() {
        let clean = clean_prompt_preview(s);
        if !clean.is_empty() {
            return Some(clean);
        }
        return None;
    }
    if let Some(arr) = content.as_array() {
        for item in arr {
            if item.get("type").and_then(|t| t.as_str()) == Some("text") {
                if let Some(t) = item.get("text").and_then(|t| t.as_str()) {
                    let clean = clean_prompt_preview(t);
                    if !clean.is_empty() {
                        return Some(clean);
                    }
                }
            }
        }
    }
    None
}

fn clean_prompt_preview(raw: &str) -> String {
    let mut s = raw.trim().to_string();
    for tag in ["<command-message>", "<local-command-stdout>", "<system-reminder>"] {
        if s.starts_with(tag) {
            if let Some(idx) = s.find('\n') {
                s = s[idx + 1..].trim().to_string();
            }
        }
    }
    s.lines()
        .map(str::trim)
        .find(|l| {
            !l.is_empty()
                && !l.starts_with('<')
                && !l.starts_with('{')
                && !l.starts_with('[')
                && !l.starts_with("Linked sessions now")
                && !l.starts_with("Base directory for this skill")
                && !l.starts_with("Background (from the session")
        })
        .unwrap_or("")
        .to_string()
}

fn truncate_title(s: &str, max_chars: usize) -> String {
    let single_line = s.replace(['\n', '\r', '\t'], " ");
    let trimmed = single_line.trim();
    if trimmed.chars().count() <= max_chars {
        trimmed.to_string()
    } else {
        let mut out: String = trimmed.chars().take(max_chars.saturating_sub(1)).collect();
        out.push('…');
        out
    }
}

/// The transcript, or its last `tail_limit` messages, and whether older messages exist beyond it
/// (the app loads them page by page when the reader scrolls to the top).
pub fn load_transcript(
    project_id: &str,
    session_id: &str,
    tail_limit: Option<usize>,
) -> Result<(Vec<TranscriptMessage>, bool)> {
    let (messages, has_more) = load_transcript_jsonl(project_id, session_id, tail_limit)?;
    Ok((with_cwd_moves(messages, session_id, tail_limit.is_some()), has_more))
}

fn with_cwd_moves(mut messages: Vec<TranscriptMessage>, session_id: &str, windowed: bool) -> Vec<TranscriptMessage> {
    let tail_limit = windowed.then_some(0usize);
    let floor = messages.iter().find_map(|m| m.timestamp.clone());
    for mv in desktop_cwd_moves(session_id) {
        let ts = mv.timestamp.clone().unwrap_or_default();
        if tail_limit.is_some() && floor.as_deref().map(|f| ts.as_str() < f).unwrap_or(false) {
            continue;
        }
        let at = messages
            .iter()
            .position(|m| m.timestamp.as_deref().map(|t| t > ts.as_str()).unwrap_or(false))
            .unwrap_or(messages.len());
        messages.insert(at, mv);
    }
    messages
}

/// The project folder that holds `<session_id>.jsonl`.
pub fn find_project_of_session(session_id: &str) -> Option<String> {
    let file = format!("{}.jsonl", session_id);
    for d in fs::read_dir(claude_projects_dir()).ok()?.flatten() {
        if d.path().join(&file).exists() {
            return d.file_name().to_str().map(String::from);
        }
    }
    None
}

/// Messages from `BEFORE` before the record `uuid` to the end of the session, and whether older
/// ones exist: a tail load that reaches back far enough to hold the record (docs/SEARCH.md).
/// The third value is the id of the message that holds the record (differs from `uuid` for the
/// later parts of a streamed reply). An unknown uuid falls back to the normal tail of `tail_limit`.
pub fn load_transcript_around(
    project_id: &str,
    session_id: &str,
    uuid: &str,
    tail_limit: Option<usize>,
) -> Result<(Vec<TranscriptMessage>, bool, Option<String>)> {
    const BEFORE: usize = 30;
    let path = claude_projects_dir().join(project_id).join(format!("{}.jsonl", session_id));
    if !path.exists() {
        return Ok((Vec::new(), false, None));
    }
    let file_len = fs::metadata(&path).with_context(|| format!("stat {:?}", path))?.len();
    let mut window: u64 = 4 * 1024 * 1024;
    loop {
        let start = file_len.saturating_sub(window);
        let (mut messages, pos) = parse_transcript_indexed(&path, start)?;
        match pos.get(uuid).copied() {
            // the first parsed message may straddle the window start: need real room before the hit
            Some(p) if start == 0 || p > BEFORE => {
                let from = p.saturating_sub(BEFORE);
                messages.drain(..from);
                let has_more = from > 0 || start > 0;
                // a reply streamed in parts is one message under its first record's id
                let target = messages.get(p - from).map(|m| m.id.clone());
                return Ok((with_cwd_moves(messages, session_id, true), has_more, target));
            }
            _ if start == 0 => {
                let (m, h) = load_transcript(project_id, session_id, tail_limit)?;
                return Ok((m, h, None));
            }
            _ => window = window.saturating_mul(4),
        }
    }
}

fn load_transcript_jsonl(
    project_id: &str,
    session_id: &str,
    tail_limit: Option<usize>,
) -> Result<(Vec<TranscriptMessage>, bool)> {
    let path = claude_projects_dir()
        .join(project_id)
        .join(format!("{}.jsonl", session_id));

    if !path.exists() {
        return Ok((Vec::new(), false));
    }

    let file_len = fs::metadata(&path)
        .with_context(|| format!("stat {:?}", path))?
        .len();

    // Without a limit the caller wants everything: one forward pass.
    let Some(limit) = tail_limit else {
        return Ok((parse_transcript_from(&path, 0)?, false));
    };

    // Session files grow to hundreds of MB, but the UI only needs the last `limit`
    // messages. Parse a tail window and widen it (x4) until it holds strictly more
    // than `limit` messages: the extra one absorbs an assistant message whose
    // streamed parts straddle the window start, so every message we return is whole.
    let mut window: u64 = 2 * 1024 * 1024;
    loop {
        let start = file_len.saturating_sub(window);
        let mut messages = parse_transcript_from(&path, start)?;
        if start == 0 || messages.len() > limit {
            let has_more = messages.len() > limit;
            if has_more {
                let cut = messages.len() - limit;
                messages.drain(..cut);
            }
            return Ok((messages, has_more));
        }
        window = window.saturating_mul(4);
    }
}

/// Parse transcript records starting at byte `offset`. A non-zero offset usually
/// lands mid-line, so the first partial line is skipped.
fn parse_transcript_from(path: &Path, offset: u64) -> Result<Vec<TranscriptMessage>> {
    Ok(parse_transcript_indexed(path, offset)?.0)
}

/// Like `parse_transcript_from`, plus where each record uuid ended up in the returned messages
/// (an assistant reply streamed as several records is one message, so all its uuids map to it).
fn parse_transcript_indexed(path: &Path, offset: u64) -> Result<(Vec<TranscriptMessage>, HashMap<String, usize>)> {
    let mut file = File::open(path).with_context(|| format!("open {:?}", path))?;
    if offset > 0 {
        file.seek(SeekFrom::Start(offset))?;
    }
    let mut reader = BufReader::with_capacity(256 * 1024, file);
    if offset > 0 {
        let mut skipped = Vec::new();
        reader.read_until(b'\n', &mut skipped)?;
    }

    // Every message parsed, in file order, never removed; `visible` holds the indices the
    // conversation shows now. A rewind marker cuts `visible`; an undo marker (its leaf lies after
    // the end of `visible`) puts back what the marker before it cut.
    let mut all: Vec<TranscriptMessage> = Vec::new();
    let mut visible: Vec<usize> = Vec::new();
    let mut last_cut: Vec<usize> = Vec::new();
    let mut assistant_id_to_idx: HashMap<String, usize> = HashMap::new();
    // How many messages existed right after each record, by record uuid: where a rewind cuts.
    let mut len_after: HashMap<String, usize> = HashMap::new();
    let mut rec_idx: HashMap<String, usize> = HashMap::new();

    for line_res in reader.lines() {
        let line = match line_res {
            Ok(l) => l,
            Err(_) => continue,
        };
        if line.is_empty() || !line.starts_with('{') {
            continue;
        }
        let val: Value = match serde_json::from_str(&line) {
            Ok(v) => v,
            Err(_) => continue,
        };
        if let Some(cut) = rewind_cut(&val, &len_after) {
            let end = visible.last().map(|i| i + 1).unwrap_or(0);
            if cut <= end {
                last_cut = visible.iter().copied().filter(|i| *i >= cut).collect();
                visible.retain(|i| *i < cut);
            } else {
                // Undo: nothing was added after the marker being undone, so what it cut comes back.
                let back: Vec<usize> = last_cut.iter().copied().filter(|i| *i < cut).collect();
                visible.extend(back);
                last_cut.clear();
            }
            continue;
        }
        if let Some(msg) = parse_jsonl_record(&val) {
            // Streamed parts of one assistant reply share the API message id: one message.
            let api_id = (msg.role == "assistant")
                .then(|| val.get("message").and_then(|m| m.get("id")).and_then(|v| v.as_str()))
                .flatten()
                .map(|s| s.to_string());
            let ruuid = val.get("uuid").and_then(|v| v.as_str()).map(|s| s.to_string());
            match api_id.as_ref().and_then(|aid| assistant_id_to_idx.get(aid)).copied() {
                Some(i) => {
                    all[i].blocks.extend(msg.blocks);
                    if let Some(u) = ruuid {
                        rec_idx.insert(u, i);
                    }
                }
                None => {
                    if let Some(aid) = api_id {
                        assistant_id_to_idx.insert(aid, all.len());
                    }
                    if let Some(u) = ruuid {
                        rec_idx.insert(u, all.len());
                    }
                    visible.push(all.len());
                    last_cut.clear();
                    all.push(msg);
                }
            }
        }
        if let Some(u) = val.get("uuid").and_then(|v| v.as_str()) {
            len_after.insert(u.to_string(), all.len());
        }
    }

    let pos_of: HashMap<usize, usize> = visible.iter().enumerate().map(|(p, i)| (*i, p)).collect();
    let uuid_pos: HashMap<String, usize> =
        rec_idx.into_iter().filter_map(|(u, i)| pos_of.get(&i).map(|p| (u, *p))).collect();
    let mut taken: Vec<Option<TranscriptMessage>> = all.into_iter().map(Some).collect();
    let messages: Vec<TranscriptMessage> = visible.into_iter().filter_map(|i| taken[i].take()).collect();
    Ok((messages, uuid_pos))
}

/// Where a rewind cuts the messages parsed so far, when `val` is the CLI's rewind marker.
///
/// Why (2026-12-03): `rewind_conversation` deletes nothing. The CLI appends
/// `{"type":"last-prompt","leafUuid":L,"explicit":true,"rewound":true}` and resumes from record L
/// (null: from the start). Everything written after L and before the marker left the
/// conversation, so the transcript keeps only the messages that existed right after L; a reopened
/// session showed the rewound turn again before this. A full parentUuid-chain rebuild was measured
/// first and rejected: on 74 of 1862 local transcripts the chain breaks (parents never written),
/// which would have hidden thousands of real messages. If L lies before the parsed window, the
/// window holds nothing that survived.
///
/// Undo (2026-12-03, docs/re/08): `undo_rewind` appends the same marker with the old leaf, so a
/// leaf after the end of what is shown means "bring back what the last marker cut".
fn rewind_cut(val: &Value, len_after: &HashMap<String, usize>) -> Option<usize> {
    if val.get("type").and_then(|v| v.as_str()) != Some("last-prompt")
        || val.get("rewound").and_then(|v| v.as_bool()) != Some(true)
    {
        return None;
    }
    let leaf = val.get("leafUuid").and_then(|v| v.as_str());
    Some(leaf.and_then(|l| len_after.get(l).copied()).unwrap_or(0))
}

fn strip_harness_tags(raw: &str) -> String {
    let mut s = raw.to_string();
    for tag in ["system-reminder", "command-message", "local-command-caveat"] {
        let open = format!("<{}>", tag);
        let close = format!("</{}>", tag);
        while let Some(start) = s.find(&open) {
            if let Some(rel_end) = s[start..].find(&close) {
                let end = start + rel_end + close.len();
                s.replace_range(start..end, "");
            } else {
                break;
            }
        }
    }
    s.trim().to_string()
}

/// Text a system record carries for the reader, taken from whichever field the record
/// uses (no per-subtype table): `content`, the formatted error, a refusal explanation or
/// the hook errors. Wrapper tags such as `<local-command-stdout>` are removed.
fn notice_text(val: &Value) -> String {
    let pick = |v: Option<&Value>| v.and_then(|x| x.as_str()).map(str::trim).filter(|s| !s.is_empty()).map(String::from);
    let mut text = pick(val.get("content"))
        .or_else(|| pick(val.get("error").and_then(|e| e.get("formatted"))))
        .or_else(|| pick(val.get("apiRefusalExplanation")))
        .or_else(|| {
            let errs: Vec<String> = val
                .get("hookErrors")
                .and_then(|e| e.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
                .unwrap_or_default();
            if errs.is_empty() { None } else { Some(errs.join("\n")) }
        })
        .unwrap_or_default();
    if text.starts_with('<') {
        if let Some(close) = text.find('>') {
            let tag = &text[1..close];
            let end = format!("</{}>", tag);
            if !tag.is_empty() && !tag.contains(' ') && text.ends_with(&end) {
                text = text[close + 1..text.len() - end.len()].trim().to_string();
            }
        }
    }
    text
}

/// Drop bookkeeping and bulk from a record so only data a row could show remains.
fn prune_notice_data(v: &Value) -> Value {
    const BOOKKEEPING: [&str; 12] = [
        "parentUuid", "logicalParentUuid", "uuid", "sessionId", "cwd", "userType", "entrypoint",
        "version", "gitBranch", "slug", "isSidechain", "isMeta",
    ];
    match v {
        Value::Object(m) => Value::Object(
            m.iter()
                .filter(|(k, _)| !BOOKKEEPING.contains(&k.as_str()))
                .filter(|(_, x)| !matches!(x, Value::Array(a) if a.len() > 16))
                .filter(|(_, x)| !matches!(x, Value::String(s) if s.len() > 4000))
                .map(|(k, x)| (k.clone(), prune_notice_data(x)))
                .collect(),
        ),
        _ => v.clone(),
    }
}

fn parse_system_record(val: &Value) -> Option<TranscriptMessage> {
    let subtype = val.get("subtype")?.as_str()?.to_string();
    let text = notice_text(val);
    if text.is_empty() {
        return None;
    }
    Some(TranscriptMessage {
        id: val.get("uuid").and_then(|u| u.as_str()).unwrap_or("").to_string(),
        role: "system".to_string(),
        timestamp: val.get("timestamp").and_then(|t| t.as_str()).map(String::from),
        model: None,
        parent_tool_use_id: None,
        blocks: vec![ContentBlock::Notice {
            subtype,
            level: val.get("level").and_then(|l| l.as_str()).unwrap_or("").to_string(),
            text,
            data: prune_notice_data(val),
        }],
    })
}

/// `cwdMoves` of the desktop app's session metadata (not in the jsonl): "Session moved to".
fn desktop_cwd_moves(session_id: &str) -> Vec<TranscriptMessage> {
    let Some(home) = dirs::home_dir() else { return Vec::new() };
    let root = home.join("Library/Application Support/Claude/claude-code-sessions");
    let mut out = Vec::new();
    let mut stack = vec![root];
    while let Some(dir) = stack.pop() {
        let Ok(rd) = fs::read_dir(&dir) else { continue };
        for e in rd.flatten() {
            let p = e.path();
            if p.is_dir() {
                stack.push(p);
                continue;
            }
            let named = p.file_name().and_then(|n| n.to_str()).map(|n| n.starts_with("local_") && n.ends_with(".json")).unwrap_or(false);
            if !named {
                continue;
            }
            let Ok(txt) = fs::read_to_string(&p) else { continue };
            if !txt.contains(session_id) || !txt.contains("cwdMoves") {
                continue;
            }
            let Ok(v) = serde_json::from_str::<Value>(&txt) else { continue };
            let matches = ["cliSessionId", "lastAssistantCliSessionId"]
                .iter()
                .any(|k| v.get(*k).and_then(|x| x.as_str()) == Some(session_id));
            if !matches {
                continue;
            }
            for mv in v.get("cwdMoves").and_then(|m| m.as_array()).cloned().unwrap_or_default() {
                let Some(at) = mv.get("at").and_then(|a| a.as_i64()) else { continue };
                let dir_s = mv.get("directory").and_then(|d| d.as_str()).unwrap_or("").to_string();
                let secs = at.div_euclid(1000);
                let ts = chrono_like_iso(secs, at.rem_euclid(1000));
                out.push(TranscriptMessage {
                    id: format!("cwdMove:{}", at),
                    role: "system".to_string(),
                    timestamp: Some(ts),
                    model: None,
                    parent_tool_use_id: None,
                    blocks: vec![ContentBlock::Notice {
                        subtype: "cwd_move".to_string(),
                        level: "info".to_string(),
                        text: dir_s,
                        data: mv.clone(),
                    }],
                });
            }
        }
    }
    out
}

/// ISO-8601 UTC string from unix seconds (no chrono dependency).
fn chrono_like_iso(secs: i64, ms: i64) -> String {
    let days = secs.div_euclid(86400);
    let rem = secs.rem_euclid(86400);
    // civil-from-days (Howard Hinnant)
    let z = days + 719468;
    let era = z.div_euclid(146097);
    let doe = z.rem_euclid(146097);
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = if m <= 2 { y + 1 } else { y };
    format!("{:04}-{:02}-{:02}T{:02}:{:02}:{:02}.{:03}Z", y, m, d, rem / 3600, (rem % 3600) / 60, rem % 60, ms)
}

/// The `<task-notification>` message the CLI writes to the transcript when a background task
/// ends, built from the stream's `system/task_notification` event.
///
/// Why (2026-12-06): the CLI streams only the event; the message itself goes to the transcript
/// file (a queued prompt, not replayed on stdout), so a live session showed no "Background
/// command completed" row until it was reopened. Across 1535 such records in 600 local
/// transcripts every one belongs to a task that fired this event (background Bash and Agent
/// calls, Bash moved to the background, Monitor, Workflow, SendMessage), so the live message
/// stands for the one the file gets; a reload replaces it with the file's record.
pub fn task_notification_message(val: &Value) -> Option<TranscriptMessage> {
    let task_id = val.get("task_id")?.as_str()?;
    let field = |k: &str| val.get(k).and_then(|v| v.as_str()).filter(|s| !s.is_empty());
    let mut text = format!("<task-notification>\n<task-id>{task_id}</task-id>\n");
    if let Some(t) = field("tool_use_id") {
        text += &format!("<tool-use-id>{t}</tool-use-id>\n");
    }
    if let Some(f) = field("output_file") {
        text += &format!("<output-file>{f}</output-file>\n");
    }
    text += &format!("<status>{}</status>\n", field("status").unwrap_or("completed"));
    if let Some(s) = field("summary") {
        text += &format!("<summary>{s}</summary>\n");
    }
    text += "</task-notification>";
    Some(TranscriptMessage {
        id: field("uuid").map(String::from).unwrap_or_else(|| format!("task-notification-{task_id}")),
        role: "user".into(),
        timestamp: None,
        model: None,
        parent_tool_use_id: field("parent_tool_use_id").map(String::from),
        blocks: vec![ContentBlock::Text { text }],
    })
}

pub fn parse_jsonl_record(val: &Value) -> Option<TranscriptMessage> {
    let typ = val.get("type")?.as_str()?;
    if typ == "system" {
        return parse_system_record(val);
    }
    if typ != "user" && typ != "assistant" {
        return None;
    }
    if val.get("isMeta").and_then(|v| v.as_bool()) == Some(true) {
        return None;
    }
    // The compaction summary the CLI injects as a user turn; the `compact_boundary` notice
    // is the row that stands for it.
    if val.get("isCompactSummary").and_then(|v| v.as_bool()) == Some(true) {
        return None;
    }

    let msg_obj = val.get("message")?;
    let role = msg_obj
        .get("role")
        .and_then(|r| r.as_str())
        .unwrap_or(typ)
        .to_string();
    let id = val
        .get("uuid")
        .and_then(|u| u.as_str())
        .or_else(|| msg_obj.get("id").and_then(|i| i.as_str()))
        .unwrap_or("")
        .to_string();
    let timestamp = val
        .get("timestamp")
        .and_then(|t| t.as_str())
        .map(|s| s.to_string());
    let model = msg_obj
        .get("model")
        .and_then(|m| m.as_str())
        .map(|s| s.to_string());
    let parent_tool_use_id = val
        .get("parent_tool_use_id")
        .and_then(|p| p.as_str())
        .map(|s| s.to_string());

    let content = msg_obj.get("content")?;
    let mut blocks = Vec::new();

    if let Some(s) = content.as_str() {
        let cleaned = if role == "user" { strip_harness_tags(s) } else { s.to_string() };
        if !cleaned.is_empty() {
            blocks.push(ContentBlock::Text { text: cleaned });
        }
    } else if let Some(arr) = content.as_array() {
        for item in arr {
            let btype = item.get("type").and_then(|t| t.as_str()).unwrap_or("");
            match btype {
                "text" => {
                    if let Some(text) = item.get("text").and_then(|t| t.as_str()) {
                        let cleaned = if role == "user" { strip_harness_tags(text) } else { text.to_string() };
                        if !cleaned.is_empty() {
                            blocks.push(ContentBlock::Text { text: cleaned });
                        }
                    }
                }
                "thinking" => {
                    if let Some(thinking) = item.get("thinking").and_then(|t| t.as_str()) {
                        if !thinking.is_empty() {
                            blocks.push(ContentBlock::Thinking {
                                thinking: thinking.to_string(),
                            });
                        }
                    }
                }
                "tool_use" => {
                    let tid = item
                        .get("id")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    let name = item
                        .get("name")
                        .and_then(|v| v.as_str())
                        .unwrap_or("tool")
                        .to_string();
                    let input = item.get("input").cloned().unwrap_or(Value::Null);
                    blocks.push(ContentBlock::ToolUse {
                        id: tid,
                        name,
                        input,
                    });
                }
                "tool_result" => {
                    let tool_use_id = item
                        .get("tool_use_id")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    let is_error = item
                        .get("is_error")
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false);
                    let content_str = extract_tool_result_text(item.get("content"));
                    blocks.push(ContentBlock::ToolResult {
                        tool_use_id,
                        content: content_str,
                        is_error,
                    });
                }
                "image" => {
                    let media_type = item
                        .get("source")
                        .and_then(|s| s.get("media_type"))
                        .and_then(|m| m.as_str())
                        .unwrap_or("image/png")
                        .to_string();
                    let data = item
                        .get("source")
                        .and_then(|s| s.get("data"))
                        .and_then(|d| d.as_str())
                        .map(|s| s.to_string());
                    blocks.push(ContentBlock::Image { media_type, data });
                }
                _ => {}
            }
        }
    }

    if blocks.is_empty() {
        return None;
    }

    Some(TranscriptMessage {
        id,
        role,
        timestamp,
        model,
        parent_tool_use_id,
        blocks,
    })
}

fn extract_tool_result_text(content: Option<&Value>) -> String {
    let Some(c) = content else {
        return String::new();
    };
    if let Some(s) = c.as_str() {
        return truncate_tool_output(s);
    }
    if let Some(arr) = c.as_array() {
        let mut parts = Vec::new();
        for item in arr {
            if let Some(t) = item.get("text").and_then(|v| v.as_str()) {
                parts.push(t.to_string());
            } else if item.get("type").and_then(|v| v.as_str()) == Some("image") {
                parts.push("[image]".to_string());
            }
        }
        return truncate_tool_output(&parts.join("\n"));
    }
    truncate_tool_output(&c.to_string())
}

fn truncate_tool_output(s: &str) -> String {
    const MAX_BYTES: usize = 16_384;
    if s.len() <= MAX_BYTES {
        s.to_string()
    } else {
        let mut end = MAX_BYTES;
        while !s.is_char_boundary(end) && end > 0 {
            end -= 1;
        }
        format!("{}\n… [truncated {} bytes]", &s[..end], s.len() - end)
    }
}

pub fn delete_session_file(project_id: &str, session_id: &str) -> Result<()> {
    let path = claude_projects_dir()
        .join(project_id)
        .join(format!("{}.jsonl", session_id));
    if path.exists() {
        fs::remove_file(&path)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn probe_keeps_the_last_prompts_permission_mode() {
        let path = std::env::temp_dir().join(format!("clust-probe-mode-{}.jsonl", std::process::id()));
        let lines = [
            r#"{"type":"user","permissionMode":"default","message":{"role":"user","content":"a"}}"#,
            r#"{"type":"assistant","message":{"role":"assistant","model":"claude-haiku","content":[]}}"#,
            r#"{"type":"user","permissionMode":"bypassPermissions","message":{"role":"user","content":"b"}}"#,
        ];
        std::fs::write(&path, lines.join("\n")).unwrap();
        let len = std::fs::metadata(&path).unwrap().len();
        let m = probe_session_file(&path, len);
        let _ = std::fs::remove_file(&path);
        assert_eq!(m.permission_mode.as_deref(), Some("bypassPermissions"));
    }

    #[test]
    fn live_task_notification_reads_like_the_transcript_record() {
        let ev = serde_json::json!({"type": "system", "subtype": "task_notification", "task_id": "b1",
            "tool_use_id": "toolu_1", "status": "failed", "summary": "Agent \"x\" failed", "uuid": "u-1"});
        let m = task_notification_message(&ev).unwrap();
        assert_eq!((m.id.as_str(), m.role.as_str(), m.parent_tool_use_id.is_none()), ("u-1", "user", true));
        let ContentBlock::Text { text } = &m.blocks[0] else { panic!() };
        assert!(text.starts_with("<task-notification>\n<task-id>b1</task-id>\n<tool-use-id>toolu_1</tool-use-id>"));
        assert!(text.contains("<status>failed</status>") && text.ends_with("</task-notification>"));
        assert!(task_notification_message(&serde_json::json!({"subtype": "task_notification"})).is_none());
    }

    fn parse(lines: &[&str]) -> Vec<String> {
        static N: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
        let n = N.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        let path = std::env::temp_dir().join(format!("clust-rewind-{}-{}.jsonl", std::process::id(), n));
        fs::write(&path, lines.join("\n") + "\n").unwrap();
        let out = parse_transcript_from(&path, 0).unwrap();
        let _ = fs::remove_file(&path);
        out.into_iter().map(|m| m.role + ":" + &m.id).collect()
    }

    const U1: &str = r#"{"type":"user","uuid":"u1","message":{"role":"user","content":"first"}}"#;
    const A1: &str = r#"{"type":"assistant","uuid":"a1","message":{"id":"m1","role":"assistant","content":[{"type":"text","text":"one"}]}}"#;
    const U2: &str = r#"{"type":"user","uuid":"u2","message":{"role":"user","content":"second"}}"#;
    const A2: &str = r#"{"type":"assistant","uuid":"a2","message":{"id":"m2","role":"assistant","content":[{"type":"text","text":"two"}]}}"#;

    #[test]
    fn record_uuids_map_to_their_message_even_when_a_reply_is_streamed_in_parts() {
        let a1b = r#"{"type":"assistant","uuid":"a1b","message":{"id":"m1","role":"assistant","content":[{"type":"text","text":"more"}]}}"#;
        let path = std::env::temp_dir().join(format!("clust-uuidmap-{}.jsonl", std::process::id()));
        fs::write(&path, [U1, A1, a1b, U2].join("\n") + "\n").unwrap();
        let (msgs, pos) = parse_transcript_indexed(&path, 0).unwrap();
        let _ = fs::remove_file(&path);
        assert_eq!(msgs.len(), 3);
        assert_eq!((pos["u1"], pos["a1"], pos["a1b"], pos["u2"]), (0, 1, 1, 2));
    }

    #[test]
    fn rewind_marker_drops_the_rewound_turns() {
        let all = parse(&[U1, A1, U2, A2]);
        assert_eq!(all.len(), 4);
        // Rewound to the second prompt: the CLI resumes from a1.
        let mid = r#"{"type":"last-prompt","leafUuid":"a1","explicit":true,"rewound":true}"#;
        assert_eq!(parse(&[U1, A1, U2, A2, mid]), all[..2].to_vec());
        // Rewound to the first prompt, then a new turn.
        let start = r#"{"type":"last-prompt","leafUuid":null,"explicit":true,"rewound":true}"#;
        assert_eq!(parse(&[U1, A1, U2, A2, start, U2]).len(), 1);
        // A plain last-prompt record changes nothing.
        let plain = r#"{"type":"last-prompt","leafUuid":"u1"}"#;
        assert_eq!(parse(&[U1, A1, plain, U2, A2]).len(), 4);
    }

    #[test]
    fn undo_marker_brings_the_cut_turns_back() {
        let all = parse(&[U1, A1, U2, A2]);
        let cut = r#"{"type":"last-prompt","leafUuid":"a1","explicit":true,"rewound":true}"#;
        let undo = r#"{"type":"last-prompt","leafUuid":"a2","explicit":true,"rewound":true,"undoOf":"a1"}"#;
        let redo = r#"{"type":"last-prompt","leafUuid":"a1","explicit":true,"rewound":true,"undoOf":"a2"}"#;
        assert_eq!(parse(&[U1, A1, U2, A2, cut, undo]), all);
        assert_eq!(parse(&[U1, A1, U2, A2, cut, undo, redo]), all[..2].to_vec());
        // A second rewind after a new turn: undoing it restores only what it cut, not the first cut.
        let u3 = r#"{"type":"user","uuid":"u3","message":{"role":"user","content":"third"}}"#;
        let a3 = r#"{"type":"assistant","uuid":"a3","message":{"id":"m3","role":"assistant","content":[{"type":"text","text":"three"}]}}"#;
        let cut2 = r#"{"type":"last-prompt","leafUuid":"a1","explicit":true,"rewound":true}"#;
        let undo2 = r#"{"type":"last-prompt","leafUuid":"a3","explicit":true,"rewound":true,"undoOf":"a1"}"#;
        let shown = parse(&[U1, A1, U2, A2, cut, u3, a3, cut2, undo2]);
        assert_eq!(shown, vec!["user:u1", "assistant:a1", "user:u3", "assistant:a3"]);
    }
}
