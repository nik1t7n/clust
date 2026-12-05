#!/usr/bin/env python3
"""What Claude.app says, read straight from the extracted bundle, for parity checks and drift.

Used by tools/ax/parity.py (`t.sh parity`) to get the expected values, and by
tools/re/drift_check.py to report what changed in the components parity tracks.

Why a second extraction next to design/tokens.json (2026-12-03): tokens.json leaves out the
dframe layer (`.dframe-root`, `.df-sidebar-geometry`) that holds the sidebar and header sizes, so
this module re-runs the same extractor (tools/re/extract_tokens.py, which stays the engine) with
the dframe classes on. Both skip the iOS-only @supports blocks (extract_tokens.supports_in_electron).
The result is cached per Claude.app version (~/.claude-native/re/<version>/parity-tokens.json):
the first run takes a second, later ones milliseconds.

Tracked items live in TRACKED_CLASSES / TRACKED_STRINGS: add a component by adding one line.
"""
import glob
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import extract_tokens as et  # noqa: E402

CUR = os.path.expanduser("~/.claude-native/re/current")
ION = os.path.join(CUR, "ion")

# Components whose Tailwind class strings parity depends on: name -> an anchor that occurs in the
# component's class string (a token, a utility, a hook class). Drift reports every distinct
# string literal that contains the anchor, old vs new. One line per component.
TRACKED_CLASSES = {
    "user bubble": "bg-[var(--cds-bg-user-message)]",
    "composer shell": "shadow-composer",
    "composer radius": "rounded-composer",
    "sidebar row": "hit-row-main",
    "sidebar row control": "df-row-control",
    "sidebar hover reveal": "df-sidebar-hover-reveal",
    "tooltip": "bg-[var(--cds-tooltip-bg)]",
    "menu group header": "text-footnote font-medium text-muted",
}

# UI strings parity expects Claude.app to still have (en-US). Drift reports any that vanish.
TRACKED_STRINGS = [
    "Type / for commands",
    "Describe something to build, change, or fix",
    "Choose environment",
    "New session",
    "Search",
    "Hide sidebar",
    "Show sidebar",
    "Mark as unread",
    "Fork",
    "Pin",
    "Rename",
    "Archive",
    "This computer",
    "Bypass permissions",
]


def version(ion=ION):
    p = os.path.join(ion, ".claude-app-version")
    return open(p).read().strip() if os.path.exists(p) else "unknown"


_tokens_cache = {}


def tokens(ion=ION):
    """{'dark': {var: {px|hex|value}}, 'light': {...}} for macOS (rem scale 1, dframe layer on)."""
    if ion in _tokens_cache:
        return _tokens_cache[ion]
    cache = os.path.join(os.path.dirname(os.path.realpath(ion)), "parity-tokens.json")
    if os.path.exists(cache) and os.path.getmtime(cache) > os.path.getmtime(et.__file__):
        out = json.load(open(cache))
    else:
        ctxs = json.load(open(os.path.join(HERE, "contexts.json")))
        for c in ctxs.values():
            c["classes"] = ["cds-root", "dframe-root", "df-sidebar-geometry"]
        out = et.extract(ion, ctxs)
        try:
            json.dump(out, open(cache, "w"))
        except OSError:
            pass
    _tokens_cache[ion] = out
    return out


_css_cache = {}


def raw_css(ion=ION):
    if ion not in _css_cache:
        _css_cache[ion] = "\n".join(css for _, css in et.load_css(ion))
    return _css_cache[ion]


def token(name, theme="dark", ion=ION):
    """A variable's value: number (px, or percent as a fraction) or '#RRGGBBAA' hex, else None.

    Falls back to a raw declaration in the CSS (component-scoped variables such as
    `--cds-message-bubble-measure` that the cascade replay does not match), resolving `var(--x)`
    through the token table."""
    t = tokens(ion)[theme].get(name)
    if t is None:
        m = re.search(re.escape(name) + r":\s*([^;}]+)", raw_css(ion))
        if not m:
            return None
        v = m.group(1).strip()
        ref = re.fullmatch(r"var\((--[\w-]+)\)", v)
        if ref:
            return token(ref.group(1), theme, ion)
        if re.fullmatch(r"[\d.]+%", v):
            return float(v[:-1]) / 100
        px = et.to_px(v.replace("*rem-scale", "").replace("* var(--cds-rem-scale)", ""), 16.0)
        return px
    if "hex" in t:
        return t["hex"].upper()
    if "px" in t:
        return t["px"]
    v = t.get("value", "")
    if re.fullmatch(r"[\d.]+%", v):
        return float(v[:-1]) / 100
    return None


def i18n(ion=ION):
    p = os.path.join(ion, "i18n", "en-US.json")
    return json.load(open(p)) if os.path.exists(p) else {}


def class_strings(ion=ION, anchors=None):
    """{component: sorted distinct string literals containing the component's anchor}."""
    anchors = anchors or TRACKED_CLASSES
    out = {k: set() for k in anchors}
    lit = {k: re.compile(rb'(?:(?<![\w"\'`\\)\]])"([^"\n;]{0,400})"|(?<![\w"\'`\\)\]])`([^`\n;]{0,400})`)') for k in anchors}
    files = glob.glob(os.path.join(ion, "assets", "**", "*.js"), recursive=True)
    for f in files:
        try:
            data = open(f, "rb").read()
        except OSError:
            continue
        for name, a in anchors.items():
            ab = a.encode()
            if ab not in data:
                continue
            for m in lit[name].finditer(data):
                s = (m.group(1) or m.group(2) or b"")
                if ab in s and s[:1] not in b")}]":
                    out[name].add(s.decode("utf-8", "replace"))
    return {k: sorted(v) for k, v in out.items()}


def drift_report(prev_ion, cur_ion=ION):
    """Markdown lines: changed class strings of tracked components and changed UI strings.

    prev_ion: an earlier extracted ion dir (~/.claude-native/re/<old>/ion), or None."""
    lines = []
    if not prev_ion or not os.path.isdir(prev_ion):
        lines.append("No earlier extracted version on disk, so no comparison (the next update will have one).")
        return lines
    old_c, new_c = class_strings(prev_ion), class_strings(cur_ion)
    moved = 0
    for name in TRACKED_CLASSES:
        a, b = set(old_c.get(name, [])), set(new_c.get(name, []))
        if a == b:
            continue
        moved += 1
        lines.append(f"- class strings of **{name}** (`{TRACKED_CLASSES[name]}`) changed")
        for s in sorted(a - b)[:4]:
            lines.append(f"  - removed: `{s[:200]}`")
        for s in sorted(b - a)[:4]:
            lines.append(f"  - added: `{s[:200]}`")
    if not moved:
        lines.append("- class strings of the tracked components: unchanged")
    old_s, new_s = i18n(prev_ion), i18n(cur_ion)
    gone = [s for s in TRACKED_STRINGS if s in set(old_s.values()) and s not in set(new_s.values())]
    for s in gone:
        lines.append(f"- tracked UI string no longer in Claude.app: `{s}`")
    changed = [(k, old_s[k], new_s[k]) for k in old_s if k in new_s and old_s[k] != new_s[k]]
    added = [k for k in new_s if k not in old_s]
    removed = [k for k in old_s if k not in new_s]
    lines.append(f"- UI strings (en-US): {len(changed)} changed, {len(added)} added, {len(removed)} removed")
    for k, o, n in changed[:25]:
        lines.append(f"  - `{o[:100]}` -> `{n[:100]}`")
    if len(changed) > 25:
        lines.append(f"  - ... and {len(changed) - 25} more")
    return lines


if __name__ == "__main__":
    # python3 tools/re/parity_data.py [var ...]  -> print values (a quick look-up)
    for v in sys.argv[1:] or ["--cds-radius-composer", "--cds-pad-lg", "--df-row-h"]:
        print(v, token(v, "dark"), token(v, "light"))
