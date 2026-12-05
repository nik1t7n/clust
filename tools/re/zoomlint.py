#!/usr/bin/env python3
"""Keep every view length zoom-aware (see app/Sources/ClaudeNative/Zoom.swift).

A raw CSS-px literal in a layout position (padding, frame, spacing, radius, font size,
offset, insets, size constants) does not follow the UI zoom, so at 120 % it renders 1/1.2
too small next to zoomed text. Such literals are written `12.z` instead.

    zoomlint.py          report offenders, exit 1 if any (run by app/build-app.sh)
    zoomlint.py --fix    rewrite them in place (`12` -> `12.z`, size constants -> computed)

Literals with |value| <= 1 are hairlines/ratios and stay raw. A line ending in
`// zoom:raw` is skipped on purpose (window minimum sizes, measured pixel values).
String literals and comments are ignored, so inline HTML/CSS is never touched.
"""
import os
import re
import sys

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SRC = os.path.join(REPO, "app/Sources/ClaudeNative")
SKIP_FILES = {"App.swift", "Zoom.swift"}

NUM = r"-?\d+(?:\.\d+)?"
LABELS = ("width|height|minWidth|maxWidth|idealWidth|minHeight|maxHeight|idealHeight|spacing|"
          "cornerRadius|radius|size|ofSize|minLength|top|leading|bottom|trailing|x|y|lineSpacing")
PATTERNS = [
    # labelled arguments: .frame(width: 28), spacing: 8, cornerRadius: 6, .offset(y: -2) ...
    re.compile(rf"(?<![\w.])(?:{LABELS})\s*:\s*(?P<n>{NUM})(?![\w.])"),
    # .padding(8), .padding(.horizontal, 12), .padding([.top, .bottom], 4), .lineSpacing(3)
    re.compile(rf"\.(?:padding|lineSpacing)\(\s*(?:(?:\.\w+|\[[^\]]*\])\s*,\s*)?(?P<n>{NUM})\s*\)"),
    # stored defaults: var size: CGFloat = 28 (evaluated per instance, so `28.z` follows zoom)
    re.compile(rf"(?<!static )(?:var|let) \w+: CGFloat = (?P<n>{NUM})(?![\w.])"),
]
CONST = re.compile(rf"^(?P<ind>\s*)(?P<mod>(?:private |fileprivate )?static) let (?P<name>\w+): CGFloat = (?P<n>{NUM})\s*$")


def code_mask(text: str) -> list:
    """True for characters that are code (not inside a string literal or comment)."""
    mask = [True] * len(text)
    i, n = 0, len(text)
    while i < n:
        if text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            for k in range(i, j):
                mask[k] = False
            i = j
        elif text.startswith('"""', i):
            j = text.find('"""', i + 3)
            j = n if j < 0 else j + 3
            for k in range(i, j):
                mask[k] = False
            i = j
        elif text[i] == '"':
            j = i + 1
            while j < n and text[j] != '"' and text[j] != "\n":
                j += 2 if text[j] == "\\" else 1
            for k in range(i, min(j + 1, n)):
                mask[k] = False
            i = j + 1
        else:
            i += 1
    return mask


def scan(text: str):
    """Yield (start, end) spans of raw numbers that should be zoomed."""
    mask = code_mask(text)
    lines_raw = set()
    pos = 0
    for line in text.split("\n"):
        if line.rstrip().endswith("// zoom:raw"):
            lines_raw.add(pos)
        pos += len(line) + 1
    line_starts = [m.start() for m in re.finditer(r"^", text, re.M)]

    def line_start(p):
        lo, hi = 0, len(line_starts) - 1
        while lo < hi:
            mid = (lo + hi + 1) // 2
            if line_starts[mid] <= p:
                lo = mid
            else:
                hi = mid - 1
        return line_starts[lo]

    spans = set()
    for pat in PATTERNS:
        for m in pat.finditer(text):
            s, e = m.span("n")
            if not mask[s] or line_start(s) in lines_raw:
                continue
            if abs(float(m.group("n"))) <= 1:
                continue
            spans.add((s, e))
    return sorted(spans)


def process(path: str, fix: bool):
    text = open(path).read()
    found = []
    out_lines = []
    for ln, line in enumerate(text.split("\n"), 1):
        m = CONST.match(line)
        if m and abs(float(m.group("n"))) > 1 and not line.rstrip().endswith("// zoom:raw"):
            found.append((ln, line.strip()))
            line = f"{m.group('ind')}{m.group('mod')} var {m.group('name')}: CGFloat {{ {m.group('n')}.z }}"
        out_lines.append(line)
    text2 = "\n".join(out_lines)
    spans = scan(text2)
    for s, _ in spans:
        ln = text2.count("\n", 0, s) + 1
        found.append((ln, text2.split("\n")[ln - 1].strip()))
    if fix and found:
        for s, e in reversed(spans):
            num = text2[s:e]
            text2 = text2[:s] + (f"({num}).z" if num.startswith("-") else f"{num}.z") + text2[e:]
        open(path, "w").write(text2)
    return found


def main():
    fix = "--fix" in sys.argv
    total = 0
    for root, _, files in os.walk(SRC):
        if "Generated" in root:
            continue
        for f in sorted(files):
            if not f.endswith(".swift") or f in SKIP_FILES:
                continue
            found = process(os.path.join(root, f), fix)
            total += len(found)
            if not fix:
                for ln, src in found:
                    print(f"{os.path.relpath(os.path.join(root, f), REPO)}:{ln}: raw length, write N.z: {src[:110]}")
    if fix:
        print(f"zoomlint: rewrote {total} raw lengths")
    elif total:
        print(f"zoomlint: {total} raw lengths (run tools/re/zoomlint.py --fix)")
        sys.exit(1)
    else:
        print("zoomlint: ok")


if __name__ == "__main__":
    main()
