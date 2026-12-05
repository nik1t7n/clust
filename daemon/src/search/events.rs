//! Structured history: every transcript event in a DuckDB table, for read-only SQL from agents
//! and the CLI (docs/SEARCH.md, "Event table and SQL").
//!
//! Word and meaning search answer "where was X said"; questions about structure ("which sessions
//! edited this file", "which commands failed yesterday", "tokens per project") need SQL over the
//! log itself. The table is derived from the JSONL transcripts like the word index, keeps its own
//! read offsets, and fills in the background (a full fill is one parse of the history). Nothing
//! is guessed at ingest: tool inputs stay JSON, so any field is reachable with `input->>'key'`.
//!
//! Kept light: two DuckDB threads, a 128 MB memory cap, no external file access. Queries run
//! on a second connection inside a transaction that is always rolled back, as one statement
//! wrapped in `SELECT ... FROM (<query>) LIMIT n`, with a time limit.

use std::borrow::Cow;
use std::collections::HashMap;


use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use anyhow::{anyhow, Context, Result};
use duckdb::{params, Config, Connection};
use serde::de::IgnoredAny;
use serde::Deserialize;
use serde_json::{json, Value};

use super::extract::{head_tail, strip_tag_blocks, TOOL_RESULT_HEAD, TOOL_RESULT_TAIL};
use super::{FileEntry, SessionDir};

/// Bumped when the table layout or what is extracted changes: the file is rebuilt.
const VERSION: i64 = 3;
/// Text of a message kept in the table (the full text is in the word index).
const TEXT_CHARS: usize = 4000;
/// Any string inside a tool input longer than this is cut (file contents of Write and Edit).
const INPUT_STRING_CHARS: usize = 1000;
/// Rows a query may return, and the longest cell shown.
pub const MAX_ROWS: usize = 2000;
const CELL_CHARS: usize = 4000;
const QUERY_TIMEOUT: Duration = Duration::from_secs(20);
/// Rows written per transaction.
const WRITE_BATCH: usize = 4096;

/// What an agent needs to write a query: tables, columns and what they hold.
pub const SCHEMA: &str = r#"Read-only DuckDB SQL over the sessions of every local coding agent on this Mac (Claude Code, Codex, Qwen Code). ts is TIMESTAMPTZ shown in local time; now() - INTERVAL 1 DAY works. Every table has agent: 'claude' | 'codex' | 'qwen'.

events: one row per message part, in order (session_id, pos, block)
  agent, session_id, project_id, subagent (bool: a subagent's transcript or sidechain), ts,
  uuid (message id, as in search hits), parent_uuid, message_id (API message id),
  kind: 'user' | 'assistant' | 'summary' (compaction summaries) | 'tool_use' | 'tool_result' | 'usage' (tokens of one model response, Codex and Qwen),
  tool (tool name, on tool_use), tool_use_id (links a tool_use to its tool_result),
  is_error (bool, on tool_result), input (JSON tool input: input->>'file_path', input->>'command', ...),
  text (message text, or tool output head and tail; up to 4000 chars),
  model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens (usage repeats on every
  part of one API message: use api_calls for totals), cwd, git_branch, src (transcript file), pos, block
tool_calls: tool_use joined to its result: agent, session_id, project_id, subagent, ts, tool, input, is_error, result, uuid, cwd, git_branch
api_calls: one row per API message: agent, message_id, session_id, project_id, ts, model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens
sessions: every session: agent, session_id, project_id, project (folder name), cwd, title (NULL when unknown), archived, first_ts, last_ts, events
Examples:
  SELECT ts, session_id, input->>'file_path' FROM tool_calls WHERE tool IN ('Edit','Write','MultiEdit') AND input->>'file_path' LIKE '%Search.swift' ORDER BY ts DESC
  SELECT ts, input->>'command', left(result, 200) FROM tool_calls WHERE tool = 'Bash' AND is_error AND ts > now() - INTERVAL 1 DAY
  SELECT s.project, sum(output_tokens) FROM api_calls a JOIN sessions s USING (session_id) GROUP BY 1 ORDER BY 2 DESC
  SELECT agent, count(*) FROM sessions WHERE last_ts > now() - INTERVAL 7 DAY GROUP BY 1
Tool names differ by agent (Claude Bash/Edit/Read, Codex exec_command/apply_patch, Qwen run_shell_command/edit/read_file): SELECT agent, tool, count(*) FROM tool_calls GROUP BY 1, 2 ORDER BY 3 DESC shows them."#;

#[derive(Clone, Copy, Default)]
struct Seen {
    offset: u64,
    size: u64,
    ino: u64,
}

pub struct EventStore {
    path: PathBuf,
    /// Writer: appends, deletes, offsets.
    conn: Mutex<Connection>,
    /// Reader for agent queries, so a long query never holds up indexing.
    reader: Mutex<Connection>,
    seen: Mutex<HashMap<String, Seen>>,
    sessions_fp: Mutex<u64>,
}

/// One row of `event_rows`.
struct Row {
    pos: i64,
    block: i32,
    subagent: bool,
    ts_ms: i64,
    uuid: Option<String>,
    parent_uuid: Option<String>,
    message_id: Option<String>,
    kind: &'static str,
    tool: Option<String>,
    tool_use_id: Option<String>,
    is_error: Option<bool>,
    input: Option<String>,
    text: Option<String>,
    model: Option<String>,
    usage: [Option<i64>; 4],
    cwd: Option<String>,
    git_branch: Option<String>,
}

impl EventStore {
    pub fn open(dir: &Path) -> Result<Self> {
        std::fs::create_dir_all(dir)?;
        let path = dir.join("events.duckdb");
        let conn = Self::connect(&path)?;
        let ver: i64 = conn
            .query_row("SELECT v FROM meta", [], |r| r.get(0))
            .unwrap_or(-1);
        let conn = if ver != VERSION {
            drop(conn);
            let _ = std::fs::remove_file(&path);
            let _ = std::fs::remove_file(path.with_extension("duckdb.wal"));
            let c = Self::connect(&path)?;
            c.execute_batch(&create_sql()).context("create event tables")?;
            c
        } else {
            conn
        };
        let mut seen = HashMap::new();
        {
            let mut st = conn.prepare("SELECT src, \"offset\", size, ino FROM files")?;
            let rows = st.query_map([], |r| {
                Ok((r.get::<_, String>(0)?, Seen { offset: r.get::<_, i64>(1)? as u64, size: r.get::<_, i64>(2)? as u64, ino: r.get::<_, i64>(3)? as u64 }))
            })?;
            for r in rows.flatten() {
                seen.insert(r.0, r.1);
            }
        }
        let _ = conn.execute_batch("CHECKPOINT");
        let reader = conn.try_clone()?;
        Ok(Self { path, conn: Mutex::new(conn), reader: Mutex::new(reader), seen: Mutex::new(seen), sessions_fp: Mutex::new(0) })
    }

    fn connect(path: &Path) -> Result<Connection> {
        let cfg = Config::default()
            .threads(2)?
            .max_memory("128MB")?
            .with("enable_external_access", "false")?;
        Connection::open_with_flags(path, cfg).with_context(|| format!("open {}", path.display()))
    }

    /// Whether this file has lines the table has not read.
    pub(super) fn needs(&self, e: &FileEntry) -> bool {
        self.seen.lock().unwrap().get(&e.rel).map_or(true, |s| s.size != e.size || s.ino != e.ino)
    }

    /// Reads what was appended to a file (all of it when it is new or was replaced).
    pub(super) fn index_file(&self, e: &FileEntry) -> Result<usize> {
        let prev = self.seen.lock().unwrap().get(&e.rel).copied();
        let mut start = 0u64;
        let mut replace = false;
        match prev {
            Some(p) if p.ino == e.ino && e.size >= p.offset => start = p.offset,
            Some(_) => replace = true,
            None => {}
        }
        if e.compressed && prev.is_some() {
            replace = true;
            start = 0;
        }
        let mut recs = super::sources::Records::open(e, start)?;
        let mut lines: Vec<Vec<u8>> = Vec::new();
        let mut pos = start;
        let mut rows = Vec::new();
        let mut total = 0usize;
        while let Some((at, after)) = recs.next(&mut lines)? {
            for l in lines.drain(..) {
                extract(&l, at as i64, e.subagent_file, e.mtime_ms, &mut rows);
            }
            pos = after;
            // small transactions: memory stays flat however big the transcript is
            if rows.len() >= WRITE_BATCH {
                total += rows.len();
                self.write(e, std::mem::take(&mut rows), Seen { offset: pos, size: e.size, ino: e.ino }, replace)?;
                replace = false;
            }
        }
        total += rows.len();
        self.write(e, rows, Seen { offset: pos, size: e.size, ino: e.ino }, replace)?;
        Ok(total)
    }

    fn write(&self, e: &FileEntry, rows: Vec<Row>, seen: Seen, replace: bool) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute_batch("BEGIN TRANSACTION")?;
        let res = (|| -> Result<()> {
            if replace {
                conn.execute("DELETE FROM event_rows WHERE src = ?", params![e.rel])?;
            }
            if !rows.is_empty() {
                let mut app = conn.appender("event_rows")?;
                for r in rows {
                    app.append_row(params![
                        e.rel,
                        r.pos,
                        r.block,
                        e.session_id,
                        e.project_id,
                        r.subagent,
                        r.ts_ms,
                        r.uuid,
                        r.parent_uuid,
                        r.message_id,
                        r.kind,
                        r.tool,
                        r.tool_use_id,
                        r.is_error,
                        r.input,
                        r.text,
                        r.model,
                        r.usage[0],
                        r.usage[1],
                        r.usage[2],
                        r.usage[3],
                        r.cwd,
                        r.git_branch,
                        e.agent.as_str(),
                    ])?;
                }
                app.flush()?;
            }
            conn.execute(
                "INSERT OR REPLACE INTO files VALUES (?, ?, ?, ?)",
                params![e.rel, seen.offset as i64, seen.size as i64, seen.ino as i64],
            )?;
            Ok(())
        })();
        match res {
            Ok(()) => {
                conn.execute_batch("COMMIT")?;
                self.seen.lock().unwrap().insert(e.rel.clone(), seen);
                Ok(())
            }
            Err(err) => {
                let _ = conn.execute_batch("ROLLBACK");
                Err(err)
            }
        }
    }

    /// A vanished transcript takes its rows with it.
    pub(super) fn remove(&self, rel: &str) {
        let conn = self.conn.lock().unwrap();
        let _ = conn.execute("DELETE FROM event_rows WHERE src = ?", params![rel]);
        let _ = conn.execute("DELETE FROM files WHERE src = ?", params![rel]);
        self.seen.lock().unwrap().remove(rel);
    }

    /// Titles and projects, replaced when the session directory changed.
    pub(super) fn set_sessions(&self, dir: &SessionDir) {
        let fp = {
            use std::hash::{Hash, Hasher};
            let mut h = std::collections::hash_map::DefaultHasher::new();
            let mut keys: Vec<&String> = dir.sessions.keys().collect();
            keys.sort();
            for k in keys {
                let s = &dir.sessions[k];
                (k, &s.title, &s.project_id, s.archived).hash(&mut h);
            }
            dir.projects.hash(&mut h);
            h.finish()
        };
        if *self.sessions_fp.lock().unwrap() == fp {
            return;
        }
        let conn = self.conn.lock().unwrap();
        let res = (|| -> Result<()> {
            conn.execute_batch("BEGIN TRANSACTION; DELETE FROM session_titles; DELETE FROM projects;")?;
            let mut app = conn.appender("session_titles")?;
            for (id, s) in &dir.sessions {
                app.append_row(params![id, s.title, s.archived])?;
            }
            app.flush()?;
            drop(app);
            let mut app = conn.appender("projects")?;
            for (id, name, cwd) in &dir.projects {
                app.append_row(params![id, name, cwd])?;
            }
            app.flush()?;
            drop(app);
            conn.execute_batch("COMMIT")?;
            Ok(())
        })();
        match res {
            Ok(()) => *self.sessions_fp.lock().unwrap() = fp,
            Err(e) => {
                let _ = conn.execute_batch("ROLLBACK");
                tracing::warn!("event table sessions: {:#}", e);
            }
        }
    }

    /// Moves the write-ahead log into the file, so replayed rows do not sit in memory.
    pub fn checkpoint(&self) {
        let _ = self.conn.lock().unwrap().execute_batch("CHECKPOINT");
    }

    pub fn rows(&self) -> i64 {
        let conn = self.conn.lock().unwrap();
        conn.query_row("SELECT count(*) FROM event_rows", [], |r| r.get(0)).unwrap_or(0)
    }

    /// Runs one read-only statement; columns and rows as strings.
    pub fn query(&self, sql: &str, limit: usize) -> Result<Value> {
        let t0 = Instant::now();
        let limit = limit.clamp(1, MAX_ROWS);
        let body = sql.trim().trim_end_matches(';').trim();
        if body.is_empty() {
            return Err(anyhow!("empty query"));
        }
        let conn = self.reader.lock().unwrap();
        // DuckDB's own parser decides: exactly one SELECT (json_serialize_sql refuses anything
        // else), so nothing can close the read-only transaction or write behind the wrapper
        let parsed: String = conn.query_row("SELECT json_serialize_sql(?::VARCHAR)", params![body], |r| r.get(0))?;
        let pv: Value = serde_json::from_str(&parsed).unwrap_or(Value::Null);
        if pv["error"].as_bool() != Some(false) {
            let msg = pv["error_message"].as_str().unwrap_or("not a query");
            return Err(anyhow!("only one SELECT statement is allowed: {msg}"));
        }
        if pv["statements"].as_array().map_or(0, |a| a.len()) != 1 {
            return Err(anyhow!("only one SELECT statement is allowed"));
        }
        let wrapped = format!("SELECT COLUMNS(*)::VARCHAR FROM ({body}\n) LIMIT {}", limit + 1);
        let handle = conn.interrupt_handle();
        let (tx, rx) = std::sync::mpsc::channel::<()>();
        let watchdog = std::thread::spawn(move || {
            if rx.recv_timeout(QUERY_TIMEOUT).is_err() {
                handle.interrupt();
            }
        });
        conn.execute_batch("BEGIN TRANSACTION")?;
        let out = (|| -> Result<(Vec<String>, Vec<Vec<Value>>)> {
            let mut st = conn.prepare(&wrapped)?;
            let mut rows_out: Vec<Vec<Value>> = Vec::new();
            let mut rows = st.query([])?;
            let mut cols: Vec<String> = Vec::new();
            while let Some(r) = rows.next()? {
                if cols.is_empty() {
                    cols = r.as_ref().column_names();
                }
                let n = cols.len();
                let mut row = Vec::with_capacity(n);
                for i in 0..n {
                    let v: Option<String> = r.get(i)?;
                    row.push(v.map_or(Value::Null, |s| Value::String(cut(&s, CELL_CHARS))));
                }
                rows_out.push(row);
            }
            drop(rows);
            if cols.is_empty() {
                cols = st.column_names();
            }
            Ok((cols, rows_out))
        })();
        let _ = conn.execute_batch("ROLLBACK");
        let _ = tx.send(());
        let _ = watchdog.join();
        let (cols, mut rows) = out.map_err(|e| {
            if t0.elapsed() >= QUERY_TIMEOUT {
                anyhow!("query stopped after {} s", QUERY_TIMEOUT.as_secs())
            } else {
                e
            }
        })?;
        let truncated = rows.len() > limit;
        rows.truncate(limit);
        Ok(json!({"columns": cols, "rows": rows, "truncated": truncated, "took_ms": t0.elapsed().as_millis() as u64}))
    }

    /// The first typed message of every session of the other agents (their logs carry no title).
    pub fn first_user_texts(&self) -> HashMap<String, String> {
        let conn = self.reader.lock().unwrap();
        let mut out = HashMap::new();
        let sql = "SELECT session_id, arg_min(text, pos) FROM event_rows WHERE agent <> 'claude' AND kind = 'user' GROUP BY 1";
        if let Ok(mut st) = conn.prepare(sql) {
            if let Ok(rows) = st.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, Option<String>>(1)?))) {
                for (sid, t) in rows.flatten() {
                    if let Some(t) = t {
                        out.insert(sid, t);
                    }
                }
            }
        }
        out
    }

    /// A session of another agent read back from the table, in the shape of the daemon's
    /// `get_transcript` (`messages` with `blocks`), for `read_session` and `--read`. Text is the
    /// table's (messages up to 4000 chars, tool output head and tail).
    pub fn transcript(&self, session: &str, around: Option<&str>, limit: usize) -> Result<Value> {
        let conn = self.reader.lock().unwrap();
        let sid: Option<String> = conn
            .query_row(
                "SELECT session_id FROM event_rows WHERE session_id = ?1 OR (length(?1) >= 4 AND starts_with(session_id, ?1)) ORDER BY session_id = ?1 DESC LIMIT 1",
                params![session],
                |r| r.get(0),
            )
            .ok();
        let Some(sid) = sid else { return Ok(json!({"messages": [], "has_more": false})) };
        let mut st = conn.prepare(
            "SELECT uuid, kind, ts_ms, text, tool, input, is_error FROM event_rows
             WHERE session_id = ? AND kind <> 'usage' ORDER BY src, pos, block",
        )?;
        let rows = st.query_map(params![sid], |r| {
            Ok((
                r.get::<_, Option<String>>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, i64>(2)?,
                r.get::<_, Option<String>>(3)?,
                r.get::<_, Option<String>>(4)?,
                r.get::<_, Option<String>>(5)?,
                r.get::<_, Option<bool>>(6)?,
            ))
        })?;
        let mut msgs: Vec<Value> = Vec::new();
        for (uuid, kind, ts, text, tool, input, is_error) in rows.flatten() {
            let uuid = uuid.unwrap_or_default();
            let (role, block) = match kind.as_str() {
                "tool_use" => ("assistant", json!({"type": "tool_use", "name": tool,
                    "input": input.as_deref().and_then(|i| serde_json::from_str::<Value>(i).ok()).unwrap_or(Value::Null)})),
                "tool_result" => {
                    let body = text.unwrap_or_default();
                    let body = if is_error == Some(true) { format!("(error) {body}") } else { body };
                    ("user", json!({"type": "tool_result", "content": body}))
                }
                other => (if other == "assistant" { "assistant" } else if other == "summary" { "summary" } else { "user" },
                          json!({"type": "text", "text": text.unwrap_or_default()})),
            };
            let same = msgs.last().is_some_and(|m| m["id"] == json!(uuid) && m["role"] == json!(role));
            if same {
                if let Some(b) = msgs.last_mut().and_then(|m| m["blocks"].as_array_mut()) {
                    b.push(block);
                }
            } else {
                let when = chrono::DateTime::from_timestamp_millis(ts).map(|t| t.to_rfc3339()).unwrap_or_default();
                msgs.push(json!({"id": uuid, "role": role, "timestamp": when, "blocks": [block]}));
            }
        }
        let at = around.and_then(|a| msgs.iter().position(|m| m["id"] == json!(a)));
        let from = match at {
            Some(p) => p.saturating_sub(30),
            None => msgs.len().saturating_sub(limit),
        };
        let has_more = from > 0;
        let target = at.map(|p| msgs[p]["id"].clone());
        Ok(json!({"messages": msgs.split_off(from), "has_more": has_more, "target_id": target, "session_id": sid}))
    }

    pub fn schema(&self) -> Value {
        json!({"schema": SCHEMA, "events": self.rows(), "file": self.path.display().to_string()})
    }
}

fn create_sql() -> String {
    format!(
        r#"
CREATE TABLE meta(v BIGINT);
INSERT INTO meta VALUES ({VERSION});
CREATE TABLE files(src VARCHAR PRIMARY KEY, "offset" BIGINT, size BIGINT, ino BIGINT);
CREATE TABLE event_rows(
  src VARCHAR, pos BIGINT, block INTEGER, session_id VARCHAR, project_id VARCHAR, subagent BOOLEAN,
  ts_ms BIGINT, uuid VARCHAR, parent_uuid VARCHAR, message_id VARCHAR, kind VARCHAR,
  tool VARCHAR, tool_use_id VARCHAR, is_error BOOLEAN, input JSON, text VARCHAR, model VARCHAR,
  input_tokens BIGINT, output_tokens BIGINT, cache_read_tokens BIGINT, cache_write_tokens BIGINT,
  cwd VARCHAR, git_branch VARCHAR, agent VARCHAR);
CREATE TABLE session_titles(session_id VARCHAR, title VARCHAR, archived BOOLEAN);
CREATE TABLE projects(project_id VARCHAR, project VARCHAR, cwd VARCHAR);
CREATE VIEW events AS
  SELECT agent, session_id, project_id, subagent, to_timestamp(ts_ms / 1000.0) AS ts,
         uuid, parent_uuid, message_id, kind, tool, tool_use_id, is_error, input, text, model,
         input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, cwd, git_branch, src, pos, block
  FROM event_rows;
CREATE VIEW tool_calls AS
  SELECT u.agent, u.session_id, u.project_id, u.subagent, u.ts, u.tool, u.input, r.is_error, r.text AS result, u.uuid, u.cwd, u.git_branch
  FROM events u LEFT JOIN events r ON r.kind = 'tool_result' AND r.tool_use_id = u.tool_use_id AND r.session_id = u.session_id
  WHERE u.kind = 'tool_use';
CREATE VIEW api_calls AS
  SELECT message_id, any_value(agent) AS agent, any_value(session_id) AS session_id, any_value(project_id) AS project_id, min(ts) AS ts,
         any_value(model) AS model, max(input_tokens) AS input_tokens, max(output_tokens) AS output_tokens,
         max(cache_read_tokens) AS cache_read_tokens, max(cache_write_tokens) AS cache_write_tokens
  FROM events WHERE kind IN ('assistant', 'tool_use', 'usage') AND message_id IS NOT NULL GROUP BY message_id;
CREATE VIEW sessions AS
  SELECT any_value(e.agent) AS agent, e.session_id, e.project_id, coalesce(any_value(p.project), e.project_id) AS project, any_value(p.cwd) AS cwd,
         any_value(t.title) AS title, coalesce(any_value(t.archived), false) AS archived,
         min(e.ts) AS first_ts, max(e.ts) AS last_ts, count(*) AS events
  FROM events e LEFT JOIN session_titles t USING (session_id) LEFT JOIN projects p USING (project_id)
  GROUP BY e.session_id, e.project_id;
"#
    )
}

// ---- extraction -----------------------------------------------------------------------------

#[derive(Deserialize)]
struct Rec<'a> {
    #[serde(rename = "type", borrow, default)]
    typ: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    uuid: Option<Cow<'a, str>>,
    #[serde(rename = "parentUuid", borrow, default)]
    parent_uuid: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    timestamp: Option<Cow<'a, str>>,
    #[serde(rename = "isSidechain", default)]
    is_sidechain: Option<bool>,
    #[serde(rename = "isMeta", default)]
    is_meta: Option<bool>,
    #[serde(rename = "isCompactSummary", default)]
    is_compact: Option<bool>,
    #[serde(rename = "toolUseResult", default)]
    tool_use_result: Option<IgnoredAny>,
    #[serde(borrow, default)]
    cwd: Option<Cow<'a, str>>,
    #[serde(rename = "gitBranch", borrow, default)]
    git_branch: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    message: Option<Msg<'a>>,
    #[serde(borrow, default)]
    summary: Option<Cow<'a, str>>,
    #[serde(rename = "leafUuid", borrow, default)]
    leaf_uuid: Option<Cow<'a, str>>,
}

#[derive(Deserialize)]
struct Msg<'a> {
    #[serde(borrow, default)]
    id: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    model: Option<Cow<'a, str>>,
    #[serde(default)]
    usage: Option<Usage>,
    #[serde(default)]
    content: Option<Value>,
}

#[derive(Deserialize)]
struct Usage {
    input_tokens: Option<i64>,
    output_tokens: Option<i64>,
    cache_read_input_tokens: Option<i64>,
    cache_creation_input_tokens: Option<i64>,
}

fn extract(line: &[u8], pos: i64, subagent_file: bool, fallback_ts: i64, out: &mut Vec<Row>) {
    if line.first() != Some(&b'{') {
        return;
    }
    let Ok(rec) = serde_json::from_slice::<Rec>(line) else { return };
    let typ = rec.typ.as_deref().unwrap_or("");
    let ts_ms = rec
        .timestamp
        .as_deref()
        .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
        .map(|t| t.timestamp_millis())
        .unwrap_or(fallback_ts);
    let s = |c: &Option<Cow<str>>| c.as_deref().map(str::to_string);
    let base = |block: i32, kind: &'static str| Row {
        pos,
        block,
        subagent: subagent_file || rec.is_sidechain == Some(true),
        ts_ms,
        uuid: s(&rec.uuid),
        parent_uuid: s(&rec.parent_uuid),
        message_id: None,
        kind,
        tool: None,
        tool_use_id: None,
        is_error: None,
        input: None,
        text: None,
        model: None,
        usage: [None; 4],
        cwd: s(&rec.cwd),
        git_branch: s(&rec.git_branch),
    };
    if typ == "usage" {
        // tokens of one model response, from the logs of other agents (sources.rs)
        if let Some(m) = &rec.message {
            let mut r = base(0, "usage");
            r.message_id = m.id.as_deref().map(str::to_string);
            r.model = m.model.as_deref().map(str::to_string);
            if let Some(u) = &m.usage {
                r.usage = [u.input_tokens, u.output_tokens, u.cache_read_input_tokens, u.cache_creation_input_tokens];
            }
            out.push(r);
        }
        return;
    }
    if typ == "summary" {
        if let Some(t) = rec.summary.as_deref() {
            let mut r = base(0, "summary");
            r.uuid = s(&rec.leaf_uuid);
            r.text = Some(cut(t, TEXT_CHARS));
            out.push(r);
        }
        return;
    }
    if (typ != "user" && typ != "assistant") || rec.is_meta == Some(true) {
        return;
    }
    let Some(msg) = &rec.message else { return };
    let is_tool_answer = rec.tool_use_result.is_some();
    let compact = rec.is_compact == Some(true);
    let text_kind: &'static str = if typ == "assistant" { "assistant" } else if compact { "summary" } else { "user" };
    let with_msg = |mut r: Row| {
        if typ == "assistant" {
            r.message_id = msg.id.as_deref().map(str::to_string);
            r.model = msg.model.as_deref().map(str::to_string);
            if let Some(u) = &msg.usage {
                r.usage = [u.input_tokens, u.output_tokens, u.cache_read_input_tokens, u.cache_creation_input_tokens];
            }
        }
        r
    };
    let clean = |t: &str| -> String {
        if typ == "user" && !compact {
            strip_tag_blocks(t)
        } else {
            t.to_string()
        }
    };
    match &msg.content {
        Some(Value::String(t)) => {
            if typ == "user" && is_tool_answer {
                return;
            }
            let t = clean(t);
            if !t.trim().is_empty() {
                let mut r = with_msg(base(0, text_kind));
                r.text = Some(cut(&t, TEXT_CHARS));
                out.push(r);
            }
        }
        Some(Value::Array(blocks)) => {
            let mut text = String::new();
            for (i, b) in blocks.iter().enumerate() {
                let bt = b.get("type").and_then(Value::as_str).unwrap_or("");
                match bt {
                    "text" => {
                        if typ == "user" && is_tool_answer {
                            continue;
                        }
                        let Some(t) = b.get("text").and_then(Value::as_str) else { continue };
                        let t = clean(t);
                        if t.trim().is_empty() {
                            continue;
                        }
                        if !text.is_empty() {
                            text.push_str("\n\n");
                        }
                        text.push_str(&t);
                    }
                    "tool_use" => {
                        let mut r = with_msg(base(i as i32 + 1, "tool_use"));
                        r.tool = b.get("name").and_then(Value::as_str).map(str::to_string);
                        r.tool_use_id = b.get("id").and_then(Value::as_str).map(str::to_string);
                        r.input = b.get("input").map(|v| cap_strings(v).to_string());
                        out.push(r);
                    }
                    "tool_result" => {
                        let body = match b.get("content") {
                            Some(Value::String(s)) => s.clone(),
                            Some(Value::Array(inner)) => inner
                                .iter()
                                .filter_map(|ib| ib.get("text").and_then(Value::as_str))
                                .collect::<Vec<_>>()
                                .join("\n"),
                            _ => String::new(),
                        };
                        let mut r = base(i as i32 + 1, "tool_result");
                        r.tool_use_id = b.get("tool_use_id").and_then(Value::as_str).map(str::to_string);
                        r.is_error = Some(b.get("is_error").and_then(Value::as_bool).unwrap_or(false));
                        r.text = Some(head_tail(&body, TOOL_RESULT_HEAD, TOOL_RESULT_TAIL));
                        out.push(r);
                    }
                    _ => {}
                }
            }
            if !text.is_empty() {
                let mut r = with_msg(base(0, text_kind));
                r.text = Some(cut(&text, TEXT_CHARS));
                out.push(r);
            }
        }
        _ => {}
    }
}

/// The input with every long string cut, so a Write of a whole file stays small.
fn cap_strings(v: &Value) -> Value {
    match v {
        Value::String(s) if s.chars().count() > INPUT_STRING_CHARS => {
            Value::String(format!("{}...[{} chars]", cut_plain(s, INPUT_STRING_CHARS), s.chars().count()))
        }
        Value::Array(a) => Value::Array(a.iter().map(cap_strings).collect()),
        Value::Object(o) => Value::Object(o.iter().map(|(k, v)| (k.clone(), cap_strings(v))).collect()),
        other => other.clone(),
    }
}

fn cut_plain(s: &str, n: usize) -> &str {
    match s.char_indices().nth(n) {
        Some((i, _)) => &s[..i],
        None => s,
    }
}

fn cut(s: &str, n: usize) -> String {
    match s.char_indices().nth(n) {
        Some((i, _)) => format!("{}...", &s[..i]),
        None => s.to_string(),
    }
}

/// Plain text of a `history_sql` / `history_schema` answer for the terminal.
pub fn render(data: &Value) -> String {
    if let Some(s) = data.get("schema").and_then(Value::as_str) {
        let n = data.get("events").and_then(Value::as_i64).unwrap_or(0);
        return format!("{s}\n\n{n} event rows.\n");
    }
    let cols: Vec<&str> = data["columns"].as_array().map(|a| a.iter().filter_map(Value::as_str).collect()).unwrap_or_default();
    let mut out = String::new();
    out.push_str(&cols.join("\t"));
    out.push('\n');
    let rows = data["rows"].as_array().cloned().unwrap_or_default();
    for r in &rows {
        let cells: Vec<String> = r
            .as_array()
            .map(|a| a.iter().map(|v| v.as_str().map(|s| s.replace(['\n', '\t'], " ")).unwrap_or_else(|| "NULL".into())).collect())
            .unwrap_or_default();
        out.push_str(&cells.join("\t"));
        out.push('\n');
    }
    let more = if data["truncated"].as_bool() == Some(true) { ", more not shown (--limit)" } else { "" };
    out.push_str(&format!("({} rows in {} ms{})\n", rows.len(), data["took_ms"].as_u64().unwrap_or(0), more));
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn run(line: &str) -> Vec<Row> {
        let mut v = Vec::new();
        extract(line.as_bytes(), 0, false, 0, &mut v);
        v
    }

    #[test]
    fn parts_of_a_record() {
        let a = run(r#"{"type":"assistant","uuid":"u1","timestamp":"2026-12-04T10:00:00Z","cwd":"/p","message":{"id":"m1","model":"claude-opus-5-5","usage":{"input_tokens":5,"output_tokens":7},"content":[{"type":"text","text":"hi"},{"type":"tool_use","id":"t1","name":"Edit","input":{"file_path":"/a.swift","old_string":"x"}}]}}"#);
        assert_eq!(a.len(), 2);
        assert_eq!(a[0].kind, "tool_use");
        assert_eq!(a[0].tool.as_deref(), Some("Edit"));
        assert!(a[0].input.as_deref().unwrap().contains("/a.swift"));
        assert_eq!(a[1].kind, "assistant");
        assert_eq!(a[1].usage[1], Some(7));
        let u = run(r#"{"type":"user","uuid":"u2","toolUseResult":{},"message":{"content":[{"type":"tool_result","tool_use_id":"t1","is_error":true,"content":"boom"}]}}"#);
        assert_eq!(u.len(), 1);
        assert_eq!(u[0].is_error, Some(true));
        assert!(run(r#"{"type":"user","isMeta":true,"uuid":"u3","message":{"content":"x"}}"#).is_empty());
    }

    #[test]
    fn store_roundtrip_and_read_only() {
        let dir = std::env::temp_dir().join(format!("clust-events-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let st = EventStore::open(&dir).unwrap();
        let f = dir.join("s1.jsonl");
        std::fs::write(&f, concat!(
            r#"{"type":"user","uuid":"u1","timestamp":"2026-12-04T10:00:00Z","message":{"content":"hello"}}"#, "\n",
            r#"{"type":"assistant","uuid":"u2","timestamp":"2026-12-04T10:00:01Z","message":{"id":"m","content":[{"type":"tool_use","id":"t","name":"Bash","input":{"command":"ls"}}]}}"#, "\n",
            r#"{"type":"user","uuid":"u3","toolUseResult":{},"message":{"content":[{"type":"tool_result","tool_use_id":"t","is_error":true,"content":"nope"}]}}"#, "\n",
        )).unwrap();
        let md = std::fs::metadata(&f).unwrap();
        let e = super::super::entry("p", "s1", "p/s1.jsonl".into(), f.clone(), false, &md);
        assert!(st.needs(&e));
        assert_eq!(st.index_file(&e).unwrap(), 3);
        assert!(!st.needs(&e));
        let q = st.query("SELECT tool, input->>'command' AS cmd, is_error FROM tool_calls", 10).unwrap();
        assert_eq!(q["rows"][0], json!(["Bash", "ls", "true"]));
        assert!(st.query("DELETE FROM event_rows", 10).is_err());
        assert!(st.query("SELECT 1; DELETE FROM event_rows", 10).is_err());
        assert!(st.query("SELECT 1); COMMIT; DELETE FROM event_rows; SELECT (1", 10).is_err());
        let q = st.query("WITH x AS (SELECT count(*) AS n FROM events WHERE ts > now() - INTERVAL 100 YEAR) SELECT n FROM x", 10).unwrap();
        assert_eq!(q["rows"][0], json!(["3"]));
        assert_eq!(st.rows(), 3);
        drop(st);
        // reopened: offsets kept, nothing read twice
        let st = EventStore::open(&dir).unwrap();
        assert!(!st.needs(&e));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
