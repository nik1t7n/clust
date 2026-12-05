#!/usr/bin/env python3
"""Report what changed between the committed design/tokens.json and the working copy.

Prints added / removed / changed tokens per context, highlighting the ones Swift
code actually uses (names referenced as DT.C.x / DT.L.x ...), so after a Claude.app
update you see in seconds which visible things moved.
"""
import json
import os
import re
import subprocess

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
PATH = "design/tokens.json"


def ident(name):
    parts = [p for p in re.split(r"[^A-Za-z0-9]+", name.lstrip("-")) if p]
    out = parts[0].lower() + "".join(p[:1].upper() + p[1:] for p in parts[1:])
    return "t" + out if out[0].isdigit() else out


def main():
    try:
        old = json.loads(subprocess.check_output(["git", "-C", REPO, "show", f"HEAD:{PATH}"], stderr=subprocess.DEVNULL))
    except subprocess.CalledProcessError:
        print("no committed tokens snapshot yet; nothing to compare")
        return
    new = json.load(open(os.path.join(REPO, PATH)))
    src = ""
    for d, _, files in os.walk(os.path.join(REPO, "app/Sources")):
        for f in files:
            if f.endswith(".swift") and "Generated" not in d:
                src += open(os.path.join(d, f)).read()
    used = set(re.findall(r"DT\.[CLTEN]\.(\w+?)(?:NS)?\b", src))
    total = 0
    for ctx in sorted(set(old["contexts"]) | set(new["contexts"])):
        o, n = old["contexts"].get(ctx, {}), new["contexts"].get(ctx, {})
        added = sorted(set(n) - set(o))
        removed = sorted(set(o) - set(n))
        changed = sorted(k for k in set(o) & set(n) if o[k] != n[k])
        total += len(added) + len(removed) + len(changed)
        if not (added or removed or changed):
            continue
        print(f"[{ctx}] +{len(added)} -{len(removed)} ~{len(changed)}")
        for k in removed:
            mark = "  USED IN SWIFT" if ident(k) in used else ""
            print(f"  - {k}{mark}")
        for k in changed:
            mark = "  USED IN SWIFT" if ident(k) in used else ""
            a = o[k].get("hex") or o[k].get("px") or o[k]["value"]
            b = n[k].get("hex") or n[k].get("px") or n[k]["value"]
            print(f"  ~ {k}: {a} -> {b}{mark}")
        for k in added[:40]:
            print(f"  + {k}")
    print("no token drift" if total == 0 else f"{total} token changes")


if __name__ == "__main__":
    main()
