#!/usr/bin/env python3
"""Gold-set eval of history search (docs/SEARCH.md, "Targets").

Sends every query of a gold set (default tools/search/gold.jsonl, one {"q": ..., "expect": [session
id prefixes]} per line, written from your own history and never committed) to a running clauded
over its socket, for each mode given, and prints hit@1, hit@5, MRR and latency. A hit counts when a returned session id
starts with one of the expected prefixes. Reads nothing but the socket's answers.

  tools/search/eval.py --socket /private/tmp/x/clauded.sock --modes words,auto [--runs 3] [--json]
"""

import argparse
import json
import os
import socket
import statistics
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))


def rpc(sock_path, payload, timeout=30.0):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout)
    s.connect(sock_path)
    s.sendall((json.dumps(payload) + "\n").encode())
    buf = b""
    while True:
        chunk = s.recv(1 << 20)
        if not chunk:
            break
        buf += chunk
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            if not line.strip():
                continue
            msg = json.loads(line)
            if msg.get("kind") == "response" and msg.get("id") == payload["id"]:
                s.close()
                return msg
    s.close()
    raise RuntimeError("no reply")


def result_of(msg):
    # The daemon answers {"kind": "response", "id", "ok", "data" | "error"}.
    if not msg.get("ok", False):
        raise RuntimeError(str(msg.get("error")))
    return msg.get("data") or {}


def rank_of(hits, expect):
    seen = []
    for h in hits:
        sid = h.get("session_id", "")
        if sid not in seen:
            seen.append(sid)
    for i, sid in enumerate(seen):
        if any(sid.startswith(p) for p in expect):
            return i + 1
    return None


def pct(xs, p):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(round(p / 100 * (len(xs) - 1))))]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--socket", default=os.path.expanduser("~/.claude-native/clauded.sock"))
    ap.add_argument("--gold", default=os.path.join(HERE, "gold.jsonl"))
    ap.add_argument("--modes", default="words,auto")
    ap.add_argument("--runs", type=int, default=1, help="repeat each query; latency uses all runs")
    ap.add_argument("--limit", type=int, default=20)
    ap.add_argument("--timeout-ms", type=int, default=5000)
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--show-misses", action="store_true")
    ap.add_argument("--tune", action="append", default=[],
                    help='ranking knobs as JSON, e.g. {"w_tri":0.5}; repeat to compare several')
    a = ap.parse_args()

    if not os.path.exists(a.gold):
        sys.exit(f"no gold set at {a.gold}: write one query per line from your own history, "
                 '{"q": "what you would type", "expect": ["first chars of the session id"]}')
    gold = [json.loads(l) for l in open(a.gold) if l.strip()]
    report = {}
    n = 0
    tunes = [json.loads(t) for t in a.tune] or [None]
    for mode, tune in [(m, t) for t in tunes for m in a.modes.split(",")]:
        label = mode if tune is None else f"{mode} {json.dumps(tune, separators=(',', ':'))}"
        ranks, lat, sem = [], [], {}
        misses = []
        for g in gold:
            best = None
            for r in range(a.runs):
                n += 1
                t0 = time.perf_counter()
                req = {
                    "op": "search", "id": f"eval{n}", "query": g["q"], "filter": {},
                    "mode": mode, "limit": a.limit, "group_by_session": True,
                    "semantic_timeout_ms": a.timeout_ms,
                }
                if tune:
                    req["tune"] = tune
                res = result_of(rpc(a.socket, req))
                lat.append((time.perf_counter() - t0) * 1000)
                st = res.get("semantic", "?")
                sem[st] = sem.get(st, 0) + 1
                if r == 0:
                    best = rank_of(res.get("hits", []), g["expect"])
            ranks.append(best)
            if best != 1:
                misses.append((g["q"], best))
        k = len(ranks)
        report[label] = {
            "hit@1": sum(1 for r in ranks if r == 1) / k,
            "hit@5": sum(1 for r in ranks if r and r <= 5) / k,
            "mrr": sum(1 / r for r in ranks if r) / k,
            "p50_ms": round(statistics.median(lat), 1),
            "p95_ms": round(pct(lat, 95), 1),
            "semantic": sem,
            "misses": misses,
        }

    if a.json:
        json.dump(report, sys.stdout, ensure_ascii=False, indent=1)
        print()
        return
    print(f"{'mode':40} {'hit@1':>6} {'hit@5':>6} {'mrr':>6} {'p50 ms':>8} {'p95 ms':>8}  semantic")
    for mode, r in report.items():
        print(f"{mode:40} {r['hit@1']:6.2f} {r['hit@5']:6.2f} {r['mrr']:6.2f} {r['p50_ms']:8} {r['p95_ms']:8}  {r['semantic']}")
        if a.show_misses:
            for q, rank in r["misses"]:
                print(f"   miss rank={rank}: {q}")


if __name__ == "__main__":
    main()
