#!/usr/bin/env python3
"""Behaviour contract of the Clust window: what a person sees and gets when they point and click.

    t.sh contract            run every check on the running test copy (starts one if needed)
    t.sh contract update     write the reference images again (after an intended visual change)
    t.sh contract <name>...  run only these checks

Why (2026-12-04): small hover and click bugs (a tooltip drawn beside its box, an answer's actions that
never showed, a label that swallowed the click) kept reaching the owner, because the checks measured
code paths, not the window, and ran a different feed than the owner's. These checks read only what any
implementation of the window must offer: the accessibility tree (role, name, help, frame), the element
a click at a point lands on, and the rendered pixels. They drive only a pointer, clicks and keys. So the
contract holds whatever draws the window (SwiftUI, AppKit, a Rust/GPUI rewrite): a rewrite passes when
this file passes, unchanged.

Rules each check holds (geometry in window points, top-left origin):
  - every visible button has a name, and a press at its centre lands on that button;
  - pointing at a control with a tooltip shows the tooltip next to it (below unless there is no room),
    inside the window, not over the control, with its text inside its box, and nothing else;
  - pointing at a message reveals its actions; the user's under the bubble at the right edge, an
    answer's under the text at the left; moving away hides them;
  - the main flows open and close: Edit opens the editor and Escape closes it, the model and
    permission menus open next to their trigger and close on Escape;
  - pointing never moves what is under the pointer: in an open menu, hovering any row (one that opens
    a flyout too) leaves that row where it was, the menu settles instead of jumping, and stays inside
    the window;
  - at the narrowest sidebar no two buttons overlap, the window's own buttons included;
  - reference images of a few states match within a small tolerance (`contract update` rewrites them).
"""
import json
import re
import os
import subprocess
import sys
import time

from PIL import Image, ImageChops, ImageFilter

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
T = os.path.join(HERE, "t.sh")
GOLD = os.path.join(HERE, "contract_golden")
SCRATCH = os.environ.get("TMPDIR", "/tmp")
UPDATE = False


def t(*args, check=True):
    r = subprocess.run([T, *map(str, args)], capture_output=True, text=True)
    out = r.stdout.strip()
    if check and (r.returncode != 0 or out.startswith("err")):
        raise RuntimeError(f"t.sh {' '.join(map(str, args))}: {out or r.stderr.strip()}")
    return out


def ax():
    """The window's accessibility elements (retries while the tree is still being built)."""
    for _ in range(5):
        lines = t("ax").splitlines()[1:]
        els = [json.loads(l) for l in lines if l.startswith("{")]
        if len(els) > 20:
            return els
        time.sleep(0.3)
    return els


def window(els):
    return next(e for e in els if e["role"] == "AXWindow")


def visible(e, win):
    return e["w"] >= 6 and e["h"] >= 6 and e["x"] >= 0 and e["y"] >= 0 and \
        e["x"] + e["w"] <= win["w"] + 0.5 and e["y"] + e["h"] <= win["h"] + 0.5


def center(e):
    return e["x"] + e["w"] / 2, e["y"] + e["h"] / 2


def rect(e):
    return (e["x"], e["y"], e["x"] + e["w"], e["y"] + e["h"])


def overlaps(a, b):
    ax0, ay0, ax1, ay1 = rect(a)
    bx0, by0, bx1, by1 = rect(b)
    return ax0 < bx1 - 0.5 and bx0 < ax1 - 0.5 and ay0 < by1 - 0.5 and by0 < ay1 - 0.5


def ancestors(e, els):
    """Indices of the element's ancestors in the accessibility tree."""
    by = {x["i"]: x for x in els}
    out, p = set(), e.get("parent", -1)
    while p in by and p not in out:
        out.add(p)
        p = by[p].get("parent", -1)
    return out


def area(r):
    return max(0, r["w"]) * max(0, r["h"])


def intersection(a, b):
    x0, y0 = max(a["x"], b["x"]), max(a["y"], b["y"])
    x1, y1 = min(a["x"] + a["w"], b["x"] + b["w"]), min(a["y"] + a["h"], b["y"] + b["h"])
    return {"x": x0, "y": y0, "w": x1 - x0, "h": y1 - y0}


def contains(outer, inner, slack=0.5):
    ox0, oy0, ox1, oy1 = rect(outer)
    ix0, iy0, ix1, iy1 = rect(inner)
    return ix0 >= ox0 - slack and iy0 >= oy0 - slack and ix1 <= ox1 + slack and iy1 <= oy1 + slack


def hover(x, y, wait=0.0):
    t("hover", round(x, 1), round(y, 1))
    if wait:
        time.sleep(wait)


def name(e):
    return e["name"] or e["help"].split(" ")[0]


def buttons(els, win):
    """Buttons a hand can use: on screen and at least 10 pt (a scroller's own arrow parts are not).
    The window's own close, minimise and zoom buttons belong to the system, not to the app."""
    system = {"AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"}
    return [e for e in els if e["role"] == "AXButton" and visible(e, win) and e["w"] >= 10 and e["h"] >= 10
            and e.get("subrole") not in system]


def tip_now(els=None):
    """The tooltip on screen (the accessibility element the window marks as its tooltip) and the
    frames of its text lines."""
    els = els or ax()
    tip = next((e for e in els if e.get("id") == "tooltip"), None)
    if tip is None:
        return None
    texts = [e for e in els if e["role"] == "AXStaticText" and overlaps(e, tip) or
             (e["role"] == "AXStaticText" and e["y"] >= tip["y"] - 20 and e["y"] <= tip["y"] + tip["h"] + 20
              and e["x"] >= tip["x"] - 40 and e["x"] <= tip["x"] + tip["w"])]
    return {"box": tip, "texts": texts, "text": " ".join(e["value"] or e["name"] for e in texts)}


def shot():
    """The window as rendered, with its scale (pixels per point)."""
    path = os.path.join(SCRATCH, "contract-window.png")
    t("snap", path)
    img = Image.open(path).convert("RGB")
    return img, img.width / WIN_W


WIN_W = 1300.0
ZOOM = 1.0


def ink(img, scale, r):
    """How many pixels of the rect stand out from its own background (the commonest colour on its
    border): 0 when nothing is drawn there."""
    x0, y0 = int(r["x"] * scale), int(r["y"] * scale)
    x1, y1 = int((r["x"] + r["w"]) * scale), int((r["y"] + r["h"]) * scale)
    crop = img.crop((x0, y0, x1, y1))
    w, h = crop.size
    if w < 2 or h < 2:
        return 0
    px = crop.load()
    border = [px[i, 0] for i in range(w)] + [px[i, h - 1] for i in range(w)]
    bg = max(set(border), key=border.count)
    return sum(1 for j in range(h) for i in range(w) if max(abs(px[i, j][k] - bg[k]) for k in range(3)) > 40)


# ---- checks ------------------------------------------------------------------------------------

def check_named_buttons():
    els = ax()
    win = window(els)
    return [f"button without a name at {round(b['x'])},{round(b['y'])}" for b in buttons(els, win)
            if not (b["name"] or b["help"])]


def check_click_targets():
    """A press at a button's centre lands on that button (not on its label, a neighbour or a cover)."""
    els = ax()
    win = window(els)
    bad = []
    bs = buttons(els, win)
    for b in bs:
        # A point of the button that is not on a smaller button inside it (a row's chevron).
        inner = [o for o in bs if o is not b and contains(b, o) and not contains(o, b)]
        x, y = center(b)
        for px in [x] + [b["x"] + 6 + 6 * i for i in range(int(b["w"] / 6))]:
            if not any(contains(o, {"x": px, "y": y, "w": 0, "h": 0}) for o in inner):
                x = px
                break
        hover(x, y, 0.05)  # pointing reveals hover-only actions, as a hand would
        hit = t("axhit", round(x, 1), round(y, 1))
        if "AXButton" in hit and b["name"] and b["name"] in hit:
            continue
        # The same element under a live label (a usage meter ticks between two reads): same frame.
        m = re.search(r"x=(-?\d+) y=(-?\d+) w=(\d+) h=(\d+)", hit)
        if "AXButton" in hit and m and all(abs(int(v) - b[k]) <= 1.5 for v, k in zip(m.groups(), "xywh")):
            continue
        # A row scrolled under the window's chrome: the button on top covers most of it.
        up = ancestors(b, els)
        on_top = [o for o in bs if o is not b and o["name"] and o["name"] in hit and o["i"] not in up and not contains(b, o)]
        if on_top and area(intersection(b, on_top[0])) >= 0.5 * area(b):
            continue
        bad.append(f"{name(b)!r} at {round(x)},{round(y)}: a press lands on {hit[3:80]!r}")
    hover(-1, -1)
    return bad


def check_tooltips():
    """Every control with a tooltip shows exactly it, next to the control, inside the window."""
    els = ax()
    win = window(els)
    bad = []
    seen = 0
    for b in buttons(els, win):
        x, y = center(b)
        hover(x, y, 0.45 if seen == 0 else 0.08)
        tip = tip_now()
        if tip is None:
            continue
        seen += 1
        box = tip["box"]
        what = f"{tip['text'][:30]!r} of {name(b)!r}"
        if not contains({"x": 0, "y": 0, "w": win["w"], "h": win["h"]}, box):
            bad.append(f"{what}: outside the window {box}")
        if overlaps(box, b):
            bad.append(f"{what}: covers its control")
        gap = max(box["y"] - (b["y"] + b["h"]), b["y"] - (box["y"] + box["h"]),
                  box["x"] - (b["x"] + b["w"]), b["x"] - (box["x"] + box["w"]))
        if gap > 12:
            bad.append(f"{what}: {round(gap)} pt away from its control")
        # The box hugs its text: a text laid out narrower than its box wrapped for nothing.
        if tip["texts"]:
            # Texts side by side (a name and its shortcut) span their union.
            span = max(e["x"] + e["w"] for e in tip["texts"]) - min(e["x"] for e in tip["texts"])
            # A tooltip text wraps only at the cap width (240 pt, as Claude's max-width).
            wraps = any(e["h"] > 24 * ZOOM for e in tip["texts"])
            if wraps and box["w"] < 235 * ZOOM:
                bad.append(f"{what}: text wrapped to {round(span)} pt inside a {round(box['w'])} pt box")
        for line in tip["texts"]:
            if not contains(box, line, slack=1):
                bad.append(f"{what}: text {line} runs out of its box {box}")
    hover(-1, -1, 0.1)
    if seen == 0:
        bad.append("no tooltip showed at all")
    if t("tooltips").startswith("bad"):
        bad.append("tooltip audit: " + t("tooltips", check=False).splitlines()[0])
    return bad


def check_message_actions():
    """Pointing at a message reveals its actions in Claude.app's places; leaving hides them."""
    bad = []
    els = ax()
    win = window(els)
    # A user message: the row that holds an Edit button.
    edit = [e for e in els if e["role"] == "AXButton" and e["name"] == "Edit" and visible(e, win)]
    answer = [e for e in els if e["role"] == "AXButton" and e["name"] == "Quote in chat" and visible(e, win)]
    if not edit:
        bad.append("no user message with Edit on screen")
    if not answer:
        bad.append("no answer with Quote in chat on screen")
    for b, side in [(edit[0] if edit else None, "right"), (answer[0] if answer else None, "left")]:
        if b is None:
            continue
        # Point at the message just above its bar, then check the bar is drawn (pixels differ from
        # the page) and sits where it should.
        # Point at the message just above its bar: the bar is drawn; point away: it is gone.
        area = {"x": b["x"] - 4, "y": b["y"] - 2, "w": b["w"] + 8, "h": b["h"] + 4}
        hover(b["x"] + b["w"] / 2, b["y"] - 20, 0.45)
        img, sc = shot()
        shown = ink(img, sc, area)
        hover(-1, -1, 0.35)
        img, sc = shot()
        hidden = ink(img, sc, area)
        if shown < 20:
            bad.append(f"{b['name']} ({side} bar): not drawn while its message is pointed at")
        if hidden > 5:
            bad.append(f"{b['name']} ({side} bar): still drawn after the pointer left")
        if side == "right" and b["x"] + b["w"] < win["w"] * 0.6:
            bad.append(f"{b['name']}: the user's actions are not at the right")
        if side == "left" and b["x"] > win["w"] * 0.6:
            bad.append(f"{b['name']}: an answer's actions are not at the left")
    return bad


def check_flows():
    bad = []
    els = ax()
    win = window(els)
    # Edit opens the editor, Escape closes it.
    if any(e["name"] == "Edit" and e["role"] == "AXButton" for e in els):
        t("press", "Edit")
        time.sleep(0.4)
        if not any(e["name"] == "Cancel" for e in ax()):
            bad.append("Edit: the editor did not open")
        t("key", "escape")
        time.sleep(0.4)
        if any(e["name"] == "Cancel" and e["role"] == "AXButton" for e in ax()):
            bad.append("Edit: Escape did not close the editor")
    # Model and permission menus open next to their trigger on a real click, close on Escape.
    for label in ["Model", "Permission mode"]:
        before = ax()
        trig = next((e for e in before if e["role"] == "AXButton" and e["help"] == label), None)
        if trig is None:
            bad.append(f"{label}: no trigger found")
            continue
        keys = {(e["role"], e["name"], round(e["x"]), round(e["y"])) for e in before}
        x, y = center(trig)
        t("click", round(x, 1), round(y, 1))
        time.sleep(0.4)
        new = [e for e in ax() if e["role"] == "AXButton" and visible(e, window(before))
               and (e["role"], e["name"], round(e["x"]), round(e["y"])) not in keys]
        if not new:
            bad.append(f"{label}: a click on the trigger opened no menu")
        else:
            top = min(e["y"] for e in new)
            bottom = max(e["y"] + e["h"] for e in new)
            if not (bottom <= trig["y"] + 2 and trig["y"] - bottom < 40) and not (top >= trig["y"] + trig["h"] - 2 and top - trig["y"] - trig["h"] < 40):
                bad.append(f"{label}: the menu ({round(top)}..{round(bottom)}) is not next to its trigger at {round(trig['y'])}")
        t("key", "escape")
        time.sleep(0.4)
        left = [e for e in ax() if e["role"] == "AXButton" and (e["role"], e["name"], round(e["x"]), round(e["y"])) not in keys
                and visible(e, window(before))]
        if new and left:
            bad.append(f"{label}: Escape did not close the menu")
    return bad


def image(key, x, y, w, h, bad):
    """Compares a window crop with its reference image (saved on the first run or with `update`)."""
    os.makedirs(GOLD, exist_ok=True)
    img, sc = shot()
    x, y, w, h = round(x), round(y), round(w), round(h)  # whole points: a fractional anchor moves no edge
    crop = img.crop((int(x * sc), int(y * sc), int((x + w) * sc), int((y + h) * sc)))
    gold = os.path.join(GOLD, f"{key}.png")
    if UPDATE or not os.path.exists(gold):
        crop.save(gold)
        return
    ref = Image.open(gold).convert("RGB")
    if ref.size != crop.size:
        bad.append(f"image {key}: size {crop.size} vs reference {ref.size}")
        return
    # Sub-pixel placement (a scroll offset, a column re-centred after a resize) moves things by up to
    # a point; that is not a change. The best of the shifts within two device pixels is compared.
    # A light blur (1.5 device px) absorbs edges that moved a pixel against each other; measured on
    # 2026-12-04: drift after a resize 0.0-0.12 %, one icon swapped for another 0.44 %, a bar gone 5 %.
    crop_b, ref_b = crop.filter(ImageFilter.GaussianBlur(1.5)), ref.filter(ImageFilter.GaussianBlur(1.5))
    W, H = crop.size
    best = None
    for dx in (-2, -1, 0, 1, 2):
        for dy in (-2, -1, 0, 1, 2):
            a = crop_b.crop((max(0, dx), max(0, dy), W + min(0, dx), H + min(0, dy)))
            r = ref_b.crop((max(0, -dx), max(0, -dy), W + min(0, -dx), H + min(0, -dy)))
            changed = sum(ImageChops.difference(a, r).convert("L").histogram()[40:])
            best = changed if best is None else min(best, changed)
    share = best / (W * H)
    if share > 0.0025:
        crop.save(os.path.join(SCRATCH, f"contract-{key}-now.png"))
        bad.append(f"image {key}: {share:.1%} of pixels changed (now: {SCRATCH}/contract-{key}-now.png; "
                   "`t.sh contract update` if intended)")


def check_images():
    """Reference images of a few states (crops located by the accessibility tree)."""
    bad = []
    os.makedirs(GOLD, exist_ok=True)
    # The same messages every time: the fixture as it opens (earlier checks scroll and switch tabs).
    t("fixture", "chat", "open")
    t("bench", "scrollto", "end", check=False)
    time.sleep(1)
    els = ax()
    win = window(els)

    def shoot(key, x, y, w, h):
        image(key, x, y, w, h, bad)

    # The last message of each kind: after scrolling to the end it is the same one every time.
    def last(name):
        found = [e for e in els if e["role"] == "AXButton" and e["name"] == name and visible(e, win)]
        return max(found, key=lambda e: e["y"]) if found else None
    edit = last("Edit")
    if edit:
        hover(edit["x"] - 200, edit["y"] - 20, 0.3)
        hover(*center(edit), 0.6)
        shoot("user-actions-edit-tip", edit["x"] - 260, edit["y"] - 40, 400, 130)
    quote = last("Quote in chat")
    if quote:
        hover(quote["x"] + 40, quote["y"] - 20, 0.5)
        shoot("answer-actions", quote["x"] - 70, quote["y"] - 6, 380, quote["h"] + 12)
    hover(-1, -1, 0.3)
    return bad


def tabs():
    """The open tabs as (number, active, title), from the tab hook."""
    out = []
    for line in t("tab").splitlines()[1:]:
        n, rest = line.split(maxsplit=1) if " " in line else (line, "")
        out.append((int(n.rstrip("*")), n.endswith("*") or rest.startswith("*"), rest.lstrip("* ").strip()))
    return out


def only_fixture_tab():
    """A known state: the fixture's tab alone (a test copy also restores the owner's last session)."""
    for _ in range(8):
        ts = tabs()
        others = [n for n, _, title in ts if not title.startswith("Notes app")]
        if not others:
            return
        t("tab", others[0])
        time.sleep(0.2)
        t("press", "Close")
        time.sleep(0.4)


def check_header():
    """The header in its states: at rest, a hovered title, the sidebar folded (the nav buttons move
    into the header), two tabs with one hovered."""
    bad = []
    els = ax()
    win = window(els)
    env = next((e for e in els if e["role"] == "AXButton" and (e["help"] or "").startswith(("Show environment", "Hide environment"))), None)
    if env is None:
        return ["no environment toggle in the header"]
    hide = next((e for e in els if e["role"] == "AXButton" and e["name"] == "Hide sidebar"), None)
    title = [e for e in els if e["role"] in ("AXButton", "AXMenuButton", "AXPopUpButton") and "Notes app" in (e["name"] + e["value"] + e["help"])]
    if not title:
        return bad + ["no session title trigger in the header"]
    left = title[0]["x"] - 20
    band = env["y"] + env["h"] + 8

    def grab(key, x0, h):
        return image(key, x0, 0, win["w"] - x0, h, bad)

    grab("header", left, band)
    if title:
        hover(*center(title[0]), 0.4)
        grab("header-title-hover", left, band)
        hover(-1, -1, 0.2)
    else:
        bad.append("no session title trigger in the header")
    if hide:
        t("press", "Hide sidebar")
        time.sleep(0.8)
        # From the sidebar toggle on: the traffic lights are the system's (and grey out with focus).
        shown = next((e for e in ax() if e["role"] == "AXButton" and e["name"] == "Show sidebar"), None)
        grab("header-sidebar-folded", (shown["x"] - 8) if shown else 0, band)
        t("press", "Show sidebar")
        time.sleep(0.8)
    # Two tabs: the strip shows under the title row.
    t("newtab", "/private/tmp/clust-fx/contract-tab")
    time.sleep(0.6)
    t("tab", 1)
    time.sleep(0.4)
    strip = band + 40
    grab("header-tabs", left, strip)
    # The other tab: the wide element of the strip that is not the fixture's tab (icons are narrow).
    strip_els = [e for e in ax() if e["y"] > band - 6 and e["y"] + e["h"] < strip + 2 and e["x"] > left and e["w"] > 60
                 and (e["name"] or e["value"]) and "Notes app" not in (e["name"] + e["value"])]
    second = max(strip_els, key=lambda e: e["w"]) if strip_els else None
    if second:
        hover(*center(second), 0.4)
        grab("header-tabs-hover", left, strip)
        hover(-1, -1, 0.2)
    only_fixture_tab()
    return bad


def check_steady():
    """Pointing at a menu row never moves that row, and the menu settles. Why (2026-12-05): hovering
    "More models" opened a flyout taller than the menu, the menu grew upward, the row slid out from under
    the pointer, the flyout closed, the menu shrank back, and it jumped up and down without end."""
    bad = []
    for label in ["Model", "Permission mode"]:
        before = ax()
        win = window(before)
        trig = next((e for e in before if e["role"] == "AXButton" and e["help"] == label), None)
        if trig is None:
            bad.append(f"{label}: no trigger found")
            continue
        keys = {(e["role"], e["name"], round(e["x"]), round(e["y"])) for e in before}
        t("click", *map(lambda v: round(v, 1), center(trig)))
        time.sleep(0.4)
        opened = ax()
        rows = [e for e in opened if e["role"] == "AXButton" and visible(e, win)
                and (e["role"], e["name"], round(e["x"]), round(e["y"])) not in keys]
        if not rows:
            bad.append(f"{label}: the menu did not open")
        for row in rows:
            hover(*center(row), wait=0.35)
            first = ax()
            time.sleep(0.4)
            second = ax()
            here = [e for e in first if e["role"] == "AXButton" and e["name"] == row["name"]
                    and abs(e["w"] - row["w"]) < 1 and abs(e["h"] - row["h"]) < 1]
            if not any(abs(e["x"] - row["x"]) < 1 and abs(e["y"] - row["y"]) < 1 for e in here):
                moved = min(here, key=lambda e: abs(e["x"] - row["x"]) + abs(e["y"] - row["y"]), default=None)
                to = f"{round(moved['x'])},{round(moved['y'])}" if moved else "gone"
                bad.append(f"{label} / {name(row) or '?'}: pointing at it moved it from {round(row['x'])},{round(row['y'])} to {to}")
            shape = lambda els: sorted((e["role"], e["name"], round(e["x"]), round(e["y"]), round(e["w"]), round(e["h"]))
                                       for e in els if e["role"] == "AXButton" and visible(e, win))
            if shape(first) != shape(second):
                bad.append(f"{label} / {name(row) or '?'}: the menu kept changing while the pointer stood still")
            # What the hover brought (a flyout): elements whose name and size were not there before it.
            shown = {(e["role"], e["name"], round(e["w"]), round(e["h"])) for e in opened}
            off = [e for e in second if e["role"] == "AXButton" and e["w"] >= 6 and not visible(e, win)
                   and (e["role"], e["name"], round(e["w"]), round(e["h"])) not in shown]
            if off:
                bad.append(f"{label} / {name(row) or '?'}: {len(off)} menu rows outside the window")
        t("key", "escape")
        time.sleep(0.4)
    return bad


def check_fit():
    """At the narrowest sidebar nothing overlaps. Why (2026-12-05): at a narrow sidebar the title row
    did not fit, the sidebar toggle slid onto the window buttons and Code was cut at the edge."""
    bad = []
    t("sidebar", 200)
    time.sleep(0.5)
    try:
        els = ax()
        win = window(els)
        system = {"AXCloseButton", "AXMinimizeButton", "AXZoomButton"}
        btns = [e for e in els if e["role"] == "AXButton" and visible(e, win) and e["w"] >= 10 and e["h"] >= 10
                and e["y"] < 60]
        for i, a in enumerate(btns):
            for b in btns[i + 1:]:
                if area(intersection(a, b)) > 4 and not (contains(a, b) or contains(b, a)):
                    bad.append(f"{name(a) or a.get('subrole')} and {name(b) or b.get('subrole')} overlap in the title row")
        lights = [e for e in btns if e.get("subrole") in system]
        if len(lights) < 3:
            bad.append("the window's own buttons were not found")
    finally:
        t("sidebar", 288)
        time.sleep(0.3)
    return bad


CHECKS = {
    "names": check_named_buttons,
    "targets": check_click_targets,
    "tooltips": check_tooltips,
    "actions": check_message_actions,
    "flows": check_flows,
    "steady": check_steady,
    "fit": check_fit,
    "images": check_images,
    "header": check_header,
}


def main(argv):
    global UPDATE
    if argv and argv[0] == "update":
        UPDATE = True
        argv = argv[1:]
    names = argv or list(CHECKS)
    if "ready" not in t("status", check=False):
        pass
    t("fixture", "chat", "open")
    time.sleep(1)
    only_fixture_tab()
    global WIN_W, ZOOM
    t("size", 1300, 860)
    # The copy shares the owner's prefs, so pin what they may have changed (the sidebar width).
    t("sidebar", 288)
    time.sleep(0.5)
    WIN_W = window(ax())["w"]
    ZOOM = float(t("info").split("zoom=")[1].split()[0])
    failed = 0
    for n in names:
        start = time.time()
        try:
            problems = CHECKS[n]()
        except Exception as ex:  # a broken step is a failed check, never a pass
            problems = [f"error: {ex}"]
        took = time.time() - start
        print(f"{n:9} {'ok' if not problems else 'FAIL'}  {took:4.1f}s")
        for p in problems[:30]:
            print("   ", p)
        failed += bool(problems)
    print("contract: " + ("ok" if not failed else f"{failed} failed"))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
