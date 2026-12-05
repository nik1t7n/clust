#!/usr/bin/env python3
"""Feed bench analyzer: reads the JSONL traces of docs/perf/feed-bench.md and prints one row per
engine, fixture and scenario.

    analyze.py [trace dir] [--json out.json]

Metrics (all from the trace, engine-agnostic):
  frames, hitches (dt > 12.5 ms), hitch ms/s (sum of dt - 8.33 over hitches, per second),
  p95 / p99 / worst dt;
  breaks: consecutive visible rows not exactly `spacing` apart (overlap < -0.5, hole > +0.5 pt);
  motion error: the first row visible in two frames moves by m, expected -input of the previous
  frame; for streaming at the end the last row's bottom must stay put instead; sum and worst |error|;
  memory at the `mem` marks.
"""
import glob
import json
import os
import sys

BUDGET = 1000 / 120
HITCH = 12.5


def pct(xs, p):
    if not xs:
        return 0.0
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(round(p / 100 * (len(xs) - 1))))]


def analyze(path):
    meta, frames, mems, edits = {}, [], {}, []
    for line in open(path):
        line = line.strip()
        if not line:
            continue
        d = json.loads(line)
        ev = d.get("ev")
        if ev == "meta":
            meta = d
        elif ev == "frame":
            frames.append(d)
        elif ev == "mem":
            mems[d["name"]] = d["mb"]
        elif ev == "edit":
            edits.append(d)
    if not frames:
        return None
    spacing = meta.get("spacing_pt", 6)
    scen = meta.get("scenario", "")
    dts = [f["dt"] for f in frames[1:]]
    secs = max(1e-9, (frames[-1]["t"] - frames[0]["t"]) / 1000)
    hitches = [d for d in dts if d > HITCH]
    hitch_ms = sum(d - BUDGET for d in hitches)
    # main-thread CPU per tick ("c", when the trace has it): the same hitch measure without the time
    # spent waiting for a core, for runs on a machine other work shares
    cpus = [f["c"] for f in frames[1:] if "c" in f]
    cpu_ms = sum(c - BUDGET for c in cpus if c > HITCH)
    cpu_busy = sum(cpus) / (secs * 1000) * 100 if cpus else 0.0

    overlaps = holes = 0
    worst_break = 0.0
    for f in frames:
        rows = sorted(f["rows"], key=lambda r: r[0])
        for a, b in zip(rows, rows[1:]):
            gap = b[1] - (a[1] + a[2]) - spacing
            if gap < -0.5:
                overlaps += 1
                worst_break = max(worst_break, -gap)
            elif gap > 0.5:
                holes += 1
                worst_break = max(worst_break, gap)

    # Bottom-pinned phases: streaming scenarios that never scrolled away from the end.
    pinned_end = scen in ("stream_end", "stream", "send_midturn")
    vh = meta.get("viewport_h", 0)
    n_rows = meta.get("rows", 0)
    errs = []
    for prev, cur in zip(frames, frames[1:]):
        pr = {r[0]: r for r in prev["rows"]}
        common = [r for r in cur["rows"] if r[0] in pr]
        if not common:
            # the scroll passed more than a screen: no row to compare, motion unknown
            errs.append(None)
            continue
        if pinned_end and prev["input"] == 0:
            # the end: the bottom of the lowest row keeps its distance to the viewport bottom
            last_p = max(prev["rows"], key=lambda r: r[0])
            last_c = max(cur["rows"], key=lambda r: r[0])
            errs.append((last_p[1] + last_p[2]) - (last_c[1] + last_c[2]))
        else:
            r = common[0]
            moved = r[1] - pr[r[0]][1]
            inp = prev["input"]
            # At the first or last row the scroll stops short of the input: a clamp, not a jump.
            ids = [x[0] for x in cur["rows"]]
            last = max(cur["rows"], key=lambda x: x[0])
            at_edge = 0 in ids or (last[0] == n_rows - 1 and last[1] + last[2] <= vh + 0.5)
            if at_edge and inp and 0 <= -moved / inp <= 1:
                errs.append(0.0)
            else:
                errs.append(moved + inp)
    # A frame that shows a scroll one tick late and the next that catches up cancel out: that is
    # latency ("late"), not a jump. What does not cancel is a jump of the content.
    late = jumps = 0
    jump_sum = jump_max = 0.0
    i = 0
    while i < len(errs):
        e = errs[i]
        if e is None or abs(e) <= 0.5:
            i += 1
            continue
        # cancelled by the next frame, or the next frame cannot tell (it scrolled past a screen)
        if i + 1 < len(errs) and (errs[i + 1] is None or abs(e + errs[i + 1]) <= 0.5):
            late += 1
            i += 2
            continue
        jumps += 1
        jump_sum += abs(e)
        jump_max = max(jump_max, abs(e))
        i += 1

    return {
        "engine": meta.get("engine"), "fixture": meta.get("fixture"), "scenario": scen,
        "rows": meta.get("rows"), "frames": len(frames), "secs": round(secs, 2),
        "hitches": len(hitches), "hitch_ms_s": round(hitch_ms / secs, 1),
        "cpu_ms_s": round(cpu_ms / secs, 1), "cpu_busy": round(cpu_busy, 0), "cpu_p95": round(pct(cpus, 95), 1),
        "p95": round(pct(dts, 95), 1), "p99": round(pct(dts, 99), 1), "worst": round(max(dts) if dts else 0, 1),
        "overlaps": overlaps, "holes": holes, "worst_break": round(worst_break, 1),
        "late": late, "jumps": jumps, "jump_sum": round(jump_sum, 1), "jump_max": round(jump_max, 1),
        "mem": mems,
    }


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    d = args[0] if args else "/private/tmp/clust-bench/traces"
    out = []
    for p in sorted(glob.glob(os.path.join(d, "*.jsonl"))):
        r = analyze(p)
        if r:
            out.append(r)
    hdr = f"{'engine':7} {'fixture':7} {'scenario':15} {'frames':>6} {'hitch':>5} {'ms/s':>6} {'cpu':>6} {'busy%':>5} {'cpu95':>5} {'p95':>6} {'p99':>6} {'worst':>7} {'ovl':>4} {'hole':>4} {'brk':>6} {'late':>5} {'jumps':>5} {'jmp.sum':>8} {'jmp.max':>8}  mem"
    print(hdr)
    for r in out:
        mem = " ".join(f"{k}={v:.0f}" for k, v in r["mem"].items())
        print(f"{r['engine']:7} {r['fixture']:7} {r['scenario']:15} {r['frames']:6} {r['hitches']:5} {r['hitch_ms_s']:6} {r['cpu_ms_s']:6} {r['cpu_busy']:5.0f} {r['cpu_p95']:5} {r['p95']:6} {r['p99']:6} {r['worst']:7} "
              f"{r['overlaps']:4} {r['holes']:4} {r['worst_break']:6} {r['late']:5} {r['jumps']:5} {r['jump_sum']:8} {r['jump_max']:8}  {mem}")
    if "--json" in sys.argv:
        path = sys.argv[sys.argv.index("--json") + 1]
        json.dump(out, open(path, "w"), indent=1)


if __name__ == "__main__":
    main()
