#!/usr/bin/env python3
"""Follow a Claude.app update by itself and write one report of what moved.

Why: after every Claude.app update the clone drifts (design tokens, control requests, host slash
commands, the CLI's initialize answer). This is the one entry point that runs the whole check:

  1. read the installed Claude.app version (Info.plist);
  2. if docs/re/drift/<version>.md exists, exit at once (a few milliseconds, no output work);
  3. otherwise run tools/re/update.sh (unpack + regenerate), drift.py, protocol_drift.py, the
     host slash command check below, the parity drift (changed UI strings and class strings of
     the components `t.sh parity` tracks, tools/re/parity_data.py) and the snapshot check of the whole
     app (tools/re/snapshot.py: units, strings, styles; its full report is docs/re/snapshot/), and write
     docs/re/drift/<version>.md;
  4. show a macOS notification with the verdict and the report path.

It never commits. Regenerated files (design/tokens.json, design/protocol.json,
design/host_slash.json, Generated/*.swift) stay as a working-tree diff for review.

Host slash commands: the registry in Claude.app's ion bundle (HOST_SLASH_COMMANDS) is parsed
structurally (the array literal that holds the duplicate check), snapshotted into
design/host_slash.json, and compared both with the previous snapshot (added, removed, renamed)
and with app/Sources/ClaudeNative/HostSlash.swift (what the clone lacks).

Usage: tools/re/drift_check.py [--force] [--no-live] [--no-notify] [--settle SECONDS] [--app PATH]
  --force      rerun although a report for this version exists (overwrites it)
  --no-live    skip the CLI initialize probe (protocol_drift.py --no-live)
  --settle N   wait N seconds first (the LaunchAgent uses it so a half-installed update settles)
"""
import fcntl
import json
import os
import plistlib
import re
import subprocess
import sys
import time
from datetime import date

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
HOME = os.path.expanduser("~")
CUR = os.path.join(HOME, ".claude-native/re/current")
SLASH_SNAPSHOT = "design/host_slash.json"
SWIFT_TABLE = "app/Sources/ClaudeNative/HostSlash.swift"


def arg_value(name, default=None):
    return sys.argv[sys.argv.index(name) + 1] if name in sys.argv else default


def installed_version(app):
    with open(os.path.join(app, "Contents/Info.plist"), "rb") as f:
        return plistlib.load(f)["CFBundleShortVersionString"]


def run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, cwd=REPO, **kw)


def git_head(path):
    r = run(["git", "show", f"HEAD:{path}"])
    return json.loads(r.stdout) if r.returncode == 0 else None


# ---- host slash commands -------------------------------------------------------------------

def bundle_registry():
    """name -> {aliases, hidden, off, desc} from the HOST_SLASH_COMMANDS array in the ion bundle."""
    v1 = os.path.join(CUR, "ion/assets/v1")
    for fn in sorted(os.listdir(v1)):
        if not fn.endswith(".js"):
            continue
        s = open(os.path.join(v1, fn), errors="ignore").read()
        m = re.search(r"for\(let \w+ of (\w+)\)\{if\(\w+\.has\(\w+\.name\)\)throw[^;]{0,80}HOST_SLASH_COMMANDS duplicate", s)
        if not m:
            continue
        arr = re.search(r"[,;\s]" + re.escape(m.group(1)) + r"=\[\{name:", s)
        if not arr:
            continue
        return parse_array(s, arr.end() - len("{name:") - 1)
    raise RuntimeError("HOST_SLASH_COMMANDS registry not found in the ion bundle")


def parse_array(s, i):
    """Split the array literal starting at s[i] == '[' into its top-level objects."""
    depth, start, quote, j, objs = 0, None, None, i, []
    while j < len(s):
        c = s[j]
        if quote:
            if c == "\\":
                j += 1
            elif c == quote:
                quote = None
        elif c in "\"'`":
            quote = c
        elif c in "{[(":
            if c == "{" and depth == 1:
                start = j
            depth += 1
        elif c in "}])":
            depth -= 1
            if depth == 1 and c == "}":
                objs.append(s[start:j + 1])
            if depth == 0:
                break
        j += 1
    out = {}
    for o in objs:
        n = re.match(r'\{name:"([^"]+)"', o)
        if not n:
            continue
        a = re.search(r"aliases:\[([^\]]*)\]", o)
        d = re.search(r"description:(\w+\.\w+)", o)
        out[n.group(1)] = {
            "aliases": re.findall(r'"([^"]+)"', a.group(1)) if a else [],
            "hidden": "hidden:!0" in o,
            "off": "disabled:!0" in o or "gate:e=>!1" in o,
            "desc": d.group(1) if d else "",
        }
    return out


def swift_table():
    s = open(os.path.join(REPO, SWIFT_TABLE)).read()
    out = {}
    for m in re.finditer(r'\.init\(name:\s*"([^"]+)"(?:,\s*aliases:\s*\[([^\]]*)\])?', s):
        out[m.group(1)] = re.findall(r'"([^"]+)"', m.group(2) or "")
    return out


def slash_check(reg, old):
    """Return (lines, moved count)."""
    lines, moved = [], 0
    if old is None:
        lines.append(f"First snapshot: {len(reg)} commands recorded in {SLASH_SNAPSHOT}. Nothing to compare yet.")
    else:
        added = sorted(set(reg) - set(old))
        removed = sorted(set(old) - set(reg))
        renamed = []
        for r in list(removed):
            for a in list(added):
                if reg[a]["desc"] and reg[a]["desc"] == old[r]["desc"]:
                    renamed.append((r, a))
                    removed.remove(r)
                    added.remove(a)
                    break
        for r, a in renamed:
            lines.append(f"- Renamed: `/{r}` is now `/{a}`.")
        for a in added:
            lines.append(f"- Added: `/{a}`" + (f" (aliases: {', '.join(reg[a]['aliases'])})" if reg[a]["aliases"] else "") + ".")
        for r in removed:
            lines.append(f"- Removed: `/{r}`.")
        for n in sorted(set(reg) & set(old)):
            if sorted(reg[n]["aliases"]) != sorted(old[n]["aliases"]):
                lines.append(f"- Aliases of `/{n}` changed: {', '.join(old[n]['aliases']) or 'none'} -> {', '.join(reg[n]['aliases']) or 'none'}.")
                moved += 1
        moved += len(renamed) + len(added) + len(removed)
        if not lines:
            lines.append("The registry has the same commands and aliases as the last snapshot.")
    table = swift_table()
    names_in_bundle = set(reg) | {a for r in reg.values() for a in r["aliases"]}
    lines.append("")
    lines.append(f"Against `{SWIFT_TABLE}` ({len(table)} commands in the clone, {len(reg)} in Claude.app):")
    gone = sorted(n for n in table if n not in names_in_bundle)
    for n in gone:
        lines.append(f"- In the clone, not in the Claude.app registry any more: `/{n}` (check if it still exists there).")
    for n in sorted(table):
        if n in reg:
            miss = sorted(set(reg[n]["aliases"]) - set(table[n]))
            extra = sorted(set(table[n]) - set(reg[n]["aliases"]))
            if miss:
                lines.append(f"- `/{n}` lacks the alias {', '.join('`' + a + '`' for a in miss)} that Claude.app has.")
            if extra:
                lines.append(f"- `/{n}` has the alias {', '.join('`' + a + '`' for a in extra)} that Claude.app does not list.")
        elif n in names_in_bundle:
            lines.append(f"- `/{n}` is now only an alias of another command in Claude.app.")
    have = set(table) | {a for v in table.values() for a in v}
    todo = sorted(n for n, r in reg.items() if n not in have and not r["hidden"] and not r["off"])
    lines.append(f"- Claude.app commands the clone does not answer itself yet ({len(todo)}, many go to the CLI anyway): "
                 + (", ".join(f"`/{n}`" for n in todo) or "none") + ".")
    moved += len(gone)
    return lines, moved


# ---- parsing the other two tools' output ---------------------------------------------------

def token_section(out):
    used, other, ctx, summary = [], 0, "", ""
    for ln in out.splitlines():
        if ln.startswith("["):
            ctx = ln.split("]")[0][1:]
        elif ln.startswith("  ") and ln.strip()[0] in "+-~":
            if "USED IN SWIFT" in ln:
                used.append(f"- `{ctx}`: " + ln.strip().replace("  USED IN SWIFT", "").replace("USED IN SWIFT", "").strip())
            else:
                other += 1
        elif ln.strip():
            summary = ln.strip()
    return used, other, summary


def protocol_sections(out):
    sec, cur = {}, None
    for ln in out.splitlines():
        if ln.startswith("CLI:"):
            sec["cli"] = [ln]
        elif ln and not ln.startswith(" ") and ln.endswith(":"):
            cur = ln[:-1]
            sec[cur] = []
        elif ln.startswith("  ") and cur and ln.strip():
            sec[cur].append(ln.strip())
        elif ln and not ln.startswith(" "):
            cur = None
            sec.setdefault("tail", []).append(ln)
    return sec


def notify(title, text):
    if "--no-notify" in sys.argv:
        return
    esc = lambda x: x.replace("\\", "\\\\").replace('"', '\\"')
    subprocess.run(["osascript", "-e", f'display notification "{esc(text)}" with title "{esc(title)}"'],
                   capture_output=True)


def main():
    app = arg_value("--app", "/Applications/Claude.app")
    if "--settle" in sys.argv:
        time.sleep(float(arg_value("--settle")))
    try:
        version = installed_version(app)
    except (OSError, KeyError):
        print(f"no Claude.app at {app}")
        return 0
    rel = f"docs/re/drift/{version}.md"
    report = os.path.join(REPO, rel)
    if os.path.exists(report) and "--force" not in sys.argv:
        print(f"report for {version} exists: {rel}")
        return 0

    os.makedirs(os.path.join(HOME, ".claude-native"), exist_ok=True)
    lock = open(os.path.join(HOME, ".claude-native/drift-check.lock"), "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        print("another drift check is running")
        return 0

    t0 = time.time()
    env = os.environ.copy()
    env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + HOME + "/.local/bin:" + HOME + "/.cargo/bin:" + env.get("PATH", "")
    os.environ["PATH"] = env["PATH"]
    up = run(["bash", "tools/re/update.sh", "--no-drift", app], env=env)
    if up.returncode != 0:
        tail = "\n".join((up.stdout + up.stderr).strip().splitlines()[-8:])
        print(tail)
        notify("Claude.app drift check failed", f"{version}: update.sh failed, see ~/.claude-native/drift-check.log")
        return 1

    tok = run(["python3", "tools/re/drift.py"]).stdout
    prot_args = ["python3", "tools/re/protocol_drift.py", "-v"] + (["--no-live"] if "--no-live" in sys.argv else [])
    pr = run(prot_args)
    live_note = ""
    if pr.returncode != 0 and "--no-live" not in sys.argv:
        live_note = "The CLI probe failed (" + (pr.stderr.strip().splitlines() or ["no answer"])[-1] + "); the initialize shape was not rechecked."
        pr = run(prot_args + ["--no-live"])
    reg = bundle_registry()
    old_slash = git_head(SLASH_SNAPSHOT)
    json.dump({"claude_app_version": version, "commands": reg},
              open(os.path.join(REPO, SLASH_SNAPSHOT), "w"), indent=1, sort_keys=True)
    slash_lines, slash_moved = slash_check(reg, old_slash["commands"] if old_slash else None)

    used, other, tsum = token_section(tok)
    ps = protocol_sections(pr.stdout)
    app_req = ps.get("Claude.app control requests", [])
    init_changes = [f"- Key path {'added' if x.startswith('+') else 'removed'}: {x[1:].strip()}" for x in ps.get("initialize key paths", [])] + \
                   [f"- {x}" for x in ps.get("initialize retyped", [])]
    cli = ps.get("cli", [])
    backlog = []
    m = re.search(r"does not send yet: (\d+) of (\d+)", pr.stdout)
    plines = pr.stdout.splitlines()
    for i, ln in enumerate(plines):
        if "does not send yet" in ln and i + 1 < len(plines):
            backlog = [x.strip() for x in plines[i + 1].split(",") if x.strip()]
    added_req = [x[1:].strip() for x in app_req if x.startswith("+")]
    removed_req = [x[1:].strip() for x in app_req if x.startswith("-")]
    new_unsent = [x for x in added_req if x in backlog]

    # What parity tracks (tools/re/parity_data.py): class strings of the components and UI strings,
    # old vs the previous extracted version still on disk (update.sh keeps one folder per version).
    sys.path.insert(0, os.path.join(REPO, "tools/re"))
    import parity_data
    prev = None
    base = os.path.join(HOME, ".claude-native/re")
    cands = [d for d in os.listdir(base) if d != "current" and d != version and os.path.isdir(os.path.join(base, d, "ion"))]
    if cands:
        prev = os.path.join(base, max(cands, key=lambda d: os.path.getmtime(os.path.join(base, d))), "ion")
    parity_lines = parity_data.drift_report(prev, os.path.join(base, version, "ion"))
    parity_moved = sum(1 for x in parity_lines if x.startswith("- class strings of **") or x.startswith("- tracked UI string no longer"))

    moved = len(used) + len(added_req) + len(removed_req) + len(init_changes) + len(cli) + slash_moved + parity_moved
    verdict = ("Nothing moved since the last snapshot." if moved == 0
               else f"{moved} thing{'s' if moved != 1 else ''} moved since the last snapshot.")

    L = [f"# Claude.app {version}: drift report", "",
         f"**{verdict}**", "",
         f"Checked {date.today().isoformat()} against the installed Claude.app {version}. "
         "Regenerated files are left as an uncommitted diff in the working tree; nothing was committed.", ""]

    L += ["## Design tokens", ""]
    if used:
        L += ["Changed tokens that the Swift code uses:", ""] + used
    else:
        L += ["No token that the Swift code uses changed."]
    L += ["", f"Other token changes the Swift code does not use: {other}. ({tsum})", ""]

    L += ["## Control requests", ""]
    if added_req or removed_req:
        L += [f"- Added in Claude.app: {', '.join('`' + x + '`' for x in added_req) or 'none'}.",
              f"- Removed from Claude.app: {', '.join('`' + x + '`' for x in removed_req) or 'none'}."]
        if new_unsent:
            L += [f"- New ones the clone does not send: {', '.join('`' + x + '`' for x in new_unsent)}."]
    else:
        L += ["Claude.app sends the same control requests as in the last snapshot."]
    if m:
        L += ["", f"Standing backlog: Claude.app sends {m.group(2)} request types, the clone does not send {m.group(1)} of them yet "
              "(`tools/re/protocol_drift.py -v` lists them)."]

    L += ["", "## Host slash commands", ""] + slash_lines

    L += ["", "## CLI initialize shape", ""]
    if live_note:
        L += [live_note]
    elif "--no-live" in sys.argv:
        L += ["The live probe was skipped (--no-live), so the shape was not rechecked."]
    elif cli or init_changes:
        L += cli + init_changes
    else:
        L += ["The CLI answers `initialize` with the same fields and types as in the last snapshot."]

    L += ["", "## UI strings and class strings that parity tracks", ""] + parity_lines + [
        "", "Check the clone against the new values: `tools/ax/t.sh parity all` (docs/TESTING.md)."]

    # The snapshot of the whole app (tools/re/snapshot.py, docs/re/15-snapshot.md): what changed in units,
    # strings and styles, and which of it touches what the Swift code ported. Full report in docs/re/snapshot/.
    L += ["", "## Snapshot of the whole app", ""]
    sn = run(["python3", "tools/re/snapshot.py", "check", "--summary", "--dir", os.path.join(base, version)])
    if sn.returncode == 0 and sn.stdout.strip():
        L += [sn.stdout.strip(), "", "`tools/re/check.sh` prints the full report; after porting, `tools/re/snapshot.py adopt` moves the snapshot."]
    else:
        L += ["The snapshot check failed: " + ((sn.stderr.strip().splitlines() or ["no output"])[-1]) + "."]

    L += ["", "## Files to review", ""]
    st = run(["git", "status", "--short"]).stdout.strip()
    L += ["Working-tree changes after this run (review, then commit what you accept):", "", "```", st or "(clean)", "```", ""]
    os.makedirs(os.path.dirname(report), exist_ok=True)
    open(report, "w").write("\n".join(L))

    dur = time.time() - t0
    print(f"{verdict} Report: {report} ({dur:.0f} s)")
    notify(f"Claude.app {version}: {verdict.rstrip('.')}", f"Report: {rel}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
