#!/usr/bin/env python3
"""Every app preference goes through `Prefs.store` (TestHooks.swift).

Why (2026-12-03): the test copy is the same bundle as the owner's Clust. A preference written to
`UserDefaults.standard` or a bare `@AppStorage` from a test changes the owner's app (theme, zoom,
sidebar width, transcript width). It happened twice in one day, so the build refuses it.
"""
import pathlib, re, sys

src = pathlib.Path(__file__).resolve().parents[2] / "app/Sources/ClaudeNative"
bad = []
for f in sorted(src.rglob("*.swift")):
    for n, line in enumerate(f.read_text().splitlines(), 1):
        code = line.split("//", 1)[0]
        if f.name == "TestHooks.swift" and "Prefs" in f.read_text() and "dictionaryRepresentation" in code:
            continue
        if "UserDefaults.standard" in code or re.search(r"@AppStorage\((?![^)]*store:)", code):
            bad.append(f"{f.relative_to(src)}:{n}: {line.strip()}")
if bad:
    print("prefslint: use Prefs.store (or @AppStorage(..., store: Prefs.store)):")
    print("\n".join(bad))
    sys.exit(1)
print("prefslint: ok")
