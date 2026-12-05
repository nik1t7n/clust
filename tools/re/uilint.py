#!/usr/bin/env python3
"""uilint: interaction rules that keep small hover and click bugs out (docs/perf/tooltips.md).

1. No system tooltips: `.help(...)` in SwiftUI and `toolTip =` on AppKit views draw the pale macOS bubble,
   which Claude.app never shows and which misdraws inside the AppKit feed. Use `.claudeTooltip(...)`,
   or `TooltipCenter.shared.hover(... from: view ...)` in AppKit.
2. Every `.sheet` / `.popover` content gets `.tooltipRoot()`, or its tooltips have nowhere to draw.
3. Nothing is added into a window's content view: it is SwiftUI's hosting view, which owns the order of
   its layers, so a view added there can be composited under the shell and never be seen (2026-12-04:
   the composer menus opened and closed on click, invisible). Overlays go to the frame view, above the
   content view (`CMenuLayer.attach`).
4. No SF Symbols: Claude.app draws every icon with its Anthropicons font, and SF Symbols differ in shape
   and stroke (2026-12-05: the owner saw the mismatch). Use `CIcon(glyph:)` in AppKit, `ClaudeIcon` or
   `ClaudeSymbol` in SwiftUI. Only the font-missing fallback may name a symbol, marked `uilint:fallback`.
"""
import pathlib, re, sys

root = pathlib.Path(__file__).resolve().parents[2] / "app/Sources/ClaudeNative"
bad = []
for f in sorted(root.glob("*.swift")):
    lines = f.read_text().splitlines()
    for i, line in enumerate(lines, 1):
        code = line.split("//", 1)[0]
        if re.search(r"\.help\(", code) or re.search(r"\btoolTip\s*=", code):
            bad.append(f"{f.name}:{i}: system tooltip, use .claudeTooltip: {line.strip()}")
        if re.search(r"Image\(systemName:|systemImage:|NSImage\(systemSymbolName:|NSImage\(symbolName:", code) \
                and "uilint:fallback" not in line:
            bad.append(f"{f.name}:{i}: SF Symbol, use a Claude glyph (CIcon / ClaudeIcon / ClaudeSymbol): {line.strip()}")
        if re.search(r"\.(sheet|popover)\(", code):
            block = "\n".join(l.split("//", 1)[0] for l in lines[i - 1:i + 90])
            if "tooltipRoot()" not in block:
                bad.append(f"{f.name}:{i}: sheet/popover content without .tooltipRoot()")
    # Rule 3: `.contentView?.addSubview(` directly, or a name bound to `.contentView` then given a subview.
    text = "\n".join(l.split("//", 1)[0] for l in lines)
    for m in re.finditer(r"\.contentView[?!]?\.addSubview\(", text):
        bad.append(f"{f.name}:{text[:m.start()].count(chr(10)) + 1}: subview added into a window's content view")
    for m in re.finditer(r"\blet\s+(\w+)\s*=\s*[\w.]*\.contentView\b(?!\s*\?*\.)", text):
        name = m.group(1)
        tail = text[m.end():m.end() + 2000]
        n = re.search(r"\b" + name + r"\.addSubview\(", tail)
        if n:
            bad.append(f"{f.name}:{text[:m.end() + n.start()].count(chr(10)) + 1}: subview added into a window's content view ({name})")
for b in bad:
    print(b)
print(f"uilint: {'ok' if not bad else str(len(bad)) + ' problems'}")
sys.exit(1 if bad else 0)
