#!/usr/bin/env python3
"""Fixture for the history-search UI (app/Sources/ClaudeNative/SearchMock.swift).

    searchfx.py            write three sessions (cwd under /private/tmp/clust-fx/search-*) and the
                           mock's unit list /private/tmp/clust-fx/search-mock.json

Use:   CLAUDE_NATIVE_TEST_SEARCH_FIXTURE=/private/tmp/clust-fx/search-mock.json tools/ax/t.sh start
The mock is active only in a test copy that has this variable (see SearchMock.swift); the owner's
app never has it. Sessions are written with the same generator as `t.sh fixture` (fixtures.py), so
what the mock "finds" is really in the transcripts the test daemon serves: "open at message" and
"load older" run against real data. Text is invented.

  search-notes    recent (hours ago), 14 messages, hits for "sync", "conflict"
  search-parser   9 days old, hits for "parser" and "recovery"; one hit in a subagent unit
  search-long     700 messages: the phrase "scroll anchor" at message 40 (deep: older than the first page
                  of a tail load, so around_uuid matters) and again near the end
"""
import json
import os
import sys
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fixtures as fx  # noqa: E402

OUT = os.path.join(fx.FX_ROOT, "search-mock.json")
UNITS = []


def ts_ms(rec):
    return int(datetime.strptime(rec["timestamp"], "%Y-%m-%dT%H:%M:%S.%fZ").replace(tzinfo=timezone.utc).timestamp() * 1000)


def harvest(s, project, archived=False):
    """Every typed user text and assistant text of the session becomes a mock unit."""
    for r in s.recs:
        msg = r.get("message") or {}
        text = None
        if r["type"] == "user" and isinstance(msg.get("content"), str):
            role, text = "user", msg["content"]
        elif r["type"] == "assistant":
            parts = [b["text"] for b in msg.get("content", []) if b.get("type") == "text"]
            if parts:
                role, text = "assistant", "\n".join(parts)
        if text:
            UNITS.append({"session_id": s.sid, "project_id": s.cwd.replace("/", "-"), "message_uuid": r["uuid"],
                          "role": role, "ts_ms": ts_ms(r), "subagent": False, "archived": archived,
                          "session_title": s.title, "project_name": project, "text": text,
                          "also": ALSO.get(text.split(".")[0][:40], "")})


ALSO = {}


def notes():
    s = fx.Session("search-notes", "Notes app: sync conflicts")
    s.t = datetime.now(timezone.utc) - timedelta(hours=3)
    s.user("The notes app loses edits when two devices sync at once. Can you find where the sync conflict is decided?")
    s.text("The conflict is decided in `merge_notes` in sync.py: it keeps the note with the newer `edited` stamp and drops the other, so a slower device loses its edit.")
    s.user("Keep both versions instead and show the person a conflict marker.")
    s.text("I changed `merge_notes` to return both versions when the stamps differ by less than a minute, and the editor now shows a conflict marker above the note.")
    s.user("Add a test for the sync conflict with two devices editing the same line.")
    s.text("Added `test_conflict_keeps_both` to test_sync.py. It edits the same line on two fake devices, syncs both and checks that two versions survive.")
    s.user("The speech to text button in the editor stopped working after the update.")
    ALSO["The speech to text button in the editor stopped working after the update"] = "dictation voice input microphone"
    s.text("The microphone permission was reset by the update. I added a check that asks for it again the first time the button is pressed.")
    s.user("Now write release notes for the sync fix.")
    s.text("Release notes: edits made on two devices at the same time are now both kept. A conflict marker shows where they differ, so nothing is lost during sync.")
    s.user("Thanks, ship it.")
    s.text("Done. The sync change is committed on the branch `fix/sync-conflict`; nothing is pushed.")
    harvest(s, "Notes app")
    for u in UNITS:   # meaning phrase for the microphone message
        if u["text"].startswith("The speech to text"):
            u["also"] = "dictation voice input microphone"
    s.write()
    return s


def parser():
    s = fx.Session("search-parser", "Parser rewrite: error recovery")
    s.t = datetime.now(timezone.utc) - timedelta(days=9)
    s.user("Rewrite the parser so one syntax error does not stop the whole file.")
    s.text("The parser now has an error recovery step: on a bad token it skips to the next statement boundary, records the error and continues.")
    s.user("What happens with an unclosed bracket?")
    s.text("An unclosed bracket is reported at the opening bracket, and the recovery step closes it at the end of the line, so the rest of the file still parses.")
    s.user("Add a test with three errors in one file.")
    s.text("Added `test_three_errors_one_file`: the parser reports all three errors, in order, and the tree for the valid parts is intact.")
    harvest(s, "Parser")
    s.write()
    return s


def long_session():
    s = fx.Session("search-long", "Long review: feed scrolling")
    s.t = datetime.now(timezone.utc) - timedelta(days=2)
    topics = ["feed", "cache", "layout", "sidebar", "composer", "router", "logger", "config"]
    i = 0
    while len(s.recs) < 700:
        t = topics[i % len(topics)]
        i += 1
        if i == 40:
            s.user("The feed jumps when older pages load: the scroll anchor drifts by a few rows. Can you look?")
            s.text("The scroll anchor is taken from the top visible row; when a page is inserted above, the row height estimates change and the anchor drifts. I keep the distance from the end instead.")
            continue
        if i == 330:
            s.user("Does the scroll anchor still drift on a very long session?")
            s.text("No: with the distance from the end kept, the scroll anchor holds on a 2000-message session; I checked it by loading three older pages in a row.")
            continue
        s.user(f"Message {i}: please review the {t} module and say what you find.")
        s.text(f"The {t} module looks fine. Review number {i}: it is small and has one public function.")
    harvest(s, "Feed app")
    s.write()
    return s


if __name__ == "__main__":
    os.makedirs(fx.FX_ROOT, exist_ok=True)
    made = [notes(), parser(), long_session()]
    # A subagent unit in the parser session (hidden unless the "Subagents" chip is on).
    UNITS.append({"session_id": made[1].sid, "project_id": made[1].cwd.replace("/", "-"), "message_uuid": "00000000-0000-0000-0000-00000000dead",
                  "role": "assistant", "ts_ms": UNITS[-1]["ts_ms"], "subagent": True, "archived": False,
                  "session_title": made[1].title, "project_name": "Parser", "text": "Subagent note: the parser recovery step was benchmarked on 400 files.", "also": ""})
    with open(OUT, "w") as f:
        json.dump({"units": UNITS}, f, ensure_ascii=False)
    for s in made:
        print(s.kind, s.sid, s.cwd)
    print(len(UNITS), "units ->", OUT)
