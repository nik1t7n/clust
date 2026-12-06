use crate::protocol::{CommandInfo, ImageAttachment, ModelInfo};
use anyhow::{anyhow, Context, Result};
use serde_json::{json, Value};
use std::path::PathBuf;
use std::process::Stdio;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use uuid::Uuid;

/// Discover the official `claude` CLI binary.
///
/// An explicit binary (`--claude-bin`, `CLAUDE_NATIVE_BIN`) always wins. Otherwise the newest
/// installed version is used, whether it is the one Claude.app downloads and keeps current
/// (`~/Library/Application Support/Claude/claude-code/<version>/`) or one on PATH / Homebrew.
///
/// Why (2026-12-05): Clust took the first `claude` on PATH. On the owner's Mac that was a Homebrew
/// install three weeks older than Claude.app's (2.1.308 against 2.1.336), so Clust's sessions
/// lacked what the newer CLI does on its own and Claude.app's sessions had: compacting a long
/// conversation that was idle when it is resumed (`idleCompaction`), newer settings keys and
/// tools. Running the same CLI as Claude.app is what makes a setting behave the same in both.
pub fn discover_claude_bin(override_bin: Option<&str>) -> Result<PathBuf> {
    let explicit = override_bin.map(String::from).or_else(|| std::env::var("CLAUDE_NATIVE_BIN").ok());
    if let Some(p) = explicit {
        let pb = PathBuf::from(&p);
        if pb.exists() {
            EXPLICIT.store(true, std::sync::atomic::Ordering::Relaxed);
            return Ok(pb);
        }
    }
    newest_installed().ok_or_else(|| anyhow!("Could not find `claude` CLI binary. Install Claude Code or set CLAUDE_NATIVE_BIN."))
}

static EXPLICIT: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
static CURRENT: std::sync::Mutex<Option<(std::time::Instant, PathBuf)>> = std::sync::Mutex::new(None);

/// The binary a new process should run: the newest installed one, looked up again at most every
/// five minutes, so a CLI that Claude.app updates is picked up without restarting clauded.
pub fn current_bin(fallback: &PathBuf) -> PathBuf {
    if EXPLICIT.load(std::sync::atomic::Ordering::Relaxed) {
        return fallback.clone();
    }
    let mut g = CURRENT.lock().unwrap_or_else(|e| e.into_inner());
    if let Some((at, p)) = g.as_ref() {
        if at.elapsed() < std::time::Duration::from_secs(300) && p.exists() {
            return p.clone();
        }
    }
    let p = newest_installed().unwrap_or_else(|| fallback.clone());
    *g = Some((std::time::Instant::now(), p.clone()));
    p
}

fn parse_version(s: &str) -> Option<Vec<u64>> {
    let v = s.split_whitespace().next()?;
    let parts: Option<Vec<u64>> = v.split('.').map(|x| x.parse().ok()).collect();
    parts.filter(|p| p.len() >= 2)
}

/// Every installed `claude` with its version; the newest wins (a tie keeps the earlier source).
fn newest_installed() -> Option<PathBuf> {
    let mut found: Vec<(Vec<u64>, PathBuf)> = vec![];
    if let Some(home) = dirs::home_dir() {
        let base = home.join("Library/Application Support/Claude/claude-code");
        for ver_dir in std::fs::read_dir(&base).into_iter().flatten().flatten() {
            let Some(ver) = parse_version(&ver_dir.file_name().to_string_lossy()) else { continue };
            for h in std::fs::read_dir(ver_dir.path()).into_iter().flatten().flatten() {
                let bin = h.path().join("claude.app/Contents/MacOS/claude");
                if bin.exists() {
                    found.push((ver.clone(), bin));
                }
            }
        }
    }
    let mut others: Vec<PathBuf> = vec![PathBuf::from("/opt/homebrew/bin/claude"), PathBuf::from("/usr/local/bin/claude")];
    if let Some(home) = dirs::home_dir() {
        others.push(home.join(".local/bin/claude"));
        others.push(home.join(".claude/local/claude"));
    }
    if let Ok(path_var) = std::env::var("PATH") {
        others.extend(path_var.split(':').map(|d| PathBuf::from(d).join("claude")));
    }
    let mut seen = std::collections::HashSet::new();
    for pb in others {
        let Ok(real) = std::fs::canonicalize(&pb) else { continue };
        if !seen.insert(real) {
            continue;
        }
        // `claude --version` answers in about 50 ms; a binary that does not answer in 5 s is skipped.
        let Ok(mut child) = std::process::Command::new(&pb).arg("--version").stdout(Stdio::piped()).stderr(Stdio::null()).spawn() else { continue };
        let t0 = std::time::Instant::now();
        let status = loop {
            match child.try_wait() {
                Ok(Some(st)) => break Some(st),
                Ok(None) if t0.elapsed() < std::time::Duration::from_secs(5) => std::thread::sleep(std::time::Duration::from_millis(20)),
                _ => {
                    let _ = child.kill();
                    break None;
                }
            }
        };
        if status.is_none() {
            continue;
        }
        let mut out = String::new();
        if let Some(mut so) = child.stdout.take() {
            use std::io::Read;
            let _ = so.read_to_string(&mut out);
        }
        if let Some(ver) = parse_version(out.trim()) {
            found.push((ver, pb));
        }
    }
    let mut best: Option<(Vec<u64>, PathBuf)> = None;
    for (v, p) in found {
        if best.as_ref().map_or(true, |(bv, _)| v > *bv) {
            best = Some((v, p));
        }
    }
    best.map(|(_, p)| p)
}

#[derive(Debug, Clone)]
pub struct SpawnOptions {
    pub claude_bin: PathBuf,
    pub cwd: String,
    pub resume_session_id: Option<String>,
    pub fork_session: bool,
    pub model: Option<String>,
    pub effort: Option<String>,
    pub permission_mode: Option<String>,
    pub fast_mode: Option<bool>,
    /// The output style chosen for this session (the title-bar menu or set_session_output_style),
    /// passed at spawn so it survives the process; None keeps the user's own default.
    pub output_style: Option<String>,
    /// `--thinking-display` ("summarized" or "omitted"), as the app's transcript view wants it.
    pub thinking_display: Option<String>,
    pub no_session_persistence: bool,
    /// The key the session's link to the session that started it is kept under (its id, or the
    /// temporary tab key of a new one), for Claude.app's side-session brief.
    pub link_key: Option<String>,
}

pub struct ClaudeProcess {
    pub child: Child,
    pub stdin: ChildStdin,
    pub stdout: BufReader<ChildStdout>,
    pub pid: Option<u32>,
    /// The last lines the CLI wrote to stderr: why it exited, when it exits on its own.
    pub stderr_tail: std::sync::Arc<std::sync::Mutex<std::collections::VecDeque<String>>>,
}

impl ClaudeProcess {
    pub fn spawn(opts: &SpawnOptions) -> Result<Self> {
        let mut cmd = Command::new(&opts.claude_bin);
        cmd.arg("--output-format")
            .arg("stream-json")
            .arg("--verbose")
            .arg("--input-format")
            .arg("stream-json")
            .arg("--include-partial-messages")
            .arg("--permission-prompt-tool=stdio")
            // Echo every user message the process takes in (Claude.app passes it too): messages
            // that arrive through Remote Control from the phone show up in the feed.
            .arg("--replay-user-messages");

        if let Some(sid) = &opts.resume_session_id {
            cmd.arg("--resume").arg(sid);
            if opts.fork_session {
                cmd.arg("--fork-session");
            }
        }
        if let Some(model) = &opts.model {
            if !model.is_empty() {
                cmd.arg("--model").arg(model);
            }
        }
        if let Some(d) = opts.thinking_display.as_deref().filter(|d| !d.is_empty()) {
            cmd.arg("--thinking-display").arg(d);
        }
        if let Some(effort) = &opts.effort {
            if !effort.is_empty() {
                cmd.arg("--effort").arg(effort);
            }
        }
        if let Some(pmode) = &opts.permission_mode {
            if !pmode.is_empty() {
                cmd.arg("--permission-mode").arg(pmode);
            }
        }
        // Makes bypassPermissions selectable later (set_permission_mode); it does not enable it.
        cmd.arg("--allow-dangerously-skip-permissions");
        let mut flags = serde_json::Map::new();
        if opts.fast_mode == Some(true) {
            flags.insert("fastMode".into(), serde_json::json!(true));
        }
        if let Some(style) = opts.output_style.as_deref().filter(|s| !s.is_empty()) {
            flags.insert("outputStyle".into(), serde_json::json!(style));
        }
        if !flags.is_empty() {
            cmd.arg("--settings").arg(serde_json::Value::Object(flags).to_string());
        }
        if opts.no_session_persistence {
            cmd.arg("--no-session-persistence");
        } else if let (Some(sock), Ok(exe)) = (crate::search::socket_path(), std::env::current_exe()) {
            // History search for the agent: our own MCP server (`clauded mcp`), added next to the
            // owner's MCP config (never replacing it), with its two read-only tools pre-allowed.
            cmd.arg("--mcp-config").arg(crate::search::mcp::config_json(&exe, sock));
            cmd.arg("--allowedTools").arg(crate::search::mcp::allowed_tools());
            // Claude.app's instructions for its host tools (host_prompt.rs).
            let parent = opts.link_key.as_deref().and_then(crate::host_mcp::parent_of);
            cmd.arg("--append-system-prompt").arg(crate::host_prompt::append_prompt(parent.as_deref()));
        }

        // Folders the session was granted (ccd_directory request_directory), kept per session.
        if let Some(sid) = &opts.resume_session_id {
            for d in crate::session_mgr::stored_settings(sid).add_dirs.unwrap_or_default() {
                if std::path::Path::new(&d).is_dir() {
                    cmd.arg("--add-dir").arg(d);
                }
            }
        }

        let cwd_path = PathBuf::from(&opts.cwd);
        if cwd_path.exists() {
            cmd.current_dir(&cwd_path);
        }

        // Clean inherited env vars that could interfere with nested claude runs
        cmd.env_remove("CLAUDECODE");
        // Claude.app starts every session with file checkpointing on; without it `rewind_files`
        // has nothing to restore and answers canRewind=false (docs/re/08-rewind-side-titles.md).
        cmd.env("CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING", "1");
        // SendUserFile: the model can put pictures, pages and files in the chat. The CLI enables it
        // for a first-party host or when attachments go by path; Clust reads them from the path
        // (it renders the tool call), so nothing is uploaded (docs/perf/host-mcp.md).
        cmd.env("CLAUDE_CODE_ATTACHMENTS_BY_PATH", "1");
        // Which session the host MCP servers act for (sender of send_message, defaults of
        // start_session). A new session has no id until the CLI makes one.
        match &opts.resume_session_id {
            Some(sid) if !opts.fork_session => { cmd.env("CLUST_SESSION_ID", sid); }
            _ => { cmd.env_remove("CLUST_SESSION_ID"); }
        }
        cmd.stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        let mut child = cmd
            .spawn()
            .with_context(|| format!("failed to spawn {:?}", opts.claude_bin))?;
        let pid = child.id();
        let stdin = child.stdin.take().ok_or_else(|| anyhow!("no stdin"))?;
        let stdout = child.stdout.take().ok_or_else(|| anyhow!("no stdout"))?;

        // Drain stderr in background so it never blocks, keeping its last lines: a CLI that exits
        // on its own (expired login, missing transcript, bad MCP config) says why only there.
        let stderr_tail = std::sync::Arc::new(std::sync::Mutex::new(std::collections::VecDeque::new()));
        if let Some(stderr) = child.stderr.take() {
            let tail = stderr_tail.clone();
            tokio::spawn(async move {
                let mut reader = BufReader::new(stderr).lines();
                while let Ok(Some(line)) = reader.next_line().await {
                    if !line.trim().is_empty() {
                        tracing::debug!(target: "claude_stderr", "{}", line);
                        if let Ok(mut t) = tail.lock() {
                            if t.len() == 40 {
                                t.pop_front();
                            }
                            t.push_back(line);
                        }
                    }
                }
            });
        }

        Ok(Self {
            child,
            stdin,
            stdout: BufReader::with_capacity(64 * 1024, stdout),
            pid,
            stderr_tail,
        })
    }

    pub async fn write_json(&mut self, value: &Value) -> Result<()> {
        let mut line = serde_json::to_string(value)?;
        line.push('\n');
        self.stdin.write_all(line.as_bytes()).await?;
        self.stdin.flush().await?;
        Ok(())
    }

    pub async fn send_initialize(&mut self) -> Result<String> {
        let req_id = format!("init-{}", Uuid::new_v4());
        let msg = json!({
            "type": "control_request",
            "request_id": req_id,
            "request": {
                "subtype": "initialize"
            }
        });
        self.write_json(&msg).await?;
        Ok(req_id)
    }

    pub async fn send_user_message(
        &mut self,
        session_id: &str,
        text: &str,
        images: &[ImageAttachment],
        priority: Option<&str>,
        message_uuid: Option<&str>,
    ) -> Result<()> {
        let mut content = Vec::new();
        for img in images {
            content.push(json!({
                "type": "image",
                "source": {
                    "type": "base64",
                    "media_type": img.media_type,
                    "data": img.data
                }
            }));
        }
        if !text.is_empty() {
            content.push(json!({
                "type": "text",
                "text": text
            }));
        }
        let mut msg = json!({
            "type": "user",
            "session_id": session_id,
            "message": {
                "role": "user",
                "content": content
            },
            "parent_tool_use_id": Value::Null
        });
        if let Some(p) = priority {
            msg["priority"] = json!(p);
        }
        if let Some(u) = message_uuid {
            msg["uuid"] = json!(u);
        }
        self.write_json(&msg).await
    }

    pub async fn send_interrupt(&mut self) -> Result<()> {
        let msg = json!({
            "type": "control_request",
            "request_id": format!("int-{}", Uuid::new_v4()),
            "request": {
                "subtype": "interrupt"
            }
        });
        self.write_json(&msg).await
    }

    /// Any control request: {"type":"control_request","request_id","request":{"subtype",...body}}.
    pub async fn send_control(&mut self, request_id: &str, subtype: &str, body: &Value) -> Result<()> {
        let mut req = match body {
            Value::Object(m) => Value::Object(m.clone()),
            _ => json!({}),
        };
        req["subtype"] = json!(subtype);
        let msg = json!({
            "type": "control_request",
            "request_id": request_id,
            "request": req
        });
        self.write_json(&msg).await
    }

    pub async fn send_set_model(&mut self, model: &str) -> Result<()> {
        let msg = json!({
            "type": "control_request",
            "request_id": format!("mdl-{}", Uuid::new_v4()),
            "request": {
                "subtype": "set_model",
                "model": model
            }
        });
        self.write_json(&msg).await
    }

    pub async fn send_set_permission_mode(&mut self, mode: &str) -> Result<()> {
        let msg = json!({
            "type": "control_request",
            "request_id": format!("pm-{}", Uuid::new_v4()),
            "request": {
                "subtype": "set_permission_mode",
                "mode": mode
            }
        });
        self.write_json(&msg).await
    }

    pub async fn send_permission_response(
        &mut self,
        request_id: &str,
        tool_use_id: &str,
        behavior: &str,
        updated_input: Option<Value>,
        updated_permissions: Option<Value>,
        message: Option<String>,
    ) -> Result<()> {
        let payload = if behavior == "allow" {
            let mut obj = json!({
                "behavior": "allow",
                "updatedInput": updated_input.unwrap_or_else(|| json!({})),
                "toolUseID": tool_use_id
            });
            if let Some(perms) = updated_permissions {
                obj["updatedPermissions"] = perms;
            }
            obj
        } else {
            json!({
                "behavior": "deny",
                "message": message.unwrap_or_else(|| "User denied tool use".to_string()),
                "toolUseID": tool_use_id
            })
        };

        let msg = json!({
            "type": "control_response",
            "response": {
                "subtype": "success",
                "request_id": request_id,
                "response": payload
            }
        });
        self.write_json(&msg).await
    }
}

#[derive(Debug, Clone, Default)]
pub struct InitProbeResult {
    pub claude_version: Option<String>,
    pub account_email: Option<String>,
    pub subscription_type: Option<String>,
    pub models: Vec<ModelInfo>,
    pub commands: Vec<CommandInfo>,
    pub fast_mode_state: Option<String>,
    pub fast_mode_disabled_reason: Option<String>,
}

pub fn parse_init_response(resp: &Value) -> InitProbeResult {
    let mut out = InitProbeResult::default();
    out.claude_version = resp
        .get("claude_code_version")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    if let Some(acc) = resp.get("account") {
        out.account_email = acc
            .get("email")
            .and_then(|v| v.as_str())
            .map(|s| s.to_string());
        out.subscription_type = acc
            .get("subscriptionType")
            .and_then(|v| v.as_str())
            .map(|s| s.to_string());
    }
    out.fast_mode_state = resp
        .get("fast_mode_state")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    out.fast_mode_disabled_reason = resp
        .get("fast_mode_disabled_reason")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    if let Some(arr) = resp.get("models").and_then(|v| v.as_array()) {
        for m in arr {
            let value = m
                .get("value")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let display_name = m
                .get("displayName")
                .and_then(|v| v.as_str())
                .unwrap_or(&value)
                .to_string();
            let description = m
                .get("description")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let supported_effort_levels = m
                .get("supportedEffortLevels")
                .and_then(|v| v.as_array())
                .map(|a| {
                    a.iter()
                        .filter_map(|x| x.as_str().map(|s| s.to_string()))
                        .collect()
                })
                .unwrap_or_default();
            let flag = |k: &str| m.get(k).and_then(|v| v.as_bool()).unwrap_or(false);
            let resolved_model = m
                .get("resolvedModel")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            if !value.is_empty() {
                out.models.push(ModelInfo {
                    value,
                    display_name,
                    description,
                    supported_effort_levels,
                    resolved_model,
                    supports_effort: flag("supportsEffort"),
                    supports_fast_mode: flag("supportsFastMode"),
                    supports_auto_mode: flag("supportsAutoMode"),
                    overflow: flag("overflow"),
                });
            }
        }
    }
    if let Some(arr) = resp.get("commands").and_then(|v| v.as_array()) {
        for c in arr {
            let name = c
                .get("name")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let description = c
                .get("description")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let argument_hint = c
                .get("argumentHint")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            if !name.is_empty() {
                out.commands.push(CommandInfo {
                    name,
                    description,
                    argument_hint,
                });
            }
        }
    }
    out
}

/// Run a quick one-shot `initialize` probe and immediately exit the child process (0 MB left behind).
pub async fn probe_claude_metadata(claude_bin: PathBuf) -> Result<InitProbeResult> {
    let cwd = dirs::home_dir()
        .unwrap_or_else(|| PathBuf::from("/tmp"))
        .to_string_lossy()
        .to_string();
    let opts = SpawnOptions {
        claude_bin,
        cwd,
        resume_session_id: None,
        fork_session: false,
        model: None,
        effort: None,
        permission_mode: None,
        fast_mode: None,
        output_style: None,
        thinking_display: None,
        no_session_persistence: true,
        link_key: None,
    };
    let mut proc = ClaudeProcess::spawn(&opts)?;
    let init_id = proc.send_initialize().await?;

    let mut line = String::new();
    let result = tokio::time::timeout(std::time::Duration::from_secs(12), async {
        loop {
            line.clear();
            let n = proc.stdout.read_line(&mut line).await?;
            if n == 0 {
                return Err(anyhow!("claude exited before init response"));
            }
            if let Ok(val) = serde_json::from_str::<Value>(&line) {
                if val.get("type").and_then(|v| v.as_str()) == Some("control_response") {
                    if let Some(r) = val.get("response") {
                        if r.get("request_id").and_then(|v| v.as_str()) == Some(&init_id) {
                            if let Some(payload) = r.get("response") {
                                return Ok(parse_init_response(payload));
                            }
                        }
                    }
                }
            }
        }
    })
    .await;

    let _ = proc.child.kill().await;
    match result {
        Ok(inner) => inner,
        Err(_) => Err(anyhow!("timed out probing claude metadata")),
    }
}

/// One-shot control request on a short-lived process (used when the session has no live worker,
/// e.g. plan usage for the ring or the context breakdown of a hibernated session).
pub async fn probe_control(
    claude_bin: PathBuf,
    cwd: String,
    resume_session_id: Option<String>,
    subtype: &str,
    body: &Value,
    timeout_secs: u64,
) -> Result<Value> {
    let opts = SpawnOptions {
        claude_bin,
        cwd,
        resume_session_id,
        fork_session: false,
        model: None,
        effort: None,
        permission_mode: None,
        fast_mode: None,
        output_style: None,
        thinking_display: None,
        no_session_persistence: false,
        link_key: None,
    };
    let mut proc = ClaudeProcess::spawn(&opts)?;
    let req_id = format!("probe-{}", Uuid::new_v4());
    proc.send_control(&req_id, subtype, body).await?;
    let mut line = String::new();
    let result = tokio::time::timeout(std::time::Duration::from_secs(timeout_secs), async {
        loop {
            line.clear();
            let n = proc.stdout.read_line(&mut line).await?;
            if n == 0 {
                return Err(anyhow!("claude exited before answering {}", subtype));
            }
            if let Ok(val) = serde_json::from_str::<Value>(&line) {
                if val.get("type").and_then(|v| v.as_str()) == Some("control_response") {
                    if let Some(r) = val.get("response") {
                        if r.get("request_id").and_then(|v| v.as_str()) == Some(&req_id) {
                            if r.get("subtype").and_then(|v| v.as_str()) == Some("error") {
                                return Err(anyhow!(
                                    "{}",
                                    r.get("error").and_then(|v| v.as_str()).unwrap_or("control error")
                                ));
                            }
                            return Ok(r.get("response").cloned().unwrap_or(Value::Null));
                        }
                    }
                }
            }
        }
    })
    .await;
    let _ = proc.child.kill().await;
    match result {
        Ok(inner) => inner,
        Err(_) => Err(anyhow!("timed out waiting for {}", subtype)),
    }
}
