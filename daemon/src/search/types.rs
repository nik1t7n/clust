//! Shared types of history search (docs/SEARCH.md is the contract). Lexical index, semantic
//! index and the app all speak these shapes; change them only together with the contract.

use serde::{Deserialize, Serialize};

/// Who wrote an indexed unit.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Role {
    /// Text the person typed (harness-injected blocks removed).
    User,
    /// Claude's visible text.
    Assistant,
    /// A tool call with its input, and its result (head and tail, capped).
    Tool,
    /// A compaction summary or session summary.
    Summary,
}

/// Which coding agent wrote the session. Every agent's log is read into the same units and
/// event rows (`sources.rs`), so search, meaning, SQL and reading work alike for all of them.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Agent {
    #[default]
    Claude,
    Codex,
    Qwen,
}

impl Agent {
    pub const ALL: [Agent; 3] = [Agent::Claude, Agent::Codex, Agent::Qwen];

    pub fn as_str(self) -> &'static str {
        match self {
            Agent::Claude => "claude",
            Agent::Codex => "codex",
            Agent::Qwen => "qwen",
        }
    }

    pub fn parse(s: &str) -> Option<Agent> {
        Agent::ALL.into_iter().find(|a| a.as_str().eq_ignore_ascii_case(s.trim()))
    }

    pub fn code(self) -> u64 {
        self as u64
    }

    pub fn from_code(c: u64) -> Agent {
        Agent::ALL.get(c as usize).copied().unwrap_or_default()
    }
}

/// One indexed unit: a message, or one chunk of a long message.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DocMeta {
    /// Rows stored before agents existed are Claude's.
    #[serde(default)]
    pub agent: Agent,
    pub session_id: String,
    pub project_id: String,
    /// The transcript record's uuid: where "open at message" jumps.
    pub message_uuid: String,
    pub role: Role,
    /// Unix milliseconds of the record.
    pub ts_ms: i64,
    /// Subagent (sidechain) transcript.
    pub subagent: bool,
    /// Chunk index inside a long message (0 for most).
    pub chunk: u32,
}

/// Filters every search mode applies. Empty lists mean "any".
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Filter {
    /// Coding agents to search; empty = all.
    #[serde(default)]
    pub agents: Vec<Agent>,
    #[serde(default)]
    pub project_ids: Vec<String>,
    #[serde(default)]
    pub session_ids: Vec<String>,
    #[serde(default)]
    pub roles: Vec<Role>,
    /// Unix milliseconds, inclusive.
    #[serde(default)]
    pub after_ms: Option<i64>,
    /// Unix milliseconds, exclusive.
    #[serde(default)]
    pub before_ms: Option<i64>,
    #[serde(default)]
    pub include_archived: bool,
    #[serde(default)]
    pub include_subagents: bool,
}

impl Filter {
    /// Whether a unit passes the filter. Archived sessions are excluded by the caller, which
    /// knows the archive state.
    pub fn accepts(&self, m: &DocMeta) -> bool {
        (self.agents.is_empty() || self.agents.contains(&m.agent))
            && (self.project_ids.is_empty() || self.project_ids.iter().any(|p| p == &m.project_id))
            && (self.session_ids.is_empty() || self.session_ids.iter().any(|s| s == &m.session_id))
            && (self.roles.is_empty() || self.roles.contains(&m.role))
            && self.after_ms.map_or(true, |a| m.ts_ms >= a)
            && self.before_ms.map_or(true, |b| m.ts_ms < b)
            && (self.include_subagents || !m.subagent)
    }
}

/// Which signal found a hit.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Source {
    Words,
    Trigram,
    Meaning,
}

/// One search result.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Hit {
    #[serde(flatten)]
    pub meta: DocMeta,
    pub session_title: String,
    pub project_name: String,
    /// Up to ~240 chars of the unit around the best match.
    pub snippet: String,
    /// (start, length) in chars of `snippet` to highlight.
    pub highlights: Vec<(u32, u32)>,
    pub score: f32,
    pub sources: Vec<Source>,
}

/// State of the semantic layer, reported with every answer.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SemanticState {
    /// Vectors are used.
    On,
    /// No key configured.
    Off,
    /// Key present but the service failed (no network, no credit, rate limit): words only.
    Unavailable,
    /// Not asked for (mode = words).
    Skipped,
}

impl DocMeta {
    /// Stable identity of a unit across both indexes and restarts.
    pub fn key(&self) -> String {
        format!("{}/{}/{}", self.session_id, self.message_uuid, self.chunk)
    }
}

/// A unit of text to index, produced by the extractor. Both indexes receive the same units.
#[derive(Debug, Clone)]
pub struct Unit {
    pub meta: DocMeta,
    pub text: String,
}

impl Role {
    /// Roles whose text is embedded (sent to the embedding service). Tool output never is.
    pub fn embedded(self) -> bool {
        !matches!(self, Role::Tool)
    }
}
