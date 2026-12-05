//! The instructions Claude.app appends to a Code-tab session's system prompt, extracted from its
//! bundle (`tools/re/extract_host_prompt.cjs` -> `assets/host_prompt.json`) and given to every
//! session Clust starts with `--append-system-prompt`, in Claude.app's order. The tools alone say
//! what they do; these sections say when to use them (offer vs own_initiative, the task list and
//! wrap-up, panes, terminal links, pull requests), so a session behaves the same in both apps.
//! A session another session started also gets Claude.app's "You are a session started from
//! another session" brief, naming its parent.

use std::sync::OnceLock;

use serde_json::{json, Value};

static PROMPT_JSON: &str = include_str!(concat!(env!("OUT_DIR"), "/host_prompt.json"));

fn data() -> &'static Value {
    static V: OnceLock<Value> = OnceLock::new();
    V.get_or_init(|| serde_json::from_str(PROMPT_JSON).unwrap_or(json!({})))
}

/// Claude.app's tool names where Clust's differ (the CLI reserves "computer-use").
fn local_names(s: &str) -> String {
    s.replace("mcp__computer-use__", &format!("mcp__{}__", crate::host_panes::COMPUTER))
}

/// The text appended for a session; `parent` is the session that started it, if any.
pub fn append_prompt(parent: Option<&str>) -> String {
    let d = data();
    let sec = |k: &str| d["sections"][k].as_str().unwrap_or("").to_string();
    let mut out = String::new();
    for k in ["files_links", "file_pane", "panes", "terminal_links"] {
        out.push_str(&sec(k));
    }
    if let (Some(p), Some(child)) = (parent, d["child"].as_str()) {
        let id = if p.starts_with("local_") { p.to_string() } else { format!("local_{}", p) };
        out.push_str(&child.replace("local_PARENT", &id));
    }
    out.push_str(&sec("sessions"));
    out.push_str(&sec("decide_start"));
    out.push_str(&sec("no_cloud"));
    for k in ["pr", "ci_monitor", "task_list", "computer"] {
        out.push_str(&sec(k));
    }
    local_names(&out)
}

/// Claude.app's note to a session whose side sessions all ended their turns.
pub fn side_event() -> String {
    data()["side_event"].as_str().unwrap_or("").to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn composes_claude_app_sections() {
        if env!("CLUST_CLAUDE_APP_ASSETS") == "0" {
            eprintln!("skipped: built without Claude.app's assets (tools/re/update.sh)");
            return;
        }
        let p = append_prompt(None);
        assert!(p.contains("## Starting other sessions"));
        assert!(p.contains("# Task list and wrap-up"));
        assert!(!p.contains("mcp__computer-use__"));
        assert!(!p.contains("started from another session"));
        let c = append_prompt(Some("abc"));
        assert!(c.contains("local_abc"));
        assert!(side_event().starts_with("<side-sessions-event>"));
    }
}
