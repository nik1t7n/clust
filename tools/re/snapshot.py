#!/usr/bin/env python3
"""Snapshot of the reverse engineering of the whole Claude.app, and the cheap incremental check against it.

    tools/re/check.sh                  what changed in the installed Claude.app since the snapshot (the one word)
    tools/re/snapshot.py build         write the snapshot of the unpacked current version into design/snapshot/
    tools/re/snapshot.py check         same as check.sh: unpack if new, build, diff, report -> docs/re/snapshot/<old>-to-<new>.md
    tools/re/snapshot.py ported        regenerate design/re/ported.json (which anchors our Swift code cites)
    tools/re/snapshot.py adopt         after review: replace design/snapshot with the new version (never commits)
    tools/re/snapshot.py selftest      rename-invariance test (seeded random rename of every binding, snapshot must not move)

THE SEPARATION THAT IS THE WHOLE POINT
    design/snapshot/   a pure record of the ORIGINAL Claude.app. Generated only, never hand-edited. It never
                       mentions our code, and nothing of ours is in it.
    design/re/ported.json (+ ported.overrides.json)
                       OUR side: which snapshot anchors the Swift sources cite or implement. Generated from the
                       Swift sources and a small hand-kept override file. It never changes the snapshot.
    The check joins the two at report time only. So the snapshot can be replaced by a newer one without a
    conflict, and at any moment `git diff design/snapshot` shows what the original changed and
    `git diff design/re app` shows what we changed.

THE CYCLE
    check (report) -> decide what to port -> port (cite stable anchors in the Swift comments) -> `ported` ->
    adopt (snapshot moves to the new version) -> commit. docs/re/15-snapshot.md has the same in prose.

WHAT THE SNAPSHOT HOLDS (all files sorted, one JSON object per line, so git history is the incremental record)
    meta.json             Claude.app version, counts, build stamp
    features.jsonl        one line per unit fingerprint: {"k": fingerprint, "a": [anchor ids], "h": [body hashes], "n": copies}
    anchors-<kind>.jsonl  anchor id -> text, for kinds i18n, class, text, svg, attr, id, ipc, cssvar
    css-vars.jsonl, css-rules.jsonl, files.jsonl, main-i18n.jsonl, main.jsonl   the other areas
  Not in the snapshot (build specific, so they would be noise in git): chunk file names, minified names, the
  normalized bodies. They live per version in ~/.claude-native/re/<version>/snapshot-cache/ (a sqlite file with
  the bodies, zlib compressed) and are only used to expand what changed.

ENGINEERING RATIONALE
  Problem: minified chunk and function names and chunk file names change on every build, so a raw diff of two
  bundles is noise. Measured on 18.21953.0: 7150 JS chunks, 141 MB, 384k top-level statements.
  Decision: key everything by anchors that survive a build (tools/re/js/extract.mjs has the details): i18n ids
  (content hashes of the message, 44.8k unique), Tailwind class strings (31k), data-/aria-/role attributes, SVG
  paths and data URIs, CSS custom properties, bridge (IPC) names, snake_case ids (flags, events) and product text.
  A unit (a top-level statement, or the oversized children of one) is identified by the sorted set of its
  anchors; 57k units carry at least one anchor, 202k are logic-only plumbing and are only counted. Its body is
  normalized (bindings -> positional placeholders, real scopes resolved, !0 -> true, memo-cache slot numbers
  erased) and hashed. If a body hash moves while the anchor set stays, it is a real change; if the anchor set
  moves (a message edited, which changes its id), units are paired by anchor overlap (Jaccard >= 0.5).
  Validation of the normalization without a second build on disk: `selftest` renames every binding of the
  real chunks with a seeded random map (including import/export locals), re-parses the renamed source and
  rebuilds; the snapshot must be byte-identical. Result in docs/re/15-snapshot.md.
  Measured: extraction of everything 9 s (8 workers; 55 s of cpu), whole `build` about half a minute, the
  committed snapshot a few MB compressed. A cached version re-checks in a few seconds.
  Alternatives rejected: diff of beautified bundles (names still differ); token-shingle hashes (cannot tell a
  rename from a change, slower); keying by chunk file name (content hash of the file, changes on any edit);
  committing the normalized bodies (80 MB raw, git cannot diff them well, and they are regenerable from the
  version dir that update.sh keeps); one big JSON (no line diffs in git).
  Known blind spots, on purpose: logic that carries no anchor at all; a swapped call to another helper with the
  same arity (helpers are g1..gN); the Electron main process (only bytecode ships: its i18n and bridge channel
  names and visible strings are recorded, its logic is not).
"""
from __future__ import annotations

import argparse
import base64
import collections
import difflib
import fcntl
import gzip
import hashlib
import json
import os
import plistlib
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import zlib

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
HOME = os.path.expanduser("~")
RE_ROOT = os.path.join(HOME, ".claude-native/re")
SNAP = os.path.join(REPO, "design/snapshot")
PORTED = os.path.join(REPO, "design/re/ported.json")
OVERRIDES = os.path.join(REPO, "design/re/ported.overrides.json")
REPORT_DIR = os.path.join(REPO, "docs/re/snapshot")
JS_DIR = os.path.join(REPO, "tools/re/js")
SWIFT_DIR = os.path.join(REPO, "app/Sources")
SCHEMA = 1
KINDS = ["i18n", "class", "text", "svg", "attr", "id", "ipc", "cssvar"]
SPREAD = 12          # an anchor in more units than this is too generic to say "this unit is ported"
TEXT_CAP = 160


def log(*a):
    print(*a, file=sys.stderr, flush=True)


def jdump(o):
    return json.dumps(o, separators=(",", ":"), ensure_ascii=False, sort_keys=True)


def b64(b):
    return base64.urlsafe_b64encode(b).decode().rstrip("=")


def fingerprint(ids):
    return b64(hashlib.sha1("\n".join(ids).encode()).digest()[:8])


def anchor_id(kind, value):
    return b64(hashlib.sha1((kind + "\0" + value).encode()).digest()[:6])


# ================================================================== BUILD-BEGIN (hashed into the cache stamp)

def build_stamp():
    h = hashlib.sha1()
    h.update(open(os.path.join(JS_DIR, "extract.mjs"), "rb").read())
    src = open(os.path.abspath(__file__), encoding="utf-8").read()
    a = re.search(r"^# =+ BUILD-BEGIN", src, re.M).start()
    b = re.search(r"^# =+ BUILD-END", src, re.M).start()
    h.update(src[a:b].encode())
    return h.hexdigest()[:12]


def ensure_node():
    if not os.path.isdir(os.path.join(JS_DIR, "node_modules/acorn")):
        log("installing the parser (acorn) into tools/re/js ...")
        subprocess.run(["npm", "ci", "--no-audit", "--no-fund"], cwd=JS_DIR, check=True, capture_output=True)


def run_extract(v1, out, rename=None, workers=None):
    ensure_node()
    cmd = ["node", os.path.join(JS_DIR, "extract.mjs"), v1, out]
    if workers:
        cmd += ["--workers", str(workers)]
    if rename:
        cmd += ["--rename", str(rename[0]), rename[1]]
    subprocess.run(cmd, check=True)


CSS_NOISE = re.compile(r"\s+")


def css_rules(css_text):
    """[(context, selector, body)] with nesting of at-rules flattened into the context string."""
    out = []
    s = css_text
    n = len(s)
    i = 0

    def skip_string(i, q):
        i += 1
        while i < n and s[i] != q:
            i += 2 if s[i] == "\\" else 1
        return i + 1

    def block(i, ctx):
        # parse statements until the closing brace of this block (or end of text)
        while i < n:
            while i < n and s[i] in " \t\r\n":
                i += 1
            if i >= n or s[i] == "}":
                return i + 1
            if s.startswith("/*", i):
                i = s.find("*/", i) + 2 if s.find("*/", i) >= 0 else n
                continue
            start = i
            depth_paren = 0
            while i < n and not (s[i] in "{;}" and depth_paren == 0):
                if s[i] in "\"'":
                    i = skip_string(i, s[i])
                    continue
                if s[i] == "(":
                    depth_paren += 1
                elif s[i] == ")":
                    depth_paren -= 1
                i += 1
            head = CSS_NOISE.sub(" ", s[start:i]).strip()
            if i >= n or s[i] == "}":
                if head:
                    out.append((ctx, head, ""))
                return i + 1 if i < n else i
            if s[i] == ";":
                if head:
                    out.append((ctx, head, ""))
                i += 1
                continue
            # a block
            bstart = i + 1
            if head.startswith("@") and head.split(" ")[0].lower() in ("@media", "@supports", "@layer", "@container", "@scope", "@starting-style"):
                i = block(bstart, (ctx + " " + head).strip())
            else:
                depth, j = 1, bstart
                while j < n and depth:
                    c = s[j]
                    if c in "\"'":
                        j = skip_string(j, c)
                        continue
                    if c == "{":
                        depth += 1
                    elif c == "}":
                        depth -= 1
                    j += 1
                out.append((ctx, head, CSS_NOISE.sub(" ", s[bstart:j - 1]).strip()))
                i = j
        return i

    block(0, "")
    return out


def build_css(v1):
    vars_ = collections.defaultdict(set)
    rules = {}
    for fn in sorted(os.listdir(v1)):
        if not fn.endswith(".css"):
            continue
        text = open(os.path.join(v1, fn), encoding="utf-8", errors="ignore").read()
        for ctx, sel, body in css_rules(text):
            key = (ctx + " | " + sel).strip(" |") if ctx else sel
            rules.setdefault(key, set()).add(hashlib.sha1(body.encode()).hexdigest()[:10])
            for m in re.finditer(r"(--[\w-]+)\s*:\s*([^;]+)", body):
                vars_[m.group(1)].add(m.group(2).strip()[:200])
    return vars_, {k: ",".join(sorted(v)) for k, v in rules.items()}


def asset_name(rel):
    # name-<8 char build hash>.ext -> name.ext
    d, f = os.path.split(rel)
    m = re.match(r"^(.*)-[A-Za-z0-9_-]{8}(\.[A-Za-z0-9]+)$", f)
    return os.path.join(d, m.group(1) + m.group(2)) if m else rel


def build_files(ver_dir):
    out = []
    ion = os.path.join(ver_dir, "ion")
    for root, dirs, files in os.walk(ion):
        for f in files:
            full = os.path.join(root, f)
            rel = os.path.relpath(full, ion)
            if f.endswith((".js", ".css")) and rel.startswith("assets/v1"):
                continue
            if f == ".claude-app-version" or f == ".DS_Store":
                continue
            data = open(full, "rb").read()
            out.append({"p": "ion/" + asset_name(rel), "h": hashlib.sha1(data).hexdigest()[:10], "z": len(data)})
    res = os.path.join(ver_dir, "app/resources")
    for root, dirs, files in os.walk(res):
        for f in files:
            full = os.path.join(root, f)
            rel = os.path.relpath(full, res)
            if rel.startswith("i18n/") and f != "en-US.json":
                continue
            if f == ".DS_Store":
                continue
            data = open(full, "rb").read()
            out.append({"p": "app/" + rel, "h": hashlib.sha1(data).hexdigest()[:10], "z": len(data)})
    pj = os.path.join(ver_dir, "app/package.json")
    if os.path.exists(pj):
        data = open(pj, "rb").read()
        out.append({"p": "app/package.json", "h": hashlib.sha1(data).hexdigest()[:10], "z": len(data)})
    return sorted(out, key=lambda r: (r["p"], r["h"]))


EIPC = re.compile(rb"\$eipc_message\$_[0-9a-fA-F-]{36}_\$_([A-Za-z0-9_.$-]+)")
ASCII_RUN = re.compile(rb"[\x20-\x7e]{12,}")


def build_main(ver_dir):
    """Bridge channel names and product text of the Electron main process (only bytecode ships)."""
    base = os.path.join(ver_dir, "app/compile-cache")
    ipc, text = set(), set()
    if not os.path.isdir(base):
        return []
    for root, dirs, files in os.walk(base):
        for f in sorted(files):
            if not f.endswith(".jsc"):
                continue
            data = open(os.path.join(root, f), "rb").read()
            for m in EIPC.finditer(data):
                ipc.add(m.group(1).decode().replace("_$_", "."))
            for m in ASCII_RUN.finditer(data):
                t = m.group(0).decode()
                if " " in t and re.match(r"^[A-Z][^{};=<>]*[.?!:]$", t.strip()) and len(t.split()) >= 4 and "$eipc" not in t:
                    text.add(t.strip()[:TEXT_CAP])
    rows = [{"k": "ipc", "v": v} for v in ipc] + [{"k": "text", "v": v} for v in text]
    return sorted(rows, key=lambda r: (r["k"], r["v"]))


def build_snapshot(ver_dir, out_dir, cache_db, version, verbose=True, rename=None):
    """Extract, aggregate and write the snapshot files into out_dir and the body cache into cache_db."""
    t0 = time.time()
    ion = os.path.join(ver_dir, "ion")
    v1 = rename[1] if rename else os.path.join(ion, "assets/v1")
    raw = tempfile.NamedTemporaryFile(suffix=".jsonl", delete=False)
    raw.close()
    try:
        if rename:
            # the renamed copy needs the unrenamed files to exist too: rename writes every chunk into rename[1]
            os.makedirs(rename[1], exist_ok=True)
            run_extract(os.path.join(ion, "assets/v1"), raw.name, rename=rename)
        else:
            run_extract(v1, raw.name)
        if verbose:
            log(f"  extract {time.time() - t0:.1f}s")
        anchors = {}       # id -> (kind, value, msg)
        units = {}         # fp -> [anchor ids, set(hashes), count]
        rows = []          # cache rows
        chunks = []
        seen = set()
        anchorless = 0
        for line in open(raw.name, encoding="utf-8"):
            if not line.strip():
                continue
            r = json.loads(line)
            if r["t"] == "chunk":
                chunks.append((r["c"], r["f"], r["skipped"], r["units"], jdump(r["imports"]), jdump(r["exports"]), r["size"]))
                anchorless += r["skipped"]
                continue
            ids = set()
            for kind, value in r["a"]:
                msg = None
                if kind == "i18n":
                    iid, msg, _d = json.loads(value)
                    value = iid
                elif kind == "text":
                    value = value[:TEXT_CAP]
                aid = anchor_id(kind, value)
                prev = anchors.get(aid)
                if prev is None or (msg is not None and prev[2] is not None and msg < prev[2]):
                    anchors[aid] = (kind, value, msg)
                ids.add(aid)
            ids = sorted(ids)
            fp = fingerprint(ids)
            u = units.get(fp)
            if u is None:
                units[fp] = u = [ids, set(), 0]
            u[1].add(r["h"][:8])
            u[2] += 1
            key = (fp, r["h"][:8], r["c"])
            if key not in seen:
                seen.add(key)
                rows.append((fp, r["h"][:8], r["c"], r["f"], jdump(r["d"]), zlib.compress(r["b"].encode(), 6)))
        if verbose:
            log(f"  aggregate {time.time() - t0:.1f}s  units={len(units)} anchors={len(anchors)}")

        files = {}
        by_kind = collections.defaultdict(list)
        for aid, (kind, value, msg) in anchors.items():
            by_kind[kind].append((value, msg))
        for kind in KINDS:
            # the anchor id is derived from kind and value, so it is not stored; i18n lines are [id, message]
            rows_k = sorted(by_kind.get(kind, []))
            files[f"anchors-{kind}.jsonl"] = [jdump([v, m] if m is not None else v) for v, m in rows_k]
        # one line per unit fingerprint: [anchor ids joined by space, body hashes joined by space, copies if > 1];
        # the fingerprint itself is derived from the anchor ids, so it is not stored
        feat = []
        for fp, u in units.items():
            row = [" ".join(u[0]), " ".join(sorted(u[1]))] + ([u[2]] if u[2] > 1 else [])
            feat.append(jdump(row))
        files["features.jsonl"] = sorted(feat)

        vars_, rules = ({}, {}) if rename else build_css(v1)
        files["css-vars.jsonl"] = [jdump({"n": n, "v": sorted(v)}) for n, v in sorted(vars_.items())]
        files["css-rules.jsonl"] = [jdump([sel, h]) for sel, h in sorted(rules.items())]
        files["files.jsonl"] = [jdump(r) for r in build_files(ver_dir)] if not rename else []
        i18n_app = os.path.join(ver_dir, "app/resources/i18n/en-US.json")
        files["main-i18n.jsonl"] = ([jdump({"id": k, "m": v}) for k, v in sorted(json.load(open(i18n_app)).items())] if os.path.exists(i18n_app) and not rename else [])
        files["main.jsonl"] = [jdump(r) for r in build_main(ver_dir)] if not rename else []
        meta = {"app": "Claude.app", "version": version, "schema": SCHEMA, "stamp": build_stamp(),
                "units": len(units), "unit_instances": sum(u[2] for u in units.values()), "anchorless_units": anchorless,
                "chunks": len(chunks), "anchors": {k: len(v) for k, v in sorted(by_kind.items())}}
        files["meta.json"] = [json.dumps(meta, indent=1, sort_keys=True, ensure_ascii=False)]
        write_files(out_dir, files)

        if cache_db:
            if os.path.exists(cache_db):
                os.remove(cache_db)
            db = sqlite3.connect(cache_db)
            db.execute("create table units(fp text, h text, chunk text, file text, names text, body blob)")
            db.execute("create table chunks(chunk text, file text, skipped int, units int, imports text, exports text, size int)")
            db.executemany("insert into units values(?,?,?,?,?,?)", rows)
            db.executemany("insert into chunks values(?,?,?,?,?,?,?)", chunks)
            db.execute("create index u_fp on units(fp)")
            db.execute("create index u_chunk on units(chunk)")
            db.execute("create index c_chunk on chunks(chunk)")
            db.commit()
            db.close()
        if verbose:
            log(f"  total {time.time() - t0:.1f}s")
        return meta
    finally:
        os.unlink(raw.name)


def write_files(out_dir, files):
    if os.path.isdir(out_dir):
        shutil.rmtree(out_dir)
    os.makedirs(out_dir)
    for name, lines in files.items():
        with open(os.path.join(out_dir, name), "w", encoding="utf-8", newline="\n") as f:
            f.write("\n".join(lines) + ("\n" if lines else ""))

# ================================================================== BUILD-END


# ---------------------------------------------------------------- version dirs and caches

def version_dir(version):
    return os.path.join(RE_ROOT, version)


def cache_paths(vdir):
    c = os.path.join(vdir, "snapshot-cache")
    return c, os.path.join(c, "snapshot"), os.path.join(c, "units.sqlite")


def source_signature(vdir):
    """Cheap fingerprint of an unpacked version folder (file count, sizes, newest mtime): a folder that was
    edited after its cache was built (only ever a hand-made test copy) must not reuse the cache."""
    n = size = 0
    newest = 0.0
    for sub in ("ion/assets/v1", "app/resources/i18n"):
        d = os.path.join(vdir, sub)
        if os.path.isdir(d):
            for e in os.scandir(d):
                st = e.stat()
                n += 1
                size += st.st_size
                newest = max(newest, st.st_mtime)
    return f"{n}:{size}:{newest}"


def ensure_built(vdir, version, force=False):
    """The snapshot of an unpacked version dir, from the per-version cache when its stamp still matches."""
    cdir, sdir, db = cache_paths(vdir)
    stamp = build_stamp()
    mp = os.path.join(sdir, "meta.json")
    sigp = os.path.join(cdir, "source.sig")
    sig = source_signature(vdir)
    if not force and os.path.exists(mp) and os.path.exists(db) and os.path.exists(sigp):
        m = json.load(open(mp))
        if m.get("stamp") == stamp and m.get("version") == version and open(sigp).read() == sig:
            return sdir, db, True
    os.makedirs(cdir, exist_ok=True)
    build_snapshot(vdir, sdir, db, version)
    open(sigp, "w").write(sig)
    return sdir, db, False


def read_app_version(app):
    with open(os.path.join(app, "Contents/Info.plist"), "rb") as f:
        return plistlib.load(f)["CFBundleShortVersionString"]


def unpack_if_new(app):
    v = read_app_version(app)
    vdir = version_dir(v)
    if not os.path.isdir(os.path.join(vdir, "ion")):
        log(f"unpacking Claude.app {v} with update.sh --unpack-only")
        subprocess.run(["bash", os.path.join(REPO, "tools/re/update.sh"), "--unpack-only", app], check=True)
    return v, vdir


# ---------------------------------------------------------------- loading a snapshot

class Snap:
    def __init__(self, d):
        self.dir = d
        self.meta = json.load(open(os.path.join(d, "meta.json")))
        self.units = {}        # fingerprint -> (anchor ids, body hashes, copies)
        for line in open(os.path.join(d, "features.jsonl"), encoding="utf-8"):
            r = json.loads(line)
            ids = r[0].split(" ")
            self.units[fingerprint(ids)] = (ids, r[1].split(" "), r[2] if len(r) > 2 else 1)
        self.anchors = {}      # id -> (kind, value, msg)
        for k in KINDS:
            p = os.path.join(d, f"anchors-{k}.jsonl")
            if os.path.exists(p):
                for line in open(p, encoding="utf-8"):
                    r = json.loads(line)
                    v, m = (r[0], r[1]) if isinstance(r, list) else (r, None)
                    self.anchors[anchor_id(k, v)] = (k, v, m)
        self.by_value = {(k, v): i for i, (k, v, m) in self.anchors.items()}
        self._au = None

    def rows(self, name):
        p = os.path.join(self.dir, name)
        return [json.loads(x) for x in open(p, encoding="utf-8")] if os.path.exists(p) else []

    def anchor_units(self):
        if self._au is None:
            au = collections.defaultdict(set)
            for fp, (ids, _h, _n) in self.units.items():
                for a in ids:
                    au[a].add(fp)
            self._au = au
        return self._au

    def label(self, aid):
        k, v, m = self.anchors.get(aid, ("?", aid, None))
        return k, (m if m is not None else v)


def get_body(db_path, fp, h):
    if not db_path or not os.path.exists(db_path):
        return None
    db = sqlite3.connect(db_path)
    try:
        r = db.execute("select body, chunk, file from units where fp=? and h=? limit 1", (fp, h)).fetchone()
    finally:
        db.close()
    return (zlib.decompress(r[0]).decode(), r[1], r[2]) if r else None


def unit_rows(db_path, fp):
    if not db_path or not os.path.exists(db_path):
        return []
    db = sqlite3.connect(db_path)
    try:
        return db.execute("select h, chunk, file, names from units where fp=?", (fp,)).fetchall()
    finally:
        db.close()


def pretty(body):
    """One statement or argument per line, string aware. For diff display only."""
    out, cur, i, n = [], [], 0, len(body)
    while i < n:
        c = body[i]
        if c in "\"'`":
            j = i + 1
            while j < n and body[j] != c:
                j += 2 if body[j] == "\\" else 1
            cur.append(body[i:j + 1])
            i = j + 1
            continue
        if c == "}":
            if cur:
                out.append("".join(cur))
                cur = []
            cur.append("}")
        elif c in ";,{":
            cur.append(c)
            out.append("".join(cur))
            cur = []
        else:
            cur.append(c)
        i += 1
    if cur:
        out.append("".join(cur))
    return [x for x in out if x]


def window(a, b, ctx=28, width=150):
    """The two strings cut to the region where they differ (common prefix and suffix dropped), with context."""
    p = 0
    while p < min(len(a), len(b)) and a[p] == b[p]:
        p += 1
    q = 0
    while q < min(len(a), len(b)) - p and a[-1 - q] == b[-1 - q]:
        q += 1
    def cut(x):
        lo, hi = max(0, p - ctx), min(len(x), len(x) - q + ctx)
        t = ("..." if lo > 0 else "") + x[lo:hi] + ("..." if hi < len(x) else "")
        return t if len(t) <= width else t[:width - 3] + "..."
    return cut(a), cut(b)


def body_diff(old, new, limit=14, width=150):
    d = [x for x in difflib.unified_diff(pretty(old), pretty(new), n=0, lineterm="") if not x.startswith(("---", "+++", "@@"))]
    out, i = [], 0
    while i < len(d):
        j = i
        while j < len(d) and d[j].startswith("-"):
            j += 1
        k = j
        while k < len(d) and d[k].startswith("+"):
            k += 1
        if j > i and k - j == j - i:       # a block of replaced lines: show each pair around its difference
            for m in range(j - i):
                x, y = window(d[i + m][1:], d[j + m][1:], width=width)
                out += ["-" + x, "+" + y]
            i = k
        else:
            out.append(d[i][:width] + ("..." if len(d[i]) > width else ""))
            i += 1
    if len(out) > limit:
        n = len(out) - limit
        out = out[:limit] + [f"... {n} more changed lines"]
    return out


# ---------------------------------------------------------------- provenance (ours)

def load_ported(path=PORTED):
    if not os.path.exists(path):
        return None
    return json.load(open(path))


SWIFT_QUOTED = re.compile(r'"((?:[^"\\]|\\.)*)"|`([^`]*)`')
BACKTICK_NAME = re.compile(r"`([A-Za-z_$][\w$]{1,7})`")
CHUNK_ID = re.compile(r"(?<![\w-])((?:c[0-9a-f]{8})|(?:shared-\d+)|(?:shared-frame)|(?:vendor-[a-z]+))(?![\w])")
TOKEN = re.compile(r"[A-Za-z0-9+/_.=:-]+")


def swift_files():
    out = []
    for root, dirs, files in os.walk(SWIFT_DIR):
        dirs[:] = [d for d in dirs if d not in (".build", "Generated")]
        for f in files:
            if f.endswith(".swift"):
                out.append(os.path.join(root, f))
    return sorted(out)


def resolve_name(db, chunk, name):
    """Fingerprints of the units in `chunk` that declare `name`, directly or through an import."""
    fps = set()

    def declared(ch, nm):
        res = set()
        for fp, names in db.execute("select fp, names from units where chunk=?", (ch,)):
            if nm in json.loads(names):
                res.add(fp)
        return res

    fps |= declared(chunk, name)
    if fps:
        return fps
    row = db.execute("select imports from chunks where chunk=? limit 1", (chunk,)).fetchone()
    if row:
        imp = json.loads(row[0]).get(name)
        if imp:
            src = re.sub(r"\.js$", "", os.path.basename(imp[0]))
            src = re.sub(r"-[A-Za-z0-9_-]{8}$", "", src)
            ex = db.execute("select exports from chunks where chunk=? limit 1", (src,)).fetchone()
            if ex:
                local = json.loads(ex[0]).get(imp[1])
                if local:
                    fps |= declared(src, local)
    return fps


def scan_swift(snap, db_path):
    """Citations of the original found in the Swift sources: [{f, l, via, c, anchors:[ids], units:[fps]}]."""
    by_value = snap.by_value
    msg_index = collections.defaultdict(list)   # message text -> anchor ids (i18n and text anchors)
    for aid, (k, v, m) in snap.anchors.items():
        if k == "i18n" and m:
            msg_index[m].append(aid)
        elif k == "text":
            msg_index[v].append(aid)
    tok_index = collections.defaultdict(set)
    class_tokens = {}
    for aid, (k, v, m) in snap.anchors.items():
        if k == "class":
            ts = v.split()
            class_tokens[aid] = frozenset(ts)
            for t in ts:
                tok_index[t].add(aid)
    path_index = {}
    for aid, (k, v, m) in snap.anchors.items():
        if k == "svg":
            for p in re.findall(r"\bd=['\"]([^'\"]+)['\"]", v) + ([v] if not v.startswith("data:") else []):
                path_index[re.sub(r"\s+", " ", p.strip())] = aid
    cvars = {r["n"] for r in snap.rows("css-vars.jsonl")}
    db = sqlite3.connect(db_path) if db_path and os.path.exists(db_path) else None
    chunk_set = set()
    if db:
        chunk_set = {r[0] for r in db.execute("select distinct chunk from chunks")}
    cites = {}

    def add(path, line, via, c, anchors=(), units=()):
        key = (path, via, c)
        e = cites.get(key)
        if e is None:
            cites[key] = {"f": path, "l": line, "via": via, "c": c, "anchors": sorted(set(anchors)), "units": sorted(set(units))}
        else:
            e["anchors"] = sorted(set(e["anchors"]) | set(anchors))
            e["units"] = sorted(set(e["units"]) | set(units))

    unresolved = []
    for full in swift_files():
        rel = os.path.relpath(full, REPO)
        text = open(full, encoding="utf-8", errors="ignore").read().splitlines()
        file_chunks = []
        file_names = []
        for ln, line in enumerate(text, 1):
            stripped = line.strip()
            is_comment = stripped.startswith("//")
            # 1. stable ids and names anywhere on the line
            for m in TOKEN.finditer(line):
                t = m.group(0).strip(".:-/=_")
                if len(t) < 5:
                    continue
                for cand in {t, t.split("=", 1)[-1], t.split("=", 1)[0]}:
                    for kind in ("i18n", "id", "ipc", "cssvar"):
                        aid = by_value.get((kind, cand))
                        if aid and (kind != "id" or "_" in cand):
                            add(rel, ln, kind, cand, anchors=[aid])
                    if cand in cvars:
                        add(rel, ln, "cssvar", cand)
                    if cand.startswith(("data-", "aria-")) or cand.startswith("role="):
                        for k2 in (cand,):
                            aid = by_value.get(("attr", k2))
                            if aid:
                                add(rel, ln, "attr", k2, anchors=[aid])
            # 2. quoted strings: class strings, svg paths, product text
            for m in SWIFT_QUOTED.finditer(line):
                s = m.group(1) if m.group(1) is not None else m.group(2)
                s = s.replace('\\"', '"').strip()
                if not s:
                    continue
                toks = s.split()
                if len(toks) >= 3:
                    key = " ".join(sorted(set(toks)))
                    aid = by_value.get(("class", key))
                    if aid:
                        add(rel, ln, "class", key, anchors=[aid])
                    else:
                        ts = set(toks)
                        cands = None
                        for t in ts:
                            cs = tok_index.get(t)
                            if cs is None:
                                cands = set()
                                break
                            cands = set(cs) if cands is None else cands & cs
                        if cands and len(cands) <= 5 and len(ts) >= 4:
                            add(rel, ln, "class", key, anchors=cands)
                norm = re.sub(r"\s+", " ", s)
                if norm in path_index:
                    add(rel, ln, "svg", norm[:60], anchors=[path_index[norm]])
                if not is_comment and (len(s) >= 8 and " " in s) and s in msg_index:
                    add(rel, ln, "text", s[:80], anchors=msg_index[s])
            # 3. chunk ids and minified names, from comments
            if is_comment:
                for m in CHUNK_ID.finditer(line):
                    if m.group(1) in chunk_set:
                        file_chunks.append((m.group(1), ln))
                for m in BACKTICK_NAME.finditer(line):
                    file_names.append((m.group(1), ln))
        for ch, ln in file_chunks:
            found = set()
            for nm, nl in file_names:
                if db:
                    found |= resolve_name(db, ch, nm)
            if found:
                add(rel, ln, "name", ch, units=found)
            elif db:
                us = {r[0] for r in db.execute("select distinct fp from units where chunk=?", (ch,))}
                if us and len(us) <= 12:
                    add(rel, ln, "chunk", ch, units=us)
                else:
                    unresolved.append({"f": rel, "l": ln, "c": ch, "why": f"chunk has {len(us)} anchored units and no cited name resolves in it"})
    return list(cites.values()), unresolved


def apply_overrides(snap, cites):
    if not os.path.exists(OVERRIDES):
        return []
    bad = []
    for o in json.load(open(OVERRIDES)).get("entries", []):
        kind, _, value = o["anchor"].partition(":")
        aid = snap.by_value.get((kind, value))
        if kind == "unit":
            cites.append({"f": o["swift"], "l": o.get("line", 0), "via": "override", "c": o["anchor"], "anchors": [], "units": [value]})
        elif aid:
            cites.append({"f": o["swift"], "l": o.get("line", 0), "via": "override", "c": o["anchor"], "anchors": [aid], "units": []})
        else:
            bad.append(o["anchor"])
    return bad


def make_ported(snap, db_path, version, previous=None):
    cites, unresolved = scan_swift(snap, db_path)
    bad = apply_overrides(snap, cites)
    # carry over: a citation by chunk or minified name of an older build resolves to nothing in this one;
    # keep what it resolved to before (fingerprints are stable across builds), as long as the Swift text still cites it
    carried = 0
    if previous:
        have = {(c["f"], c["via"], c["c"]) for c in cites}
        old = {(c["f"], c["via"], c["c"]): c for c in previous.get("citations", [])}
        for u in list(unresolved):
            for (f, via, c), oc in old.items():
                if f == u["f"] and c == u["c"] and via in ("name", "chunk") and (f, via, c) not in have:
                    oc = dict(oc)
                    oc["l"] = u["l"]
                    oc["carried"] = True
                    cites.append(oc)
                    unresolved.remove(u)
                    carried += 1
                    break
        have = {(c["f"], c["via"], c["c"]) for c in cites}
        for key, oc in old.items():
            if key not in have and oc.get("via") in ("name", "chunk") and os.path.exists(os.path.join(REPO, oc["f"])):
                txt = open(os.path.join(REPO, oc["f"]), encoding="utf-8", errors="ignore").read()
                if oc["c"] in txt:
                    oc = dict(oc)
                    oc["carried"] = True
                    cites.append(oc)
                    carried += 1
    cites.sort(key=lambda c: (c["f"], c["l"], c["via"], c["c"]))
    anchors, units = collections.defaultdict(list), collections.defaultdict(list)
    for c in cites:
        ref = [c["f"], c["l"]]
        for a in c["anchors"]:
            if ref not in anchors[a]:
                anchors[a].append(ref)
        for u in c["units"]:
            if ref not in units[u]:
                units[u].append(ref)
    return {"snapshot": version, "doc": "Generated by tools/re/snapshot.py ported from app/Sources and design/re/ported.overrides.json. Maps anchors and unit fingerprints of the snapshot to the Swift files and lines that cite them. Not hand-edited.",
            "anchors": dict(sorted(anchors.items())), "units": dict(sorted(units.items())),
            "citations": cites, "unresolved": unresolved, "unknown_overrides": bad, "carried": carried}


# ---------------------------------------------------------------- diff

def jaccard(a, b):
    if not a or not b:
        return 0.0
    i = len(a & b)
    return i / (len(a) + len(b) - i)


def diff_snapshots(old, new):
    """Units: same / body-changed / anchors-changed (paired) / added / removed."""
    ou, nu = old.units, new.units
    same, body_changed = 0, []
    removed, added = [], []
    for fp in ou:
        if fp in nu:
            if sorted(ou[fp][1]) == sorted(nu[fp][1]) and ou[fp][2] == nu[fp][2]:
                same += 1
            else:
                body_changed.append(fp)
        else:
            removed.append(fp)
    for fp in nu:
        if fp not in ou:
            added.append(fp)
    # pair removed and added by anchor overlap; match against the largest anchor sets first
    inv = collections.defaultdict(list)
    for fp in added:
        for a in nu[fp][0]:
            inv[a].append(fp)
    pairs, taken_new = [], set()
    cands = []
    for fp in removed:
        a = set(ou[fp][0])
        score = collections.Counter()
        for x in a:
            if len(inv.get(x, ())) <= 40:
                for nf in inv.get(x, ()):
                    score[nf] += 1
        for nf, inter in score.items():
            j = inter / (len(a) + len(nu[nf][0]) - inter)
            if j >= 0.5:
                cands.append((j, fp, nf))
    cands.sort(key=lambda t: (-t[0], t[1], t[2]))
    taken_old = set()
    for j, fp, nf in cands:
        if fp in taken_old or nf in taken_new:
            continue
        taken_old.add(fp)
        taken_new.add(nf)
        pairs.append((fp, nf, j))
    removed = [f for f in removed if f not in taken_old]
    added = [f for f in added if f not in taken_new]
    # second pass for units whose few anchors were all edited (a lone svg path, one class string): no anchor is
    # shared, so pair by the similarity of the anchor texts, among units with the same kinds of anchors
    def sig(snap, fp):
        items = sorted(snap.label(a) for a in snap.units[fp][0])
        return tuple(k for k, _v in items), " | ".join(str(v) for _k, v in items)
    buckets = collections.defaultdict(list)
    for fp in added:
        kinds, text = sig(new, fp)
        buckets[kinds].append((fp, text))
    cands2 = []
    for fp in removed:
        kinds, text = sig(old, fp)
        if len(old.units[fp][0]) > 6 or len(buckets.get(kinds, ())) > 400:
            continue
        for nf, ntext in buckets.get(kinds, ()):
            if nf in taken_new:
                continue
            sm = difflib.SequenceMatcher(None, text[:600], ntext[:600], autojunk=False)
            if sm.real_quick_ratio() >= 0.8 and sm.quick_ratio() >= 0.8 and sm.ratio() >= 0.8:
                cands2.append((sm.ratio(), fp, nf))
    cands2.sort(key=lambda t: (-t[0], t[1], t[2]))
    for j, fp, nf in cands2:
        if fp in taken_old or nf in taken_new:
            continue
        taken_old.add(fp)
        taken_new.add(nf)
        pairs.append((fp, nf, j))
    removed = [f for f in removed if f not in taken_old]
    added = [f for f in added if f not in taken_new]
    return {"same": same, "body_changed": sorted(body_changed), "pairs": sorted(pairs), "removed": sorted(removed), "added": sorted(added)}


def dict_diff(old, new, kind):
    o = {v: (i, m) for i, (k, v, m) in old.anchors.items() if k == kind}
    n = {v: (i, m) for i, (k, v, m) in new.anchors.items() if k == kind}
    return sorted(set(n) - set(o)), sorted(set(o) - set(n)), sorted(v for v in set(o) & set(n) if o[v][1] != n[v][1])


# ---------------------------------------------------------------- report

def short(s, n=90):
    s = re.sub(r"\s+", " ", str(s)).strip()
    return s if len(s) <= n else s[:n - 3] + "..."


def visible(snap, ids, limit=4):
    """User-visible strings of a unit: messages first, then product text."""
    msgs, texts = [], []
    for a in ids:
        k, v = snap.label(a)
        if k == "i18n":
            msgs.append(v)
        elif k == "text":
            texts.append(v)
    return (msgs + texts)[:limit]


def score(snap, ids):
    s = 0
    for a in ids:
        k = snap.anchors.get(a, ("?",))[0]
        s += {"i18n": 3, "text": 1, "svg": 2, "class": 1, "attr": 1, "ipc": 2, "id": 1, "cssvar": 1}.get(k, 0)
    return s


def kind_counts(snap, ids):
    c = collections.Counter(snap.anchors.get(a, ("?",))[0] for a in ids)
    return ", ".join(f"{n} {k}" for k, n in sorted(c.items(), key=lambda t: (-t[1], t[0])))


def port_refs(ported, snap, fp, ids):
    refs = []
    if not ported:
        return refs
    au = snap.anchor_units()
    for r in ported["units"].get(fp, []):
        refs.append(r)
    for a in ids:
        if a in ported["anchors"] and len(au.get(a, ())) <= SPREAD:
            refs.extend(ported["anchors"][a])
    seen, out = set(), []
    for r in refs:
        t = (r[0], r[1])
        if t not in seen:
            seen.add(t)
            out.append(r)
    return sorted(out)


def fmt_refs(refs, n=4):
    s = ", ".join(f"{r[0]}:{r[1]}" for r in refs[:n])
    return s + (f" (+{len(refs) - n} more)" if len(refs) > n else "")


def report(old, new, old_db, new_db, ported, old_ver, new_ver, max_changed=40, max_groups=25):
    D = diff_snapshots(old, new)
    L = []
    add = L.append
    port_changed = []     # (kind, old_fp, new_fp, refs)
    for fp in D["body_changed"]:
        refs = port_refs(ported, old, fp, old.units[fp][0])
        if refs:
            port_changed.append(("body", fp, fp, refs))
    for fo, fn, j in D["pairs"]:
        refs = port_refs(ported, old, fo, old.units[fo][0]) or port_refs(ported, new, fn, new.units[fn][0])
        if refs:
            port_changed.append(("anchors", fo, fn, refs))
    for fp in D["removed"]:
        refs = port_refs(ported, old, fp, old.units[fp][0])
        if refs:
            port_changed.append(("removed", fp, None, refs))
    for fp in D["added"]:
        refs = port_refs(ported, new, fp, new.units[fp][0])
        if refs:
            port_changed.append(("added", None, fp, refs))

    # vanished anchors that Clust cites
    vanished = []
    if ported:
        for a, refs in ported["anchors"].items():
            if a in old.anchors and a not in new.anchors:
                k, v = old.label(a)
                vanished.append((k, v, refs))
    covered = {(r[0], r[1]) for t in port_changed for r in t[3]}
    vanished = [t for t in vanished if not all((r[0], r[1]) in covered for r in t[2])]
    css_o = {r["n"]: r["v"] for r in old.rows("css-vars.jsonl")}
    css_n = {r["n"]: r["v"] for r in new.rows("css-vars.jsonl")}
    css_changed = sorted(n for n in css_o if n in css_n and css_o[n] != css_n[n])
    css_added, css_removed = sorted(set(css_n) - set(css_o)), sorted(set(css_o) - set(css_n))

    n_added_units = len(D["added"])
    n_removed_units = len(D["removed"])
    verdict = (f"{len(port_changed) + len(vanished)} changed thing{'s' if len(port_changed) + len(vanished) != 1 else ''} touch what Clust ported, "
               f"{n_added_units} new unit{'s' if n_added_units != 1 else ''}, {n_removed_units} removed.")
    if not (port_changed or vanished or D["body_changed"] or D["pairs"] or D["added"] or D["removed"]):
        verdict = "Nothing changed in the units, strings and styles of Claude.app."

    add(f"# Claude.app {old_ver} -> {new_ver}: snapshot check")
    add("")
    add(f"**{verdict}**")
    add("")
    add(f"Snapshot {old_ver} ({old.meta['units']} units) against installed {new_ver} ({new.meta['units']} units). "
        f"Unchanged: {D['same']}. Body changed, same anchors: {len(D['body_changed'])}. Anchors changed (paired): {len(D['pairs'])}. "
        f"New: {n_added_units}. Removed: {n_removed_units}.")
    add("")

    # ---- 1. changed things that Clust ported
    add(f"## Changed things Clust ported ({len(port_changed) + len(vanished)})")
    add("")
    if not port_changed and not vanished:
        add("None. No unit or anchor cited from the Swift sources changed.")
    order = {"body": 0, "anchors": 1, "removed": 2, "added": 3}
    port_changed.sort(key=lambda t: (order[t[0]], -score(new if t[2] else old, (new if t[2] else old).units[t[2] or t[1]][0]), t[1] or "", t[2] or ""))
    for kind, fo, fn, refs in port_changed[:max_changed]:
        snap = new if fn else old
        ids = snap.units[fn or fo][0]
        vis = visible(snap, ids, 3)
        title = "; ".join(f'"{short(v, 50)}"' for v in vis) or "; ".join(f"{k} {short(v, 40)}" for k, v in sorted(snap.label(a) for a in ids)[:2])
        add(f"### {title}")
        add(f"- Change: {'body changed' if kind == 'body' else 'anchors changed' if kind == 'anchors' else 'removed' if kind == 'removed' else 'new, matches a cited anchor'}. Anchor set: {kind_counts(snap, ids)}.")
        add(f"- Swift: {fmt_refs(refs)}")
        if kind == "body":
            oh = set(old.units[fo][1]) - set(new.units[fn][1])
            nh = set(new.units[fn][1]) - set(old.units[fo][1])
            pairs = []
            for a in sorted(oh):
                ob = get_body(old_db, fo, a)
                if not ob:
                    continue
                best = None
                for b in sorted(nh):
                    nb = get_body(new_db, fn, b)
                    if nb:
                        r = difflib.SequenceMatcher(None, ob[0][:4000], nb[0][:4000], autojunk=False).quick_ratio()
                        if best is None or r > best[0]:
                            best = (r, nb[0])
                pairs.append((ob[0], best[1] if best else ""))
            if not oh and nh:
                pairs = [("", get_body(new_db, fn, sorted(nh)[0])[0])] if get_body(new_db, fn, sorted(nh)[0]) else []
            for ob, nb in pairs[:2]:
                add("```diff")
                L.extend(body_diff(ob, nb))
                add("```")
            if not pairs:
                add("- Old body not on disk (version folder gone): body hash differs only.")
        elif kind == "anchors":
            oa, na = set(old.units[fo][0]), set(new.units[fn][0])
            add("```diff")
            gone, came = sorted(old.label(a) for a in oa - na), sorted(new.label(a) for a in na - oa)
            used = set()
            for k, v in gone[:8]:
                mate = next((i for i, (k2, v2) in enumerate(came) if k2 == k and i not in used and len(v) > 100), None)
                if mate is not None:
                    used.add(mate)
                    x, y = window(str(v), str(came[mate][1]), width=110)
                    add(f"- {k}: {x}")
                    add(f"+ {k}: {y}")
                else:
                    add(f"- {k}: {short(v, 100)}")
            for i, (k, v) in enumerate(came[:8]):
                if i not in used:
                    add(f"+ {k}: {short(v, 100)}")
            add("```")
            ob = get_body(old_db, fo, old.units[fo][1][0])
            nb = get_body(new_db, fn, new.units[fn][1][0])
            if ob and nb:
                bd = body_diff(ob[0], nb[0], limit=8)
                if bd:
                    add("```diff")
                    L.extend(bd)
                    add("```")
        add("")
    if len(port_changed) > max_changed:
        add(f"... and {len(port_changed) - max_changed} more ported units changed.")
        add("")
    if vanished:
        add("### Anchors that Clust cites and that no longer exist")
        for k, v, refs in sorted(vanished, key=lambda t: (t[0], t[1]))[:30]:
            add(f"- {k} `{short(v, 70)}`: {fmt_refs(refs, 2)}")
        add("")

    # ---- 2. new features not in Clust
    ported_new = {t[2] for t in port_changed if t[2]}
    cand = [fp for fp in D["added"] if fp not in ported_new]
    groups = collections.defaultdict(list)
    for fp in cand:
        rows = unit_rows(new_db, fp)
        key = rows[0][1] if rows else "?"
        groups[key].append(fp)
    ranked = []
    for ch, fps in groups.items():
        sc = sum(score(new, new.units[f][0]) for f in fps)
        ranked.append((sc, ch, fps))
    ranked.sort(key=lambda t: (-t[0], t[1]))
    add(f"## New features not in Clust ({len(cand)} units in {len(ranked)} areas)")
    add("")
    if not ranked:
        add("None.")
        add("")
    for sc, ch, fps in ranked[:max_groups]:
        allids = [a for f in fps for a in new.units[f][0]]
        strs, seen = [], set()
        for f in sorted(fps, key=lambda f: -score(new, new.units[f][0])):
            for v in visible(new, new.units[f][0], 3):
                if v not in seen:
                    seen.add(v)
                    strs.append(v)
        extra = [new.label(a) for a in allids if new.anchors.get(a, ("?",))[0] in ("ipc", "id")]
        extra = sorted({v for k, v in extra})[:4]
        add(f"- **{ch}** ({len(fps)} units, score {sc}; {kind_counts(new, allids)})")
        for v in strs[:6]:
            add(f"  - \"{short(v, 100)}\"")
        if extra:
            add(f"  - names: {', '.join('`' + short(x, 40) + '`' for x in extra)}")
    if len(ranked) > max_groups:
        rest = sum(len(f) for _s, _c, f in ranked[max_groups:])
        add(f"- ... {len(ranked) - max_groups} smaller areas with {rest} units (lowest scores).")
    add("")

    # ---- 3. removed
    add(f"## Removed things ({n_removed_units} units)")
    add("")
    rem = [fp for fp in D["removed"] if fp not in {t[1] for t in port_changed}]
    rr = sorted(rem, key=lambda f: -score(old, old.units[f][0]))
    for fp in rr[:15]:
        vis = visible(old, old.units[fp][0], 2)
        add(f"- {'; '.join(chr(34) + short(v, 70) + chr(34) for v in vis) or kind_counts(old, old.units[fp][0])}")
    if len(rr) > 15:
        add(f"- ... {len(rr) - 15} more.")
    if not rr:
        add("None.")
    add("")

    # ---- 4. other areas
    add("## Other areas")
    add("")
    ia, ir, ic = dict_diff(old, new, "i18n")
    add(f"- i18n messages: +{len(ia)}, -{len(ir)}, text changed under the same id: {len(ic)}.")
    for kind in ("class", "svg", "attr", "ipc", "id", "text"):
        a, r, _c = dict_diff(old, new, kind)
        add(f"- {kind} anchors: +{len(a)}, -{len(r)}." + (f" New: {', '.join('`' + short(x, 40) + '`' for x in a[:5])}." if kind in ("ipc", "svg") and a else ""))
    add(f"- CSS variables: +{len(css_added)}, -{len(css_removed)}, value changed {len(css_changed)}."
        + (f" Changed: {', '.join('`' + x + '`' for x in css_changed[:8])}." if css_changed else ""))
    ro, rn = dict(old.rows("css-rules.jsonl")), dict(new.rows("css-rules.jsonl"))
    add(f"- CSS rules: +{len(set(rn) - set(ro))}, -{len(set(ro) - set(rn))}, body changed {sum(1 for s in ro if s in rn and ro[s] != rn[s])}.")
    fo, fnw = {r["p"]: r["h"] for r in old.rows("files.jsonl")}, {r["p"]: r["h"] for r in new.rows("files.jsonl")}
    fa, fr = sorted(set(fnw) - set(fo)), sorted(set(fo) - set(fnw))
    fc = sorted(p for p in fo if p in fnw and fo[p] != fnw[p])
    add(f"- Files (assets, resources): +{len(fa)}, -{len(fr)}, content changed {len(fc)}." + (f" New: {', '.join('`' + x + '`' for x in fa[:6])}." if fa else ""))
    mo = {(r["k"], r["v"]) for r in old.rows("main.jsonl")}
    mn = {(r["k"], r["v"]) for r in new.rows("main.jsonl")}
    add(f"- Main process (bridge channels, text): +{len(mn - mo)}, -{len(mo - mn)}." + (f" New: {', '.join('`' + short(v, 50) + '`' for k, v in sorted(mn - mo)[:5])}." if mn - mo else ""))
    mio = {r["id"]: r["m"] for r in old.rows("main-i18n.jsonl")}
    min_ = {r["id"]: r["m"] for r in new.rows("main-i18n.jsonl")}
    add(f"- Main process i18n: +{len(set(min_) - set(mio))}, -{len(set(mio) - set(min_))}, changed {sum(1 for k in mio if k in min_ and mio[k] != min_[k])}.")
    add("")
    # ---- 5. noise
    add("## Noise")
    add("")
    add(f"Logic-only units (no anchor, only counted): {old.meta['anchorless_units']} -> {new.meta['anchorless_units']}. "
        f"Chunks: {old.meta['chunks']} -> {new.meta['chunks']}. Same fingerprint and body: {D['same']}. "
        f"Generic anchors (in more than {SPREAD} units) do not mark a unit as ported.")
    add("")
    summary = {"verdict": verdict, "ported_changed": len(port_changed) + len(vanished), "added": n_added_units, "removed": n_removed_units,
               "body_changed": len(D["body_changed"]), "paired": len(D["pairs"]), "areas": len(ranked)}
    return "\n".join(L), summary


# ---------------------------------------------------------------- commands

def resolve_target(args):
    if args.dir:
        d = os.path.abspath(args.dir.rstrip("/"))
        return os.path.basename(d), d
    app = args.app or "/Applications/Claude.app"
    return unpack_if_new(app)


def cmd_build(args):
    ver, vdir = resolve_target(args)
    sdir, db, cached = ensure_built(vdir, ver, force=args.force)
    log(f"snapshot of {ver}: {'cached' if cached else 'built'}")
    out = os.path.abspath(args.out) if args.out else SNAP
    shutil.rmtree(out, ignore_errors=True)
    shutil.copytree(sdir, out)
    size = sum(os.path.getsize(os.path.join(out, f)) for f in os.listdir(out))
    print(f"design/snapshot written for {ver}: {size / 1e6:.1f} MB in {len(os.listdir(out))} files")
    return 0


def cmd_ported(args, version=None):
    snap = Snap(SNAP)
    ver = snap.meta["version"]
    _c, _s, db = cache_paths(version_dir(ver))
    prev = load_ported()
    p = make_ported(snap, db if os.path.exists(db) else None, ver, prev)
    os.makedirs(os.path.dirname(PORTED), exist_ok=True)
    with open(PORTED, "w", encoding="utf-8") as f:
        f.write(json.dumps(p, indent=1, sort_keys=True, ensure_ascii=False) + "\n")
    via = collections.Counter(c["via"] for c in p["citations"])
    print(f"ported.json: {len(p['anchors'])} anchors and {len(p['units'])} units mapped from {len(p['citations'])} citations in "
          f"{len({c['f'] for c in p['citations']})} Swift files ({', '.join(f'{k} {v}' for k, v in sorted(via.items()))}); "
          f"{len(p['unresolved'])} unresolved, {p['carried']} carried from the previous map")
    return 0


def cmd_check(args):
    t0 = time.time()
    if not os.path.exists(os.path.join(SNAP, "meta.json")):
        print("no committed snapshot: run `tools/re/snapshot.py build` and commit design/snapshot first")
        return 2
    ver, vdir = resolve_target(args)
    old = Snap(SNAP)
    sdir, new_db, cached = ensure_built(vdir, ver)
    new = Snap(sdir)
    if old.meta["version"] == ver and old.meta["stamp"] == new.meta["stamp"] and all(
            open(os.path.join(SNAP, f), "rb").read() == open(os.path.join(sdir, f), "rb").read() for f in os.listdir(SNAP)):
        msg = f"Claude.app {ver} is the snapshot version and nothing differs ({time.time() - t0:.1f} s)."
        print(msg)
        return 0
    _c, _s, old_db = cache_paths(version_dir(old.meta["version"]))
    ported = load_ported()
    text, summary = report(old, new, old_db, new_db, ported, old.meta["version"], ver)
    if ported is None:
        text = "> design/re/ported.json is missing: run `tools/re/snapshot.py ported`; nothing is marked as ported below.\n\n" + text
    os.makedirs(REPORT_DIR, exist_ok=True)
    rp = os.path.join(REPORT_DIR, f"{old.meta['version']}-to-{ver}.md")
    open(rp, "w", encoding="utf-8").write(text + "\n")
    if args.summary:
        print(f"{summary['verdict']} Full report: {os.path.relpath(rp, REPO)}")
    else:
        print(text)
        print(f"\n(report: {os.path.relpath(rp, REPO)}, {time.time() - t0:.1f} s, snapshot {'cached' if cached else 'built'})")
    return 0


def cmd_adopt(args):
    ver, vdir = resolve_target(args)
    sdir, db, cached = ensure_built(vdir, ver)
    old = json.load(open(os.path.join(SNAP, "meta.json")))["version"] if os.path.exists(os.path.join(SNAP, "meta.json")) else None
    shutil.rmtree(SNAP, ignore_errors=True)
    shutil.copytree(sdir, SNAP)
    print(f"design/snapshot is now Claude.app {ver} (was {old}). Not committed: review `git diff --stat design/snapshot`, then commit.")
    if not args.no_ported:
        cmd_ported(args)
    return 0


def cmd_selftest(args):
    ver, vdir = resolve_target(args)
    sdir, db, _ = ensure_built(vdir, ver)
    tmp = tempfile.mkdtemp(prefix="snap-rename-")
    try:
        ok = True
        for seed in args.seeds:
            rdir = os.path.join(tmp, f"v1-{seed}")
            out = os.path.join(tmp, f"snap-{seed}")
            t = time.time()
            rdb = os.path.join(tmp, f"u-{seed}.sqlite")
            build_snapshot(vdir, out, rdb, ver, verbose=False, rename=(seed, rdir))
            # compare only the unit areas (css, files, main are not touched by renaming and not rebuilt here)
            same = True
            diffs = []
            for f in sorted(os.listdir(out)):
                if f in ("meta.json",) or f.startswith(("css-", "files", "main")):
                    continue
                if open(os.path.join(out, f), "rb").read() != open(os.path.join(sdir, f), "rb").read():
                    same = False
                    diffs.append(f)
            if not same and "features.jsonl" in diffs:
                A, B = Snap(sdir), Snap(out)
                bad = [fp for fp in A.units if fp not in B.units or A.units[fp][1] != B.units[fp][1]]
                print(f"  {len(bad)} of {len(A.units)} units differ")
                for fp in bad[:3]:
                    ob = get_body(db, fp, A.units[fp][1][0])
                    rows = unit_rows(rdb, fp)
                    nb = get_body(rdb, fp, rows[0][0]) if rows else None
                    if ob and nb:
                        print("  ", fp, "\n".join(body_diff(ob[0], nb[0], limit=6)))
            a = open(os.path.join(rdir, os.listdir(rdir)[0]), encoding="utf-8").read()[:80]
            print(f"seed {seed}: {'IDENTICAL' if same else 'DIFFERENT ' + ','.join(diffs)} ({time.time() - t:.0f} s; example renamed head: {a!r})")
            ok = ok and same
            shutil.rmtree(rdir, ignore_errors=True)
        return 0 if ok else 1
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[1], formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("cmd", choices=["build", "check", "ported", "adopt", "selftest"])
    ap.add_argument("--app", help="Claude.app path (default /Applications/Claude.app)")
    ap.add_argument("--dir", help="an unpacked version folder to use instead of the installed app (the folder name is the version)")
    ap.add_argument("--out", help="build: write here instead of design/snapshot")
    ap.add_argument("--force", action="store_true", help="build: ignore the per-version cache")
    ap.add_argument("--summary", action="store_true", help="check: print the verdict only (for drift_check.py)")
    ap.add_argument("--no-ported", action="store_true", help="adopt: do not regenerate design/re/ported.json")
    ap.add_argument("--seeds", type=int, nargs="*", default=[1, 2], help="selftest: PRNG seeds")
    args = ap.parse_args()
    os.environ["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + HOME + "/.cargo/bin:" + os.environ.get("PATH", "")
    return {"build": cmd_build, "check": cmd_check, "ported": cmd_ported, "adopt": cmd_adopt, "selftest": cmd_selftest}[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
