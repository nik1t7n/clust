# Claude.app Full Reverse-Engineering Audit & Feature Matrix

Reverse-engineered directly from `/Applications/Claude.app/Contents/Resources/{app.asar,ion-dist.asar}` and live `~/.claude/projects/*.jsonl` transcripts.

## Complete Feature Matrix (Claude.app vs ClaudeNative)

| Domain | Feature in Claude.app | Implementation Status in ClaudeNative |
| --- | --- | --- |
| **Chat & Formatting** | Markdown prose, headings, lists, blockquotes, hr, strikethrough, inline code, tables, syntax-highlighted code blocks | Built |
| **Math / LaTeX** | KaTeX (`0.16.x`) display (`$$...$$`, `\[...\]`) & inline (`$...$`, `\(...\)`) | Built (auto-detect KaTeX `WKWebView`) |
| **Charts & Diagrams** | Imagine `mcp__visualize__show_widget` HTML/SVG/Chart.js/D3 + exact CSS token sheet + `sendPrompt()` + `openLink()`, Mermaid diagrams | Built (`InlineWebRenderers.swift`) |
| **Artifacts & Canvas** | `Artifact` inline card + Split Workspace Drawer preview (`WKWebView` for HTML/SVG, Files viewer for code) | Built |
| **Plans & Wrap-Up** | Live Plan Checklist (`TodoWrite` + `mcp__ccd_turn__update_plan`), Quick-Reply Action Card (`mcp__ccd_turn__wrap_up`), Chapter markers (`ccd_session__mark_chapter`) | Built + adding Chapter dividers |
| **Cross-Session Links** | Markdown links `[Session Name](#local_<uuid>)` mapping Desktop `local_<uuid>` to `cliSessionId` | Built |
| **Session Breadcrumbs** | Back/Forward `< >` nav; upgraded to interactive **Breadcrumb Trail** (recent/linked sessions + parent->child fork lineage + live status dots) | Built |
| **Queue, Steering & Interrupt** | Typing while running queues messages (`queuedMessages`), shows queued pill with `Send now` / `Cancel`, `⌘↵` steers/interrupts immediately, auto-drains on `turnComplete`, `Esc` interrupts | Built |
| **Quote in Chat & Diff Comments** | Quote assistant message/code into composer (`> ...`), click `+` on any diff line in Changes to attach `Add comment on line N` review comments into composer | Built |
| **Image Lightbox & Screenshot Thumbs** | Click any chat image or `Read` screenshot thumbnail (`t2006-*.png`) next to activity rows to open full-screen zoom/copy Lightbox | Built |
| **Subagents & Sibling Messages** | Collapsible Subagent cards (`Agent`/`Task` with model, subagent_type, background flag, prompt, nested tool steps, result) + clickable sibling `SendMessage` cards | Built |
| **Transcript View Modes** | 4-way mode (`Normal`, `Focus`, `Thinking`, `Verbose`) in Title menu & Settings | **Upgrading 2-way -> 4-way (Stage 1)** |
| **Voice Dictation** | `⌘D` dictation trigger & mic button in composer | Wired to macOS Dictation (`⌘D` shortcut added) |
| **Workspace Drawer Pro** | Line-numbered collapsible per-file Diff viewer with green/red accent bars, search, multi-tab drawer, real interactive PTY terminal (`forkpty`) | Planned Stage 2 |
| **PR & Worktrees (`ccd_pr`, `ccd_host`)** | PR status badge (`#256`), `Create PR`, worktree cleanup, sync with base branch | Planned Stage 2 |
| **Scheduled Tasks & Cloud** | Scheduled tasks list, Continue in cloud, Remote Control toggle | Planned Stage 2 |
