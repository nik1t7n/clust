#!/usr/bin/env python3
"""Convert Claude.app's bundled Anthropic fonts (woff2) to TTF for CoreText.

The fonts stay on this machine: they are read from the locally installed Claude.app
bundle and written to ~/.claude-native/fonts (never committed). ClaudeNative registers
whatever it finds there at launch and falls back to the system font otherwise.

Usage: extract_fonts.py <extracted ion-dist dir> [out dir]
Needs fontTools + brotli (tools/re/.venv).
"""
import json
import os
import re
import sys

from fontTools.ttLib import TTFont

FACE = re.compile(r"@font-face\{([^}]*)\}")


def faces(dist):
    seen = {}
    for dirpath, _, names in os.walk(os.path.join(dist, "assets")):
        for nm in names:
            if not nm.endswith(".css"):
                continue
            css = open(os.path.join(dirpath, nm), encoding="utf-8", errors="replace").read()
            for body in FACE.findall(css):
                fam = re.search(r"font-family:\s*\"?([\w-]+)\"?", body)
                src = re.search(r"url\(\"?([^)\"]+\.woff2)\"?\)", body)
                if not fam or not src or not fam.group(1).lower().startswith("anthropic"):
                    continue
                style = re.search(r"font-style:\s*(\w+)", body)
                weight = re.search(r"font-weight:\s*([\d ]+)", body)
                ur = re.search(r"unicode-range:\s*([^;]+)", body)
                key = (fam.group(1), style.group(1) if style else "normal", src.group(1))
                seen[key] = {
                    "family": fam.group(1),
                    "style": style.group(1) if style else "normal",
                    "weight": weight.group(1).strip() if weight else "400",
                    "src": src.group(1),
                    "unicode_range": ur.group(1).strip() if ur else None,
                }
    return list(seen.values())


def main():
    dist = sys.argv[1]
    out = sys.argv[2] if len(sys.argv) > 2 else os.path.expanduser("~/.claude-native/fonts")
    os.makedirs(out, exist_ok=True)
    manifest = []
    for f in faces(dist):
        woff = os.path.join(dist, f["src"].lstrip("/"))
        if not os.path.exists(woff):
            print("missing", woff)
            continue
        name = f"{f['family']}-{f['style']}-{os.path.basename(woff).split('.')[0]}.ttf"
        dst = os.path.join(out, name)
        font = TTFont(woff)
        font.flavor = None
        font.save(dst)
        ps = font["name"].getDebugName(6)
        fam = font["name"].getDebugName(16) or font["name"].getDebugName(1)
        axes = [(a.axisTag, a.minValue, a.defaultValue, a.maxValue) for a in font["fvar"].axes] if "fvar" in font else []
        manifest.append({**f, "file": name, "postscript": ps, "internal_family": fam, "axes": axes})
        print(f"{f['family']:30} {f['style']:7} -> {name}  ps={ps} axes={axes}")
    json.dump(manifest, open(os.path.join(out, "fonts.json"), "w"), indent=1)


if __name__ == "__main__":
    main()
