# 15. Snapshot of the whole Claude.app

## Problem

The owner wants to say "check" and see, cheaply, what changed in Claude.app since the last review: which
changes touch things Clust already copied, and which new things are candidates to add. A raw diff of two
bundles cannot answer that: Claude.app 18.21953.0 is 7150 minified JS chunks (141 MB, 384k top-level
statements), and every build renames the chunk files, every minified function and every local.

## Decision

`tools/re/snapshot.py` keeps a **snapshot** in `design/snapshot/` that is a pure record of the original app, and
compares the installed app with it by **anchors that survive a build**. The snapshot never contains our code and
our code never changes it; the join with our side happens only when the report is made.

| Side | Where | Written by |
|---|---|---|
| Original (what Claude.app is) | `design/snapshot/` | `snapshot.py build` / `adopt`, never by hand |
| Ours (what Clust cites or implements) | `design/re/ported.json`, `design/re/ported.overrides.json`, the Swift sources | `snapshot.py ported`, hand-kept overrides |

`git diff design/snapshot` is what the original changed; `git diff design/re app` is what we changed.

### The cycle

1. `tools/re/check.sh` (the one word). It unpacks the installed Claude.app if the version is new (`update.sh
   --unpack-only`), builds its snapshot (cached per version in `~/.claude-native/re/<version>/snapshot-cache/`),
   diffs it with the committed one and writes `docs/re/snapshot/<old>-to-<new>.md`. The LaunchAgent run of
   `drift_check.py` includes the verdict line and the report path.
2. Decide what to port from the report: "changed things Clust ported" first, then "new features not in Clust".
3. Port. In the Swift comments cite **stable anchors**: the i18n message id (`XoJ1IA+O+8`), the Tailwind class
   string, `data-testid` values, SVG path data, snake_case ids, bridge names. Chunk ids and minified names
   (`c1c1ec7b9`, `MKe`) are also understood, but they are valid for one build only.
4. `tools/re/snapshot.py ported` rebuilds `design/re/ported.json` from the Swift sources.
5. `tools/re/snapshot.py adopt` replaces the committed snapshot with the new version (and reruns `ported`). It never
   commits: review `git diff --stat design/snapshot`, then commit. The next check starts from there.

### What the snapshot holds

All files are sorted, one JSON value per line, so git history is the incremental record (about 14 MB raw, 4.9 MB
compressed for 18.21953.0; a version with a few edits changes a few lines).

| File | Content |
|---|---|
| `meta.json` | Claude.app version, counts, build stamp |
| `features.jsonl` | one line per unit: anchor ids, body hashes, copies (the fingerprint is derived from the anchor ids) |
| `anchors-<kind>.jsonl` | the text behind an anchor id: `i18n` (id and message), `class`, `text`, `svg`, `attr`, `id`, `ipc`, `cssvar` |
| `css-vars.jsonl`, `css-rules.jsonl` | custom properties with values, rule bodies as hashes |
| `files.jsonl` | assets and resources by content hash, build hash stripped from names |
| `main-i18n.jsonl`, `main.jsonl` | the main process: its en-US messages, bridge channel names (uuid stripped), visible text |

Not in the snapshot, because it is build specific: chunk file names, minified names, the normalized bodies. They
live per version in the cache (sqlite, bodies zlib compressed) and only expand what changed. The cache of the old
version is read from its folder (`update.sh` keeps one per version); if it is gone, the report still lists the
anchor changes and says the old body is not on disk.

### How a unit is identified (the core)

A **unit** is a top-level statement, or the oversized children of one (weight above 9000: one per AST node plus
string length, so it does not move with the length of minified names). Its **fingerprint** is the sorted set of
the anchors inside it. Units with no anchor (204k of about 260k) are logic-only plumbing and are only counted.

Its **body** is normalized and hashed (`tools/re/js/extract.mjs`, acorn): bindings declared inside the unit become
`a1, a2, ...` by first appearance, outside bindings `g1, g2, ...`, real globals and property names stay, scopes are
resolved properly (params, `var` hoisting, `let`/`const`, catch, class and function-expression names, shorthand
properties), `!0`/`!1`/`void 0` become `true`/`false`/`undefined`, and the React-compiler memo cache (`let $=H(14)`,
`$[3]`, `X($,3,v)`) loses its slot count and indexes, because one added slot renumbers a whole component.

The diff reads the two snapshots by fingerprint:

- same fingerprint, different body hashes: a real change of the code; a small normalized diff is shown;
- fingerprint gone and another appeared with at least half of the anchors (Jaccard 0.5), or, for units with few
  anchors, similar anchor text: the same unit with edited anchors (an i18n message edit changes its id);
- the rest is new or removed.

An anchor found in more than 12 units (`Cancel`, `flex`) does not mark a unit as ported; it is only reported if it
vanishes from the app altogether.

### Provenance: which anchors Clust ported

`snapshot.py ported` scans `app/Sources` (read only) for: i18n ids, snake_case ids, bridge names, `data-`/`aria-`/
`role` values, CSS variables (any token that is an anchor of the snapshot); quoted class strings (exact, or
a subset of an anchor's tokens); SVG path data; Swift string literals equal to an i18n message or product text
(not in comments); chunk ids and backticked minified names in comments, resolved through the per-version cache
(`MKe` in `c1c1ec7b9` to its unit; an imported name such as `cf` follows the import to the chunk that exports it).
`design/re/ported.overrides.json` adds anchors by hand. Citations by chunk or name resolve against the snapshot's
own version; after `adopt` they are carried over from the previous map for as long as the Swift text still cites
them, and `unresolved` lists those that never resolved (a chunk with hundreds of units and no resolvable name).

## Measurements (18.21953.0, this Mac, 10 cores)

| What | Result |
|---|---|
| Extraction of all 7150 chunks (parse and normalize, 8 workers) | 8 s (55 s cpu); parse alone is 7 s single thread |
| Whole `build` | 11 s |
| `check` with a new version | about 12 s (build 11 s, diff 1 s); unchanged version 0.7 s |
| Snapshot | 45 975 units, 150 059 anchors, 14 MB raw, 4.9 MB gzip |
| Two builds | byte-identical |
| Mapped from Swift | 469 anchors and 153 units, from 570 citations in 57 files |

**Rename invariance** (`snapshot.py selftest`). Only one version is on disk, so a second build cannot be compared.
Instead every binding of every chunk (locals, module-level names, import and export local sides) is renamed with a
seeded random map, the renamed source is written out, parsed and extracted again from scratch, and the unit areas
of the snapshot are compared byte for byte. Seeds 1, 2 and 3: identical. The first attempt failed and found a real
defect: units were split by character count, and longer names pushed some over the limit (327 of 45 965 units
differed); the split now uses the name-independent weight. Duplicated vendor code is not a usable second control:
the 3 738 fingerprints that occur more than once inside the build are mostly different components that share
strings, not one component minified twice.

**Simulated change** (a clone of the version folder with four edits). Edited label "New" -> "Unread" in the line
component, an edited wave path of the `cf` SVG, a new chunk with one new message, a deleted chunk with one message.
The report listed the label unit and the SVG under "Changed things Clust ported" with
`app/Sources/ClaudeNative/UnreadLine.swift:87` and `:10`, the new message under new features, the deleted message
under removed. A fifth edit (`maskRepeat`) shows as "body changed" with a one-line diff. `adopt` then changed 6 lines
of `design/snapshot`.

## Alternatives rejected

- Diff of beautified bundles: names still differ, so the diff is the whole app.
- Token shingles / fuzzy hashes: cannot tell a rename from a change, and are slower than a scope-aware parse.
- Keying by chunk file name: it is a content hash of the file, so it changes on any edit.
- Committing the normalized bodies: 78 MB, git cannot diff them well, and they can be regenerated from the version
  folder that `update.sh` keeps.
- One JSON file: no useful line diffs in git.

## Left out on purpose

- Logic that carries no anchor at all, and a swapped call to another helper with the same shape (helpers are `g1..gN`).
- The Electron main process logic: only bytecode ships; its i18n, bridge channel names and visible text are recorded.
- Locales other than en-US, and the contents of fonts, images and wasm (only their content hash).
- A fuzzy match between a changed i18n message and the Swift literal that copied the old text: the old id or text
  vanishes and is reported under "Anchors that Clust cites and that no longer exist".
- Moving the Swift citations to stable anchors: the existing comments cite chunk ids and minified names, which work
  for this build and are carried over by `ported`.
