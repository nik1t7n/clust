mod auto_resume;
mod claude_proc;
mod host_mcp;
mod host_panes;
mod host_prompt;
mod registry;
mod indexer;
mod json_store;
mod leveldb;
mod protocol;
mod rewind;
mod sandbox;
mod search;
mod session_mgr;
mod sidebar;
mod side_notes;
mod terminals;

use anyhow::{Context, Result};
use protocol::{ClientRequest, ServerMessage};
use serde_json::{json, Value};
use session_mgr::{
    get_environment_info, git_diff_details, git_status_summary, list_project_files,
    read_project_file, run_shell_command, SessionManager,
};
use std::path::PathBuf;
use std::sync::Arc;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, UnixListener};
use tokio::sync::mpsc;

struct Config {
    socket_path: PathBuf,
    tcp_bind: Option<String>,
    idle_secs: u64,
    max_warm: usize,
    claude_bin: Option<String>,
}

fn parse_args() -> Config {
    let mut socket_path = dirs::home_dir()
        .unwrap_or_else(|| PathBuf::from("/tmp"))
        .join(".claude-native")
        .join("clauded.sock");
    let mut tcp_bind = None;
    // Claude.app's WarmLifecycle: a hidden tab's idle process ends after 15 minutes; one on
    // screen is never ended (set_visible_sessions).
    let mut idle_secs = 900u64;
    let mut max_warm = 2usize;
    let mut claude_bin = None;

    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--socket" => {
                if let Some(v) = args.next() {
                    socket_path = PathBuf::from(v);
                }
            }
            "--tcp" => {
                tcp_bind = args.next();
            }
            "--idle-secs" => {
                if let Some(v) = args.next().and_then(|s| s.parse().ok()) {
                    idle_secs = v;
                }
            }
            "--max-warm" => {
                if let Some(v) = args.next().and_then(|s| s.parse().ok()) {
                    max_warm = v;
                }
            }
            "--claude-bin" => {
                claude_bin = args.next();
            }
            _ => {}
        }
    }

    Config {
        socket_path,
        tcp_bind,
        idle_secs,
        max_warm,
        claude_bin,
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    // `clauded search ...` and `clauded mcp` are clients of a running daemon, not daemons.
    {
        let argv: Vec<String> = std::env::args().skip(1).collect();
        match argv.first().map(|s| s.as_str()) {
            Some("search") => std::process::exit(search::cli::run(argv[1..].to_vec()).await),
            Some("mcp") => {
                let mut socket = search::cli::default_socket();
                let mut server = search::mcp::SERVER_NAME.to_string();
                let mut it = argv[1..].iter();
                while let Some(a) = it.next() {
                    if a == "--socket" {
                        if let Some(v) = it.next() {
                            socket = PathBuf::from(v);
                        }
                    } else if a == "--server" {
                        if let Some(v) = it.next() {
                            server = v.clone();
                        }
                    }
                }
                // The stores (links, proposals, PRs) live next to the daemon's socket, as the
                // daemon's own: a test daemon's sessions never touch the owner's files.
                if let Some(dir) = socket.parent() {
                    sidebar::set_state_dir(dir.to_path_buf());
                }
                std::process::exit(search::mcp::run(socket, server).await);
            }
            _ => {}
        }
    }
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("clauded=info")),
        )
        .init();

    if std::env::args().any(|a| a == "--dump-sidebar") {
        let m = sidebar::load_model();
        println!("{}", serde_json::to_string_pretty(&m)?);
        return Ok(());
    }
    let cfg = parse_args();
    let _ = OWN_SOCKET.set(cfg.socket_path.clone());
    if let Some(parent) = cfg.socket_path.parent() {
        sidebar::set_state_dir(parent.to_path_buf());
        sandbox::init(&cfg.socket_path);
    }
    let claude_bin = claude_proc::discover_claude_bin(cfg.claude_bin.as_deref())?;
    tracing::info!(
        bin = %claude_bin.display(),
        socket = %cfg.socket_path.display(),
        idle_secs = cfg.idle_secs,
        max_warm = cfg.max_warm,
        "Starting clauded"
    );

    let mgr = SessionManager::new(claude_bin, cfg.idle_secs, cfg.max_warm);
    terminals::init(mgr.clone());
    side_notes::init(mgr.clone());
    let auto_resume = auto_resume::AutoResumeManager::new(
        auto_resume::AutoResumeManager::default_state_path(),
        !sandbox::on(),
    );
    auto_resume.spawn_loop(mgr.clone());

    if let Some(parent) = cfg.socket_path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    // One daemon per socket: a second one would take the socket path from a live daemon, which
    // keeps running unreachable and holds the search index (2026-12-06).
    let Some(_instance_lock) = claim_socket(&cfg.socket_path)? else {
        return Ok(());
    };
    if cfg.socket_path.exists() {
        let _ = std::fs::remove_file(&cfg.socket_path);
    }

    let unix_listener = UnixListener::bind(&cfg.socket_path)
        .with_context(|| format!("bind unix socket {:?}", cfg.socket_path))?;
    let own_inode = {
        use std::os::unix::fs::MetadataExt;
        std::fs::metadata(&cfg.socket_path).map(|m| m.ino()).ok()
    };
    // Only this user may connect: the socket runs shells and sessions with this user's rights.
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&cfg.socket_path, std::fs::Permissions::from_mode(0o600))?;
    }
    tracing::info!("Listening on unix://{}", cfg.socket_path.display());

    // History index: opens and builds on its own low-priority threads, after the socket is up.
    search::set_socket(cfg.socket_path.clone());
    search::start(&sidebar::private_dir());
    if !sandbox::on() {
        tokio::spawn(host_panes::pr_monitor_loop(cfg.socket_path.clone(), mgr.clone()));
    }

    // Optional TCP listener for remote-server mode (e.g. --tcp 127.0.0.1:7890 over SSH/Tailscale)
    if let Some(addr) = cfg.tcp_bind {
        // Anyone who reaches the port could run commands as this user (a web page can POST to a
        // localhost port, and its body lines would be read as requests), so TCP needs a token:
        // the client's first line is {"op":"auth","token":"..."}, anything else closes the link.
        let token = std::env::var("CLAUDE_NATIVE_AUTH_TOKEN").ok().filter(|t| t.len() >= 32).ok_or_else(|| {
            anyhow::anyhow!("--tcp needs CLAUDE_NATIVE_AUTH_TOKEN (at least 32 characters) in the environment")
        })?;
        let tcp_listener = TcpListener::bind(&addr)
            .await
            .with_context(|| format!("bind tcp {}", addr))?;
        tracing::info!("Listening on tcp://{}", addr);
        let mgr_tcp = mgr.clone();
        let ar_tcp = auto_resume.clone();
        tokio::spawn(async move {
            loop {
                match tcp_listener.accept().await {
                    Ok((stream, peer)) => {
                        tracing::debug!("TCP client connected: {}", peer);
                        let m = mgr_tcp.clone();
                        let a = ar_tcp.clone();
                        let token = token.clone();
                        tokio::spawn(async move {
                            let (r, w) = stream.into_split();
                            let mut r = tokio::io::BufReader::new(r);
                            if !tcp_authorized(&mut r, &token).await {
                                tracing::warn!("TCP client {} refused: no valid auth line", peer);
                                return;
                            }
                            handle_client(r, w, m, a).await;
                        });
                    }
                    Err(e) => tracing::error!("TCP accept error: {}", e),
                }
            }
        });
    }

    let sock_cleanup = cfg.socket_path.clone();
    tokio::select! {
        _ = async {
            loop {
                match unix_listener.accept().await {
                    Ok((stream, _)) => {
                        let m = mgr.clone();
                        let a = auto_resume.clone();
                        tokio::spawn(async move {
                            let (r, w) = stream.into_split();
                            handle_client(r, w, m, a).await;
                        });
                    }
                    Err(e) => tracing::error!("Unix accept error: {}", e),
                }
            }
        } => {}
        _ = tokio::signal::ctrl_c() => {
            tracing::info!("Shutting down clauded");
        }
        _ = async {
            match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
                Ok(mut s) => { s.recv().await; }
                Err(_) => std::future::pending::<()>().await,
            }
        } => {
            tracing::info!("SIGTERM: shutting down clauded");
        }
    }
    // Every session's CLI ends the way a clean quit ends it (SIGINT: transcript flushed, Remote
    // Control detached), within the four seconds app/update-app.sh waits before SIGKILL. Before
    // this the daemon died at once and left its CLIs to die on a broken pipe (2026-12-06 audit).
    mgr.shutdown_all(std::time::Duration::from_secs(4)).await;

    // Only our own socket: a path another daemon has bound since is not ours to remove.
    {
        use std::os::unix::fs::MetadataExt;
        if own_inode.is_some() && std::fs::metadata(&sock_cleanup).map(|m| m.ino()).ok() == own_inode {
            let _ = std::fs::remove_file(&sock_cleanup);
        }
    }
    Ok(())
}

/// Takes `<socket>.lock` (flock, held for the daemon's life, with its pid inside). When another
/// daemon holds it and answers on the socket, this one is not needed: returns None and the
/// caller exits. When the holder no longer answers (its socket path was removed or replaced),
/// nobody can reach it, so it is stopped and the lock taken over.
fn claim_socket(socket: &std::path::Path) -> Result<Option<std::fs::File>> {
    use std::io::{Read, Seek, Write};
    use std::os::unix::io::AsRawFd;
    let lock_path = socket.with_extension("lock");
    let mut f = std::fs::OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(&lock_path)
        .with_context(|| format!("open {:?}", lock_path))?;
    for attempt in 0..3 {
        if unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0 {
            f.set_len(0)?;
            f.rewind()?;
            write!(f, "{}", std::process::id())?;
            f.flush()?;
            return Ok(Some(f));
        }
        let mut text = String::new();
        f.rewind()?;
        let _ = f.read_to_string(&mut text);
        let holder: i32 = text.trim().parse().unwrap_or(0);
        if std::os::unix::net::UnixStream::connect(socket).is_ok() {
            tracing::info!(holder, "another clauded serves this socket; exiting");
            return Ok(None);
        }
        if holder <= 1 || attempt == 2 {
            anyhow::bail!("{:?} is locked by pid {} and its socket does not answer", lock_path, holder);
        }
        tracing::warn!(holder, "clauded holding this socket's lock no longer answers on it; stopping it");
        unsafe { libc::kill(holder, libc::SIGTERM) };
        for _ in 0..50 {
            if unsafe { libc::kill(holder, 0) } != 0 {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
        if unsafe { libc::kill(holder, 0) } == 0 {
            unsafe { libc::kill(holder, libc::SIGKILL) };
            std::thread::sleep(std::time::Duration::from_millis(300));
        }
    }
    unreachable!()
}

/// Reads the first line of a TCP client within 10 s and checks its token in constant time.
async fn tcp_authorized<R: tokio::io::AsyncBufRead + Unpin>(r: &mut R, token: &str) -> bool {
    use tokio::io::{AsyncBufReadExt, AsyncReadExt};
    let mut line = String::new();
    let read = tokio::time::timeout(std::time::Duration::from_secs(10), async {
        let mut limited = r.take(4096);
        limited.read_line(&mut line).await
    })
    .await;
    if !matches!(read, Ok(Ok(n)) if n > 0) {
        return false;
    }
    let Ok(v) = serde_json::from_str::<serde_json::Value>(line.trim()) else { return false };
    let given = v["token"].as_str().unwrap_or("");
    v["op"] == "auth" && given.len() == token.len() && given.bytes().zip(token.bytes()).fold(0u8, |acc, (a, b)| acc | (a ^ b)) == 0
}

async fn handle_client<R, W>(
    reader: R,
    mut writer: W,
    mgr: Arc<SessionManager>,
    ar: Arc<auto_resume::AutoResumeManager>,
)
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin + Send + 'static,
{
    let (out_tx, mut out_rx) = mpsc::unbounded_channel::<String>();

    // Writer task
    let writer_task = tokio::spawn(async move {
        while let Some(line) = out_rx.recv().await {
            if writer.write_all(line.as_bytes()).await.is_err() {
                break;
            }
            if writer.write_all(b"\n").await.is_err() {
                break;
            }
            let _ = writer.flush().await;
        }
    });

    // Event broadcast forwarder
    let mut events_rx = mgr.subscribe();
    let out_tx_ev = out_tx.clone();
    let event_task = tokio::spawn(async move {
        loop {
            match events_rx.recv().await {
                Ok(ev) => {
                    let msg = ServerMessage::Event { event: ev };
                    if let Ok(s) = serde_json::to_string(&msg) {
                        if out_tx_ev.send(s).is_err() {
                            break;
                        }
                    }
                }
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
            }
        }
    });

    // Request reader loop
    let mut lines = BufReader::new(reader).lines();
    while let Ok(Some(line)) = lines.next_line().await {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let req: ClientRequest = match serde_json::from_str(trimmed) {
            Ok(r) => r,
            Err(e) => {
                let err_msg = ServerMessage::Response {
                    id: String::new(),
                    ok: false,
                    data: None,
                    error: Some(format!("Invalid request JSON: {}", e)),
                };
                if let Ok(s) = serde_json::to_string(&err_msg) {
                    let _ = out_tx.send(s);
                }
                continue;
            }
        };

        let mgr_c = mgr.clone();
        let ar_c = ar.clone();
        let out_c = out_tx.clone();
        tokio::spawn(async move {
            let resp = dispatch_request(req, mgr_c, ar_c).await;
            if let Ok(s) = serde_json::to_string(&resp) {
                let _ = out_c.send(s);
            }
        });
    }

    event_task.abort();
    drop(out_tx);
    let _ = writer_task.await;
}

/// This daemon's own socket: host tools started from the app (a proposal's Start button) go
/// through it, the same path a session's MCP call takes.
static OWN_SOCKET: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();

/// Host tool calls waiting for the app's answer, by call id.
static APP_CALLS: std::sync::LazyLock<std::sync::Mutex<std::collections::HashMap<String, tokio::sync::oneshot::Sender<(bool, String)>>>> =
    std::sync::LazyLock::new(|| std::sync::Mutex::new(std::collections::HashMap::new()));

async fn dispatch_request(
    req: ClientRequest,
    mgr: Arc<SessionManager>,
    ar: Arc<auto_resume::AutoResumeManager>,
) -> ServerMessage {
    if let Some(why) = sandbox::refusal(&req, &mgr).await {
        tracing::warn!("{}", why);
        return err_resp(request_id(&req), why);
    }
    match req {
        ClientRequest::Ping { id } => ok_resp(id, json!({ "pong": true })),
        ClientRequest::GetInfo { id } => {
            let info = mgr.get_info().await;
            ok_resp(id, serde_json::to_value(info).unwrap_or(Value::Null))
        }
        ClientRequest::ListProjects { id } => {
            let status_map = mgr.status_map().await;
            match tokio::task::spawn_blocking(move || indexer::scan_all_sessions(&status_map, false)).await {
                Ok(Ok((projects, _, model))) => ok_resp(id, json!({ "projects": projects, "sidebar": model })),
                Ok(Err(e)) => err_resp(id, e.to_string()),
                Err(e) => err_resp(id, e.to_string()),
            }
        }
        ClientRequest::ListSessions {
            id,
            project_id,
            limit,
            include_archived,
        } => {
            let status_map = mgr.status_map().await;
            let inc_arch = include_archived.unwrap_or(false);
            match tokio::task::spawn_blocking(move || indexer::scan_all_sessions(&status_map, inc_arch)).await {
                Ok(Ok((projects, mut sessions, model))) => {
                    if let Some(pid) = project_id {
                        sessions.retain(|s| s.project_id == pid);
                    }
                    if let Some(lim) = limit {
                        sessions.truncate(lim);
                    }
                    ok_resp(id, json!({ "projects": projects, "sessions": sessions, "sidebar": model }))
                }
                Ok(Err(e)) => err_resp(id, e.to_string()),
                Err(e) => err_resp(id, e.to_string()),
            }
        }
        ClientRequest::Search { id, query, filter, mode, limit, group_by_session, semantic_timeout_ms, exact, tune } => {
            let Some(svc) = search::service() else {
                return err_resp(id, "search index is starting".to_string());
            };
            let params = search::SearchParams { query, filter, mode, limit, group_by_session, semantic_timeout_ms, exact, tune };
            match svc.search(params).await {
                Ok(ans) => ok_resp(id, serde_json::to_value(ans).unwrap_or(Value::Null)),
                Err(e) => err_resp(id, format!("{:#}", e)),
            }
        }
        ClientRequest::HistorySql { id, sql, limit } => {
            let Some(ev) = search::service().and_then(|s| s.events()) else {
                return err_resp(id, "the event table is starting".to_string());
            };
            match tokio::task::spawn_blocking(move || ev.query(&sql, limit.unwrap_or(100))).await {
                Ok(Ok(v)) => ok_resp(id, v),
                Ok(Err(e)) => err_resp(id, format!("{:#}", e)),
                Err(e) => err_resp(id, e.to_string()),
            }
        }
        ClientRequest::HistorySchema { id } => match search::service().and_then(|s| s.events()) {
            Some(ev) => match tokio::task::spawn_blocking(move || ev.schema()).await {
                Ok(v) => ok_resp(id, v),
                Err(e) => err_resp(id, e.to_string()),
            },
            None => err_resp(id, "the event table is starting".to_string()),
        },
        ClientRequest::SearchStatus { id } => match search::service() {
            Some(svc) => ok_resp(id, svc.status()),
            None => ok_resp(id, json!({"units": 0, "vectors": 0, "pending_index": 0, "pending_vectors": 0,
                                       "semantic": "off", "building": true, "last_error": null})),
        },
        ClientRequest::GetTranscript {
            id,
            project_id,
            session_id,
            tail_limit,
            around_uuid,
        } => {
            // a session no Claude project holds may be another agent's: read it from the event table
            if project_id.is_empty() && indexer::find_project_of_session(&session_id).is_none() {
                if let Some(ev) = search::service().and_then(|s| s.events()) {
                    let limit = tail_limit.unwrap_or(40);
                    return match tokio::task::spawn_blocking(move || ev.transcript(&session_id, around_uuid.as_deref(), limit)).await {
                        Ok(Ok(v)) => ok_resp(id, v),
                        Ok(Err(e)) => err_resp(id, format!("{:#}", e)),
                        Err(e) => err_resp(id, e.to_string()),
                    };
                }
            }
            match tokio::task::spawn_blocking(move || {
                let project_id = if project_id.is_empty() {
                    indexer::find_project_of_session(&session_id).unwrap_or_default()
                } else {
                    project_id
                };
                match around_uuid {
                    Some(u) => indexer::load_transcript_around(&project_id, &session_id, &u, tail_limit),
                    None => indexer::load_transcript(&project_id, &session_id, tail_limit).map(|(m, h)| (m, h, None)),
                }
            })
            .await
            {
                Ok(Ok((messages, has_more, target_id))) => {
                    ok_resp(id, json!({ "messages": messages, "has_more": has_more, "target_id": target_id }))
                }
                Ok(Err(e)) => err_resp(id, e.to_string()),
                Err(e) => err_resp(id, e.to_string()),
            }
        }
        ClientRequest::SendMessage {
            id,
            session_id,
            client_tab_id,
            fork_session,
            cwd,
            text,
            images,
            model,
            effort,
            permission_mode,
            priority,
            message_uuid,
            fast_mode,
            if_free,
        } => {
            match mgr
                .send_message(
                    session_id,
                    client_tab_id,
                    fork_session.unwrap_or(false),
                    cwd,
                    text,
                    images,
                    model,
                    effort,
                    permission_mode,
                    priority,
                    message_uuid,
                    fast_mode,
                    if_free.unwrap_or(false),
                )
                .await
            {
                Ok(sid) => ok_resp(id, json!({ "session_id": sid })),
                Err(e) => err_resp(id, e.to_string()),
            }
        }
        ClientRequest::Control {
            id,
            session_id,
            cwd,
            subtype,
            body,
            timeout_secs,
        } => match mgr.control(session_id, cwd, subtype, body, timeout_secs.unwrap_or(20)).await {
            Ok(data) => ok_resp(id, data),
            Err(e) => err_resp(id, e.to_string()),
        },
        ClientRequest::Interrupt { id, session_id } => match mgr.interrupt(&session_id).await {
            Ok(()) => ok_resp(id, json!({ "interrupted": true })),
            Err(e) => err_resp(id, e.to_string()),
        },
        ClientRequest::RespondPermission {
            id,
            session_id,
            request_id,
            tool_use_id,
            behavior,
            updated_input,
            updated_permissions,
            message,
        } => match mgr
            .respond_permission(
                &session_id,
                request_id,
                tool_use_id,
                behavior,
                updated_input,
                updated_permissions,
                message,
            )
            .await
        {
            Ok(()) => ok_resp(id, json!({ "responded": true })),
            Err(e) => err_resp(id, e.to_string()),
        },
        ClientRequest::SetModel {
            id,
            session_id,
            model,
        } => match mgr.set_model(&session_id, model).await {
            Ok(()) => ok_resp(id, json!({ "ok": true })),
            Err(e) => err_resp(id, e.to_string()),
        },
        ClientRequest::SetPermissionMode {
            id,
            session_id,
            mode,
        } => match mgr.set_permission_mode(&session_id, mode).await {
            Ok(()) => ok_resp(id, json!({ "ok": true })),
            Err(e) => err_resp(id, e.to_string()),
        },
        ClientRequest::SetSessionSettings { id, session_id, model, effort, permission_mode, fast_mode, output_style } => {
            let add = session_mgr::SessionSettings { model, effort, permission_mode, fast_mode, output_style, add_dirs: None, updated_ms: None };
            match mgr.set_session_settings(&session_id, add).await {
                Ok(merged) => ok_resp(id, json!({ "settings": merged })),
                Err(e) => err_resp(id, e.to_string()),
            }
        }
        ClientRequest::HibernateSession { id, session_id, force } => {
            match mgr.hibernate(&session_id, force).await {
                Ok(hibernated) => ok_resp(id, json!({ "hibernated": hibernated })),
                Err(e) => err_resp(id, e.to_string()),
            }
        }
        ClientRequest::UndoRewind { id, session_id } => {
            if let Err(e) = mgr.refuse_if_held(&session_id) {
                return err_resp(id, e.to_string());
            }
            mgr.stop_and_wait(&session_id).await;
            let sid = session_id.clone();
            match tokio::task::spawn_blocking(move || rewind::undo(&sid)).await {
                Ok(Ok(rewind::UndoOutcome::Done { leaf, redo })) => ok_resp(id, json!({ "undone": true, "redo": redo, "leaf": leaf })),
                Ok(Ok(rewind::UndoOutcome::Refused(why))) => ok_resp(id, json!({ "undone": false, "refusal": why })),
                Ok(Err(e)) => err_resp(id, e),
                Err(e) => err_resp(id, e.to_string()),
            }
        }
        ClientRequest::AppTool { id, session_id, server, tool, args, timeout_secs } => {
            let call_id = format!("ht-{}", uuid::Uuid::new_v4());
            let (tx, rx) = tokio::sync::oneshot::channel();
            APP_CALLS.lock().unwrap().insert(call_id.clone(), tx);
            let secs = timeout_secs.unwrap_or(60).clamp(1, 600);
            mgr.emit_event(protocol::DaemonEvent::HostToolCall { call_id: call_id.clone(), session_id, server, tool, args, timeout_secs: secs });
            let wait = std::time::Duration::from_secs(secs);
            match tokio::time::timeout(wait, rx).await {
                Ok(Ok((true, text))) => ok_resp(id, json!({ "text": text })),
                Ok(Ok((false, text))) => err_resp(id, text),
                _ => {
                    APP_CALLS.lock().unwrap().remove(&call_id);
                    err_resp(id, "Clust did not answer: its window is not open or it is busy. Tell the user; nothing was changed.".into())
                }
            }
        }
        ClientRequest::Terminal { id, session_id, action, args } => match terminals::handle(&session_id, &action, &args).await {
            Ok(v) => ok_resp(id, v),
            Err(e) => err_resp(id, e.to_string()),
        },
        ClientRequest::GrantDirectory { id, session_id, path } => {
            let add = session_mgr::SessionSettings { add_dirs: Some(vec![path.clone()]), ..Default::default() };
            match mgr.set_session_settings(&session_id, add).await {
                Ok(m) => ok_resp(id, json!({ "add_dirs": m.add_dirs })),
                Err(e) => err_resp(id, e.to_string()),
            }
        }
        ClientRequest::MoveSession { id, session_id, path } => {
            mgr.move_when_idle(session_id, path);
            ok_resp(id, json!({ "queued": true }))
        }
        ClientRequest::AppToolResult { id, call_id, ok, text } => {
            if let Some(tx) = APP_CALLS.lock().unwrap().remove(&call_id) {
                let _ = tx.send((ok, text));
            }
            ok_resp(id, json!({}))
        }
        ClientRequest::ResolveSession { id, key } => ok_resp(id, json!({ "session_id": session_mgr::bound_session(&key) })),
        ClientRequest::StartProposal { id, task_id, parent_session_id } => {
            let Some(sock) = OWN_SOCKET.get().cloned() else { return err_resp(id, "no socket".into()) };
            match host_mcp::start_proposal(&sock, &task_id, parent_session_id.as_deref()).await {
                Ok(sid) => ok_resp(id, json!({ "session_id": sid })),
                Err(e) => err_resp(id, e.to_string()),
            }
        }
        ClientRequest::SetThinkingDisplay { id, display } => {
            if !matches!(display.as_str(), "summarized" | "omitted") {
                return err_resp(id, format!("display must be summarized or omitted, not {}", display));
            }
            let m = mgr.clone();
            tokio::spawn(async move { m.set_thinking_display(display).await });
            ok_resp(id, json!({}))
        }
        ClientRequest::ProposalState { id, task_id } => ok_resp(id, host_mcp::proposal_state(&task_id)),
        ClientRequest::DismissProposal { id, task_id } => match host_mcp::dismiss_proposal(&task_id) {
            Ok(()) => ok_resp(id, json!({})),
            Err(e) => err_resp(id, e.to_string()),
        },
        ClientRequest::ListHolders { id } => ok_resp(id, mgr.list_holders().await),
        ClientRequest::TakeOver { id, session_id, cwd, model, effort, permission_mode, fast_mode, force } => {
            match mgr.take_over(session_id, cwd, model, effort, permission_mode, fast_mode, force.unwrap_or(false)).await {
                Ok(sid) => ok_resp(id, json!({ "session_id": sid })),
                Err(e) => err_resp(id, e.to_string()),
            }
        }
        ClientRequest::SetRemoteControl { id, session_id, enabled, cwd } => {
            match mgr.set_remote_control(session_id, enabled, cwd).await {
                Ok(v) => ok_resp(id, v),
                Err(e) => err_resp(id, e.to_string()),
            }
        }
        ClientRequest::SetVisibleSessions { id, session_ids } => {
            mgr.set_visible(session_ids);
            ok_resp(id, json!({}))
        }
        ClientRequest::ListActiveSessions { id } => {
            let active = mgr.list_active_sessions().await;
            ok_resp(id, json!({ "sessions": active }))
        }
        ClientRequest::ListFiles { id, cwd, query } => {
            let data = list_project_files(&cwd, query.as_deref()).await;
            ok_resp(id, data)
        }
        ClientRequest::ReadFile { id, cwd, path } => {
            let data = read_project_file(&cwd, &path).await;
            ok_resp(id, data)
        }
        ClientRequest::GitStatus { id, cwd } => {
            let data = git_status_summary(&cwd).await;
            ok_resp(id, data)
        }
        ClientRequest::GitDiff { id, cwd } => {
            let data = git_diff_details(&cwd).await;
            ok_resp(id, data)
        }
        ClientRequest::RunShell { id, cwd, command } => {
            let data = run_shell_command(&cwd, &command).await;
            ok_resp(id, data)
        }
        ClientRequest::GetEnvironment {
            id,
            cwd,
            project_id,
        } => {
            let data = get_environment_info(&cwd, &project_id).await;
            ok_resp(id, data)
        }
        ClientRequest::UpdateSessionMeta {
            id,
            session_id,
            project_id,
            title,
            archived,
        } => {
            // The title line goes into the transcript only when no other app's process writes it
            // (Claude.app refuses a rename then too); Clust's own title store gets it either way.
            let project_id = project_id.filter(|_| title.is_none() || mgr.refuse_if_held(&session_id).is_ok());
            // An archived session's Terminal-panel shells end with it (nothing shows them any more).
            if archived == Some(true) {
                terminals::close_session(&session_id);
            }
            match tokio::task::spawn_blocking(move || {
                indexer::update_session_override(&session_id, project_id.as_deref(), title, archived)
            })
            .await
            {
                Ok(Ok(_)) => ok_resp(id, json!({ "ok": true })),
                Ok(Err(e)) => err_resp(id, e.to_string()),
                Err(e) => err_resp(id, e.to_string()),
            }
        }
        ClientRequest::SidebarEdit { id, action, key, name, flag } => {
            match tokio::task::spawn_blocking(move || {
                sidebar::edit(&action, key.as_deref(), name.as_deref(), flag)
            })
            .await
            {
                Ok(Ok(model)) => ok_resp(id, json!({ "sidebar": model })),
                Ok(Err(e)) => err_resp(id, e),
                Err(e) => err_resp(id, e.to_string()),
            }
        }
        ClientRequest::DeleteSession {
            id,
            project_id,
            session_id,
        } => {
            if let Err(e) = mgr.refuse_if_held(&session_id) {
                return err_resp(id, e.to_string());
            }
            let _ = ar.cancel(&mgr, &session_id).await;
            let _ = mgr.stop_and_wait(&session_id).await;
            terminals::close_session(&session_id);
            host_mcp::forget_session(&session_id);
            host_panes::forget_session(&session_id);
            match tokio::task::spawn_blocking(move || {
                indexer::delete_session_file(&project_id, &session_id)
            })
            .await
            {
                Ok(Ok(())) => ok_resp(id, json!({ "deleted": true })),
                Ok(Err(e)) => err_resp(id, e.to_string()),
                Err(e) => err_resp(id, e.to_string()),
            }
        }
        ClientRequest::ScheduleResume {
            id,
            session_id,
            project_id,
            cwd,
            resume_at_ms,
            prompt,
            model,
            effort,
            permission_mode,
            fast_mode,
            reason,
        } => {
            let entry = protocol::ScheduledResume {
                session_id,
                project_id,
                cwd,
                resume_at_ms,
                prompt,
                model,
                effort,
                permission_mode,
                fast_mode,
                armed_at_ms: auto_resume::now_epoch_ms(),
                reason,
            };
            match ar.schedule(&mgr, entry).await {
                Ok(saved) => ok_resp(id, json!({ "schedule": saved })),
                Err(e) => err_resp(id, e.to_string()),
            }
        }
        ClientRequest::CancelScheduledResume { id, session_id } => {
            let cancelled = ar.cancel(&mgr, &session_id).await;
            ok_resp(id, json!({ "cancelled": cancelled }))
        }
        ClientRequest::ListScheduledResumes { id } => {
            let schedules = ar.list().await;
            ok_resp(id, json!({ "schedules": schedules }))
        }
    }
}

/// Every request carries an `id`; serde gives it back without listing each variant.
fn request_id(req: &ClientRequest) -> String {
    serde_json::to_value(req)
        .ok()
        .and_then(|v| v.get("id").and_then(|i| i.as_str()).map(String::from))
        .unwrap_or_default()
}

fn ok_resp(id: String, data: Value) -> ServerMessage {
    ServerMessage::Response {
        id,
        ok: true,
        data: Some(data),
        error: None,
    }
}

fn err_resp(id: String, error: String) -> ServerMessage {
    ServerMessage::Response {
        id,
        ok: false,
        data: None,
        error: Some(error),
    }
}

#[cfg(test)]
mod tests {
    use super::claim_socket;

    #[test]
    fn second_daemon_on_a_live_socket_steps_aside() {
        let dir = std::env::temp_dir().join(format!("clauded-claim-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let sock = dir.join("clauded.sock");
        let first = claim_socket(&sock).unwrap();
        assert!(first.is_some(), "the first daemon takes the lock");
        let _listener = std::os::unix::net::UnixListener::bind(&sock).unwrap();
        assert!(claim_socket(&sock).unwrap().is_none(), "a second daemon exits while the first answers");
        drop(first);
        assert!(claim_socket(&sock).unwrap().is_some(), "the lock is free once the first is gone");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
