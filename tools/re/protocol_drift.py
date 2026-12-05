#!/usr/bin/env python3
"""Protocol drift check between Claude.app, the installed `claude` CLI and this clone.

Why: the clone speaks the CLI's stream-json control protocol the way Claude.app does. When
Claude.app or the CLI updates, three things can move: the control requests Claude.app sends
(new feature = new subtype), the shape of the CLI's `initialize` answer (models, commands,
fields the pickers read), and what the clone itself handles. This script snapshots all three
into design/protocol.json (committed, so a release shows up as a git diff) and prints:

  - CLI version change and every added / removed / retyped key path in `initialize`
  - control requests Claude.app added or dropped since the last snapshot
  - requests Claude.app sends that the clone does not send yet (the parity backlog)

The live part runs the CLI with only an `initialize` control request: no prompt is sent, so
no model call and no usage. Only the shape (key paths and JSON types) is stored, never values.

Usage: tools/re/protocol_drift.py [--no-live]
"""
import glob
import json
import os
import re
import subprocess
import sys
import tempfile
import time

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
PATH = "design/protocol.json"
MAIN = os.path.expanduser("~/.claude-native/re/current/app/.vite/build")


def jtype(v):
    return {dict: "object", list: "array", str: "string", bool: "bool", type(None): "null"}.get(
        type(v), "number")


def shape(v, prefix="", out=None):
    """Key path -> JSON type. Array elements are merged under `[]`."""
    out = {} if out is None else out
    out[prefix or "$"] = jtype(v)
    if isinstance(v, dict):
        for k, x in v.items():
            shape(x, f"{prefix}.{k}" if prefix else k, out)
    elif isinstance(v, list):
        for x in v:
            shape(x, f"{prefix}[]", out)
    return out


def app_requests():
    """Control requests Claude.app sends to the CLI: every `request({subtype:"..."})` call.

    A bare `subtype:"..."` match also catches stream event names (task_started, error), answer
    types (success) and the app's own UI-plugin protocol (ui_*), which roughly doubled the count;
    only the request call is a command the clone could send."""
    subs = set()
    for f in glob.glob(os.path.join(MAIN, "*.js")):
        subs |= set(re.findall(r'request\(\{subtype:"([a-z_]+)"', open(f, errors="ignore").read()))
    return sorted(subs)


def clone_subtypes():
    subs = set()
    for root in ("daemon/src", "app/Sources"):
        for dp, _, names in os.walk(os.path.join(REPO, root)):
            for nm in names:
                if nm.endswith((".rs", ".swift")):
                    s = open(os.path.join(dp, nm), errors="ignore").read()
                    subs |= set(re.findall(r'"subtype"\s*[:=]\s*"([a-z_]+)"', s))
                    subs |= set(re.findall(r'subtype:\s*"([a-z_]+)"', s))
                    # app side: cli(.rewindFiles ...) / cliTry(.getUsage ...), the generated CC cases
                    subs |= {re.sub(r"([A-Z])", lambda m: "_" + m.group(1).lower(), c)
                             for c in re.findall(r'cli(?:Try)?\(\s*\.([a-z][A-Za-z]*)', s)}
    return sorted(subs)


def live_initialize(timeout=45):
    claude = subprocess.run(["which", "claude"], capture_output=True, text=True).stdout.strip() or "claude"
    version = subprocess.run([claude, "--version"], capture_output=True, text=True).stdout.strip()
    req = {"type": "control_request", "request_id": "drift-1", "request": {"subtype": "initialize"}}
    with tempfile.TemporaryDirectory() as cwd:
        p = subprocess.Popen(
            [claude, "--output-format", "stream-json", "--verbose", "--input-format", "stream-json",
             "--permission-prompt-tool=stdio", "--no-session-persistence"],
            cwd=cwd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        p.stdin.write(json.dumps(req) + "\n")
        p.stdin.flush()
        deadline = time.time() + timeout
        answer = None
        types = set()
        while time.time() < deadline:
            line = p.stdout.readline()
            if not line:
                break
            try:
                msg = json.loads(line)
            except ValueError:
                continue
            types.add(f"{msg.get('type')}/{msg.get('subtype', '')}".rstrip("/"))
            if msg.get("type") == "control_response":
                answer = msg.get("response", {}).get("response", msg.get("response"))
                break
        p.kill()
    if answer is None:
        sys.exit("no initialize answer from the CLI")
    return version, shape(answer), sorted(types)


def diff_sets(name, old, new):
    add, rem = sorted(set(new) - set(old)), sorted(set(old) - set(new))
    if add or rem:
        print(f"\n{name}:")
        for x in add:
            print(f"  + {x}")
        for x in rem:
            print(f"  - {x}")
    return bool(add or rem)


def main():
    live = "--no-live" not in sys.argv
    try:
        old = json.loads(subprocess.check_output(["git", "-C", REPO, "show", f"HEAD:{PATH}"],
                                                 stderr=subprocess.DEVNULL))
    except subprocess.CalledProcessError:
        old = {}
    new = {"app_requests": app_requests(), "clone_subtypes": clone_subtypes()}
    if live:
        new["cli_version"], new["initialize_shape"], new["stream_types"] = live_initialize()
    else:
        for k in ("cli_version", "initialize_shape", "stream_types"):
            if k in old:
                new[k] = old[k]
    json.dump(new, open(os.path.join(REPO, PATH), "w"), indent=1, sort_keys=True)

    changed = False
    if old.get("cli_version") != new.get("cli_version"):
        print(f"CLI: {old.get('cli_version', 'none')} -> {new.get('cli_version')}")
        changed = True
    o, n = old.get("initialize_shape", {}), new.get("initialize_shape", {})
    changed |= diff_sets("initialize key paths", o.keys(), n.keys())
    retyped = [f"  ~ {k}: {o[k]} -> {n[k]}" for k in sorted(set(o) & set(n)) if o[k] != n[k]]
    if retyped:
        print("\ninitialize retyped:\n" + "\n".join(retyped))
        changed = True
    changed |= diff_sets("Claude.app control requests", old.get("app_requests", []), new["app_requests"])
    changed |= diff_sets("clone control subtypes", old.get("clone_subtypes", []), new["clone_subtypes"])
    backlog = sorted(set(new["app_requests"]) - set(new["clone_subtypes"]))
    print(f"\n{'changes found' if changed else 'no protocol drift'} since {PATH} at HEAD")
    print(f"Claude.app requests the clone does not send yet: {len(backlog)} of {len(new['app_requests'])}")
    if "-v" in sys.argv:
        print("  " + ", ".join(backlog))


if __name__ == "__main__":
    main()
