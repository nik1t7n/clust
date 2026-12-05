//! Undo of `rewind_conversation` (docs/re/08-rewind-side-titles.md, "Undo rewind").
//!
//! Why here: the CLI has no undo. Its rewind deletes nothing: it appends
//! `{"type":"last-prompt","leafUuid":L,"explicit":true,"rewound":true}` and continues from record L.
//! Measured on CLI 2.1.308: a fresh `claude --resume <id>` honours the LAST such marker, so appending
//! one that names the old leaf and restarting the process brings the cut messages back. Claude.app
//! does the same on its side (`undoRewind` in the main process: the app keeps the pre-rewind leaf
//! and the CLI is stopped); Clust keeps nothing in memory, the transcript file is the state, so an
//! undo also works after the app restarts, until a message is sent after the marker.
//!
//! The marker carries `undoOf` (the leaf it replaced) so that the same call toggles: undoing an
//! undo is Claude.app's "Redo rewind".

use serde_json::{json, Value};
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::PathBuf;

/// How much of the file's tail is read: the marker and the records before it are near the end.
const TAIL: u64 = 16 * 1024 * 1024;

#[derive(Debug, PartialEq)]
pub enum UndoOutcome {
    /// Marker appended. `redo` is true when what was undone was itself an undo.
    Done { leaf: Option<String>, redo: bool },
    /// "sent": a message was sent after the rewind. "gone": the old leaf is not in the file.
    /// "none": the transcript does not end in a rewind.
    Refused(&'static str),
}

pub fn session_file(session_id: &str) -> Option<PathBuf> {
    let name = format!("{}.jsonl", session_id);
    for d in fs::read_dir(crate::indexer::claude_projects_dir()).ok()?.flatten() {
        let p = d.path().join(&name);
        if p.exists() {
            return Some(p);
        }
    }
    None
}

fn is_marker(v: &Value) -> bool {
    v.get("type").and_then(|t| t.as_str()) == Some("last-prompt")
        && v.get("rewound").and_then(|r| r.as_bool()) == Some(true)
}

fn str_field<'a>(v: &'a Value, k: &str) -> Option<&'a str> {
    v.get(k).and_then(|x| x.as_str())
}

/// Decide the undo from the transcript's lines (oldest first): the new marker, or why not.
pub fn plan(lines: &[Value]) -> Result<Value, &'static str> {
    // The last marker, and nothing the conversation shows after it.
    let mut at = None;
    for (i, v) in lines.iter().enumerate().rev() {
        if is_marker(v) {
            at = Some(i);
            break;
        }
        let kind = str_field(v, "type").unwrap_or("");
        if (kind == "user" || kind == "assistant") && v.get("isSidechain").and_then(|s| s.as_bool()) != Some(true) {
            return Err("sent");
        }
    }
    let at = at.ok_or("none")?;
    let marker = &lines[at];
    // Where the conversation stood before this marker.
    let target: Option<String> = if marker.get("undoOf").is_some() {
        str_field(marker, "undoOf").map(String::from)
    } else {
        let mut found = None;
        for v in lines[..at].iter().rev() {
            if is_marker(v) {
                found = Some(str_field(v, "leafUuid").map(String::from));
                break;
            }
            let kind = str_field(v, "type").unwrap_or("");
            if matches!(kind, "user" | "assistant" | "attachment" | "system")
                && v.get("isSidechain").and_then(|s| s.as_bool()) != Some(true)
            {
                if let Some(u) = str_field(v, "uuid") {
                    found = Some(Some(u.to_string()));
                    break;
                }
            }
        }
        found.ok_or("gone")?
    };
    let mut out = json!({
        "type": "last-prompt",
        "leafUuid": target,
        "explicit": true,
        "rewound": true,
        "undoOf": marker.get("leafUuid").cloned().unwrap_or(Value::Null),
    });
    if let Some(p) = marker.get("lastPrompt") {
        out["lastPrompt"] = p.clone();
    }
    if let Some(s) = marker.get("sessionId") {
        out["sessionId"] = s.clone();
    }
    Ok(out)
}

/// Append the undo marker to the session's transcript. The session's process must be stopped first.
pub fn undo(session_id: &str) -> Result<UndoOutcome, String> {
    let path = session_file(session_id).ok_or("no transcript for this session")?;
    let mut file = File::open(&path).map_err(|e| e.to_string())?;
    let len = file.metadata().map_err(|e| e.to_string())?.len();
    let start = len.saturating_sub(TAIL);
    file.seek(SeekFrom::Start(start)).map_err(|e| e.to_string())?;
    let mut buf = Vec::new();
    file.read_to_end(&mut buf).map_err(|e| e.to_string())?;
    let text = String::from_utf8_lossy(&buf);
    let mut it = text.lines();
    if start > 0 {
        it.next(); // a partial first line
    }
    let lines: Vec<Value> = it.filter_map(|l| serde_json::from_str(l).ok()).collect();
    let marker = match plan(&lines) {
        Ok(m) => m,
        Err(why) => return Ok(UndoOutcome::Refused(why)),
    };
    let redo = lines.iter().rev().find(|v| is_marker(v)).map(|m| m.get("undoOf").is_some()).unwrap_or(false);
    let leaf = marker.get("leafUuid").and_then(|l| l.as_str()).map(String::from);
    let mut out = fs::OpenOptions::new().append(true).open(&path).map_err(|e| e.to_string())?;
    // A transcript whose last line lacks its newline would glue the marker to it.
    let mut line = if buf.last().map(|b| *b != b'\n').unwrap_or(false) { "\n".to_string() } else { String::new() };
    line.push_str(&marker.to_string());
    line.push('\n');
    out.write_all(line.as_bytes()).map_err(|e| e.to_string())?;
    Ok(UndoOutcome::Done { leaf, redo })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn j(s: &str) -> Value {
        serde_json::from_str(s).unwrap()
    }

    #[test]
    fn undo_and_redo_toggle_the_leaf() {
        let u1 = j(r#"{"type":"user","uuid":"u1"}"#);
        let a1 = j(r#"{"type":"assistant","uuid":"a1"}"#);
        let u2 = j(r#"{"type":"user","uuid":"u2"}"#);
        let a2 = j(r#"{"type":"assistant","uuid":"a2"}"#);
        let att = j(r#"{"type":"attachment","uuid":"t1"}"#);
        let m1 = j(r#"{"type":"last-prompt","lastPrompt":"p","leafUuid":"a1","explicit":true,"rewound":true}"#);
        // Undo: the old leaf is the last record before the marker.
        let undo = plan(&[u1.clone(), a1.clone(), u2.clone(), a2.clone(), att.clone(), m1.clone()]).unwrap();
        assert_eq!(undo["leafUuid"], "t1");
        assert_eq!(undo["undoOf"], "a1");
        // Redo: the undo marker names where to go back to.
        let redo = plan(&[u1.clone(), a1.clone(), u2.clone(), a2.clone(), att.clone(), m1.clone(), undo.clone()]).unwrap();
        assert_eq!(redo["leafUuid"], "a1");
        assert_eq!(redo["undoOf"], "t1");
        // A message after the marker ends it.
        assert_eq!(plan(&[u1.clone(), a1.clone(), m1.clone(), u2.clone()]), Err("sent"));
        // Two rewinds in a row: undo returns to where the first one left it.
        let m2 = j(r#"{"type":"last-prompt","leafUuid":null,"explicit":true,"rewound":true}"#);
        let second = plan(&[u1.clone(), a1.clone(), u2, a2, m1, m2]).unwrap();
        assert_eq!(second["leafUuid"], "a1");
        // No rewind at all: the conversation shows messages after (the absence of) a marker.
        assert_eq!(plan(&[u1, a1]), Err("sent"));
        assert_eq!(plan(&[]), Err("none"));
    }
}
