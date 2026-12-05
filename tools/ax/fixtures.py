#!/usr/bin/env python3
"""Realistic Claude Code sessions for tests, so nobody sends a billed prompt to get something to look at.

    fixtures.py <kind>|all     write the session, print "<kind> <session id> <jsonl path> <cwd>"
    fixtures.py list           the kinds
    (through the harness: tools/ax/t.sh fixture <kind>|all, then t.sh session <id>)

Why (2026-12-03): every agent made its own transcript by hand or typed into a live session; the
shapes drifted from what Claude Code writes and nobody could compare two runs. One generator,
deterministic ids (uuid5 of the kind: re-running overwrites, never piles up), fixed timestamps.

Shapes: copied from real Claude Code 2.1.x transcripts (record envelope, tool_use / tool_result
pairs with `toolUseResult`, `system` notices such as compact_boundary and api_error, the
`[Request interrupted by user]` turn, thinking blocks with a signature, `last-prompt`) and
checked against what daemon/src/indexer.rs parses (parse_jsonl_record, parse_system_record,
probe_session_file). Text is invented; no real transcript content is copied.

Sessions live in ~/.claude/projects/<cwd with "/" -> "-">/<id>.jsonl with cwd under
/private/tmp/clust-fx/<kind>, which is a /tmp folder, so the test daemon's sandbox lets tests
type into them.
"""
import json
import os
import sys
import uuid
from datetime import datetime, timedelta, timezone

NS = uuid.UUID("c1a5f0de-7e57-4a11-9e00-0000000c1057")
FX_ROOT = "/private/tmp/clust-fx"
PROJECTS = os.path.expanduser("~/.claude/projects")
VERSION = "2.1.330"
MODEL = "claude-sonnet-5-5"
T0 = datetime(2026, 12, 1, 9, 0, 0, tzinfo=timezone.utc)


class Session:
    """Builds the records of one transcript; every record chains to the previous through parentUuid."""

    def __init__(self, kind, title=None):
        self.kind = kind
        self.cwd = f"{FX_ROOT}/{kind}"
        self.sid = str(uuid.uuid5(NS, kind))
        self.recs = []
        self.parent = None
        self.n = 0
        self.t = T0
        self.title = title

    def _uuid(self):
        self.n += 1
        return str(uuid.uuid5(NS, f"{self.kind}/{self.n}"))

    def _ts(self, secs=3):
        self.t += timedelta(seconds=secs)
        return self.t.strftime("%Y-%m-%dT%H:%M:%S.") + f"{self.n % 1000:03d}Z"

    def _env(self, **extra):
        u = self._uuid()
        rec = {"parentUuid": self.parent, "isSidechain": False, **extra, "uuid": u, "timestamp": self._ts(),
               "userType": "external", "entrypoint": "sdk-py", "cwd": self.cwd, "sessionId": self.sid,
               "version": VERSION, "gitBranch": "main"}
        return u, rec

    def _add(self, rec, uid, chain=True):
        self.recs.append(rec)
        if chain:
            self.parent = uid
        return uid

    def user(self, text):
        u, r = self._env(promptId=str(uuid.uuid5(NS, f"p{self.n}")), type="user",
                         message={"role": "user", "content": text})
        r["permissionMode"] = "default"
        return self._add(r, u)

    def assistant(self, blocks, msg_id=None, stop="end_turn", parent_tool=None, out_tokens=120, ctx=20000):
        mid = msg_id or "msg_01" + uuid.uuid5(NS, f"m{self.n}").hex[:22]
        usage = {"input_tokens": 3, "cache_creation_input_tokens": 400, "cache_read_input_tokens": ctx,
                 "output_tokens": out_tokens, "service_tier": "standard"}
        extra = {"requestId": "req_01" + uuid.uuid5(NS, f"r{self.n}").hex[:22]}
        if parent_tool:
            extra["parent_tool_use_id"] = parent_tool
        u, r = self._env(type="assistant", **extra,
                         message={"model": MODEL, "id": mid, "type": "message", "role": "assistant",
                                  "content": blocks, "stop_reason": stop, "stop_sequence": None, "usage": usage})
        return self._add(r, u)

    def text(self, t, **kw):
        return self.assistant([{"type": "text", "text": t}], **kw)

    def tool_use(self, name, inp, **kw):
        tid = "toolu_01" + uuid.uuid5(NS, f"t{self.n}").hex[:22]
        self.assistant([{"type": "tool_use", "id": tid, "name": name, "input": inp, "caller": {"type": "direct"}}],
                       stop="tool_use", **kw)
        return tid

    def tool_result(self, tid, content, result=None, is_error=False, parent_tool=None):
        extra = {"parent_tool_use_id": parent_tool} if parent_tool else {}
        block = {"tool_use_id": tid, "type": "tool_result", "content": content}
        if is_error:
            block["is_error"] = True
        rec_extra = {}
        if result is not None:
            rec_extra["toolUseResult"] = result
        u, r = self._env(promptId=str(uuid.uuid5(NS, f"p{self.n}")), type="user",
                         message={"role": "user", "content": [block]}, sourceToolAssistantUUID=self.parent,
                         **rec_extra, **extra)
        return self._add(r, u)

    def call(self, name, inp, content, result=None, is_error=False, parent_tool=None):
        tid = self.tool_use(name, inp, parent_tool=parent_tool)
        self.tool_result(tid, content, result, is_error, parent_tool=parent_tool)
        return tid

    def system(self, subtype, level="info", chain=True, **fields):
        u, r = self._env(type="system", subtype=subtype, level=level, **fields)
        r["slug"] = self.kind
        return self._add(r, u, chain)

    def raw(self, rec):
        self.recs.append({**rec, "sessionId": self.sid})

    def write(self):
        os.makedirs(self.cwd, exist_ok=True)
        d = os.path.join(PROJECTS, self.cwd.replace("/", "-"))
        os.makedirs(d, exist_ok=True)
        path = os.path.join(d, self.sid + ".jsonl")
        out = []
        if self.title:
            out.append({"type": "custom-title", "customTitle": self.title, "sessionId": self.sid})
        out += self.recs
        last = next((r for r in reversed(self.recs) if r.get("type") == "user"
                     and isinstance(r["message"]["content"], str)), None)
        if last:
            out.append({"type": "last-prompt", "lastPrompt": last["message"]["content"][:200],
                        "leafUuid": self.parent, "sessionId": self.sid})
        with open(path, "w") as f:
            for r in out:
                f.write(json.dumps(r, ensure_ascii=False, separators=(",", ":")) + "\n")
        return path


# ---------------------------------------------------------------- kinds

def chat():
    s = Session("chat", "Notes app: sorting and a tiny parser")
    s.user("How do I sort a list of notes by their last edit time in Python, newest first?")
    s.text("Use `sorted` with a key and `reverse=True`:\n\n```python\nfrom dataclasses import dataclass\nfrom datetime import datetime\n\n"
           "@dataclass\nclass Note:\n    title: str\n    edited: datetime\n\n"
           "def newest_first(notes: list[Note]) -> list[Note]:\n    return sorted(notes, key=lambda n: n.edited, reverse=True)\n```\n\n"
           "A few things worth knowing:\n\n1. `sorted` returns a new list; `list.sort()` sorts in place.\n"
           "2. The sort is **stable**, so notes with equal timestamps keep their order.\n"
           "3. For a large list that you query often, keep it in a heap or a database index instead.\n")
    s.user("And a table of the options, with a quote on why stability matters?")
    s.text("| Option | In place | Stable | Notes |\n|---|---|---|---|\n| `sorted(xs, key=f)` | no | yes | new list |\n"
           "| `xs.sort(key=f)` | yes | yes | returns `None` |\n| `heapq.nlargest(k, xs, key=f)` | no | n/a | top k only |\n\n"
           "> Stable sorting lets you sort by one key and then another, and the first order survives.\n\n"
           "Inline code like `reverse=True`, a [link](https://docs.python.org/3/howto/sorting.html) and a list:\n\n"
           "- first item\n- second item with `code`\n  - a nested item\n\n## A heading\n\nAnd a final paragraph so the feed has some length to scroll.")
    s.user("One more, and this one is long on purpose so the bubble reaches its maximum width and wraps: " + " ".join(
        ["please walk through the sorting options again, compare their memory use and their worst-case time,"] * 4))
    s.text("Short version: `sorted` and `list.sort` are both O(n log n) in time; `sorted` costs O(n) extra memory, `list.sort` O(1) extra.")
    return s


def tools():
    s = Session("tools", "Fix the greeting in server.py")
    s.user("The greeting in server.py says Hello World, make it greet by name. Look around first.")
    s.text("I'll start by finding where the greeting is built.")
    s.call("Grep", {"pattern": "Hello World", "path": ".", "output_mode": "content", "-n": True},
           "server.py:12:    return \"Hello World\"\nREADME.md:4:Prints Hello World on /",
           {"mode": "content", "numFiles": 2, "filenames": ["server.py", "README.md"], "content": "server.py:12:    return \"Hello World\"\nREADME.md:4:Prints Hello World on /", "numLines": 2})
    body = "".join(f"{i:>6}\t{l}\n" for i, l in enumerate(
        ["import http.server", "", "", "class Handler(http.server.BaseHTTPRequestHandler):", "    def do_GET(self):",
         "        name = self.path.strip('/') or None", "        self.send_response(200)", "        self.end_headers()",
         "        self.wfile.write(greeting(name).encode())", "", "", "def greeting(name):", "    return \"Hello World\"", ""], 1))
    s.call("Read", {"file_path": f"{s.cwd}/server.py"}, body,
           {"type": "text", "file": {"filePath": f"{s.cwd}/server.py", "content": body, "numLines": 14, "startLine": 1, "totalLines": 14}})
    s.call("Edit", {"file_path": f"{s.cwd}/server.py", "old_string": "def greeting(name):\n    return \"Hello World\"",
                    "new_string": "def greeting(name):\n    return f\"Hello {name}\" if name else \"Hello World\"", "replace_all": False},
           f"The file {s.cwd}/server.py has been updated successfully.",
           {"filePath": f"{s.cwd}/server.py", "oldString": "def greeting(name):\n    return \"Hello World\"",
            "newString": "def greeting(name):\n    return f\"Hello {name}\" if name else \"Hello World\"",
            "originalFile": "", "structuredPatch": [{"oldStart": 11, "oldLines": 3, "newStart": 11, "newLines": 3,
                                                       "lines": [" ", " def greeting(name):", "-    return \"Hello World\"", "+    return f\"Hello {name}\" if name else \"Hello World\""]}],
            "userModified": False, "replaceAll": False})
    s.call("Bash", {"command": "python3 -m pytest -q", "description": "Run the tests"},
           "..\n2 passed in 0.03s",
           {"stdout": "..\n2 passed in 0.03s", "stderr": "", "interrupted": False, "isImage": False, "noOutputExpected": False})
    s.call("Write", {"file_path": f"{s.cwd}/test_server.py", "content": "from server import greeting\n\n\ndef test_name():\n    assert greeting('Ada') == 'Hello Ada'\n"},
           f"File created successfully at: {s.cwd}/test_server.py",
           {"type": "create", "filePath": f"{s.cwd}/test_server.py", "content": "x", "structuredPatch": [], "originalFile": None, "userModified": False})
    s.text("Done. `greeting` now returns `Hello <name>` when the path has a name and keeps `Hello World` otherwise. The tests pass (2 passed).")
    return s


def todos():
    s = Session("todos", "Plan the release")
    s.user("Plan and do the release: bump version, changelog, tag.")
    def todo(items, old):
        s.call("TodoWrite", {"todos": items}, "Todos have been modified successfully. Ensure that you continue to use the todo list to track your progress.",
               {"oldTodos": old, "newTodos": items})
        return items
    mk = lambda *st: [{"content": c, "status": x, "activeForm": a} for (c, a), x in zip(
        [("Bump the version", "Bumping the version"), ("Write the changelog", "Writing the changelog"), ("Tag the release", "Tagging the release")], st)]
    a = todo(mk("in_progress", "pending", "pending"), [])
    s.text("Starting with the version bump.")
    b = todo(mk("completed", "in_progress", "pending"), a)
    s.text("Version bumped to 1.4.0. Now the changelog.")
    c = todo(mk("completed", "completed", "in_progress"), b)
    todo(mk("completed", "completed", "completed"), c)
    s.text("All three steps are done.")
    return s


def subagent():
    s = Session("subagent", "Survey the repo with a subagent")
    s.user("Use a subagent to survey the repo layout and report back.")
    s.text("I'll hand the survey to an Explore subagent.")
    tid = s.tool_use("Task", {"description": "Survey repo layout", "subagent_type": "Explore", "model": "haiku",
                              "prompt": "List the top-level folders of this repo and say what each is for. Read-only."})
    s.call("Bash", {"command": "ls -1", "description": "List files"}, "README.md\nsrc\ntests", parent_tool=tid,
           result={"stdout": "README.md\nsrc\ntests", "stderr": "", "interrupted": False, "isImage": False, "noOutputExpected": False})
    s.call("Read", {"file_path": f"{s.cwd}/README.md"}, "     1\t# Demo\n", parent_tool=tid,
           result={"type": "text", "file": {"filePath": f"{s.cwd}/README.md", "content": "# Demo\n", "numLines": 1, "startLine": 1, "totalLines": 1}})
    s.assistant([{"type": "text", "text": "src is the library, tests holds the pytest files, README.md is the entry doc."}], parent_tool=tid)
    s.tool_result(tid, [{"type": "text", "text": "Three top-level entries: README.md (entry doc), src (library code), tests (pytest files)."}],
                  {"status": "completed", "prompt": "List the top-level folders", "agentId": "a" + uuid.uuid5(NS, "agent").hex[:16],
                   "agentType": "Explore", "content": [{"type": "text", "text": "Three top-level entries."}], "resolvedModel": "claude-haiku-4-5",
                   "totalDurationMs": 8200, "totalTokens": 9100, "totalToolUseCount": 2})
    s.text("The subagent reports three top-level entries: `README.md`, `src` and `tests`.")
    return s


def compact():
    s = Session("compact", "A session that was compacted")
    for i in range(3):
        s.user(f"Question {i + 1} before the compaction: what does module {i + 1} do?")
        s.text(f"Module {i + 1} handles step {i + 1} of the pipeline and has no side effects.")
    prev = s.parent
    s.parent = None
    u = s.system("compact_boundary", content="Conversation compacted", logicalParentUuid=prev,
                 compactMetadata={"trigger": "manual", "preTokens": 98000, "postTokens": 12000, "durationMs": 21000})
    s.parent = u
    summ = ("This session is being continued from a previous conversation that ran out of context. Summary:\n"
            "The user asked three questions about the pipeline modules; each was answered.")
    uu, r = s._env(promptId=str(uuid.uuid5(NS, "cp")), type="user", message={"role": "user", "content": summ},
                   isVisibleInTranscriptOnly=True, isCompactSummary=True)
    s._add(r, uu)
    s.user("Continue: and what about module 4?")
    s.text("Module 4 is the exporter; it writes the result to disk.")
    return s


def away():
    # Idle compaction (Claude Code's idleCompaction): the CLI wrote a summary while the person was
    # away and applied it when they came back; the shape of a real Claude.app session (2.1.325).
    s = Session("away", "Compacted while you were away")
    for i in range(3):
        s.user(f"Step {i + 1} of the migration: what changed?")
        s.text(f"Step {i + 1} moved table {i + 1} to the new schema; the checks pass.")
    # As in the real record: the message the person sent on return comes first, then the boundary.
    s.user("I'm back. What is left?")
    prev = s.parent
    s.parent = None
    u = s.system("compact_boundary", content="Conversation compacted", logicalParentUuid=prev,
                 compactMetadata={"trigger": "auto", "preTokens": 272100, "postTokens": 31372, "durationMs": 13,
                                  "precomputed": True})
    s.parent = u
    summ = ("This session is being continued from a previous conversation that ran out of context. Summary:\n"
            "Three migration steps were done and checked.")
    uu, r = s._env(promptId=str(uuid.uuid5(NS, "aw")), type="user", message={"role": "user", "content": summ},
                   isVisibleInTranscriptOnly=True, isCompactSummary=True)
    s._add(r, uu)
    s.system("informational", level="notice",
             content="Compacted using a summary written while you were away \u00b7\u00a0turn off with \"idleCompaction\": false in settings.json")
    s.text("Only step 4 is left: the indexes.")
    return s


def errors():
    s = Session("errors", "Errors and interruptions")
    s.user("Run the build and tell me what breaks.")
    s.system("api_error", level="error", error={"message": "Connection error.", "formatted": "Unable to connect to API (ECONNRESET)",
                                                 "connection": {"code": "ECONNRESET", "message": "socket hang up", "isSSLError": False},
                                                 "isNetworkDown": False}, retryInMs=600, retryAttempt=1, maxRetries=10, source="repl_main_thread")
    s.system("api_error", level="error", error={"message": "Connection error.", "formatted": "Unable to connect to API (ECONNRESET)",
                                                 "connection": {"code": "ECONNRESET", "message": "socket hang up", "isSSLError": False},
                                                 "isNetworkDown": False}, retryInMs=1200, retryAttempt=2, maxRetries=10, source="repl_main_thread")
    s.call("Bash", {"command": "make build", "description": "Build"}, "make: *** No rule to make target 'build'.  Stop.\nExit code 2",
           {"stdout": "", "stderr": "make: *** No rule to make target 'build'.  Stop.", "interrupted": False, "isImage": False, "noOutputExpected": False},
           is_error=True)
    s.call("Read", {"file_path": f"{s.cwd}/missing.txt"}, "File does not exist. Note: your current working directory is " + s.cwd + ".",
           "Error: File does not exist.", is_error=True)
    s.text("The build fails: there is no `build` target in the Makefile, and `missing.txt` does not exist.")
    s.user("Try the long task")
    s.tool_use("Bash", {"command": "sleep 600", "description": "Long task"})
    u, r = s._env(promptId=str(uuid.uuid5(NS, "int")), type="user",
                  message={"role": "user", "content": [{"type": "tool_result", "tool_use_id": s.recs[-1]["message"]["content"][0]["id"],
                                                        "content": "The user doesn't want to proceed with this tool use. The tool use was rejected.", "is_error": True}]},
                  toolUseResult="User rejected tool use", sourceToolAssistantUUID=s.parent)
    s._add(r, u)
    u, r = s._env(promptId=str(uuid.uuid5(NS, "int2")), type="user",
                  message={"role": "user", "content": [{"type": "text", "text": "[Request interrupted by user for tool use]"}]})
    s._add(r, u)
    return s


def thinking():
    s = Session("thinking", "Thinking blocks")
    s.user("Is 2^61 - 1 prime?")
    s.assistant([{"type": "thinking", "thinking": "The user asks about the Mersenne number M61. 61 is prime, and M61 is a known Mersenne prime (found by Pervushin in 1883).\n"
                                                    "I should answer directly and mention the Lucas-Lehmer test.", "signature": "EqoBCkYIBxgCKkD" + "A" * 60},
                  {"type": "text", "text": "Yes. 2^61 - 1 = 2305843009213693951 is a Mersenne prime (the ninth one, found in 1883). The Lucas-Lehmer test confirms it."}])
    s.user("And 2^67 - 1?")
    s.assistant([{"type": "thinking", "thinking": "M67 = 147573952589676412927 is composite: Cole factored it in 1903 as 193707721 x 761838257287.", "signature": "EqoBCkYIBxgCKkD" + "B" * 60}], msg_id="msg_01thinkonly0000000000a")
    s.assistant([{"type": "text", "text": "No. 2^67 - 1 is composite: it equals 193707721 x 761838257287 (Cole, 1903)."}], msg_id="msg_01thinkonly0000000000a")
    return s


def long():
    s = Session("long", "Long session for paging and memory")
    topics = ["parser", "cache", "scheduler", "exporter", "importer", "router", "logger", "config"]
    i = 0
    while len(s.recs) < 2000:
        t = topics[i % len(topics)]
        i += 1
        s.user(f"Message {i}: please review the {t} module and say what you find.")
        if i % 4 == 0:
            s.call("Read", {"file_path": f"{s.cwd}/{t}.py"}, f"     1\t# {t}\n", {"type": "text", "file": {"filePath": f"{s.cwd}/{t}.py", "content": f"# {t}\n", "numLines": 1, "startLine": 1, "totalLines": 1}})
        s.text(f"The {t} module looks fine. Review number {i}: it is small, has one public function and `{t}_run` is covered by a test.\n\n"
               + "\n".join(f"- point {k} about {t}" for k in range(1, 1 + i % 4)))
    return s


def wrapup():
    # The desktop's wrap_up tool is called before the closing message; Claude.app shows it after that
    # message: a settled line for an older turn, the turn box with replies for the newest one.
    s = Session("wrapup", "Wrap-up question at the end of a turn")
    s.user("Check which of the four tricks from the post apply to us.")
    s.call("mcp__ccd_turn__wrap_up", {"recap": "Checked the four tricks; only the instructions one applies.",
                                      "ask": "Move the rare sections into skills?",
                                      "actions": [{"label": "Yes, move them"}, {"label": "Not now"}]}, "ok")
    s.text("Only the last trick applies: the global instructions are long and load into every session.")
    s.user("Not now. What does the SQL search do?")
    s.call("mcp__ccd_turn__wrap_up", {"recap": "Showed five real SQL questions over the event table, 10-60 ms each.",
                                      "ask": "Install the new build now?",
                                      "actions": [{"label": "Install"}, {"label": "Later"}, {"label": "Show more queries", "message": "Show five more SQL queries"}]}, "ok")
    s.text("Through SQL the search answers how many, where and what happened: tool calls with errors, tokens per project, "
           "failed commands, the sessions that edited a file. Each query takes 10 to 60 ms.")
    return s


def image():
    """A user message with two attached images, wide and tall (the lightbox opens from a thumbnail
    and pages between them)."""
    import base64, struct, zlib
    def png(w, h, blue):
        rows = b"".join(b"\0" + b"".join(bytes((x * 255 // w, y * 255 // h, blue)) for x in range(w)) for y in range(h))
        def chunk(t, d):
            return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
        return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + \
            chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")
    def att(data):
        return {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": base64.b64encode(data).decode()}}
    s = Session("image", "Screenshot attached")
    u, r = s._env(promptId=str(uuid.uuid5(NS, "pimg")), type="user", message={"role": "user", "content": [
        att(png(480, 300, 160)), att(png(300, 480, 40)),
        {"type": "text", "text": "What is wrong with this layout?"}]})
    r["permissionMode"] = "default"
    s._add(r, u)
    # A large screenshot-like file of hairlines (1 px stripes and a grid), read by a tool: the
    # tool row's thumbnail opens it, and any resampling shows as grey mush instead of crisp lines.
    os.makedirs(s.cwd, exist_ok=True)
    W, H = 2400, 1500
    def px(x, y):
        if x < W // 2: return 255 if x % 2 else 0
        return 0 if x % 40 == 0 or y % 40 == 0 else 235
    lines = b"".join(b"\0" + bytes(px(x, y) for x in range(W)) for y in range(H))
    def chunk(t, d):
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
    path = f"{s.cwd}/hairlines.png"
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", W, H, 8, 0, 0, 0, 0)) +
                chunk(b"IDAT", zlib.compress(lines)) + chunk(b"IEND", b""))
    s.call("Read", {"file_path": path}, "[image]")
    s.text("The gradient runs edge to edge with no margin; give the card some padding.")
    return s


def mix():
    """Everything whose height or look can differ between feeds: attached images, a tool-read image,
    mermaid, an inline widget, code, a table and a list, repeated so the feed is several screens."""
    import base64, struct, zlib
    def png(w, h, blue):
        rows = b"".join(b"\0" + b"".join(bytes((x * 255 // w, y * 255 // h, blue)) for x in range(w)) for y in range(h))
        def chunk(t, d):
            return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
        return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + \
            chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")
    def att(data):
        return {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": base64.b64encode(data).decode()}}
    s = Session("mix", "Images, mermaid, widget and code")
    os.makedirs(s.cwd, exist_ok=True)
    big = f"{s.cwd}/shot.png"
    with open(big, "wb") as f:
        f.write(png(900, 520, 90))
    widget = ("<div style='padding:16px;border-radius:12px;background:var(--color-background-secondary,#eee)'>"
              "<h3 style='margin:0 0 8px'>Quarterly load</h3>"
              "<div style='display:flex;gap:8px;align-items:flex-end;height:120px'>"
              + "".join(f"<div style='flex:1;background:#4a7;height:{h}px'></div>" for h in (40, 80, 60, 110, 90))
              + "</div></div>")
    for rnd in range(3):
        u, r = s._env(promptId=str(uuid.uuid5(NS, f"mix{rnd}")), type="user", message={"role": "user", "content": [
            att(png(480, 300, 160)), att(png(300, 480, 40)), {"type": "text", "text": f"Round {rnd + 1}: what does this layout need?"}]})
        r["permissionMode"] = "default"
        s._add(r, u)
        s.call("Read", {"file_path": big}, "[image]")
        s.text(f"Round {rnd + 1} flow of the request:\n\n```mermaid\ngraph TD\n  A[Request] --> B{{Valid?}}\n  B -->|yes| C[Handle]\n  B -->|no| D[Reject]\n```\n\n"
               "Then the handler:\n\n```python\ndef handle(req):\n    if not req.valid:\n        raise ValueError('bad')\n    return req.run()\n```\n\n"
               "| name | cost | note |\n|---|---|---|\n| parse | 3 ms | cached |\n| run | 41 ms | measured |\n\n- first point\n- second point with `inline code`\n")
        s.call("mcp__visualize__show_widget", {"title": f"load_{rnd}", "widget_code": widget}, "ok")
        s.text("The chart above shows the load per quarter; the last one is the peak.")
    return s


def host():
    """What the host MCP tools put in a turn (docs/perf/host-mcp.md): a plan that is moved on with
    advance, an inline widget (show_widget), a picture and a page sent with SendUserFile."""
    import struct, zlib
    s = Session("host", "Mockups in the chat")
    s.user("Draw the flow and send me the mockup")
    os.makedirs(s.cwd, exist_ok=True)
    s.call("mcp__ccd_turn__update_plan", {"items": [{"content": "Sketch the flow", "status": "in_progress"},
                                                    {"content": "Render the mockup", "status": "pending"},
                                                    {"content": "Send it", "status": "pending"}], "scope": "first_task"}, "Plan shown.")
    s.call("mcp__visualize__read_me", {"modules": ["diagram"]}, "(guidance)")
    s.call("mcp__visualize__show_widget", {"title": "signup_flow", "loading_messages": ["Drawing"],
           "widget_code": '<svg viewBox="0 0 600 120" xmlns="http://www.w3.org/2000/svg"><rect x="20" y="30" width="160" height="60" rx="10" fill="var(--color-background-secondary)" stroke="var(--color-border-secondary)"/><text x="100" y="65" text-anchor="middle" fill="var(--color-text-primary)">Sign up</text><rect x="420" y="30" width="160" height="60" rx="10" fill="var(--color-background-secondary)" stroke="var(--color-border-secondary)"/><text x="500" y="65" text-anchor="middle" fill="var(--color-text-primary)">Dashboard</text><line x1="180" y1="60" x2="420" y2="60" stroke="var(--color-text-secondary)"/></svg>'},
           "Added to the conversation.")
    s.call("mcp__ccd_turn__update_plan", {"advance": True}, "Plan shown.")
    W, H = 1200, 760
    rows = b"".join(b"\0" + b"".join(bytes((40 + x * 180 // W, 60 + y * 120 // H, 200)) for x in range(W)) for y in range(H))
    def chunk(t, d):
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
    png = f"{s.cwd}/mockup.png"
    with open(png, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", W, H, 8, 2, 0, 0, 0)) +
                chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))
    page = f"{s.cwd}/mockup.html"
    with open(page, "w") as f:
        f.write("<title>Mockup</title><h1>Mockup</h1>")
    s.call("mcp__ccd_turn__update_plan", {"advance": True}, "Plan shown.")
    s.call("SendUserFile", {"files": [png, page], "caption": "The mockup and its page.", "status": "normal"}, "Sent.")
    s.text("Here is the flow and the mockup.")
    return s


KINDS = {"mix": mix, "chat": chat, "tools": tools, "todos": todos, "subagent": subagent, "compact": compact, "away": away,
         "errors": errors, "thinking": thinking, "long": long, "wrapup": wrapup, "image": image, "host": host}


def make(kind):
    s = KINDS[kind]()
    path = s.write()
    print(kind, s.sid, path, s.cwd)


if __name__ == "__main__":
    arg = sys.argv[1] if len(sys.argv) > 1 else "list"
    if arg == "list":
        print(" ".join(KINDS) + " all")
    elif arg == "all":
        for k in KINDS:
            make(k)
    elif arg in KINDS:
        make(arg)
    else:
        sys.exit(f"unknown kind {arg}; kinds: {' '.join(KINDS)} all")
