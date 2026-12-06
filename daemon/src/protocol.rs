use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum ClientRequest {
    Ping {
        id: String,
    },
    GetInfo {
        id: String,
    },
    ListProjects {
        id: String,
    },
    ListSessions {
        id: String,
        #[serde(default)]
        project_id: Option<String>,
        #[serde(default)]
        limit: Option<usize>,
        #[serde(default)]
        include_archived: Option<bool>,
    },
    GetTranscript {
        id: String,
        /// Empty: the daemon finds the project that holds the session.
        #[serde(default)]
        project_id: String,
        session_id: String,
        #[serde(default)]
        tail_limit: Option<usize>,
        /// Open at this record: the messages from 30 before it to the end (docs/SEARCH.md).
        #[serde(default)]
        around_uuid: Option<String>,
    },
    /// History search (docs/SEARCH.md, "RPC").
    Search {
        id: String,
        query: String,
        #[serde(default)]
        filter: crate::search::types::Filter,
        #[serde(default)]
        mode: Option<String>,
        #[serde(default)]
        limit: Option<usize>,
        #[serde(default)]
        group_by_session: Option<bool>,
        #[serde(default)]
        semantic_timeout_ms: Option<u64>,
        #[serde(default)]
        exact: Option<bool>,
        #[serde(default)]
        tune: Option<std::collections::HashMap<String, f32>>,
    },
    SearchStatus {
        id: String,
    },
    /// Read-only SQL over the event table (docs/SEARCH.md, "Event table and SQL").
    HistorySql {
        id: String,
        sql: String,
        #[serde(default)]
        limit: Option<usize>,
    },
    HistorySchema {
        id: String,
    },
    SendMessage {
        id: String,
        #[serde(default)]
        session_id: Option<String>,
        #[serde(default)]
        client_tab_id: Option<String>,
        #[serde(default)]
        fork_session: Option<bool>,
        cwd: String,
        text: String,
        #[serde(default)]
        images: Vec<ImageAttachment>,
        #[serde(default)]
        model: Option<String>,
        #[serde(default)]
        effort: Option<String>,
        #[serde(default)]
        permission_mode: Option<String>,
        /// "now" | "next" | "later": how the CLI schedules a message sent while a turn runs.
        #[serde(default)]
        priority: Option<String>,
        /// Client-chosen id so a queued message can be withdrawn with cancel_async_message.
        #[serde(default)]
        message_uuid: Option<String>,
        /// Spawn-time fast mode (later changes go through apply_flag_settings).
        #[serde(default)]
        fast_mode: Option<bool>,
        /// Automated sends (the updater's "continue", auto-resume, another session's message) set
        /// this: when another app holds the session they fail instead of taking it over.
        #[serde(default)]
        if_free: Option<bool>,
    },
    /// Sessions other apps (Claude.app, a terminal) hold right now.
    ListHolders {
        id: String,
    },
    /// Take a session from the app that holds it and keep it live here (Remote Control reaches it).
    /// `force` also ends a process that is in the middle of a turn.
    TakeOver {
        id: String,
        session_id: String,
        cwd: String,
        #[serde(default)]
        model: Option<String>,
        #[serde(default)]
        effort: Option<String>,
        #[serde(default)]
        permission_mode: Option<String>,
        #[serde(default)]
        fast_mode: Option<bool>,
        #[serde(default)]
        force: Option<bool>,
    },
    /// Turn Remote Control on or off for a session (remembered; applied to the live process).
    SetRemoteControl {
        id: String,
        session_id: String,
        enabled: bool,
        #[serde(default)]
        cwd: Option<String>,
    },
    /// Generic CLI control request (set_model, apply_flag_settings, get_usage,
    /// get_context_usage, cancel_async_message ...). With a live worker the request goes to
    /// that process; otherwise a short-lived probe process answers it (resuming `session_id`).
    Control {
        id: String,
        #[serde(default)]
        session_id: Option<String>,
        #[serde(default)]
        cwd: Option<String>,
        subtype: String,
        #[serde(default)]
        body: Value,
        /// How long to wait for the CLI's answer; commands that call the model
        /// (side_question, generate_session_title) need more than the 20 s default.
        #[serde(default)]
        timeout_secs: Option<u64>,
    },
    Interrupt {
        id: String,
        session_id: String,
    },
    RespondPermission {
        id: String,
        session_id: String,
        request_id: String,
        tool_use_id: String,
        behavior: String,
        #[serde(default)]
        updated_input: Option<Value>,
        #[serde(default)]
        updated_permissions: Option<Value>,
        #[serde(default)]
        message: Option<String>,
    },
    SetModel {
        id: String,
        session_id: String,
        model: String,
    },
    SetPermissionMode {
        id: String,
        session_id: String,
        mode: String,
    },
    /// A host tool only the app can answer (its panes, terminal, windows): clauded hands it to the
    /// app as a `host_tool_call` event and answers with what the app sends back.
    AppTool {
        id: String,
        #[serde(default)]
        session_id: Option<String>,
        server: String,
        tool: String,
        #[serde(default)]
        args: Value,
        #[serde(default)]
        timeout_secs: Option<u64>,
    },
    /// The Terminal panel's shells (terminals.rs): list | open | input | resize | read | snapshot |
    /// stop | close_all, for the app's panel and the session's terminal tools alike.
    Terminal {
        id: String,
        session_id: String,
        action: String,
        #[serde(default)]
        args: Value,
    },
    /// Grant a session a folder beyond its working directory (remembered, applied live).
    GrantDirectory {
        id: String,
        session_id: String,
        path: String,
    },
    /// Move a session to another folder once its turn ends (CLI set_cwd).
    MoveSession {
        id: String,
        session_id: String,
        path: String,
    },
    /// The app's answer to a `host_tool_call`.
    AppToolResult {
        id: String,
        call_id: String,
        ok: bool,
        #[serde(default)]
        text: String,
    },
    /// The real session id of a session started under a temporary `tab-...` key (null until bound).
    ResolveSession {
        id: String,
        key: String,
    },
    /// The user pressed Start on a session another session proposed (start_session
    /// "own_initiative"): start it from its stored brief.
    StartProposal {
        id: String,
        task_id: String,
        #[serde(default)]
        parent_session_id: Option<String>,
    },
    /// How the CLI returns thinking ("summarized" while the transcript view shows thinking, else
    /// "omitted"): applied to every live process and passed to new ones at spawn.
    SetThinkingDisplay {
        id: String,
        display: String,
    },
    /// What a New task card shows: open, starting, started (with its session), withdrawn, expired.
    ProposalState {
        id: String,
        task_id: String,
    },
    /// The user dismissed a New task card: its brief is withdrawn (nothing can start it later).
    DismissProposal {
        id: String,
        task_id: String,
    },
    /// Settings another session's tools changed (ccd_session_mgmt set_session_*): remembered for
    /// the session's next process, applied to its live one, and told to the app.
    SetSessionSettings {
        id: String,
        session_id: String,
        #[serde(default)]
        model: Option<String>,
        #[serde(default)]
        effort: Option<String>,
        #[serde(default)]
        permission_mode: Option<String>,
        #[serde(default)]
        fast_mode: Option<bool>,
        #[serde(default)]
        output_style: Option<String>,
    },
    HibernateSession {
        id: String,
        session_id: String,
        /// End the process even with background tasks or Remote Control live (explicit
        /// "Hibernate", quitting). Without it such a process is kept, as the idle reaper keeps it.
        #[serde(default)]
        force: bool,
    },
    /// Undo (or redo) the last `rewind_conversation` of a session: stops its process and appends
    /// the marker that names the old leaf (rewind.rs).
    UndoRewind {
        id: String,
        session_id: String,
    },
    ListActiveSessions {
        id: String,
    },
    /// The sessions the app shows now (tabs on screen, split panes); their processes are kept.
    SetVisibleSessions {
        id: String,
        #[serde(default)]
        session_ids: Vec<String>,
    },
    ListFiles {
        id: String,
        cwd: String,
        #[serde(default)]
        query: Option<String>,
    },
    ReadFile {
        id: String,
        cwd: String,
        path: String,
    },
    GitStatus {
        id: String,
        cwd: String,
    },
    GitDiff {
        id: String,
        cwd: String,
    },
    RunShell {
        id: String,
        cwd: String,
        command: String,
    },
    GetEnvironment {
        id: String,
        cwd: String,
        project_id: String,
    },
    UpdateSessionMeta {
        id: String,
        session_id: String,
        #[serde(default)]
        project_id: Option<String>,
        #[serde(default)]
        title: Option<String>,
        #[serde(default)]
        archived: Option<bool>,
    },
    /// One edit of the sidebar overlay: pin, unread, ack, family_collapsed,
    /// section_collapsed, assign, create_section, delete_section, rename_section
    SidebarEdit {
        id: String,
        action: String,
        #[serde(default)]
        key: Option<String>,
        #[serde(default)]
        name: Option<String>,
        #[serde(default)]
        flag: Option<bool>,
    },
    DeleteSession {
        id: String,
        project_id: String,
        session_id: String,
    },
    /// Arm or update a daemon-backed auto-resume for a session (e.g. after 5-hour limit reset).
    ScheduleResume {
        id: String,
        session_id: String,
        #[serde(default)]
        project_id: String,
        cwd: String,
        resume_at_ms: i64,
        prompt: String,
        #[serde(default)]
        model: Option<String>,
        #[serde(default)]
        effort: Option<String>,
        #[serde(default)]
        permission_mode: Option<String>,
        #[serde(default)]
        fast_mode: Option<bool>,
        #[serde(default)]
        reason: Option<String>,
    },
    CancelScheduledResume {
        id: String,
        session_id: String,
    },
    ListScheduledResumes {
        id: String,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ImageAttachment {
    pub media_type: String,
    pub data: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ServerMessage {
    Response {
        id: String,
        ok: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        data: Option<Value>,
        #[serde(skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
    Event {
        event: DaemonEvent,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum DaemonEvent {
    /// clauded titled a new session after its first turn (Claude.app's auto title).
    SessionTitle {
        session_id: String,
        title: String,
    },
    /// The CLI is (or stopped) compacting the conversation (`system` / `status`).
    CompactStatus {
        session_id: String,
        compacting: bool,
    },
    SessionBound {
        client_tab_id: String,
        session_id: String,
        project_id: String,
        cwd: String,
    },
    SessionStatus {
        session_id: String,
        status: SessionRuntimeStatus,
        #[serde(skip_serializing_if = "Option::is_none")]
        pid: Option<u32>,
        #[serde(skip_serializing_if = "Option::is_none")]
        model: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        permission_mode: Option<String>,
    },
    StreamDelta {
        session_id: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        parent_tool_use_id: Option<String>,
        delta_kind: String,
        block_index: usize,
        text: String,
    },
    ContentBlockStart {
        session_id: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        parent_tool_use_id: Option<String>,
        block_index: usize,
        block_type: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        tool_id: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        tool_name: Option<String>,
    },
    MessageComplete {
        session_id: String,
        message: TranscriptMessage,
    },
    PermissionRequest {
        session_id: String,
        request: PendingPermission,
    },
    PermissionResolved {
        session_id: String,
        request_id: String,
    },
    TurnComplete {
        session_id: String,
        is_error: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        duration_ms: Option<u64>,
        #[serde(skip_serializing_if = "Option::is_none")]
        total_cost_usd: Option<f64>,
        #[serde(skip_serializing_if = "Option::is_none")]
        result_text: Option<String>,
    },
    SubagentUpdate {
        session_id: String,
        subtype: String,
        payload: Value,
    },
    SessionError {
        session_id: String,
        message: String,
    },
    MetadataUpdated {
        info: DaemonInfo,
    },
    /// CLI `command_lifecycle`: a message sent with a priority moved to queued, started or cancelled.
    CommandLifecycle {
        session_id: String,
        command_uuid: String,
        state: String,
    },
    /// CLI `rate_limit_event`: plan window utilization after a turn.
    RateLimit {
        session_id: String,
        info: Value,
    },
    /// Another app took, holds or let go of a session (`holder` None: nobody outside Clust has it).
    /// `queued` counts messages sent here that wait for that app's turn to end.
    SessionHolder {
        session_id: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        holder: Option<crate::registry::Holder>,
        #[serde(default)]
        queued: usize,
    },
    /// Another app wrote to the transcript of a session it holds; the app re-reads the tail.
    TranscriptChanged {
        session_id: String,
    },
    /// Terminal panel: new output of a tab (`tab_id` + `data`, text with \r = line rewritten and
    /// \u{8} = erase), or the session's tab list changed (`tabs`, and `show` = bring that tab up).
    Terminal {
        session_id: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        tab_id: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        data: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        tabs: Option<Value>,
        #[serde(skip_serializing_if = "Option::is_none")]
        show: Option<String>,
    },
    /// A session moved to another folder (change_directory): the tab takes the new cwd and project;
    /// `error` when the CLI refused the move.
    SessionMoved {
        session_id: String,
        cwd: String,
        project_id: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
    /// A host tool for the app to run (answer with app_tool_result).
    HostToolCall {
        call_id: String,
        session_id: Option<String>,
        server: String,
        tool: String,
        args: Value,
        /// How long clauded waits for the answer; the app stops acting after it.
        timeout_secs: u64,
    },
    /// A session's settings changed outside its tab (another session's set_session_* tools).
    SessionSettings {
        session_id: String,
        settings: crate::session_mgr::SessionSettings,
    },
    /// Remote Control of a session clauded runs: off | connecting | ready | connected | error.
    RemoteControl {
        session_id: String,
        info: RemoteControlInfo,
    },
    /// Auto-resume lifecycle: armed | cancelled | fired | skipped_running | failed.
    ScheduledResumeUpdate {
        session_id: String,
        status: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        schedule: Option<ScheduledResume>,
        #[serde(skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ScheduledResume {
    pub session_id: String,
    #[serde(default)]
    pub project_id: String,
    pub cwd: String,
    pub resume_at_ms: i64,
    pub prompt: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub permission_mode: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fast_mode: Option<bool>,
    pub armed_at_ms: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum SessionRuntimeStatus {
    Hibernated,
    Starting,
    Running,
    WaitingPermission,
    Idle,
    Error,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PendingPermission {
    pub request_id: String,
    pub tool_use_id: String,
    pub tool_name: String,
    pub input: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub decision_reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub permission_suggestions: Option<Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProjectSummary {
    pub project_id: String,
    pub name: String,
    pub cwd: String,
    pub session_count: usize,
    pub last_updated: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionSummary {
    pub session_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub local_session_id: Option<String>,
    pub project_id: String,
    pub project_name: String,
    pub cwd: String,
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub git_branch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub permission_mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fast_mode: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent_session_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub section: Option<String>,
    /// Sidebar key ("code:<local session id>") used by pins, sections and folds
    pub key: String,
    /// CLI id of the session this one is nested under in the sidebar
    #[serde(skip_serializing_if = "Option::is_none")]
    pub nest_parent_session_id: Option<String>,
    /// awaiting | error | ready (live "running" is added by the app)
    #[serde(skip_serializing_if = "Option::is_none")]
    pub dot: Option<String>,
    /// Claude.app's `errorCategory` of the error behind an "error" dot (picks the glyph)
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub error_category: Option<String>,
    /// `createdAt` of the desktop session record (ms), for the "Date created" sort
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub created_at: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pr_state: Option<String>,
    #[serde(default)]
    pub pr_count: usize,
    #[serde(default)]
    pub is_pinned: bool,
    #[serde(default)]
    pub is_unread: bool,
    #[serde(default)]
    pub is_archived: bool,
    #[serde(default)]
    pub fork_count: usize,
    pub updated_at: i64,
    pub size_bytes: u64,
    #[serde(default)]
    pub context_tokens: u64,
    pub status: SessionRuntimeStatus,
    #[serde(default)]
    pub has_pending_permission: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TranscriptMessage {
    pub id: String,
    pub role: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub timestamp: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent_tool_use_id: Option<String>,
    pub blocks: Vec<ContentBlock>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ContentBlock {
    Text {
        text: String,
    },
    Thinking {
        thinking: String,
    },
    ToolUse {
        id: String,
        name: String,
        input: Value,
    },
    ToolResult {
        tool_use_id: String,
        content: String,
        #[serde(default)]
        is_error: bool,
    },
    Image {
        media_type: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        data: Option<String>,
    },
    /// A status row of the transcript (`type:"system"` records of the CLI jsonl, and the
    /// desktop app's own session metadata such as `cwdMoves`). `text` is the CLI's own
    /// wording, `data` the record without bookkeeping fields, so the UI formats from data.
    Notice {
        subtype: String,
        #[serde(default)]
        level: String,
        #[serde(default)]
        text: String,
        #[serde(default)]
        data: Value,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct DaemonInfo {
    pub daemon_version: String,
    pub claude_bin: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub claude_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub account_email: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subscription_type: Option<String>,
    pub models: Vec<ModelInfo>,
    pub commands: Vec<CommandInfo>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fast_mode_state: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fast_mode_disabled_reason: Option<String>,
    pub active_workers: usize,
    pub daemon_pid: u32,
    pub idle_timeout_secs: u64,
    pub max_warm_workers: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ModelInfo {
    pub value: String,
    pub display_name: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub supported_effort_levels: Vec<String>,
    #[serde(default)]
    pub resolved_model: String,
    #[serde(default)]
    pub supports_effort: bool,
    #[serde(default)]
    pub supports_fast_mode: bool,
    #[serde(default)]
    pub supports_auto_mode: bool,
    /// The CLI lists this model under "More models" rather than in the main picker rows.
    #[serde(default)]
    pub overflow: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CommandInfo {
    pub name: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub argument_hint: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ActiveSessionState {
    pub session_id: String,
    pub project_id: String,
    pub cwd: String,
    pub status: SessionRuntimeStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pid: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub permission_mode: Option<String>,
    pub pending_permissions: Vec<PendingPermission>,
    pub streaming_blocks: Vec<StreamingBlockSnapshot>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote_control: Option<RemoteControlInfo>,
    /// Background tasks of the process still running (they keep the session at work).
    #[serde(default)]
    pub background_tasks: usize,
    /// The app reports it on screen (set_visible_sessions): its process is not reaped.
    #[serde(default)]
    pub on_screen: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct RemoteControlInfo {
    pub state: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bridge_session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StreamingBlockSnapshot {
    pub block_index: usize,
    pub block_type: String,
    pub text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool_name: Option<String>,
}
