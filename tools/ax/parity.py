#!/usr/bin/env python3
"""Claude.app vs Clust in seconds.

    t.sh parity <area>|all     short diff table: item, Claude.app, Clust, ok/off
    t.sh dump <area>|all       what the running test copy measures (JSON), for adding items
    areas: feed composer sidebar chrome theme strings

Expected values come from the extracted Claude.app (tools/re/parity_data.py: CSS variables and
Tailwind tokens resolved the way a Mac renders them). Actual values come from the running test
copy (`dump` hook, app/Sources/ClaudeNative/ParityProbe.swift): real laid-out frames of views
tagged `.parity("name")`, the rendered pixel colour just inside a tagged frame, the semantic
colours the views use in both appearances, and the few numbers a view declares (corner radius).

Why (2026-12-03): parity was judged by eye from screenshots, once, by whichever agent happened to
look, and Claude.app updates silently moved values. Now one command prints the state of the
details that matter, and a Claude.app update is checked against the same table.

Adding an item is one line in ITEMS below (an expected function and an actual function of
(theme, dump)). A new measured thing needs `.parity("area.name")` on the view first.
"""
import json
import os
import re
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(ROOT, "tools", "re"))
sys.path.insert(0, HERE)
import parity_data as claude  # noqa: E402

TOL_PX = 0.3       # CSS px (a measured frame is good to ~0.2 at fractional zoom)
TOL_COLOR = 3      # 0..255 per channel
AREAS = ["feed", "composer", "sidebar", "chrome", "theme", "strings"]


# ---- expected: what Claude.app has ------------------------------------------------------------
def T(var):
    return lambda th, d: claude.token(var, th)


def minus(a, b):
    return lambda th, d: a(th, d) - b(th, d)


def over(fg_var, bg_var):
    """A translucent token over an opaque one, as a rendered pixel shows it."""
    def f(th, d):
        fg, bg = claude.token(fg_var, th), claude.token(bg_var, th)
        if not (isinstance(fg, str) and isinstance(bg, str)):
            return None
        r = rgba(fg)
        b = rgba(bg)
        a = r[3] / 255
        return "#%02X%02X%02XFF" % tuple(round(r[i] * a + b[i] * (1 - a)) for i in range(3))
    return f


def LIT(value):
    return lambda th, d: value


# ---- actual: what Clust draws -----------------------------------------------------------------
def F(name, key):
    return lambda th, d: (d["frames"].get(name) or {}).get(key)


def D(name, key):
    return lambda th, d: (d["declared"].get(name) or {}).get(key)


def PAD(inner, outer, axis):
    """Distance from the outer frame's edge to the inner frame's (measured padding)."""
    def f(th, d):
        i, o = d["frames"].get(inner), d["frames"].get(outer)
        return None if not (i and o) else i[axis] - o[axis]
    return f


def RATIO(num, den, key="w"):
    def f(th, d):
        n, m = d["frames"].get(num), d["frames"].get(den)
        return None if not (n and m and m[key]) else n[key] / m[key]
    return f


def PIXEL(name):
    return lambda th, d: d["pixels"].get(name)



# ---- the table --------------------------------------------------------------------------------
# (area, item, expected, actual, kind)   kind: px | le (actual must not exceed) | color | ratio
# themed items are evaluated in dark and light.
ITEMS = [
    ("feed", "user bubble radius", T("--radius-card"), D("feed.userBubble", "radius"), "px"),
    ("feed", "user bubble padding x", T("--cds-message-bubble-pad-x"), PAD("feed.userBubble.content", "feed.userBubble", "x"), "px"),
    ("feed", "user bubble padding y", T("--cds-message-bubble-pad-y"), PAD("feed.userBubble.content", "feed.userBubble", "y"), "px"),
    ("feed", "user bubble max width (share of column)", T("--cds-message-bubble-measure"), RATIO("feed.userBubble", "feed.column"), "le"),
    ("feed", "user bubble fill", over("--cds-bg-user-message", "--cds-surface-1"), PIXEL("feed.userBubble"), "color:themed"),
    ("feed", "column width (wide window, default Narrow)", T("--transcript-measure"), F("feed.column", "w"), "px"),
    ("feed", "page background", T("--cds-surface-1"), PIXEL("feed.column"), "color:themed"),
    ("composer", "radius", T("--cds-radius-composer"), D("composer.card", "radius"), "px"),
    ("composer", "fill", T("--cds-surface-popover"), PIXEL("composer.card"), "color:themed"),
    ("sidebar", "row height", T("--df-row-h"), F("sidebar.row", "h"), "px"),
    ("sidebar", "row radius", T("--df-radius-pill"), D("sidebar.row", "radius"), "px"),
    ("chrome", "header height", minus(T("--df-header-h"), T("--frame-row-line")), F("chrome.header", "h"), "px"),
]

# UI strings: (what, the string). Expected: still in Claude.app's en-US. Actual: found in the copy's AX tree.
STRINGS = [
    ("new session button", "New session"),
    ("search button", "Search"),
    ("sidebar toggle", "Hide sidebar"),
    ("back button", "Back"),
    ("forward button", "Forward"),
    ("nested fold", "Hide nested sessions"),
]


# ---- machinery --------------------------------------------------------------------------------
def rgba(h):
    h = h.lstrip("#")
    if len(h) == 6:
        h += "FF"
    return [int(h[i:i + 2], 16) for i in (0, 2, 4, 6)]


def same_color(a, b):
    x, y = rgba(a), rgba(b)
    return all(abs(x[i] - y[i]) <= TOL_COLOR for i in range(3)) and abs(x[3] - y[3]) <= 5


# Expected values the extractor cannot give: the dark dframe overrides sit behind a descendant selector
# (`[data-mode=dark] .dframe-root`) that tools/re/extract_tokens.py does not replay.
UNRELIABLE = {("--df-sidebar-bg", "dark")}


def verdict(kind, exp, act):
    if exp is None:
        return "no-expected"
    if act is None:
        return "not-measured"
    if kind.startswith("color"):
        return "ok" if same_color(exp, act) else "off"
    if kind == "le":
        return "ok" if act <= exp + 0.01 else "off"
    return "ok" if abs(exp - act) <= TOL_PX else "off"


def fmt(kind, v):
    if v is None:
        return "-"
    if kind.startswith("color"):
        return v if isinstance(v, str) else str(v)
    return ("%.2f" % v).rstrip("0").rstrip(".")


class Copy:
    """The running test copy of this checkout."""

    def __init__(self):
        pidf = os.path.join(ROOT, ".test", "pid")
        self.pid = open(pidf).read().strip() if os.path.exists(pidf) else ""
        if not self.pid or not os.path.isdir(f"/private/tmp/claude-native-test/{self.pid}"):
            sys.exit("no test copy: run tools/ax/t.sh start")

    def run(self, *cmd):
        r = subprocess.run([os.path.join(HERE, "testctl.sh"), self.pid, *cmd], capture_output=True, text=True)
        return (r.stdout + r.stderr).strip()

    def dump(self):
        out = self.run("dump")
        if not out.startswith("ok "):
            sys.exit("dump failed: " + out[:200])
        return json.loads(out[3:])


def prepare(copy):
    """A fixture chat in the copy, a wide window, so every tagged view is on screen."""
    import fixtures
    s = fixtures.KINDS["chat"]()
    s.write()
    for _ in range(40):
        if copy.run("session", s.sid).startswith("ok"):
            break
        time.sleep(0.25)
    else:
        sys.exit("fixture chat did not open (the session list may still be loading; retry)")
    copy.run("size", "1500", "900")
    return s


def measure(copy, themes):
    dumps = {}
    for th in themes:
        copy.run("theme", th)
        time.sleep(0.9)
        dumps[th] = copy.dump()
    return dumps


def table(rows):
    w = [max(len(str(r[i])) for r in rows) for i in range(5)]
    for r in rows:
        print("  ".join(str(c).ljust(w[i]) for i, c in enumerate(r)))


def area_items(area):
    return [i for i in ITEMS if i[0] == area]


def run_parity(areas):
    copy = Copy()
    prepare(copy)
    dumps = measure(copy, ["dark", "light"])
    rows = [("area", "item", "Claude.app", "Clust", "")]
    off = 0
    for area in areas:
        for _, name, exp, act, kind in area_items(area):
            themes = ["dark", "light"] if kind.endswith("themed") else ["dark"]
            for th in themes:
                d = dumps[th]
                e, a = exp(th, d), act(th, d)
                v = verdict(kind, e, a)
                off += v != "ok"
                rows.append((area, name + (f" ({th})" if len(themes) > 1 else ""), fmt(kind, e), fmt(kind, a), v))
        if area == "theme":
            for th in ["dark", "light"]:
                for var, a in sorted(dumps[th]["colors"][th].items()):
                    e = claude.token(var, th)
                    v = "skip" if (var, th) in UNRELIABLE else verdict("color", e, a)
                    off += v != "ok"
                    rows.append(("theme", f"{var} ({th})", fmt("color", e), fmt("color", a), v))
        if area == "strings":
            vals = set(claude.i18n().values())
            for what, s in STRINGS:
                present = s in vals
                shown = copy.run("find", s).startswith("ok") and not copy.run("find", s).startswith("ok 0")
                v = "ok" if present and shown else "off"
                off += v != "ok"
                rows.append(("strings", what, "in Claude.app" if present else "GONE from Claude.app", "shown" if shown else "not on screen", v))
    table(rows)
    print(f"\n{off} off of {len(rows) - 1}  (Claude.app {claude.version()}, zoom {dumps['dark']['zoom']:.3f}, window 1500x900)")
    copy.run("theme", "system")
    return 1 if off else 0


def run_dump(areas):
    copy = Copy()
    d = copy.dump()
    keep = lambda k: any(k.startswith(a + ".") or k == a for a in areas)  # noqa: E731
    out = {"zoom": d["zoom"], "appearance": d["appearance"], "window": d["window"]}
    for sect in ("frames", "pixels", "declared"):
        out[sect] = {k: v for k, v in d[sect].items() if "all" in areas or keep(k)}
    if "all" in areas or "theme" in areas:
        out["colors"] = d["colors"]
    print(json.dumps(out, indent=1, sort_keys=True))


def main():
    if len(sys.argv) < 2 or sys.argv[1] not in ("parity", "dump"):
        sys.exit(__doc__)
    arg = sys.argv[2] if len(sys.argv) > 2 else "all"
    areas = AREAS if arg == "all" else [arg]
    bad = [a for a in areas if a not in AREAS]
    if bad:
        sys.exit(f"unknown area {bad[0]}; areas: {' '.join(AREAS)} all")
    if sys.argv[1] == "dump":
        run_dump(["all"] if arg == "all" else areas)
    else:
        sys.exit(run_parity(areas))


if __name__ == "__main__":
    main()
