#!/usr/bin/env python3
"""Builds a gold set of exact lookups (identifiers, paths, error codes) from real history.

The paraphrase gold set (gold.jsonl) rewards meaning; this one rewards words and trigrams, so
fusion weights are chosen on both and not fitted to one kind of question. For random main
sessions it takes one token the person typed that is shaped like an identifier (letters mixed
with digits, `_`, `.`, `/`, `-` or inner capitals, at least 8 chars) and that occurs in few
sessions, and expects that session back. The tokens are the owner's own text (they can hold a
password or a name), so the set is written outside the repository and never committed.

  tools/search/make_exact_gold.py [--n 30] [--seed 7] [--out /private/tmp/clust-search/gold-exact.jsonl]
"""

import argparse
import glob
import json
import os
import random
from collections import defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))


def user_texts(path):
    with open(path, errors="replace") as f:
        for line in f:
            if '"type":"user"' not in line.replace(" ", ""):
                continue
            try:
                r = json.loads(line)
            except ValueError:
                continue
            if r.get("isMeta") or r.get("isCompactSummary") or r.get("toolUseResult") is not None:
                continue
            c = r.get("message", {}).get("content")
            if isinstance(c, str) and not c.lstrip().startswith("<"):
                yield c


def shaped(tok):
    t = tok.strip("`'\"()[]{},.:;!?<>")
    if len(t) < 8 or len(t) > 60 or not any(c.isalpha() for c in t):
        return None
    inner_cap = any(a.islower() and b.isupper() for a, b in zip(t, t[1:]))
    mixed = any(c.isdigit() for c in t) or any(c in "_./-" for c in t) or inner_cap
    if not mixed or t.startswith("http") or t.count("/") > 3:
        return None
    # never a secret, hash or id: no long run of letters and digits mixed together
    run, longest = 0, 0
    for c in t:
        run = run + 1 if c.isascii() and c.isalnum() else 0
        longest = max(longest, run)
    if longest >= 16 and any(c.isdigit() for c in t):
        return None
    # identifiers, paths and hosts people type: letters, digits and _ . / - only (no
    # passwords, markup or quoting), with Latin letters (not hyphenated words of prose)
    if any(not (c.isalnum() or c in "_./-") for c in t) or not any(c.isascii() and c.isalpha() for c in t):
        return None
    return t


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--n", type=int, default=30)
    ap.add_argument("--seed", type=int, default=7)
    ap.add_argument("--out", default="/private/tmp/clust-search/gold-exact.jsonl")
    a = ap.parse_args()
    files = [p for p in glob.glob(os.path.expanduser("~/.claude/projects/*/*.jsonl"))]
    tok_sessions = defaultdict(set)
    per_session = {}
    for p in files:
        sid = os.path.basename(p)[:-6]
        toks = set()
        for t in user_texts(p):
            for w in t.split():
                s = shaped(w)
                if s:
                    toks.add(s)
        per_session[sid] = toks
        for t in toks:
            tok_sessions[t].add(sid)
    rnd = random.Random(a.seed)
    sids = [s for s, t in per_session.items() if t]
    rnd.shuffle(sids)
    out = []
    for sid in sids:
        rare = sorted(t for t in per_session[sid] if len(tok_sessions[t]) <= 3)
        if not rare:
            continue
        tok = rnd.choice(rare)
        out.append({"q": tok, "expect": sorted(s[:8] for s in tok_sessions[tok])})
        if len(out) >= a.n:
            break
    os.makedirs(os.path.dirname(a.out), exist_ok=True)
    with open(a.out, "w") as f:
        for g in out:
            f.write(json.dumps(g, ensure_ascii=False) + "\n")
    print(f"{len(out)} queries from {len(files)} sessions")


if __name__ == "__main__":
    main()
