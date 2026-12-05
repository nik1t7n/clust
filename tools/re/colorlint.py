#!/usr/bin/env python3
"""Keep colours out of the views: every colour comes from Claude.app's tokens.

A raw colour literal in a view (hex string, `Color(red:...)`, `NSColor(calibratedRed:...)`,
`CGColor(red:...)`) is a colour nobody can trace to Claude.app, so a Claude.app update or the
other theme never reaches it. Views use `ClaudeTheme.*` / `DT.C.*` (Generated/DesignTokens.swift,
from design/tokens.json), which are regenerated from the extracted bundle.

    colorlint.py            report offenders above the allowance, exit 1 if any (run by every build)
    colorlint.py --update   rewrite tools/re/colorlint.allow with today's counts (after a clean-up
                            or after reviewing new exceptions)

Scope: app/Sources/ClaudeNative/*.swift except Generated/ and Theme.swift (where tokens are
defined). Comments are ignored. A line ending in `// color:raw` is skipped on purpose (a colour
that is truly not a Claude.app token, e.g. the syntax-highlighter palette; say why in the comment).

The allowlist (tools/re/colorlint.allow) is a ratchet, one line per file: `<file> <count>  # why`.
A file may have at most that many raw colours; a file with more fails the build, a file with
fewer prints a reminder to lower it. So the exceptions that exist today stay visible and can only
shrink; they are listed with the reason, never hidden.

Why (2026-12-03): the final parity pass found hard-coded colours in views (the dark user bubble
fill, markdown code and quote colours) that no token update could ever reach; the same class of
defect twice becomes an automated check (owner rule), as zoomlint.py did for lengths.
"""
import os
import re
import sys

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SRC = os.path.join(REPO, "app/Sources/ClaudeNative")
ALLOW = os.path.join(os.path.dirname(os.path.abspath(__file__)), "colorlint.allow")
SKIP_FILES = {"Theme.swift"}

PATTERNS = [
    re.compile(r"#[0-9A-Fa-f]{8}\b|#[0-9A-Fa-f]{6}\b"),                      # hex, in code or in a string
    re.compile(r"\bColor\(\s*(?:red|white|hue|\.sRGB|\.displayP3|\.sRGBLinear)\b"),
    re.compile(r"\bNSColor\(\s*(?:calibrated\w*|srgb\w*|device\w*|displayP3\w*|genericGray\w*|red|white|hue)\s*:"),
    re.compile(r"\bCGColor\(\s*(?:red|gray|srgbRed|genericGrayGamma\w*)\s*:"),
]


def strip_comments(text: str) -> str:
    """Blank `//` and `/* */` comments (keeping newlines), leaving strings alone."""
    out, i, n = [], 0, len(text)
    while i < n:
        if text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append("".join("\n" if c == "\n" else " " for c in text[i:j]))
            i = j
        elif text[i] == '"':
            j = i + 1
            while j < n and text[j] != '"' and text[j] != "\n":
                j += 2 if text[j] == "\\" else 1
            out.append(text[i:j + 1])
            i = j + 1
        else:
            out.append(text[i])
            i += 1
    return "".join(out)


def offenders():
    res = {}
    for name in sorted(os.listdir(SRC)):
        if not name.endswith(".swift") or name in SKIP_FILES:
            continue
        raw = open(os.path.join(SRC, name), encoding="utf-8").read()
        code = strip_comments(raw).split("\n")
        rawl = raw.split("\n")
        hits = []
        for ln, line in enumerate(code, 1):
            if rawl[ln - 1].rstrip().endswith("// color:raw"):
                continue
            if any(p.search(line) for p in PATTERNS):
                hits.append((ln, rawl[ln - 1].strip()))
        if hits:
            res[name] = hits
    return res


def read_allow():
    allow = {}
    if os.path.exists(ALLOW):
        for line in open(ALLOW):
            body = line.split("#")[0].split()
            if len(body) == 2:
                allow[body[0]] = int(body[1])
    return allow


def main():
    found = offenders()
    if "--update" in sys.argv:
        old_text = open(ALLOW).read() if os.path.exists(ALLOW) else ""
        why = {}
        for line in old_text.splitlines():
            if "#" in line and line.split("#")[0].split():
                why[line.split()[0]] = line.split("#", 1)[1].strip()
        header = [l for l in old_text.splitlines() if l.startswith("#") or not l.strip()]
        with open(ALLOW, "w") as f:
            f.write("\n".join(header).rstrip("\n") + "\n\n" if header else "")
            for name, hits in sorted(found.items()):
                f.write(f"{name} {len(hits)}  # {why.get(name, 'TODO say why')}\n")
        print(f"colorlint: allowlist rewritten ({sum(len(h) for h in found.values())} raw colours in {len(found)} files)")
        return 0
    allow = read_allow()
    bad = 0
    for name, hits in found.items():
        limit = allow.get(name, 0)
        if len(hits) > limit:
            bad += 1
            print(f"{name}: {len(hits)} raw colour literals, {limit} allowed")
            for ln, text in hits[:12]:
                print(f"  {ln}: {text[:140]}")
    for name, limit in allow.items():
        have = len(found.get(name, []))
        if have < limit:
            print(f"colorlint: {name} has {have} raw colours, allowance says {limit}: run colorlint.py --update")
    if bad:
        print("\ncolorlint: use ClaudeTheme.* / DT.C.* (Claude.app tokens). A colour that is truly not a token:"
              " end the line with `// color:raw` and say why, or add the file to tools/re/colorlint.allow.")
        return 1
    print("colorlint: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
