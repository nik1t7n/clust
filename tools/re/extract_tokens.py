#!/usr/bin/env python3
"""Extract Claude.app design tokens (CSS custom properties) into design/tokens.json.

Claude.app themes everything through CSS variables declared on attribute selectors
such as `[data-color-version=v2][data-theme=claude][data-mode=dark]`, often as chains
(`--bg-100: var(--_gray-750)`). This script replays the cascade for each context in
tools/re/contexts.json (which root attributes the Code tab sets), resolves var()
chains, converts HSL triplets to hex, and writes one JSON the Swift codegen reads.
When Anthropic ships a new Claude.app, re-run `tools/re/update.sh` and diff the JSON.

Usage: extract_tokens.py <extracted ion-dist dir> <out tokens.json> [contexts.json]
"""
import colorsys
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.abspath(__file__))


def strip_comments(css: str) -> str:
    return re.sub(r"/\*.*?\*/", "", css, flags=re.S)


# Features Claude.app's Chromium (Electron) does not have: WebKit-on-iOS only.
# Why (2026-12-03): the extractor walked every @supports block, so the iOS-only
# `@supports (font:-apple-system-body) and (-webkit-touch-callout:default)` block set
# `--cds-rem-scale: 16/17` and every length came out 6% small on the Mac.
IOS_ONLY_FEATURES = ("-webkit-touch-callout", "-apple-system-body")


def supports_in_electron(prelude: str) -> bool:
    """Whether an @supports condition holds in Electron's Chromium on the Mac.

    A condition on an iOS-only feature is false there, so `@supports (...)` is skipped and
    `@supports not (...)` applies; any other condition is taken as supported.
    """
    cond = prelude[len("@supports"):].strip()
    if not any(f in cond for f in IOS_ONLY_FEATURES):
        return True
    return cond.startswith("not")


def iter_rules(css: str, media: str = ""):
    """Yield (media, selector, body) for plain rules; recurse into @media/@layer/@supports."""
    i, n = 0, len(css)
    while i < n:
        j = css.find("{", i)
        if j < 0:
            return
        prelude = css[i:j].strip()
        depth, k = 1, j + 1
        while k < n and depth:
            c = css[k]
            if c == "{":
                depth += 1
            elif c == "}":
                depth -= 1
            k += 1
        block = css[j + 1:k - 1]
        if prelude.startswith("@media"):
            yield from iter_rules(block, prelude[6:].strip())
        elif prelude.startswith("@supports"):
            if supports_in_electron(prelude):
                yield from iter_rules(block, media)
        elif prelude.startswith(("@layer", "@container")):
            yield from iter_rules(block, media)
        elif prelude.startswith("@"):
            pass  # @font-face, @keyframes, @property ...
        else:
            yield media, prelude, block
        i = k


ATTR = re.compile(r"\[([\w-]+)(?:=\"?([^\]\"]*)\"?)?\]")


def split_top(text: str, sep: str = ","):
    """Split on `sep` only outside parentheses/brackets."""
    out, depth, cur = [], 0, []
    for ch in text:
        if ch in "([":
            depth += 1
        elif ch in ")]":
            depth -= 1
        if ch == sep and depth == 0:
            out.append("".join(cur))
            cur = []
        else:
            cur.append(ch)
    out.append("".join(cur))
    return [x.strip() for x in out if x.strip()]


def has_top_combinator(sel: str) -> bool:
    depth = 0
    for ch in sel:
        if ch in "([":
            depth += 1
        elif ch in ")]":
            depth -= 1
        elif depth == 0 and ch in " >+~":
            return True
    return False


def match_one(sel: str, ctx: dict):
    """Return specificity if the selector matches the ROOT element of ctx, else None.

    Tokens are declared on the root, so any selector that needs an ancestor (a
    descendant/child combinator) cannot match it. Pseudo-classes other than the
    structural :root/:not/:is/:where (e.g. :hover) never match a resting root.
    """
    s = sel.strip()
    if not s or has_top_combinator(s):
        return None
    i, spec = 0, 0
    while i < len(s):
        if s.startswith(":root", i):
            i += 5; spec += 1; continue
        if s.startswith("html", i) or s.startswith("*", i):
            i += 4 if s.startswith("html", i) else 1; continue
        m = re.match(r"\.([\w-]+)", s[i:])
        if m:
            if m.group(1) not in ctx.get("classes", []):
                return None
            i += m.end(); spec += 1; continue
        m = ATTR.match(s[i:])
        if m:
            have = ctx.get("attrs", {}).get(m.group(1))
            if have is None or (m.group(2) and have != m.group(2)):
                return None
            i += m.end(); spec += 1; continue
        m = re.match(r":(not|is|where)\(", s[i:])
        if m:
            depth, j = 1, i + m.end()
            while j < len(s) and depth:
                depth += {"(": 1, ")": -1}.get(s[j], 0)
                j += 1
            inner = s[i + m.end():j - 1]
            hits = [match_one(x, ctx) for x in split_top(inner)]
            any_hit = any(h is not None for h in hits)
            kind = m.group(1)
            if kind == "not" and any_hit:
                return None
            if kind in ("is", "where") and not any_hit:
                return None
            if kind != "where":
                spec += max([h for h in hits if h is not None] or [1])
            i = j; continue
        return None  # :hover, ::before, tag names, ...
    return spec


def selector_matches(sel: str, ctx: dict) -> bool:
    return match_one(sel, ctx) is not None


def media_matches(media: str, ctx: dict) -> bool:
    """Evaluate a media query for a desktop Electron window (screen, fine pointer,
    hover, no forced colours / reduced motion / more contrast, ctx width)."""
    if not media:
        return True
    for alt in split_top(media):
        ok = True
        for part in re.split(r"\s+and\s+", alt.strip()):
            part = part.strip().replace("only ", "")
            neg = part.startswith("not ")
            part = part[4:] if neg else part
            feat = re.match(r"\(\s*([\w-]+)\s*(?::\s*([^)]+))?\)", part)
            if part in ("screen", "all"):
                res = True
            elif part == "print":
                res = False
            elif feat:
                name, val = feat.group(1), (feat.group(2) or "").strip()
                if name == "prefers-color-scheme":
                    res = val == ctx.get("scheme", "dark")
                elif name in ("forced-colors", "prefers-reduced-motion", "prefers-reduced-transparency", "inverted-colors"):
                    res = val in ("none", "no-preference")
                elif name == "prefers-contrast":
                    res = val == "no-preference"
                elif name in ("hover", "any-hover"):
                    res = val in ("hover", "")
                elif name in ("pointer", "any-pointer"):
                    res = val in ("fine", "")
                elif name in ("min-width", "max-width"):
                    px = float(re.sub(r"[^\d.]", "", val) or 0) * (16 if "rem" in val or "em" in val else 1)
                    w = ctx.get("width", 1512)
                    res = w >= px if name == "min-width" else w <= px
                else:
                    res = False
            else:
                res = False
            if neg:
                res = not res
            if not res:
                ok = False
                break
        if ok:
            return True
    return False


def parse_decls(body: str) -> dict:
    out = {}
    for decl in re.split(r";(?![^(]*\))", body):
        if ":" not in decl:
            continue
        k, v = decl.split(":", 1)
        k = k.strip()
        if k.startswith("--"):
            out[k] = v.strip().replace("!important", "").strip()
    return out


def resolve(name: str, env: dict, seen=None) -> str:
    seen = seen or set()
    if name in seen or name not in env:
        return env.get(name, "")
    seen.add(name)
    val = env[name]

    def sub(m):
        ref, fallback = m.group(1), (m.group(2) or "").strip()
        r = resolve(ref, env, set(seen))
        return r if r else fallback

    for _ in range(12):
        nv = re.sub(r"var\((--[\w-]+)\s*(?:,\s*([^()]*(?:\([^()]*\))?[^()]*))?\)", sub, val)
        if nv == val:
            break
        val = nv
    return val


HSL_TRIPLET = re.compile(r"^\s*(-?[\d.]+)(?:deg)?\s+([\d.]+)%\s+([\d.]+)%\s*(?:/\s*([\d.]+%?))?\s*$")


FROM_COLOR = re.compile(r"^from\s+(#[0-9a-fA-F]{3,8})\s+h\s+s\s+l(?:\s*/\s*([\d.]+%?))?$")


MIX = re.compile(r"^color-mix\(in (?:srgb|oklab|srgb-linear),\s*(.+?)\s+([\d.]+)%\s*,\s*(.+?)(?:\s+([\d.]+)%)?\s*\)$")


def rgba(hx):
    hx = hx.lstrip("#")
    a = int(hx[6:8], 16) / 255 if len(hx) == 8 else 1.0
    return [int(hx[k:k + 2], 16) for k in (0, 2, 4)] + [a]


def to_hex(value: str):
    v = value.strip()
    m = MIX.match(v)  # color-mix(in srgb, A p%, B): premultiplied linear blend
    if m:
        a_hex = to_hex(m.group(1))
        b_raw = m.group(3).strip()
        p = float(m.group(2)) / 100
        if a_hex is None:
            return None
        A = rgba(a_hex)
        B = [0, 0, 0, 0.0] if b_raw == "transparent" else (rgba(to_hex(b_raw)) if to_hex(b_raw) else None)
        if B is None:
            return None
        alpha = A[3] * p + B[3] * (1 - p)
        if alpha <= 0:
            return "#00000000"
        rgb = [(A[k] * A[3] * p + B[k] * B[3] * (1 - p)) / alpha for k in range(3)]
        out = "#%02X%02X%02X" % tuple(round(c) for c in rgb)
        return out + ("" if abs(alpha - 1) < 1e-6 else "%02X" % round(alpha * 255))
    hw = re.match(r"^hsla?\((from .*)\)$", v)
    if hw:
        v = hw.group(1).strip()
    m = FROM_COLOR.match(v)  # CSS relative colour: hsl(from #202020 h s l / .5)
    if m:
        base = to_hex(m.group(1))
        if base and m.group(2):
            a = m.group(2)
            av = float(a[:-1]) / 100 if a.endswith("%") else float(a)
            base = base[:7] + "%02X" % round(av * 255)
        return base
    m = HSL_TRIPLET.match(v) or HSL_TRIPLET.match(re.sub(r"^hsla?\((.*)\)$", r"\1", v).replace(",", " "))
    if m:
        h, s, l = float(m.group(1)) / 360, float(m.group(2)) / 100, float(m.group(3)) / 100
        r, g, b = colorsys.hls_to_rgb(h, l, s)
        a = m.group(4)
        hx = "#%02X%02X%02X" % (round(r * 255), round(g * 255), round(b * 255))
        if a:
            av = float(a[:-1]) / 100 if a.endswith("%") else float(a)
            hx += "%02X" % round(av * 255)
        return hx
    if re.fullmatch(r"#[0-9a-fA-F]{3,8}", v):
        if len(v) in (4, 5):
            v = "#" + "".join(c * 2 for c in v[1:])
        return v.upper()
    return None


def to_px(value: str, rem: float = 16.0):
    """Evaluate a length (px/rem/em, calc(), nested calc) to CSS px, else None."""
    v = value.strip()
    if not re.fullmatch(r"[\d.\s()*/+\-a-z%]+", v) or "%" in v or not re.search(r"\d(px|rem|em)\b", v):
        return None
    expr = v.replace("calc", "")
    expr = re.sub(r"(-?[\d.]+)rem", lambda m: f"({m.group(1)}*{rem})", expr)
    expr = re.sub(r"(-?[\d.]+)em", lambda m: f"({m.group(1)}*{rem})", expr)
    expr = re.sub(r"(-?[\d.]+)px", r"(\1)", expr)
    if re.search(r"[a-z]", expr):
        return None
    try:
        return round(float(eval(expr, {"__builtins__": {}}, {})), 4)
    except Exception:
        return None


def load_css(dist: str) -> list:
    """Return CSS texts in a stable order: the big theme bundle last so it wins ties."""
    files = []
    for dirpath, _, names in os.walk(os.path.join(dist, "assets")):
        for nm in names:
            if nm.endswith(".css"):
                p = os.path.join(dirpath, nm)
                files.append((os.path.getsize(p), p))
    files.sort()
    return [(p, strip_comments(open(p, encoding="utf-8", errors="replace").read())) for _, p in files]


def extract(dist: str, contexts: dict) -> dict:
    sheets = load_css(dist)
    out = {}
    for cname, ctx in contexts.items():
        env, spec = {}, {}
        order = 0
        for path, css in sheets:
            for media, prelude, body in iter_rules(css):
                if not media_matches(media, ctx):
                    continue
                decls = parse_decls(body)
                if not decls:
                    continue
                best = -1
                for sel in split_top(prelude):
                    sp = match_one(sel, ctx)
                    if sp is not None:
                        best = max(best, sp)
                if best < 0:
                    continue
                order += 1
                for k, v in decls.items():
                    if (best, order) >= spec.get(k, (-1, -1)):
                        env[k] = v
                        spec[k] = (best, order)
        tokens = {}
        for k in sorted(env):
            if k.startswith("--_") and not ctx.get("keep_private"):
                continue  # palette primitives; public tokens resolve through them
            raw = resolve(k, env)
            entry = {"value": raw}
            hx = to_hex(raw)
            if hx:
                entry["hex"] = hx
            else:
                px = to_px(raw)
                if px is not None:
                    entry["px"] = px
            tokens[k] = entry
        out[cname] = tokens
    return out


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        sys.exit(1)
    dist, out_path = sys.argv[1], sys.argv[2]
    ctx_path = sys.argv[3] if len(sys.argv) > 3 else os.path.join(ROOT, "contexts.json")
    contexts = json.load(open(ctx_path))
    meta = {}
    ver_file = os.path.join(dist, ".claude-app-version")
    if os.path.exists(ver_file):
        meta["claude_app_version"] = open(ver_file).read().strip()
    data = {"meta": meta, "contexts": extract(dist, contexts)}
    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    with open(out_path, "w") as f:
        json.dump(data, f, indent=1, ensure_ascii=False, sort_keys=True)
    for c, t in data["contexts"].items():
        print(f"{c}: {len(t)} tokens, {sum(1 for v in t.values() if 'hex' in v)} colors")


if __name__ == "__main__":
    main()
