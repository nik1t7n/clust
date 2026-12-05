# 08 - Rewind, side chat, titles, export (lane A)

Sources (Claude.app bundle, `ion/assets/v1` unless noted): rewind flow `ce21b32e2` (dialog `La`, preview `ma`, confirm `Ea`), hover actions `ce461fba7` (`ME`, `TE`: icon ArrowCounterClockwise, tooltip "Rewind to here" + "Takes this message and everything after it out of the conversation."), side chat panel `ca2ef848d` (`TB`), export `c7c83e720` (`K`), main process `app/.vite/build/index.chunk-DR6-VtTC.js` (title via CLI `maybeTitleViaCli`, `X3` rewind_conversation), SDK `c30db9bec` (`rewindFiles`, `generateSessionTitle`, `renameSession`, `askSideQuestion`).

## Rewind (rewind_files, rewind_conversation)
- Offered as a hover action on a user message (after Copy, before Fork). Refused while a turn runs.
- Opening: dry run `rewind_files {user_message_id, dry_run:true}` -> `{canRewind, filesChanged[], insertions, deletions, skippedForFailedBackup}`; canRewind=false means the dialog offers "Conversation only".
- Dialog "Rewind to this message?": message card, Restore choice (Code and conversation / Conversation only / Code only), "N files +a -b", file list, "These files are replaced or deleted..." Buttons Cancel / Rewind.
- Confirm: `rewind_files` for real, then `rewind_conversation {target_message_uuid, last_seen_user_message_uuid}` (answer `{rewound}`); the message text returns to the composer.
- The CLI only checkpoints files when `CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING=1`; Claude.app sets it for every session, so `daemon/src/claude_proc.rs` does too. Messages sent in this run have local ids, so the transcript is reloaded to find the real uuid.
- Rejected: a sheet (system) for the dialog - the window needs the Claude.app backdrop and size; `/rewind` opens the picker (see the section below).
- Not built: the "don't show again" and worktree checks. Edit, Undo and the picker are in the section below.

## Side chat (side_question)
`side_question {question, history:[{question,response}]}` answers from the session context and writes nothing into it. Claude.app's `/btw` in the Code tab opens a forked side-session pane (large); the popover of `TB` (400 wide, bottom-right, Clear and Close, "Ask a quick question" / "Follow up") matches the CLI command exactly, so it is built on that. Opened by `/btw`, `/btw <question>` and the selection pill "Ask in side chat". History is per tab.

## Titles (generate_session_title, rename_session)
After the first reply of a new session the app sends `generate_session_title {description: opening message (<=2000), persist:false}`, applies `title` unless the user renamed, and syncs with `rename_session {title, source:"host", session_id}` only when the session has a live process (as Claude.app). Header rename is inline (`/rename` or the menu), commit on Enter or blur, saved to metadata and CLI.

## Export (export_conversation)
Answer `{default_filename, text}`; saved to Downloads, toast "Session exported to {path}". Menu "Export..." and `/export`.

## message_rated
Not wired: gated by flag `claudeai_epitaxy_message_rating` and by the CLI init flags analytics/product feedback disabled; it is an outward action.

## Test results (test copy, sessions under /private/tmp/clust-lane-a-N, `newtab`)
The CLI was logged out in this environment (`claude auth status`: loggedIn false), so no model call could succeed. Verified without the model:
- `/rewind`: dialog shown (dry run answered canRewind with no changed files), Rewind removed the messages and put the text back in the composer (rewind_conversation answered by the CLI).
- `/btw question`: popover opens, `side_question` reaches the CLI and its answer text is rendered (an auth error text here).
- `/export`: file written, toast shown.
- `/rename`: inline field in the header.
Not verified: auto title (needs the model), rewind with changed files (needs a model edit), hover action visuals (a hover event does not reach the inactive test window; sidebar row hover is likewise unverifiable here, its classes are read from ion/index nav row `data-[selected=focused]` and match the code), inline rename commit.

## Edit, undo, picker, subagents in the background

Sources: Claude.app bundle ion/ce461fba7 (`kV`/`CV` editor, hover action `kE`), ion/c1c1ec7b9 (`FZe` marker row), ion/ce21b32e2 (`Qi`/`ia` picker); strings 17f3mpw, 4DHkqcnzeZ, zsWxNXrClX, uZwjel6reg, 8l4p7Zweml, im2F2fpm1Z, O8rEfJhp62, Oh8plICBtw, ew8PW2k7VZ.

Edit and resend. Claude.app edits a user message inline; Save is "rewind to this message, then send the edit". Clust does the same in `Rewind.swift` (`requestRewind(messageId:resend:)`): the dialog shows only when files would be restored ("Rewind and send this edit?"), otherwise it runs directly. Refused while the session works. Not offered for messages with images. Measured: a.txt restored, conversation cut, edited text resent; a reopened session shows only the edited turn.

Undo rewind. The CLI rewind is non-destructive (a `last-prompt` marker with `rewound:true` and `leafUuid`; the jsonl is a parentUuid tree), but it has no undo request. Decision: the daemon op `undo_rewind` (daemon/src/rewind.rs) stops the session process and appends a marker pointing at the old leaf with an `undoOf` field; `--resume` honours the last marker, and the same call toggles into Redo. The indexer (`rewind_cut`) keeps an append-only list plus the last cut so an undo marker restores it. Alternatives rejected: rewriting the transcript (destroys data), holding the messages in the app (lost on reopen). Refused once a message was sent after the marker. Measured: after Undo the BBB turn is back, the composer clears, a following send resumes (reply CCC), and the marker button disables.

The /rewind picker. Lists the feed's own user rows, oldest first, latest selected; arrows, Enter or click pick, Escape closes; picking opens the usual rewind dialog. Measured: picker shown with both turns, Enter on the latest opened the dialog, Rewind put the text in the composer and showed "Rewound here" with "Undo rewind".

Run in background on Agent rows. The button now also sits on a running subagent card (only while its tool_use belongs to the live turn). Built and compiled; not verified live: the CLI blocks long sleeps, so a subagent stayed running for only seconds and the button state could not be held for a press.
