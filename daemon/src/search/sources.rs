//! Session logs of every local coding agent, read as one kind of record (docs/SEARCH.md, "Agents").
//!
//! Claude Code transcripts are the reference shape: the word index (`extract.rs`) and the event
//! table (`events.rs`) read their records. Codex and Qwen Code logs are turned into records of
//! that shape line by line, decided by the structure of each record (never by words), so every
//! reader downstream (words, trigrams, meaning, SQL, reading a session) works for every agent:
//!
//! - Codex (`~/.codex/sessions/**/rollout-*.jsonl`, archived `~/.codex/archived_sessions/*.jsonl.zst`):
//!   typed text is the UI event of a user message (`event_msg` `item_completed` of a UserMessage,
//!   `user_message` in older logs), because `response_item` user messages also carry injected
//!   context (AGENTS.md, environment); replies are `response_item` assistant messages; tools are
//!   `*_call` items and their `*_call_output`; compaction is `compacted.message`; usage is
//!   `token_usage_record` (`token_count` in older logs); a subagent thread says so in
//!   `session_meta.source.subagent`. Reasoning is not indexed (like Claude's thinking).
//! - Qwen Code (`~/.qwen/projects/<project>/chats/<session>.jsonl`): `user` records the person typed
//!   (`provenance` other than `system`, no `subtype`), `assistant` parts (`thought` parts skipped,
//!   `functionCall` is a tool call, `usageMetadata` the usage), `tool_result` (`functionResponse`
//!   with its error status) and `chat_compression` (the state snapshot is the summary).
//!
//! A session's project is the folder it ran in, encoded the way Claude Code names its project
//! folders, so `project:NAME` finds the same folder's sessions of every agent.

use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use anyhow::{Context, Result};
use serde::Deserialize;
use serde_json::value::RawValue;
use serde_json::{json, Value};

use super::types::Agent;
use super::FileEntry;

pub fn codex_home() -> PathBuf {
    dirs::home_dir().unwrap_or_else(|| PathBuf::from("/")).join(".codex")
}

pub fn qwen_projects() -> PathBuf {
    dirs::home_dir().unwrap_or_else(|| PathBuf::from("/")).join(".qwen").join("projects")
}

/// A folder path as a project id: Claude Code's own rule for its project folders (every
/// character other than an ASCII letter or digit becomes `-`).
pub fn project_id_for(cwd: &str) -> String {
    cwd.trim_end_matches('/').chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect()
}

/// Every session file of the other agents.
pub(super) fn walk_others() -> Vec<FileEntry> {
    let mut out = walk_codex(&codex_home());
    out.extend(walk_qwen(&qwen_projects()));
    out
}

/// Folders whose timestamp changes when a session of another agent starts.
pub fn watch_dirs() -> Vec<PathBuf> {
    let mut v: Vec<PathBuf> = std::fs::read_dir(qwen_projects())
        .map(|r| r.flatten().map(|e| e.path().join("chats")).collect())
        .unwrap_or_default();
    v.push(qwen_projects());
    let today = chrono::Local::now();
    v.push(codex_home().join("sessions").join(today.format("%Y/%m/%d").to_string()));
    v.push(codex_home().join("archived_sessions"));
    v
}

/// The session id of a main session file (`None` for a Claude subagent transcript, whose
/// session is its parent's).
pub(super) fn main_session_of(rel: &str) -> Option<String> {
    let name = rel.rsplit('/').next()?;
    let stem = name.trim_end_matches(".zst").trim_end_matches(".jsonl");
    if rel.starts_with("codex/") {
        return codex_session_id(stem);
    }
    if rel.starts_with("qwen/") {
        return Some(stem.to_string());
    }
    (rel.matches('/').count() == 1).then(|| stem.to_string())
}

/// The session whose vectors go with the file `rel`: a Claude main transcript holds its whole
/// session. A Codex thread is split into several logs (`<thread>_<window>`, and a finished log is
/// replaced by its `.zst`), so one log leaving must not take the thread's other vectors with it;
/// vectors of a log that is gone simply find no unit and are never shown.
pub(super) fn vectors_session_of(rel: &str) -> Option<String> {
    if rel.starts_with("codex/") || rel.starts_with("qwen/") {
        return None;
    }
    main_session_of(rel)
}

/// `rollout-2026-11-25T06-57-51-<thread uuid>[_<window uuid>]`: the thread's uuid.
fn codex_session_id(stem: &str) -> Option<String> {
    let rest = stem.strip_prefix("rollout-")?;
    // the timestamp `YYYY-MM-DDTHH-MM-SS-` comes first
    let id = rest.get(20..56)?;
    let uuid_shaped = id.len() == 36
        && id.char_indices().all(|(i, c)| if [8, 13, 18, 23].contains(&i) { c == '-' } else { c.is_ascii_hexdigit() });
    uuid_shaped.then(|| id.to_string())
}

fn walk_qwen(root: &Path) -> Vec<FileEntry> {
    let mut out = Vec::new();
    let Ok(projects) = std::fs::read_dir(root) else { return out };
    for p in projects.flatten() {
        let pname = p.file_name().to_string_lossy().to_string();
        let Ok(chats) = std::fs::read_dir(p.path().join("chats")) else { continue };
        let project_id = project_id_for(&pname);
        for c in chats.flatten() {
            let fname = c.file_name().to_string_lossy().to_string();
            let Ok(md) = c.metadata() else { continue };
            if !md.is_file() || !fname.ends_with(".jsonl") {
                continue;
            }
            let session = fname.trim_end_matches(".jsonl").to_string();
            let mut e = super::entry(&project_id, &session, format!("qwen/{pname}/chats/{fname}"), c.path(), false, &md);
            e.agent = Agent::Qwen;
            out.push(e);
        }
    }
    out
}

/// What the first line of a Codex log says about its session.
#[derive(Clone)]
struct CodexHead {
    cwd: Option<String>,
    subagent: bool,
}

/// First lines already read, by path and inode (a log's first line never changes).
static HEADS: Mutex<Option<HashMap<PathBuf, (u64, CodexHead)>>> = Mutex::new(None);

fn walk_codex(home: &Path) -> Vec<FileEntry> {
    let mut files = Vec::new();
    collect_codex(&home.join("sessions"), &mut files, 0);
    collect_codex(&home.join("archived_sessions"), &mut files, 3);
    let mut out = Vec::with_capacity(files.len());
    let mut guard = HEADS.lock().unwrap();
    let heads = guard.get_or_insert_with(HashMap::new);
    for (path, md) in files {
        let fname = path.file_name().map(|f| f.to_string_lossy().to_string()).unwrap_or_default();
        let stem = fname.trim_end_matches(".zst").trim_end_matches(".jsonl");
        let Some(session) = codex_session_id(stem) else { continue };
        use std::os::unix::fs::MetadataExt;
        let head = match heads.get(&path) {
            Some((ino, h)) if *ino == md.ino() => h.clone(),
            _ => {
                let h = read_codex_head(&path).unwrap_or(CodexHead { cwd: None, subagent: false });
                heads.insert(path.clone(), (md.ino(), h.clone()));
                h
            }
        };
        let project_id = head.cwd.as_deref().map(project_id_for).unwrap_or_else(|| "codex".to_string());
        let rel = format!("codex/{}", path.strip_prefix(home).unwrap_or(&path).to_string_lossy());
        let mut e = super::entry(&project_id, &session, rel, path.clone(), head.subagent, &md);
        e.agent = Agent::Codex;
        e.compressed = fname.ends_with(".zst");
        e.cwd = head.cwd;
        out.push(e);
    }
    out
}

/// `sessions/YYYY/MM/DD/*.jsonl` (depth 3), `archived_sessions/*.jsonl[.zst]`.
fn collect_codex(dir: &Path, out: &mut Vec<(PathBuf, std::fs::Metadata)>, depth: u32) {
    let Ok(rd) = std::fs::read_dir(dir) else { return };
    for e in rd.flatten() {
        let Ok(md) = e.metadata() else { continue };
        let name = e.file_name().to_string_lossy().to_string();
        if md.is_dir() && depth < 3 {
            collect_codex(&e.path(), out, depth + 1);
        } else if md.is_file() && (name.ends_with(".jsonl") || name.ends_with(".jsonl.zst")) {
            out.push((e.path(), md));
        }
    }
}

fn read_codex_head(path: &Path) -> Option<CodexHead> {
    let f = File::open(path).ok()?;
    let mut r: Box<dyn BufRead> = if path.extension().is_some_and(|x| x == "zst") {
        Box::new(BufReader::new(zstd::stream::read::Decoder::new(f).ok()?))
    } else {
        Box::new(BufReader::new(f))
    };
    let mut line = Vec::new();
    r.by_ref().take(4 << 20).read_until(b'\n', &mut line).ok()?;
    let v: Value = serde_json::from_slice(&line).ok()?;
    if v.get("type").and_then(Value::as_str) != Some("session_meta") {
        return None;
    }
    let p = &v["payload"];
    Some(CodexHead {
        cwd: p.get("cwd").and_then(Value::as_str).map(str::to_string),
        subagent: p.get("source").and_then(|s| s.get("subagent")).is_some(),
    })
}

// ---------------------------------------------------------------------------------------------
// Reading: raw lines in, records of the reference shape out
// ---------------------------------------------------------------------------------------------

/// Lines of one session file as records of the reference shape.
pub(super) struct Records {
    agent: Agent,
    r: Box<dyn BufRead + Send>,
    /// Byte offset of the next line (of the decompressed stream for a compressed log).
    pos: u64,
    buf: Vec<u8>,
    st: State,
}

/// What a log said earlier that later records need.
#[derive(Default)]
struct State {
    cwd: Option<String>,
    model: Option<String>,
    /// The last typed text emitted: older Codex logs record one message as two events.
    last_user: Option<String>,
    /// Codex: per-response usage records exist, the cumulative counters are not needed.
    usage_records: bool,
    last_total: Option<i64>,
    /// Codex: call ids of tool calls seen, and those whose item said they failed.
    calls: HashSet<String>,
    failed: HashSet<String>,
}

impl Records {
    /// Opens `e` at byte `start`. A compressed log is always read whole (it never grows).
    pub(super) fn open(e: &FileEntry, start: u64) -> Result<Records> {
        let mut f = File::open(&e.path).with_context(|| format!("open {}", e.rel))?;
        let (r, pos): (Box<dyn BufRead + Send>, u64) = if e.compressed {
            (Box::new(BufReader::with_capacity(1 << 20, zstd::stream::read::Decoder::new(f)?)), 0)
        } else {
            if start > 0 {
                f.seek(SeekFrom::Start(start))?;
            }
            (Box::new(BufReader::with_capacity(1 << 20, f)), start)
        };
        Ok(Records { agent: e.agent, r, pos, buf: Vec::new(), st: State { cwd: e.cwd.clone(), ..Default::default() } })
    }

    /// Reads the next complete line and appends its records to `out`. Returns the line's start
    /// offset and the offset after it, or `None` at the end or at a line still being written.
    pub(super) fn next(&mut self, out: &mut Vec<Vec<u8>>) -> Result<Option<(u64, u64)>> {
        self.buf.clear();
        let n = self.r.read_until(b'\n', &mut self.buf)?;
        if n == 0 || self.buf.last() != Some(&b'\n') {
            return Ok(None);
        }
        let at = self.pos;
        self.pos += n as u64;
        let line = &self.buf[..n - 1];
        match self.agent {
            Agent::Claude => out.push(line.to_vec()),
            Agent::Codex => codex_line(line, at, &mut self.st, out),
            Agent::Qwen => qwen_line(line, &mut self.st, out),
        }
        Ok(Some((at, self.pos)))
    }
}

fn push(out: &mut Vec<Vec<u8>>, v: Value) {
    if let Ok(b) = serde_json::to_vec(&v) {
        out.push(b);
    }
}

fn record(typ: &str, uuid: &str, ts: Option<&str>, st: &State) -> Value {
    let mut r = json!({"type": typ, "uuid": uuid});
    if let Some(t) = ts {
        r["timestamp"] = json!(t);
    }
    if let Some(c) = &st.cwd {
        r["cwd"] = json!(c);
    }
    r
}

/// A typed message, unless it repeats the one just emitted.
fn user_text(out: &mut Vec<Vec<u8>>, st: &mut State, uuid: &str, ts: Option<&str>, text: String) {
    if text.trim().is_empty() || st.last_user.as_deref() == Some(text.as_str()) {
        return;
    }
    let mut r = record("user", uuid, ts, st);
    r["message"] = json!({"role": "user", "content": [{"type": "text", "text": text}]});
    push(out, r);
    st.last_user = Some(text);
}

fn summary(out: &mut Vec<Vec<u8>>, st: &State, uuid: &str, ts: Option<&str>, text: &str) {
    if text.trim().is_empty() {
        return;
    }
    let mut r = record("user", uuid, ts, st);
    r["isCompactSummary"] = json!(true);
    r["message"] = json!({"role": "user", "content": text});
    push(out, r);
}

fn tool_result(out: &mut Vec<Vec<u8>>, st: &State, uuid: &str, ts: Option<&str>, call_id: &str, text: String, is_error: bool) {
    let mut r = record("user", uuid, ts, st);
    r["toolUseResult"] = json!({});
    r["message"] = json!({"role": "user", "content": [{"type": "tool_result", "tool_use_id": call_id, "is_error": is_error, "content": text}]});
    push(out, r);
}

/// Usage of one model response; `input` counts cached tokens too (both Codex and Qwen do), the
/// reference shape counts them apart.
fn usage(out: &mut Vec<Vec<u8>>, st: &State, id: &str, ts: Option<&str>, input: i64, cached: i64, output: i64, cache_write: i64) {
    let mut r = record("usage", id, ts, st);
    r["message"] = json!({"id": id, "model": st.model, "usage": {
        "input_tokens": (input - cached).max(0), "output_tokens": output,
        "cache_read_input_tokens": cached, "cache_creation_input_tokens": cache_write}});
    push(out, r);
}

/// Text items of a content list (`input_text`, `output_text`, `text`), joined.
fn texts(items: Option<&Value>, kinds: &[&str]) -> String {
    let mut s = String::new();
    for it in items.and_then(Value::as_array).into_iter().flatten() {
        let kind = it.get("type").and_then(Value::as_str).unwrap_or("");
        if !kinds.contains(&kind) {
            continue;
        }
        if let Some(t) = it.get("text").and_then(Value::as_str) {
            if !s.is_empty() {
                s.push_str("\n\n");
            }
            s.push_str(t);
        }
    }
    s
}

fn int(v: &Value, k: &str) -> i64 {
    v.get(k).and_then(Value::as_i64).unwrap_or(0)
}

#[derive(Deserialize)]
struct CodexLine<'a> {
    #[serde(rename = "type", borrow, default)]
    typ: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    timestamp: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    payload: Option<&'a RawValue>,
}

/// Only the summary text of a compaction (its replacement history can be megabytes).
#[derive(Deserialize)]
struct Compacted {
    #[serde(default)]
    message: Option<String>,
}

fn codex_line(line: &[u8], pos: u64, st: &mut State, out: &mut Vec<Vec<u8>>) {
    let Ok(l) = serde_json::from_slice::<CodexLine>(line) else { return };
    let (Some(typ), Some(raw)) = (l.typ.as_deref(), l.payload) else { return };
    let ts = l.timestamp.as_deref();
    let line_id = format!("L{pos}");
    match typ {
        "compacted" => {
            if let Ok(c) = serde_json::from_str::<Compacted>(raw.get()) {
                summary(out, st, &line_id, ts, c.message.as_deref().unwrap_or(""));
            }
        }
        "turn_context" => {
            let Ok(p) = serde_json::from_str::<Value>(raw.get()) else { return };
            if let Some(m) = p.get("model").and_then(Value::as_str) {
                st.model = Some(m.to_string());
            }
            if let Some(c) = p.get("cwd").and_then(Value::as_str) {
                st.cwd = Some(c.to_string());
            }
        }
        "token_usage_record" => {
            let Ok(p) = serde_json::from_str::<Value>(raw.get()) else { return };
            st.usage_records = true;
            let u = &p["usage"];
            let id = p.get("response_id").and_then(Value::as_str).map(str::to_string).unwrap_or(line_id);
            usage(out, st, &id, ts, int(u, "input_tokens"), int(u, "cached_input_tokens"), int(u, "output_tokens"), int(u, "cache_write_input_tokens"));
        }
        "event_msg" => {
            let Ok(p) = serde_json::from_str::<Value>(raw.get()) else { return };
            match p.get("type").and_then(Value::as_str).unwrap_or("") {
                "item_completed" => {
                    let item = &p["item"];
                    let id = item.get("id").and_then(Value::as_str).unwrap_or(&line_id).to_string();
                    match item.get("type").and_then(Value::as_str).unwrap_or("") {
                        "UserMessage" => user_text(out, st, &id, ts, texts(item.get("content"), &["text"])),
                        kind => codex_item(out, st, &id, ts, kind, item),
                    }
                }
                "user_message" => {
                    let t = p.get("message").and_then(Value::as_str).unwrap_or("").to_string();
                    user_text(out, st, &line_id, ts, t);
                }
                "token_count" if !st.usage_records => {
                    let info = &p["info"];
                    let total = info.get("total_token_usage").map(|t| int(t, "total_tokens"));
                    if total.is_none() || total == st.last_total {
                        return;
                    }
                    st.last_total = total;
                    let u = &info["last_token_usage"];
                    usage(out, st, &line_id, ts, int(u, "input_tokens"), int(u, "cached_input_tokens"), int(u, "output_tokens"), int(u, "cache_write_input_tokens"));
                }
                _ => {}
            }
        }
        "response_item" => {
            let Ok(p) = serde_json::from_str::<Value>(raw.get()) else { return };
            let ptype = p.get("type").and_then(Value::as_str).unwrap_or("");
            let id = p.get("id").and_then(Value::as_str).unwrap_or(&line_id).to_string();
            if ptype == "message" {
                if p.get("role").and_then(Value::as_str) != Some("assistant") {
                    return; // typed text comes from the UI events; the rest is injected context
                }
                let t = texts(p.get("content"), &["output_text", "text"]);
                if t.trim().is_empty() {
                    return;
                }
                let mut r = record("assistant", &id, ts, st);
                r["message"] = json!({"role": "assistant", "model": st.model, "content": [{"type": "text", "text": t}]});
                push(out, r);
                st.last_user = None;
            } else if let Some(kind) = ptype.strip_suffix("_call_output") {
                let _ = kind;
                let call_id = p.get("call_id").and_then(Value::as_str).unwrap_or("");
                let (text, is_error) = codex_output(p.get("output"));
                let is_error = is_error || st.failed.contains(call_id);
                tool_result(out, st, &id, ts, call_id, text, is_error);
            } else if let Some(kind) = ptype.strip_suffix("_call") {
                let name = match (p.get("namespace").and_then(Value::as_str), p.get("name").and_then(Value::as_str)) {
                    (Some(ns), Some(n)) => format!("{ns}__{n}"),
                    (None, Some(n)) => n.to_string(),
                    _ => kind.to_string(),
                };
                let input = if let Some(a) = p.get("arguments").and_then(Value::as_str) {
                    serde_json::from_str::<Value>(a).ok().filter(Value::is_object).unwrap_or_else(|| json!({"arguments": a}))
                } else if let Some(i) = p.get("input") {
                    if i.is_object() { i.clone() } else { json!({"input": i}) }
                } else if let Some(a) = p.get("action") {
                    a.clone()
                } else {
                    json!({})
                };
                let call_id = p.get("call_id").and_then(Value::as_str).unwrap_or(&id).to_string();
                st.calls.insert(call_id.clone());
                let mut r = record("assistant", &id, ts, st);
                r["message"] = json!({"role": "assistant", "model": st.model,
                    "content": [{"type": "tool_use", "id": call_id, "name": name, "input": input}]});
                push(out, r);
                st.last_user = None;
            }
        }
        _ => {}
    }
}

/// The UI's record of a finished tool item. Its status is the only place a failure is recorded
/// (outputs are plain text), so a failed item marks its call's output as an error. A command item
/// whose id is no call of the model is a command run inside another tool (Codex's code mode runs
/// shell commands from one `exec` call): it becomes a call of its own, named like Codex's shell tool.
fn codex_item(out: &mut Vec<Vec<u8>>, st: &mut State, id: &str, ts: Option<&str>, kind: &str, item: &Value) {
    let exit = item.get("exit_code").and_then(Value::as_i64);
    let failed = item.get("status").and_then(Value::as_str) == Some("failed")
        || item.get("success").and_then(Value::as_bool) == Some(false)
        || exit.is_some_and(|c| c != 0);
    if st.calls.contains(id) {
        if failed {
            st.failed.insert(id.to_string());
        }
        return;
    }
    if kind != "CommandExecution" {
        return;
    }
    let command = match item.get("command") {
        Some(Value::String(c)) => c.clone(),
        Some(Value::Array(a)) => a.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(" "),
        _ => return,
    };
    let mut input = json!({"cmd": command});
    if let Some(c) = item.get("cwd").and_then(Value::as_str) {
        input["workdir"] = json!(c);
    }
    let mut r = record("assistant", id, ts, st);
    r["message"] = json!({"role": "assistant", "model": st.model,
        "content": [{"type": "tool_use", "id": id, "name": "exec_command", "input": input}]});
    push(out, r);
    let text = item.get("aggregated_output").and_then(Value::as_str).unwrap_or("").to_string();
    tool_result(out, st, &format!("{id}:out"), ts, id, text, failed);
}

/// A tool output as text, and whether it failed. Outputs are a string, a list of text items,
/// or (older logs) a JSON string `{"output": ..., "metadata": {"exit_code": N}}`.
fn codex_output(o: Option<&Value>) -> (String, bool) {
    match o {
        Some(Value::String(s)) => {
            if let Ok(Value::Object(m)) = serde_json::from_str::<Value>(s) {
                if let Some(out) = m.get("output").and_then(Value::as_str) {
                    let code = m.get("metadata").and_then(|x| x.get("exit_code")).and_then(Value::as_i64);
                    return (out.to_string(), code.is_some_and(|c| c != 0));
                }
            }
            (s.clone(), false)
        }
        Some(Value::Array(_)) => (texts(o, &["input_text", "output_text", "text"]), false),
        Some(Value::Object(m)) => {
            let text = m.get("content").and_then(Value::as_str).map(str::to_string).unwrap_or_else(|| Value::Object(m.clone()).to_string());
            (text, m.get("success").and_then(Value::as_bool) == Some(false))
        }
        _ => (String::new(), false),
    }
}

fn qwen_line(line: &[u8], st: &mut State, out: &mut Vec<Vec<u8>>) {
    let Ok(v) = serde_json::from_slice::<Value>(line) else { return };
    let s = |k: &str| v.get(k).and_then(Value::as_str);
    let (Some(typ), Some(uuid)) = (s("type"), s("uuid")) else { return };
    let ts = s("timestamp");
    if let Some(c) = s("cwd") {
        st.cwd = Some(c.to_string());
    }
    let parts = v.pointer("/message/parts").and_then(Value::as_array);
    let text_of = |parts: Option<&Vec<Value>>| -> String {
        let mut t = String::new();
        for p in parts.into_iter().flatten() {
            if p.get("thought").and_then(Value::as_bool) == Some(true) {
                continue;
            }
            if let Some(x) = p.get("text").and_then(Value::as_str) {
                if !t.is_empty() {
                    t.push_str("\n\n");
                }
                t.push_str(x);
            }
        }
        t
    };
    match typ {
        "user" => {
            if s("subtype").is_some() || s("provenance") == Some("system") {
                return; // notifications and other harness records
            }
            user_text(out, st, uuid, ts, text_of(parts));
        }
        "assistant" => {
            if let Some(m) = s("model") {
                st.model = Some(m.to_string());
            }
            let mut blocks = Vec::new();
            let t = text_of(parts);
            if !t.trim().is_empty() {
                blocks.push(json!({"type": "text", "text": t}));
            }
            for p in parts.into_iter().flatten() {
                if let Some(fc) = p.get("functionCall") {
                    blocks.push(json!({"type": "tool_use", "id": fc.get("id"), "name": fc.get("name"),
                        "input": fc.get("args").cloned().unwrap_or(json!({}))}));
                }
            }
            if !blocks.is_empty() {
                let mut r = record("assistant", uuid, ts, st);
                r["message"] = json!({"role": "assistant", "model": st.model, "content": blocks});
                push(out, r);
                st.last_user = None;
            }
            if let Some(u) = v.get("usageMetadata") {
                usage(out, st, uuid, ts, int(u, "promptTokenCount"), int(u, "cachedContentTokenCount"), int(u, "candidatesTokenCount"), 0);
            }
        }
        "tool_result" => {
            let failed = v.pointer("/toolCallResult/status").and_then(Value::as_str) == Some("error");
            for p in parts.into_iter().flatten() {
                let Some(fr) = p.get("functionResponse") else { continue };
                let call_id = fr.get("id").and_then(Value::as_str).unwrap_or("");
                let resp = fr.get("response").cloned().unwrap_or(Value::Null);
                let err = resp.get("error").filter(|e| !e.is_null());
                let text = match resp.get("output").or(err) {
                    Some(Value::String(x)) => x.clone(),
                    Some(other) => other.to_string(),
                    None => resp.to_string(),
                };
                tool_result(out, st, uuid, ts, call_id, text, failed || err.is_some());
            }
        }
        "system" if s("subtype") == Some("chat_compression") => {
            let first = v.pointer("/systemPayload/compressedHistory/0/parts").and_then(Value::as_array);
            summary(out, st, uuid, ts, &text_of(first));
        }
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn run(agent: Agent, lines: &[&str]) -> Vec<Value> {
        let mut st = State::default();
        let mut out = Vec::new();
        for (i, l) in lines.iter().enumerate() {
            match agent {
                Agent::Codex => codex_line(l.as_bytes(), i as u64 * 100, &mut st, &mut out),
                Agent::Qwen => qwen_line(l.as_bytes(), &mut st, &mut out),
                Agent::Claude => {}
            }
        }
        out.iter().map(|b| serde_json::from_slice(b).unwrap()).collect()
    }

    #[test]
    fn codex_records() {
        let r = run(Agent::Codex, &[
            r#"{"timestamp":"2026-11-25T00:57:55Z","type":"turn_context","payload":{"cwd":"/p","model":"gpt-x"}}"#,
            r#"{"timestamp":"2026-11-25T00:57:55Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>x</environment_context>"}]}}"#,
            r#"{"timestamp":"2026-11-25T00:57:56Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","id":"u1","content":[{"type":"text","text":"почини сборку"}]}}}"#,
            r#"{"timestamp":"2026-11-25T00:57:56Z","type":"event_msg","payload":{"type":"user_message","message":"почини сборку"}}"#,
            r#"{"timestamp":"2026-11-25T00:57:57Z","type":"response_item","payload":{"type":"reasoning","summary":[]}}"#,
            r#"{"timestamp":"2026-11-25T00:57:58Z","type":"response_item","payload":{"type":"function_call","id":"fc1","name":"exec_command","arguments":"{\"cmd\":\"cargo build\"}","call_id":"c1"}}"#,
            r#"{"timestamp":"2026-11-25T00:57:59Z","type":"response_item","payload":{"type":"function_call_output","call_id":"c1","output":"{\"output\":\"error[E0425]\",\"metadata\":{\"exit_code\":101}}"}}"#,
            r#"{"timestamp":"2026-11-25T00:58:00Z","type":"token_usage_record","payload":{"response_id":"resp1","usage":{"input_tokens":100,"cached_input_tokens":60,"output_tokens":9}}}"#,
            r#"{"timestamp":"2026-11-25T00:58:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":109},"last_token_usage":{"input_tokens":100}}}}"#,
            r#"{"timestamp":"2026-11-25T00:58:01Z","type":"response_item","payload":{"type":"message","id":"m1","role":"assistant","content":[{"type":"output_text","text":"Готово"}]}}"#,
            r#"{"timestamp":"2026-11-25T00:58:02Z","type":"compacted","payload":{"message":"summary text","replacement_history":[1,2,3]}}"#,
            r#"{"timestamp":"2026-11-25T00:58:03Z","type":"response_item","payload":{"type":"custom_tool_call","id":"ct1","name":"exec","input":"run()","call_id":"c2"}}"#,
            r#"{"timestamp":"2026-11-25T00:58:04Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"McpToolCall","id":"c2","status":"failed"}}}"#,
            r#"{"timestamp":"2026-11-25T00:58:04Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"CommandExecution","id":"x9","command":"ls /nope","cwd":"/p","exit_code":1,"status":"failed","aggregated_output":"No such file"}}}"#,
            r#"{"timestamp":"2026-11-25T00:58:05Z","type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"c2","output":"oops"}}"#,
        ]);
        let kinds: Vec<&str> = r.iter().map(|x| x["type"].as_str().unwrap()).collect();
        assert_eq!(kinds, ["user", "assistant", "user", "usage", "assistant", "user", "assistant", "assistant", "user", "user"]);
        assert_eq!(r[0]["message"]["content"][0]["text"], "почини сборку");
        assert_eq!(r[0]["cwd"], "/p");
        assert_eq!(r[1]["message"]["content"][0]["input"]["cmd"], "cargo build");
        assert_eq!(r[2]["message"]["content"][0]["is_error"], true);
        assert_eq!(r[3]["message"]["usage"]["input_tokens"], 40);
        assert_eq!(r[3]["message"]["model"], "gpt-x");
        assert_eq!(r[5]["isCompactSummary"], true);
        // a command run inside the exec call: its own call and failed result
        assert_eq!(r[7]["message"]["content"][0]["name"], "exec_command");
        assert_eq!(r[7]["message"]["content"][0]["input"]["cmd"], "ls /nope");
        assert_eq!(r[8]["message"]["content"][0]["is_error"], true);
        // the exec call's output is an error because its item failed
        assert_eq!(r[9]["message"]["content"][0]["tool_use_id"], "c2");
        assert_eq!(r[9]["message"]["content"][0]["is_error"], true);
    }

    #[test]
    fn qwen_records() {
        let r = run(Agent::Qwen, &[
            r#"{"uuid":"a","type":"user","provenance":"real_user","cwd":"/q","timestamp":"2026-12-05T04:53:50Z","message":{"role":"user","parts":[{"text":"найди порты"}]}}"#,
            r#"{"uuid":"b","type":"assistant","model":"qwen4-uncensored","message":{"role":"model","parts":[{"text":"думаю","thought":true},{"text":"Смотрю"},{"functionCall":{"id":"c1","name":"run_shell_command","args":{"command":"nmap"}}}]},"usageMetadata":{"promptTokenCount":100,"candidatesTokenCount":5,"cachedContentTokenCount":80}}"#,
            r#"{"uuid":"c","type":"tool_result","message":{"role":"user","parts":[{"functionResponse":{"id":"c1","name":"run_shell_command","response":{"error":"denied"}}}]},"toolCallResult":{"status":"error"}}"#,
            r#"{"uuid":"d","type":"user","provenance":"system","subtype":"notification","message":{"role":"user","parts":[{"text":"<task-notification>x</task-notification>"}]}}"#,
            r#"{"uuid":"e","type":"system","subtype":"chat_compression","systemPayload":{"compressedHistory":[{"role":"user","parts":[{"text":"<state_snapshot>s</state_snapshot>"}]}]}}"#,
            r#"{"uuid":"f","type":"system","subtype":"ui_telemetry"}"#,
        ]);
        let kinds: Vec<&str> = r.iter().map(|x| x["type"].as_str().unwrap()).collect();
        assert_eq!(kinds, ["user", "assistant", "usage", "user", "user"]);
        let blocks = r[1]["message"]["content"].as_array().unwrap();
        assert_eq!(blocks.len(), 2);
        assert_eq!(blocks[0]["text"], "Смотрю");
        assert_eq!(blocks[1]["name"], "run_shell_command");
        assert_eq!(r[2]["message"]["usage"]["cache_read_input_tokens"], 80);
        assert_eq!(r[3]["message"]["content"][0]["is_error"], true);
        assert_eq!(r[4]["isCompactSummary"], true);
    }

    #[test]
    fn ids_and_projects() {
        assert_eq!(project_id_for("/Users/n/Projects/a.b_c"), "-Users-n-Projects-a-b-c");
        assert_eq!(main_session_of("codex/sessions/2026/11/25/rollout-2026-11-25T06-57-51-01a21035-7e1f-7152-adb7-28107f9dee0b.jsonl").as_deref(), Some("01a21035-7e1f-7152-adb7-28107f9dee0b"));
        assert_eq!(main_session_of("codex/sessions/2026/09/15/rollout-2026-09-15T09-36-56-019fdb15-482d-7c81-a34f-88ab19ef0b23_01a0a323-a10a-7dc1-9373-bdab29b51367.jsonl.zst").as_deref(), Some("019fdb15-482d-7c81-a34f-88ab19ef0b23"));
        assert_eq!(vectors_session_of("codex/sessions/2026/11/25/rollout-2026-11-25T06-57-51-01a21035-7e1f-7152-adb7-28107f9dee0b.jsonl"), None);
        assert_eq!(main_session_of("qwen/-Users-n/chats/abc.jsonl").as_deref(), Some("abc"));
        assert_eq!(main_session_of("-Users-n/s1.jsonl").as_deref(), Some("s1"));
        assert_eq!(main_session_of("-Users-n/s1/subagents/a.jsonl"), None);
    }
}
