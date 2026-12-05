//! Transcript JSONL line -> `Unit`s (docs/SEARCH.md, "What is indexed").
//!
//! Everything is decided by the structure of the record, never by words:
//! - record `type` picks the family (`user`, `assistant`, `summary`; every other type is
//!   bookkeeping, and `api-request*`, `attachment`, `queue-operation` carry whole prompts that must
//!   never be indexed);
//! - `isMeta` drops the record, `isCompactSummary` makes it a `summary`, `toolUseResult` marks a
//!   tool answer whose text blocks are not typed by the person;
//! - inside user text, whole top-level blocks `<custom-tag ...>...</custom-tag>` (the harness
//!   wraps reminders, task notifications and command echoes this way) are cut out.
//!
//! The line is parsed with borrowed strings and `IgnoredAny` for the big duplicate payloads
//! (`toolUseResult`), so a 15 GB history parses at disk speed on all cores.

use std::borrow::Cow;
use std::fmt;

use serde::de::{IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Deserializer};
use serde_json::Value;

use super::types::{DocMeta, Role, Unit};

/// Chunk size of conversation text: about 1500 tokens.
pub const CHUNK_CHARS: usize = 6000;
/// `tool_result`: this many chars from the head and from the tail are kept. Measured 2026-12-04
/// (index MB with trigrams on conversation only): 0 -> 253, 1 k -> 396, 2 k -> 470, 4 k -> 523;
/// errors sit at the head or the tail, so 1 k each.
pub const TOOL_RESULT_HEAD: usize = 1024;
pub const TOOL_RESULT_TAIL: usize = 1024;
/// `tool_use`: one input value, and the whole compact input, are cut at these lengths.
pub const TOOL_INPUT_VALUE: usize = 600;
pub const TOOL_INPUT_TOTAL: usize = 1500;
/// Chunk numbers of tool units start here, so they never collide with the chunks of text units
/// of the same record.
pub const TOOL_CHUNK_BASE: u32 = 10_000;

/// Where a line came from.
#[derive(Debug, Clone)]
pub struct FileCtx {
    pub agent: super::types::Agent,
    pub session_id: String,
    pub project_id: String,
    /// File lives in `<session>/subagents/`.
    pub subagent_file: bool,
    /// Timestamp used when a record has none (file mtime, Unix ms).
    pub fallback_ts_ms: i64,
}

#[derive(Deserialize)]
struct Rec<'a> {
    #[serde(rename = "type", borrow, default)]
    typ: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    uuid: Option<Cow<'a, str>>,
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
    message: Option<Msg<'a>>,
    /// `type: "summary"` records (older CLI) carry the text here.
    #[serde(borrow, default)]
    summary: Option<Cow<'a, str>>,
    #[serde(rename = "leafUuid", borrow, default)]
    leaf_uuid: Option<Cow<'a, str>>,
}

#[derive(Deserialize)]
struct Msg<'a> {
    #[serde(borrow, default)]
    content: Option<Content<'a>>,
}

/// `content` is a string, or a list of blocks.
enum Content<'a> {
    Str(Cow<'a, str>),
    Blocks(Vec<Block<'a>>),
}

#[derive(Deserialize)]
struct Block<'a> {
    #[serde(rename = "type", borrow, default)]
    typ: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    text: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    name: Option<Cow<'a, str>>,
    #[serde(default)]
    input: Option<Value>,
    /// tool_result payload: a string or text blocks.
    #[serde(borrow, default)]
    content: Option<Content<'a>>,
}

impl<'de: 'a, 'a> Deserialize<'de> for Content<'a> {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V<'a>(std::marker::PhantomData<&'a ()>);
        impl<'de: 'a, 'a> Visitor<'de> for V<'a> {
            type Value = Content<'a>;
            fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
                f.write_str("string or list of blocks")
            }
            fn visit_borrowed_str<E>(self, v: &'de str) -> Result<Content<'a>, E> {
                Ok(Content::Str(Cow::Borrowed(v)))
            }
            fn visit_str<E>(self, v: &str) -> Result<Content<'a>, E> {
                Ok(Content::Str(Cow::Owned(v.to_string())))
            }
            fn visit_string<E>(self, v: String) -> Result<Content<'a>, E> {
                Ok(Content::Str(Cow::Owned(v)))
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Content<'a>, A::Error> {
                let mut out = Vec::new();
                while let Some(b) = seq.next_element::<Block<'a>>()? {
                    out.push(b);
                }
                Ok(Content::Blocks(out))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut m: A) -> Result<Content<'a>, A::Error> {
                while m.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
                Ok(Content::Blocks(Vec::new()))
            }
        }
        d.deserialize_any(V(std::marker::PhantomData))
    }
}

/// Parses one JSONL line and appends the units it yields. Lines that are not records, or are
/// bookkeeping, yield nothing.
pub fn extract_line(line: &[u8], ctx: &FileCtx, out: &mut Vec<Unit>) {
    if line.first() != Some(&b'{') {
        return;
    }
    let Ok(rec) = serde_json::from_slice::<Rec>(line) else { return };
    let typ = rec.typ.as_deref().unwrap_or("");
    let subagent = ctx.subagent_file || rec.is_sidechain == Some(true);
    let ts = rec
        .timestamp
        .as_deref()
        .and_then(parse_ts)
        .unwrap_or(ctx.fallback_ts_ms);
    let meta = |uuid: &str, role: Role, chunk: u32| DocMeta {
        agent: ctx.agent,
        session_id: ctx.session_id.clone(),
        project_id: ctx.project_id.clone(),
        message_uuid: uuid.to_string(),
        role,
        ts_ms: ts,
        subagent,
        chunk,
    };

    if typ == "summary" {
        if let (Some(s), Some(id)) = (rec.summary.as_deref(), rec.leaf_uuid.as_deref()) {
            push_chunks(out, |c| meta(id, Role::Summary, c), s);
        }
        return;
    }
    if typ != "user" && typ != "assistant" {
        return;
    }
    if rec.is_meta == Some(true) {
        return;
    }
    let Some(uuid) = rec.uuid.as_deref() else { return };
    let Some(content) = rec.message.and_then(|m| m.content) else { return };
    let is_tool_answer = rec.tool_use_result.is_some();

    let blocks = match content {
        Content::Str(s) => {
            if typ == "user" && !is_tool_answer {
                let role = if rec.is_compact == Some(true) { Role::Summary } else { Role::User };
                let text = if role == Role::User { strip_tag_blocks(&s) } else { s.into_owned() };
                push_chunks(out, |c| meta(uuid, role, c), &text);
            } else if typ == "assistant" {
                push_chunks(out, |c| meta(uuid, Role::Assistant, c), &s);
            }
            return;
        }
        Content::Blocks(b) => b,
    };

    // Text blocks of one record are one message.
    let mut text = String::new();
    let mut tool_n = 0u32;
    for b in &blocks {
        match b.typ.as_deref().unwrap_or("") {
            "text" => {
                let Some(t) = b.text.as_deref() else { continue };
                if typ == "user" && is_tool_answer {
                    continue;
                }
                let t = if typ == "user" && rec.is_compact != Some(true) {
                    Cow::Owned(strip_tag_blocks(t))
                } else {
                    Cow::Borrowed(t)
                };
                if t.trim().is_empty() {
                    continue;
                }
                if !text.is_empty() {
                    text.push_str("\n\n");
                }
                text.push_str(&t);
            }
            "tool_use" => {
                let name = b.name.as_deref().unwrap_or("tool");
                let t = compact_tool_use(name, b.input.as_ref());
                let chunk = TOOL_CHUNK_BASE + tool_n;
                tool_n += 1;
                push_one(out, meta(uuid, Role::Tool, chunk), t);
            }
            "tool_result" => {
                let body = match &b.content {
                    Some(Content::Str(s)) => Cow::Borrowed(s.as_ref()),
                    Some(Content::Blocks(inner)) => {
                        let mut s = String::new();
                        for ib in inner {
                            if let Some(t) = ib.text.as_deref() {
                                if !s.is_empty() {
                                    s.push('\n');
                                }
                                s.push_str(t);
                            }
                        }
                        Cow::Owned(s)
                    }
                    None => continue,
                };
                let t = head_tail(&body, TOOL_RESULT_HEAD, TOOL_RESULT_TAIL);
                let chunk = TOOL_CHUNK_BASE + tool_n;
                tool_n += 1;
                push_one(out, meta(uuid, Role::Tool, chunk), t);
            }
            _ => {} // thinking, image, ...
        }
    }
    if !text.is_empty() {
        let role = if typ == "assistant" {
            Role::Assistant
        } else if rec.is_compact == Some(true) {
            Role::Summary
        } else {
            Role::User
        };
        push_chunks(out, |c| meta(uuid, role, c), &text);
    }
}

fn push_one(out: &mut Vec<Unit>, meta: DocMeta, text: String) {
    if text.trim().is_empty() {
        return;
    }
    out.push(Unit { meta, text });
}

fn push_chunks(out: &mut Vec<Unit>, meta: impl Fn(u32) -> DocMeta, text: &str) {
    if text.trim().is_empty() {
        return;
    }
    for (i, c) in chunk_text(text, CHUNK_CHARS).into_iter().enumerate() {
        out.push(Unit { meta: meta(i as u32), text: c });
    }
}

fn parse_ts(s: &str) -> Option<i64> {
    chrono::DateTime::parse_from_rfc3339(s).ok().map(|d| d.timestamp_millis())
}

/// Removes whole top-level blocks `<name ...>...</name>` whose tag is a custom-element name (it
/// has a `-` or `_`: `system-reminder`, `task-notification`, `local-command-stdout`,
/// `ide_selection`). The block must start a line and its closing tag must end a line, so prose
/// that merely mentions a tag, and pasted HTML (`<div>`), stay.
pub fn strip_tag_blocks(text: &str) -> String {
    if !text.contains('<') {
        return text.trim().to_string();
    }
    let bytes = text.as_bytes();
    let mut out = String::with_capacity(text.len());
    let mut i = 0;
    let mut line_start = true;
    while i < bytes.len() {
        if line_start {
            let mut j = i;
            while j < bytes.len() && (bytes[j] == b' ' || bytes[j] == b'\t') {
                j += 1;
            }
            if j < bytes.len() && bytes[j] == b'<' {
                if let Some(end) = tag_block_end(text, j) {
                    i = end;
                    // swallow the newline after the block
                    if i < bytes.len() && bytes[i] == b'\n' {
                        i += 1;
                    }
                    continue;
                }
            }
        }
        // copy one line
        let nl = text[i..].find('\n').map(|p| i + p + 1).unwrap_or(bytes.len());
        out.push_str(&text[i..nl]);
        i = nl;
        line_start = true;
    }
    out.trim().to_string()
}

/// If a custom-named block opens at `at` (a `<`), returns the byte index after its closing tag.
fn tag_block_end(text: &str, at: usize) -> Option<usize> {
    let rest = &text[at + 1..];
    let name_len = rest
        .bytes()
        .take_while(|b| b.is_ascii_alphanumeric() || *b == b'-' || *b == b'_')
        .count();
    if name_len == 0 || !rest.as_bytes()[0].is_ascii_alphabetic() {
        return None;
    }
    let name = &rest[..name_len];
    if !name.contains('-') && !name.contains('_') {
        return None;
    }
    let after = rest.as_bytes().get(name_len)?;
    if *after != b'>' && !after.is_ascii_whitespace() {
        return None;
    }
    let close = format!("</{}>", name);
    // the closing tag that ends a line (or the text)
    let mut from = at;
    while let Some(p) = text[from..].find(&close) {
        let end = from + p + close.len();
        let tail = &text[end..];
        let line_rest = tail.split('\n').next().unwrap_or("");
        if line_rest.trim().is_empty() {
            return Some(end + line_rest.len());
        }
        from = end;
    }
    None
}

/// `name` plus the input's values, each cut short: "Bash\ncommand: git status".
fn compact_tool_use(name: &str, input: Option<&Value>) -> String {
    let mut s = String::from(name);
    match input {
        Some(Value::Object(m)) => {
            for (k, v) in m {
                if s.len() >= TOOL_INPUT_TOTAL {
                    break;
                }
                let val = match v {
                    Value::String(x) => cut_chars(x, TOOL_INPUT_VALUE),
                    Value::Null => continue,
                    other => cut_chars(&other.to_string(), TOOL_INPUT_VALUE),
                };
                s.push('\n');
                s.push_str(k);
                s.push_str(": ");
                s.push_str(&val);
            }
        }
        Some(Value::String(x)) => {
            s.push('\n');
            s.push_str(&cut_chars(x, TOOL_INPUT_VALUE));
        }
        _ => {}
    }
    cut_chars(&s, TOOL_INPUT_TOTAL)
}

fn cut_chars(s: &str, max_chars: usize) -> String {
    match s.char_indices().nth(max_chars) {
        Some((i, _)) => s[..i].to_string(),
        None => s.to_string(),
    }
}

/// The first and last `head`/`tail` chars of a long text, joined by a gap marker.
pub fn head_tail(s: &str, head: usize, tail: usize) -> String {
    // bytes >= chars, so a text shorter than head+tail bytes is short in chars too
    if s.len() <= head + tail {
        return s.to_string();
    }
    let h_end = s.char_indices().nth(head).map(|(i, _)| i);
    let t_start = s.char_indices().rev().nth(tail.saturating_sub(1)).map(|(i, _)| i);
    match (h_end, t_start) {
        (Some(h), Some(t)) if h < t => format!("{}\n...\n{}", &s[..h], &s[t..]),
        _ => s.to_string(),
    }
}

/// Cuts a long text at about `max` chars on paragraph boundaries (then lines, then hard).
pub fn chunk_text(text: &str, max: usize) -> Vec<String> {
    if text.len() <= max {
        return vec![text.to_string()];
    }
    if text.chars().count() <= max {
        return vec![text.to_string()];
    }
    let mut chunks: Vec<String> = Vec::new();
    let mut cur = String::new();
    let mut cur_chars = 0usize;
    let push_piece = |piece: &str, sep: &str, chunks: &mut Vec<String>, cur: &mut String, cur_chars: &mut usize| {
        let pc = piece.chars().count();
        if *cur_chars > 0 && *cur_chars + sep.len() + pc > max {
            chunks.push(std::mem::take(cur));
            *cur_chars = 0;
        }
        if *cur_chars > 0 {
            cur.push_str(sep);
            *cur_chars += sep.len();
        }
        cur.push_str(piece);
        *cur_chars += pc;
    };
    for para in text.split("\n\n") {
        if para.chars().count() <= max {
            push_piece(para, "\n\n", &mut chunks, &mut cur, &mut cur_chars);
            continue;
        }
        for line in para.split('\n') {
            if line.chars().count() <= max {
                push_piece(line, "\n", &mut chunks, &mut cur, &mut cur_chars);
                continue;
            }
            // a single huge line: hard cut
            let cs: Vec<char> = line.chars().collect();
            for part in cs.chunks(max) {
                let p: String = part.iter().collect();
                push_piece(&p, "\n", &mut chunks, &mut cur, &mut cur_chars);
            }
        }
    }
    if !cur.is_empty() {
        chunks.push(cur);
    }
    chunks.retain(|c| !c.trim().is_empty());
    chunks
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ctx() -> FileCtx {
        FileCtx { agent: Default::default(), session_id: "s1".into(), project_id: "p1".into(), subagent_file: false, fallback_ts_ms: 5 }
    }
    fn run(line: &str) -> Vec<Unit> {
        let mut v = Vec::new();
        extract_line(line.as_bytes(), &ctx(), &mut v);
        v
    }

    #[test]
    fn user_string_and_blocks() {
        let u = run(r#"{"type":"user","uuid":"u1","timestamp":"2026-12-01T10:00:00.000Z","message":{"role":"user","content":"привет мир"}}"#);
        assert_eq!(u.len(), 1);
        assert_eq!(u[0].meta.role, Role::User);
        assert_eq!(u[0].text, "привет мир");
        assert_eq!(u[0].meta.ts_ms, 1_796_119_200_000);
        let u = run(r#"{"type":"user","uuid":"u2","message":{"role":"user","content":[{"type":"text","text":"a"},{"type":"text","text":"b"},{"type":"image","source":{}}]}}"#);
        assert_eq!(u.len(), 1);
        assert_eq!(u[0].text, "a\n\nb");
        assert_eq!(u[0].meta.ts_ms, 5);
    }

    #[test]
    fn harness_parts_are_dropped_by_structure() {
        // isMeta
        assert!(run(r#"{"type":"user","uuid":"u","isMeta":true,"message":{"content":"caveat"}}"#).is_empty());
        // whole reminder block, typed text stays
        let u = run(r#"{"type":"user","uuid":"u","message":{"content":[{"type":"text","text":"<system-reminder>\nrules\n</system-reminder>"},{"type":"text","text":"real question"}]}}"#);
        assert_eq!(u.len(), 1);
        assert_eq!(u[0].text, "real question");
        // reminder after typed text in the same string
        let u = run(r#"{"type":"user","uuid":"u","message":{"content":"question\n<task-notification>\n<task-id>x</task-id>\n</task-notification>"}}"#);
        assert_eq!(u[0].text, "question");
        // only a block: nothing
        assert!(run(r#"{"type":"user","uuid":"u","message":{"content":"<command-name>/clear</command-name>"}}"#).is_empty());
        // pasted HTML and prose mentioning a tag stay
        let u = run(r#"{"type":"user","uuid":"u","message":{"content":"<div>x</div>\nuse <system-reminder> carefully"}}"#);
        assert_eq!(u[0].text, "<div>x</div>\nuse <system-reminder> carefully");
        // bookkeeping record types
        assert!(run(r#"{"type":"api-request","uuid":"u","message":{"content":"secret prompt"}}"#).is_empty());
        assert!(run(r#"{"type":"attachment","uuid":"u","message":{"content":"x"}}"#).is_empty());
        assert!(run(r#"{"type":"queue-operation","content":"x"}"#).is_empty());
    }

    #[test]
    fn compaction_summary_is_summary_role() {
        let u = run(r#"{"type":"user","uuid":"u","isCompactSummary":true,"message":{"content":"This session is being continued ..."}}"#);
        assert_eq!(u.len(), 1);
        assert_eq!(u[0].meta.role, Role::Summary);
        let u = run(r#"{"type":"summary","summary":"Fixing search","leafUuid":"L1"}"#);
        assert_eq!(u[0].meta.role, Role::Summary);
        assert_eq!(u[0].meta.message_uuid, "L1");
    }

    #[test]
    fn assistant_text_tool_use_and_no_thinking() {
        let u = run(r#"{"type":"assistant","uuid":"a1","isSidechain":true,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"hidden"},{"type":"text","text":"visible"},{"type":"tool_use","id":"t","name":"Bash","input":{"command":"git status","description":"x"}}]}}"#);
        assert_eq!(u.len(), 2);
        let a = u.iter().find(|x| x.meta.role == Role::Assistant).unwrap();
        assert_eq!(a.text, "visible");
        assert!(a.meta.subagent);
        let t = u.iter().find(|x| x.meta.role == Role::Tool).unwrap();
        assert!(t.text.starts_with("Bash\n") && t.text.contains("command: git status"));
        assert!(t.meta.chunk >= TOOL_CHUNK_BASE);
        assert!(u.iter().all(|x| !x.text.contains("hidden")));
        let keys: std::collections::HashSet<_> = u.iter().map(|x| x.meta.key()).collect();
        assert_eq!(keys.len(), 2);
    }

    #[test]
    fn tool_result_head_and_tail_and_text_in_tool_answer_ignored() {
        let big = format!("{}MIDDLE{}", "h".repeat(5000), "t".repeat(5000));
        let line = format!(
            r#"{{"type":"user","uuid":"r1","toolUseResult":{{"stdout":"dup"}},"message":{{"content":[{{"type":"tool_result","tool_use_id":"t","content":"{}"}},{{"type":"text","text":"harness text"}}]}}}}"#,
            big
        );
        let u = run(&line);
        assert_eq!(u.len(), 1);
        assert_eq!(u[0].meta.role, Role::Tool);
        assert!(u[0].text.len() < 4300 && !u[0].text.contains("MIDDLE") && u[0].text.starts_with("hhh") && u[0].text.ends_with("ttt"));
        // content as text blocks
        let u = run(r#"{"type":"user","uuid":"r2","toolUseResult":{},"message":{"content":[{"type":"tool_result","tool_use_id":"t","content":[{"type":"text","text":"line one"},{"type":"text","text":"line two"}]}]}}"#);
        assert_eq!(u[0].text, "line one\nline two");
    }

    #[test]
    fn subagent_file_and_garbage() {
        let mut c = ctx();
        c.subagent_file = true;
        let mut v = Vec::new();
        extract_line(br#"{"type":"user","uuid":"u","message":{"content":"task"}}"#, &c, &mut v);
        assert!(v[0].meta.subagent);
        assert!(run("not json").is_empty());
        assert!(run("{broken").is_empty());
        assert!(run(r#"{"type":"user","uuid":"u","message":{"content":42}}"#).is_empty());
    }

    #[test]
    fn chunking_on_paragraphs() {
        let para = "слово ".repeat(100); // 600 chars
        let text = vec![para.trim().to_string(); 20].join("\n\n"); // ~12000 chars
        let ch = chunk_text(&text, 6000);
        assert!(ch.len() >= 2 && ch.iter().all(|c| c.chars().count() <= 6000));
        assert_eq!(ch.join("\n\n").replace("\n\n", "\n"), text.replace("\n\n", "\n"));
        let one = "x".repeat(20_000);
        let ch = chunk_text(&one, 6000);
        assert_eq!(ch.len(), 4);
        assert_eq!(chunk_text("short", 6000), vec!["short".to_string()]);
    }
}
