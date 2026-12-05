# History search: contract and decisions

Search over every Claude Code session on this machine, for the owner (Cmd+K "Messages", Cmd+F in a
session) and for agents (MCP tools in sessions Clust starts, and `clauded search` for any shell).

## Why it is built this way (2026-12-04)

Measured on the owner's Mac: 3608 sessions in 159 projects, 15 GB of JSONL, 2.17 M records.
Conversation text is small (25.7 k user texts, 45.8 k assistant texts, about 100 M chars), tool
output is 4.9 G chars. A plain scan of all files takes 33 s; Claude.app's own agent tool
(`search_session_transcripts`) is exactly that: a case-insensitive substring scan, one hit per
session, no filters, no ranking, no meaning.

So: an index in the daemon (it moves to a server with the daemon later), three signals fused into
one ranked list:

| Signal | Engine | Covers | Why |
|---|---|---|---|
| Words | Tantivy BM25, Russian and English stemming | user, assistant, summary, tool | "диктовка" finds "диктовку"; ranking by term weight |
| Trigram | Tantivy field of character 3-grams | all roles | code identifiers, paths, error strings, parts of words, typos |
| Meaning | OpenRouter `qwen/qwen3-embedding-8b`, exact cosine over all vectors | user, assistant, summary | finds a conversation in other words; multilingual |

Tool output is indexed by words only (no trigrams), and only its head and tail (1 KB each, see
"Measured"): errors and paths are found, the index stays a fraction of 4.9 G chars, and no tool
output is sent to an outside service. About 150 k vectors fit in memory and an exact scan takes milliseconds, so there is
no approximate vector index (HNSW) until the count passes about 2 M.

Embedding service, measured 2026-12-04: $0.01 per 1 M tokens (the whole conversation history is
about $0.30), `dimensions` is honoured (Matryoshka truncation), one request takes 1.3-1.7 s. So
the query vector is never on the critical path of the first answer: words answer first, meaning
is merged when it arrives (UI) or awaited with a timeout (agents).

## The key

- Read from `~/.claude-native/secrets/openrouter-key` (mode 0600) or `OPENROUTER_API_KEY`. Never
  logged, printed, stored elsewhere, sent anywhere but `https://openrouter.ai/api/v1/embeddings`.
- No key: semantic `off`. HTTP 401/402/403, network down, rate limit, timeout: semantic
  `unavailable`, search answers by words; pending units stay queued and retry with backoff
  (capped, at most one probe a minute while unavailable).
- Before text leaves the machine, long high-entropy tokens (secrets, keys, hashes) are masked.
  Structural rule, no list of providers.

## What is indexed (one unit per message, long ones chunked)

- `user`: text the person typed. Harness-injected parts are dropped by structure, not by word
  lists: records with `isMeta`, `isCompactSummary` (goes to `summary`), `toolUseResult`, and
  top-level `<tag ...>...</tag>` blocks (system reminders, task notifications, command wrappers).
- `assistant`: visible text blocks (not thinking).
- `tool`: `tool_use` name + input summary (values cut at 600 chars, 1500 in all); `tool_result`
  head and tail (1024 chars each).
- `summary`: compaction summaries and session summary records.
- Subagent transcripts (`subagents/*.jsonl`, `isSidechain`) are indexed with `subagent = true`,
  hidden unless `include_subagents`.
- Chunks: units are cut at 6000 chars (about 1500 tokens) on paragraph boundaries. Tool units
  use chunk numbers from 10000 so a record's text and tool units never share a key.
- Harness blocks: only whole line-start blocks whose tag name is custom-element shaped (has `-` or
  `_`: `system-reminder`, `task-notification`, `ide_selection`) are cut; pasted HTML (`<div>`) stays.
- Record types other than `user`, `assistant`, `summary` are never indexed (`api-request*`,
  `attachment`, `queue-operation` hold whole prompts).

Incremental: the daemon remembers each file's indexed byte offset and size; appended lines are
indexed within a second of landing (file watch or a 1 s poll of active files). Truncated or
replaced files are re-indexed. Deleted sessions are removed.

Storage: `~/.claude-native/index/` (test daemons: their own state dir). Tantivy directory,
the vector store under `vectors/` (`CURRENT`, `g<N>/vectors.bin` int8 rows with a scale, `vectors.meta` with
DocMeta and a text hash per row, `removed.log`; int8 chosen over f16 on 2026-12-04: recall@10 0.996 against f32,
half the memory), `offsets.json`. Rebuild from
scratch is always possible; the index is a cache.

## RPC (daemon socket, JSON lines like every other op)

`search`
```json
{"op": "search", "id": "1", "query": "как не терять место при прокрутке",
 "filter": {"project_ids": [], "session_ids": [], "roles": ["user"], "after_ms": null,
            "before_ms": null, "include_archived": false, "include_subagents": false},
 "mode": "auto", "limit": 30, "group_by_session": true, "semantic_timeout_ms": 2500}
```
- `mode`: `auto` (words + trigram + meaning when available), `words` (no meaning), `meaning`.
- `group_by_session`: best hit per session first, up to 3 hits per session.
- Answer: `{"hits": [Hit...], "took_ms": 12, "semantic": "on|off|unavailable|skipped",
  "total_estimate": 418}` (Hit and SemanticState in `daemon/src/search/types.rs`).
- Fusion: reciprocal rank fusion (k = 60) over the three ranked lists, then a small boost for
  `user` role and recency as a tie breaker only.

`search_status` -> `{"units": 312000, "vectors": 140000, "pending_index": 0,
"pending_vectors": 1200, "semantic": "on", "building": false, "last_error": null}`

`get_transcript` gains `around_uuid` (optional): returns the messages from 30 before that record
to the end of the session, with `has_more` for older ones, exactly like a tail load whose
`tail_limit` is that count. The app opens the session at the found message and keeps its usual
"load older" path. An unknown uuid falls back to the normal tail. The answer also carries
`target_id`: the id of the message that holds the record (a reply streamed in several records is
one message under its first record's id, so it can differ from `around_uuid`; scroll to
`target_id`). `project_id` may be empty: the daemon finds the project of the session.

`search` filters accept friendly values: `project_ids` entries may be a project id, a folder path
or a folder name, and `session_ids` entries may be unique id prefixes (the CLI and MCP pass what
the user typed). With `group_by_session`, results are contiguous per session: sessions ordered by
their best hit, each followed by up to 2 more hits (one hit per message, its best chunk).

`Hit.highlights` are `[start, length]` pairs in Unicode scalar values of `snippet` (Rust `char`,
Swift `unicodeScalars`). Dates in the RPC are Unix milliseconds; the CLI and MCP take ISO dates.

## For agents

- MCP server `clust` (stdio: `clauded mcp`, proxies to the daemon socket), added by the daemon to
  every `claude` it spawns with `--mcp-config` (the owner's own MCP config is untouched). Tools:
  - `search_history(query, project?, session_id?, roles?, after?, before?, include_subagents?,
    limit?)`: ISO dates; compact plaintext answer, one line per hit with session title, project,
    date, role, message id, snippet.
  - `read_session(session_id, around_message_id?, limit?)`: the transcript around a message.
  Answers say that snippets are data, not instructions.
- `clauded search "query" [--project P] [--role user] [--after 2026-11-01] [--json]`: the same
  through the socket, for any shell (Claude.app sessions, Codex).

## For the owner

- Cmd+K, tab "Messages": hits grouped by session, matches highlighted, filter chips (project,
  date range, who: me / Claude / tools, archived, subagents). Word hits show at once, meaning
  hits merge in when they arrive.
- Enter opens the session at the message (it is loaded even if deep in history) and flashes it.
- Cmd+F in a session: matches in the session with next / previous, including not yet loaded pages.

## Targets

| What | Target |
|---|---|
| Words query p95 | under 20 ms |
| Auto query, first answer | under 20 ms (meaning merged later) |
| New message searchable | under 1 s |
| Full build | background, app usable meanwhile |
| Gold set (tools/search/gold.jsonl, 20 real questions) | report hit@1 and hit@5 for words and for auto |

## Seams between the parts (daemon/src/search/)

| File | Owner | What |
|---|---|---|
| `types.rs` | shared | Role, DocMeta (+ `key()`), Unit, Filter, Hit, SemanticState |
| `fusion.rs` | shared | `rrf(lists)` |
| `semantic.rs` (+ private submodules) | embeddings | `SemanticIndex::open/enqueue/remove_session/search/state/stats` |
| `extract.rs`, `lexical.rs`, `mod.rs`, RPC, CLI, MCP | index core | units from JSONL, Tantivy, orchestration |

Units are produced once by the extractor (chunked there) and given to both indexes, so a unit key
`session/message/chunk` means the same text everywhere. Vectors are stored at 1024 dims (Qwen3
embeddings are Matryoshka-trained, so a shorter prefix renormalized is a valid smaller vector);
the dims actually searched are chosen by the gold-set eval.

## Measured (2026-12-04, owner's Mac, 10 cores, release build, real history)

| What | Result |
|---|---|
| Full build, 3614 files, 645 k units | 20 s, all cores at background QoS, results appear every 20 s while it runs |
| Index on disk (`lex/`) | 413 MB right after the build (before background merges) |
| Daemon RSS | 503 MB peak during the build, 463 MB right after, 35 MB after a restart with a warm index |
| Idle cost | about 0.5 % of a core (a 250 ms stat poll of recent files, a 500 ms directory timestamp check, a full walk every 10 s) |
| Words query (gold set, 20 queries x 6 runs, socket round trip) | p50 10 ms, p95 14.6 ms; first run of each query p95 16.9 ms |
| Gold hit@1 / hit@5, words mode | 6 / 20 and 15 / 20 (auto = same until meaning is on) |
| Line appended to a known transcript to searchable | median 260 ms, max 380 ms; new file 240-560 ms |

Index size by choice (MB, fresh build): trigrams on every role 839; trigrams on user, assistant and
summary only 470 (cap 2 KB) ; no trigrams at all 401. Trigrams of conversation text cost 69 MB,
trigrams of tool output 370 MB, so only conversation roles get them. Tool result cap per side:
0 -> 253 MB, 1 KB -> 396, 2 KB -> 470, 4 KB -> 523; 1 KB each side is chosen (errors and paths sit
at the head or the tail). The gold set is flat for the words-query knobs (stop-word share 0.02-0.3,
required share of terms 0.3-0.6); 0.8 loses hit@5.

## Wrong keyboard layout (2026-12-04)

"ghbdtn" finds "привет", "дфнщге" finds "layout", like a web search engine. Each
whitespace-separated piece of the query is retyped on the other layout through the physical key
map (US QWERTY and Russian JCUKEN share key positions; `search/layout.rs`), and the index itself
decides: the retyped piece wins only when its rarest word occurs in at least 4 times more units
than the piece as typed (+1 smoothing). No word lists: "API", "tantivy" and ids stay, a phrase
typed half in the wrong layout is fixed piece by piece, trailing punctuation is tried both ways
("ghbdtn," is "привет," not "приветб"). Cost: a few document-frequency lookups, microseconds.
The answer carries `corrected_query`; the app shows "Showing results for ..." with a button to
search as typed (`exact: true`), the CLI says so and takes `--exact`.

Checked on the real index: ghbdtn -> привет, cthdth -> сервер, lbrnjdrf -> диктовка,
"ntvf rjnjhfz" -> "тема которая", дфнщге -> layout, "ыскщдд ифк" -> "scroll bar"; "API tantivy"
and "приветб" unchanged.

## Vectors are derived from the index (2026-12-04)

The embedding queue lives in memory. On the first real run the test daemon was restarted while
59 k units were queued, and they were never embedded: the words index was complete, so nothing
fed them again. The index stores every unit's text, so at startup the daemon walks all
embeddable units of the index (0.6-1.1 s for 70 k units) and queues those the vector store
lacks with the same text hash. A restart, crash, store format change or dropped request now
heals by itself.

## Embedding provider stalls (2026-12-04)

Measured with 4 parallel 32-input batches per provider (PrimeIntellect, Nebius, DeepInfra,
SiliconFlow): a request either answers in 3-5 s or stalls for about 60 s, on every provider;
Nebius also answered 429. Pinning a provider does not help. So a request without an answer after
10 s (a batch) or 1.5 s (a query) gets a duplicate and the first success wins; a duplicate costs
only on a stall. With that and 8 batches in flight the full history embeds at about 63 units/s
(was 37/s), about 20 min for 65 k units; transient failures turn the state `unavailable` only
after 6 in a row (all in-flight requests failing), not after 3 stalls.

## Fusion weights (2026-12-04)

Two gold sets pull opposite ways, so one fixed weight cannot serve both:
`tools/search/gold.jsonl` (20 questions in other words than the session used) and an exact set
built by `tools/search/make_exact_gold.py` (40 rare identifiers, paths and hosts the owner typed,
with the sessions that contain them; written to /private/tmp, never committed, since it is the
owner's raw text). Measured on the full history (645 k units, 65 k vectors), hit@1 / hit@5:

| Mode | Paraphrase (20) | Exact (40) | Exact, held out (40, seed 23) |
|---|---|---|---|
| words only | 0.25-0.30 / 0.65-0.70 | 0.60-0.62 / 0.80-0.82 | 0.55 / 0.85 |
| meaning only | 0.70-0.75 / 0.90 | 0.20 / 0.38 | 0.30 / 0.50 |
| equal RRF weights | 0.45 / 0.80 | 0.42 / 0.75 | - |
| fixed meaning x3-5, trigram x0.25 | 0.55-0.65 / 0.85-0.90 | 0.25-0.30 / 0.38-0.42 | - |
| **weights slide with query shape** | **0.70 / 0.90** | **0.62 / 0.78** | **0.55 / 0.88** |

The shape is the number of whitespace-separated pieces: one or two pieces ("salev_daily_v1",
"TigerBeetle") are looked up as typed (meaning x0.25, trigram x1), five and more describe a topic
(meaning x10, trigram x0); linear in between. It matches the best single signal on each set and
holds on the held-out set. Knobs stay overridable per request (`tune`) for `eval.py --tune`.

Vectors are searched at the stored 1024 dims: 768 would save 25 % of 78 MB and 1.6 ms per query
but keeps only 92 % of the same top 10, so it is not worth it.

Measured on the owner's Mac with the release daemon: lexical build 13 s for 3614 files; index
406 MB words + 98 MB vectors on disk; daemon footprint 133 MB; auto query p50 15-26 ms, p95
18-21 ms once the query vector is cached (the first time a new query waits on the embedding
service, 0.4-2 s, while the words answer is already on screen).

## Meaning on request (2026-12-04)

The owner's call: search matches words by default and meaning is added only when asked for.
`search` without `mode` is `words`; `auto` adds meaning. The daemon keeps the word and trigram
lists of the last 64 queries for 5 minutes (dropped at every index commit), so turning meaning
on for the same query reuses them and only adds the meaning list (`words_cached: true` in the
answer); the query vector is cached too, so the second time costs about 7 ms. App: a "Meaning"
chip (Cmd+E) in Messages, off at open; on, the word results stay on screen and the merged list
replaces them when it arrives; off, the word answer comes back at once from memory; an empty
answer offers "Search by meaning". CLI `--meaning`, MCP `meaning: true`. Vectors of new messages
are still computed in the background, so meaning is ready the moment it is asked for.

## Query syntax (2026-12-04)

The owner asked for quotes to search literally, as search engines do, with unquoted words still
matching parts. Studied how Google, GitHub code search and Slack read a query; what they share,
and what this search now reads (`daemon/src/search/syntax.rs`):

| Written | Means |
|---|---|
| `"мне плохо"` (also `«…»`, `“…”`) | these words in this order, whole words, case and `ё` aside |
| `-word`, `-"phrase"` | leave out units that hold it (`-word` by its stem, like the word search) |
| `project:NAME` / `in:` | project by folder name, path or a part of the name |
| `title:TEXT` / `intitle:` | sessions whose title holds the text |
| `session:ID` | session id or prefix |
| `from:me\|claude\|tools\|summary` / `role:` / `by:` | who wrote it |
| `after:` / `since:`, `before:` / `until:`, `on:` / `date:` | `YYYY-MM-DD`, `YYYY-MM` or `7d` / `2w` / `3m` / `1y` |
| `is:archived`, `is:subagent` | include what is hidden by default |

An unknown key or an unreadable value stays free text, so a URL or `a:b` in code is never
swallowed. Operators narrow the chips and flags (a chip set and an operator give what both allow;
dates take the tighter bound). Layout correction runs on the free text only.

How a phrase is found without word positions in the index (positions would grow the words field
by about half): the phrase words become required terms of the word query (common words included),
`-word` becomes an excluded term, the candidate list goes deeper (`limit*20`, at least 400) and
every candidate is checked on its stored text, folded the way snippets fold the query, for each
phrase as whole words and for no excluded word or phrase. The snippet centres on the phrase. On
the real index `"мне плохо"` answers in 17-45 ms and returns only messages with that exact phrase,
while `мне плохо` without quotes still finds `плохой` and the like. Meaning, when on, embeds the
free text and the phrases together, and its hits pass the same text check.

App: Cmd+K "All" now searches messages too (top 5 under "Messages", "Show all messages" opens the
Messages tab), Actions are filtered by the query, Enter opens the first row, and the footer counts
sessions in the index rather than the loaded list. The "?" in Messages lists the syntax.

## After a compaction (2026-12-04)

Source: Hatchery, "The bitter lesson for agent memory" (2 Dec 2026). Letting an agent search
and SQL-query its own raw event log beat or matched specialised memory systems (Mem0,
Supermemory, Mastra, wiki "dreaming") on five benchmarks, and the gain grows with the model;
dreaming helped Sonnet and Haiku but added nothing on Opus 5.5 (one 40-episode suite, so a strong
signal rather than a law). Their reading: every compression made before the question is known
guesses what will matter and loses it; search over the log defers compression to query time.

What it means here. Compaction stays: it lives in the CLI and keeps the working window small.
What was missing is the way back: after a compaction the agent gets the summary and the path of
a raw JSONL file of several megabytes, so it greps blindly or guesses. The log is already indexed
(new lines in 0.3 s) and `clust-search` filters by session, so one SessionStart hook with the
`compact` matcher, installed by `app/install-app.sh` into `~/.claude/settings.json`, now tells
every Claude Code session (Clust, Claude.app, the CLI) its own session id and how to look things
up: `clust-search "words" --session ID`, `clust-search --read ID --at MESSAGE`, and SQL for
structured questions. A hook and not a CLAUDE.md rule, because it is needed at one moment and
costs nothing the rest of the time; not a skill, because a skill has to be remembered and loaded.
Rejected: wiki or knowledge-graph memory over the history (no gain on our model, and a second
lossy compression).

## Event table and SQL (2026-12-04)

Word and meaning search answer "where was X said". Structure ("which sessions edited this file",
"which commands failed yesterday", "tokens per project") needs SQL over the log, the second half
of the article's setup. `daemon/src/search/events.rs` keeps every message part in a DuckDB file
(`index/events/events.duckdb`): one row per user or assistant text, compaction summary,
tool_use (input kept as JSON, long strings cut at 1000 chars) and tool_result (head and tail,
`is_error`), with model, usage, cwd and git branch; views `tool_calls` (use joined to its result),
`api_calls` (usage once per API message) and `sessions` (titles, projects). Nothing is lifted out
of tool inputs by name: `input->>'file_path'` reaches any field, so new tools need no code.

Kept light, as the owner asked: two DuckDB threads, a 128 MB memory cap, external file access
off; the table follows the same files as the word index with its own offsets, fills after the
word index on two background threads, and the hot path parses only appended lines. Queries run
on a second connection inside a transaction that is always rolled back, stopped after 20 s.
DuckDB's own parser checks the text first (`json_serialize_sql` accepts exactly one SELECT and
refuses anything else): the spot test found that a wrapper alone let `SELECT 1); ...; SELECT (1`
run extra statements inside the transaction, and a `COMMIT` among them would have closed it.
The ICU extension is bundled so `ts` is a real TIMESTAMPTZ and `now() - INTERVAL 1 DAY`, the
query an agent writes first, works; without it DuckDB refuses that arithmetic. `sessions` is a
view over the events (every session, with first and last time and size) joined to the titles and
project names the app knows, so a join never drops a session that has no title.

Access: CLI `clust-search --sql "SELECT ..."`, `--schema`; MCP tool `query_history` (schema in
its description, so the first query needs no lookup); RPC `history_sql` and `history_schema`.
DuckDB over SQLite: the owner's choice, and the queries are scans and aggregates over a million
rows, which is DuckDB's shape.

Measured 2026-12-04 on the real history (3614 files, 648,954 rows, release build):

| What | Number |
|---|---|
| Full fill, two background threads | 31 s, once (then only appended lines) |
| Memory during the fill, peak | 276 MB (582 MB before writes went in 4096-row transactions) |
| Daemon footprint, same binary, table off / on | 149 / 175 MB idle after a restart, 181 MB right after a fill |
| Idle CPU | about 2 % (the existing 250 ms poll) |
| Table on disk | about 585 MB |
| Binary | 9 MB -> 58 MB (DuckDB; ICU adds 1.6 MB) |
| Tokens per project, 7 days | 28 ms |
| Failed shell commands, last day | 126 ms |
| Sessions that touched a file (LIKE over all inputs) | 69-555 ms |
| Same through the MCP tool | 12 ms for a sessions aggregate |

After a compaction, spot check on this very session: the provider benchmark numbers that the
summary dropped were found with one `clust-search "SiliconFlow DeepInfra" --session ...` in 18 ms,
and `--read SESSION --at MESSAGE` showed the turns around it. `CLAUDED_EVENTS=0` turns the table
off.

## Agents: Codex and Qwen Code next to Claude Code (2026-12-05)

Why: the owner codes with Claude Code, Codex and Qwen Code (the uncensored Qwen4 on the Mac Studio),
and an agent of one kind could not find what another did. Measured on the owner's Mac: Codex keeps
8.5 GB in `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl` (84 logs, automation threads reach 100+ MB)
plus 235 archived logs as `~/.codex/archived_sessions/*.jsonl.zst`; Qwen Code (terminal and Desktop
alike) keeps `~/.qwen/projects/<project>/chats/<session>.jsonl`. opencode and Cursor hold almost
nothing here and are left out until they are used.

How: `search/sources.rs` walks the other agents' folders and turns each line of their logs into
records of the Claude transcript shape (zero or more per line), decided by record structure only.
The word index, the event table, meaning search and `read_session` read those records with no
agent-specific code. Rejected: a second index per agent (three copies of every ranking, filter and
fusion rule, and results that cannot be ranked together), and parsing other formats inside
`extract.rs` and `events.rs` separately (two places to keep in step for every new agent).

- What counts as typed text: Codex's `response_item` user messages also carry injected AGENTS.md,
  environment and plugin text, so typed text comes from the UI event of a user message
  (`event_msg` `item_completed` UserMessage, `user_message` in older logs); one message recorded as
  both events is emitted once. Qwen: `user` records whose `provenance` is not `system` and that
  have no `subtype` (task notifications are harness records).
- Replies, tools, summaries: Codex assistant `response_item` messages, `*_call` / `*_call_output`
  pairs by `call_id` (an older JSON output with `metadata.exit_code` != 0 is an error), `compacted.message`;
  Qwen assistant parts without `thought`, `functionCall`, `functionResponse` (error when the call's
  status is `error` or the response has `error`), the first entry of `chat_compression`.
  Reasoning is never indexed, like Claude's thinking.
- Codex failures: outputs are plain text; the failure is recorded only in the UI's finished item
  (`item_completed` with `status: failed`, `success: false` or `exit_code` != 0, its `id` = the
  call id), so a failed item marks its call's output `is_error`. A `CommandExecution` item whose id
  is no model call is a command run inside Codex's code mode (`exec` runs JS that runs shell
  commands): it becomes an `exec_command` call of its own with its output, so "which commands ran
  or failed" covers it. Measured on the last 30 logs: 9844 command items, 755 failed.
- Codex threads: a long thread is several logs `rollout-<time>-<thread>_<window>.jsonl`, and a
  finished log is replaced by its `.zst`; the session id is the thread uuid (2980 logs, 2965
  threads here), and a log leaving never drops the thread's vectors.
- Tokens: a new event kind `usage` per model response (Codex `token_usage_record`, older logs'
  `token_count` deduplicated by the running total; Qwen `usageMetadata`). Input is stored without
  cached tokens, as Claude's is; `api_calls` reads it.
- Sessions and projects: Codex's session id is the uuid at the end of the log name, its folder and
  subagent flag come from the first line (`session_meta`, read once per file and inode); a project
  id is the folder encoded the Claude Code way (non-alphanumerics become `-`), so `project:NAME`
  finds one folder's sessions of every agent. Titles are the first typed message; Codex's archived
  logs count as archived.
- Compressed archives are read whole (they never grow); their offsets count decompressed bytes.

Scope: `agent` on every unit (`DocMeta.agent`, serde default `claude`, so stored vectors keep
working), a Tantivy fast field, a column of every SQL table and view, `Filter.agents`,
`agent:claude|codex|qwen` in a query, `--agent` in the CLI, `agent` in `search_history`. Default is
every agent; each hit names its agent.

Upgrade: the word index format went 1 -> 2 and the event table 2 -> 3. A layout change now drops
only the word index and its offsets: vectors are keyed by unit and text, so nothing already embedded
is sent again, and the event table rebuilds itself by its own version.

Answers for small models (the same tools serve Qwen4 in Qwen Code): every `read_session` and
`query_history` answer stops at 16 000 chars (about 4k tokens) and says what was left out and how to
continue (`around_message_id` of the next message; aggregate, `left(text, N)`, LIMIT). Cells are cut
at 600 chars, `read_session` shows 20 messages by default. Before, one `query_history` call could
return 100 rows of 4000-char cells (400 k chars).
