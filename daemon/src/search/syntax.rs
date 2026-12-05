//! Query syntax, the way web, code and chat search engines read it (Google, GitHub, Slack):
//!
//! - `"exact phrase"`: must occur literally (case, `ё`/`е` and runs of spaces aside)
//! - `-word`, `-"phrase"`: must not occur
//! - `project:NAME`, `session:ID`, `title:TEXT`: where (values may be quoted)
//! - `from:me|claude|tools|summary` (also `role:`): who wrote it
//! - `after:DATE`, `before:DATE`, `on:DATE`: when; DATE is `YYYY-MM-DD`, `YYYY-MM` or `7d` / `2w`
//! - `is:archived`, `is:subagent`: include what is hidden by default
//!
//! Everything else is free text, searched as before (words, parts of words, layout fix,
//! meaning on request). An operator with an unknown key or an unreadable value stays free text,
//! so a URL or `a:b` in code is never swallowed. Parsing is purely structural: the operator
//! vocabulary is the syntax itself, nothing about the language of the query.

use chrono::{Datelike, Local, NaiveDate, TimeZone};

use super::types::Role;

#[derive(Debug, Default, Clone, PartialEq)]
pub struct Parsed {
    /// Free text: what the words, trigram and meaning searches get.
    pub free: String,
    pub phrases: Vec<String>,
    pub not_words: Vec<String>,
    pub not_phrases: Vec<String>,
    pub projects: Vec<String>,
    pub sessions: Vec<String>,
    pub titles: Vec<String>,
    pub roles: Vec<Role>,
    /// `agent:codex`: whose sessions (empty = every agent's; `agent:all` is the same).
    pub agents: Vec<super::types::Agent>,
    pub after_ms: Option<i64>,
    pub before_ms: Option<i64>,
    pub archived: bool,
    pub subagents: bool,
}

impl Parsed {
    /// Whether a found unit has to be checked against its text (phrases and exclusions).
    pub fn needs_check(&self) -> bool {
        !self.phrases.is_empty() || !self.not_words.is_empty() || !self.not_phrases.is_empty()
    }

    /// The text the meaning search embeds: the free words and the phrases, in order of need.
    pub fn meaning_text(&self) -> String {
        let mut parts: Vec<&str> = Vec::new();
        if !self.free.is_empty() {
            parts.push(&self.free);
        }
        parts.extend(self.phrases.iter().map(String::as_str));
        parts.join(" ")
    }
}

/// A token as written: its text, whether it was quoted, whether it had a leading `-`, and an
/// operator key when it was `key:value`.
struct Tok {
    neg: bool,
    key: Option<String>,
    text: String,
    quoted: bool,
}

fn tokens(q: &str) -> Vec<Tok> {
    let cs: Vec<char> = q.chars().collect();
    let mut out = Vec::new();
    let mut i = 0;
    while i < cs.len() {
        while i < cs.len() && cs[i].is_whitespace() {
            i += 1;
        }
        if i >= cs.len() {
            break;
        }
        let mut neg = false;
        if cs[i] == '-' && i + 1 < cs.len() && !cs[i + 1].is_whitespace() && cs[i + 1] != '-' {
            neg = true;
            i += 1;
        }
        // key: a run of ASCII letters right before ':' followed by a value
        let mut key = None;
        let ks = i;
        while i < cs.len() && cs[i].is_ascii_alphabetic() {
            i += 1;
        }
        if i > ks && i + 1 < cs.len() && cs[i] == ':' && !cs[i + 1].is_whitespace() && cs[i + 1] != '/' {
            key = Some(cs[ks..i].iter().collect::<String>().to_lowercase());
            i += 1;
        } else {
            i = ks;
        }
        let (text, quoted) = if i < cs.len() && is_quote(cs[i]) {
            let open = cs[i];
            i += 1;
            let s = i;
            while i < cs.len() && !closes(open, cs[i]) {
                i += 1;
            }
            let t: String = cs[s..i].iter().collect();
            i += 1; // closing quote (or past the end when unclosed)
            (t, true)
        } else {
            let s = i;
            while i < cs.len() && !cs[i].is_whitespace() {
                i += 1;
            }
            (cs[s..i].iter().collect(), false)
        };
        out.push(Tok { neg, key, text, quoted });
    }
    out
}

fn is_quote(c: char) -> bool {
    matches!(c, '"' | '\u{201C}' | '\u{201E}' | '\u{AB}')
}

fn closes(open: char, c: char) -> bool {
    match open {
        '"' => c == '"' || c == '\u{201D}',
        '\u{201C}' | '\u{201E}' => c == '\u{201D}' || c == '\u{201C}' || c == '"',
        '\u{AB}' => c == '\u{BB}' || c == '"',
        _ => false,
    }
}

fn role_of(v: &str) -> Option<Role> {
    Some(match v.to_lowercase().as_str() {
        "me" | "user" | "i" | "я" => Role::User,
        "claude" | "assistant" | "ai" => Role::Assistant,
        "tool" | "tools" => Role::Tool,
        "summary" | "summaries" => Role::Summary,
        _ => return None,
    })
}

/// `YYYY-MM-DD`, `YYYY-MM` or a relative `7d` / `2w` / `3m`: the local start of that day (or
/// month) and the start of the next one.
fn date_range(v: &str, now: chrono::DateTime<Local>) -> Option<(i64, i64)> {
    let start_of = |d: NaiveDate| Local.from_local_datetime(&d.and_hms_opt(0, 0, 0)?).earliest().map(|t| t.timestamp_millis());
    if let Ok(d) = NaiveDate::parse_from_str(v, "%Y-%m-%d") {
        return Some((start_of(d)?, start_of(d.succ_opt()?)?));
    }
    if let Ok(d) = NaiveDate::parse_from_str(&format!("{v}-01"), "%Y-%m-%d") {
        let next = if d.month() == 12 { NaiveDate::from_ymd_opt(d.year() + 1, 1, 1)? } else { NaiveDate::from_ymd_opt(d.year(), d.month() + 1, 1)? };
        return Some((start_of(d)?, start_of(next)?));
    }
    let (num, unit) = v.split_at(v.find(|c: char| !c.is_ascii_digit())?);
    let n: i64 = num.parse().ok()?;
    let days = match unit {
        "d" => n,
        "w" => n * 7,
        "m" => n * 30,
        "y" => n * 365,
        _ => return None,
    };
    let d = now.date_naive() - chrono::Duration::days(days);
    Some((start_of(d)?, start_of(d.succ_opt()?)?))
}

pub fn parse(q: &str) -> Parsed {
    parse_at(q, Local::now())
}

fn parse_at(q: &str, now: chrono::DateTime<Local>) -> Parsed {
    let mut p = Parsed::default();
    let mut free: Vec<String> = Vec::new();
    for t in tokens(q) {
        let text = t.text.trim().to_string();
        if text.is_empty() {
            continue;
        }
        let handled = match (t.neg, t.key.as_deref()) {
            (false, Some("project" | "in")) => {
                p.projects.push(text.clone());
                true
            }
            (false, Some("agent")) => {
                if let Some(a) = super::types::Agent::parse(&text) {
                    if !p.agents.contains(&a) {
                        p.agents.push(a);
                    }
                }
                // `agent:all` (or a name we do not know) narrows nothing
                true
            }
            (false, Some("session")) => {
                p.sessions.push(text.clone());
                true
            }
            (false, Some("title" | "intitle")) => {
                p.titles.push(text.clone());
                true
            }
            (false, Some("from" | "role" | "by")) => match role_of(&text) {
                Some(r) => {
                    if !p.roles.contains(&r) {
                        p.roles.push(r);
                    }
                    true
                }
                None => false,
            },
            (false, Some(k @ ("after" | "since" | "before" | "until" | "on" | "date"))) => match date_range(&text, now) {
                Some((a, b)) => {
                    match k {
                        "after" | "since" => p.after_ms = Some(a),
                        "before" | "until" => p.before_ms = Some(a),
                        _ => {
                            p.after_ms = Some(a);
                            p.before_ms = Some(b);
                        }
                    }
                    true
                }
                None => false,
            },
            (false, Some("is" | "has")) => match text.to_lowercase().as_str() {
                "archived" => {
                    p.archived = true;
                    true
                }
                "subagent" | "subagents" | "sidechain" => {
                    p.subagents = true;
                    true
                }
                _ => false,
            },
            _ => false,
        };
        if handled {
            continue;
        }
        // not an operator: the token as written (key and all) is text
        let whole = match &t.key {
            Some(k) => format!("{k}:{text}"),
            None => text,
        };
        match (t.neg, t.quoted) {
            (false, true) => p.phrases.push(whole),
            (true, true) => p.not_phrases.push(whole),
            (true, false) => p.not_words.push(whole),
            (false, false) => free.push(whole),
        }
    }
    p.free = free.join(" ");
    p
}

#[cfg(test)]
mod tests {
    use super::*;

    fn now() -> chrono::DateTime<Local> {
        Local.with_ymd_and_hms(2026, 12, 4, 12, 0, 0).unwrap()
    }

    #[test]
    fn phrases_and_free_text() {
        let p = parse_at("\"мне плохо\" сервер «точная фраза» -лишнее -\"не это\"", now());
        assert_eq!(p.phrases, vec!["мне плохо", "точная фраза"]);
        assert_eq!(p.free, "сервер");
        assert_eq!(p.not_words, vec!["лишнее"]);
        assert_eq!(p.not_phrases, vec!["не это"]);
        assert!(p.needs_check());
    }

    #[test]
    fn operators() {
        let p = parse_at("deploy project:claude-native from:me after:2026-11-01 before:2026-12 is:archived title:\"WaGo migration\"", now());
        assert_eq!(p.free, "deploy");
        assert_eq!(p.projects, vec!["claude-native"]);
        assert_eq!(p.roles, vec![Role::User]);
        assert_eq!(p.titles, vec!["WaGo migration"]);
        assert!(p.archived && p.after_ms.is_some() && p.before_ms.is_some());
        assert!(p.after_ms < p.before_ms);
        let on = parse_at("on:2026-12-03", now());
        assert_eq!(on.before_ms.unwrap() - on.after_ms.unwrap(), 86_400_000);
        let rel = parse_at("after:7d x", now());
        assert!(rel.after_ms.unwrap() < now().timestamp_millis());
    }

    #[test]
    fn non_operators_stay_text() {
        let p = parse_at("https://example.com a:b from:nobody kill-switch - x", now());
        assert_eq!(p.free, "https://example.com a:b from:nobody kill-switch - x");
        assert!(!p.needs_check());
        let u = parse_at("\"unclosed phrase", now());
        assert_eq!(u.phrases, vec!["unclosed phrase"]);
    }
}
