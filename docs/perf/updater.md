# The updater in seconds (2026-12-04)

## Problem

`app/update-app.sh` took 86 to 94 s. Measured step by step: cargo 0.4 s, lints 0.5 s, icon 0.4 s,
packaging and signing 0.5 s, quit 0.1 s, install 0.5 s, reopen 0.1 s, and the Swift build 47 to 75 s
(47 s warm; cold whenever a test build had removed `app/.build`, which `app/swift-build.sh` does).

The Swift build was the whole-module release build: one compiler job for all 34k lines, no incremental
mode. Its frontend timers (`-stats-output-dir`): 46 s in all, of which SIL optimization 26.7 s and type
checking 11.8 s, both on one thread; LLVM already ran on 10 threads. Slow type-check spots add up to
about 3.5 s, so fixing them would not change the picture.

## Why the installed app was the slow build

Earlier the same day the per-file -O build (incremental, 4 to 8 s after an edit) hitched about twice
as much on the heavy feed bench (resize 249 vs 116 ms/s). That was measured while the feed rows,
header and window shell were SwiftUI, where cross-file inlining of generic view code matters. Those
are AppKit now, so the number was measured again.

## Measurement (tools/bench/quick.sh appkit, heavy fixture, same Mac, interleaved)

| scenario | whole-module, hitch ms/s per run | per-file, hitch ms/s per run |
| --- | --- | --- |
| flick | 9.8, 2.7, 2.9 | 11.7, 3.2 |
| stream | 37.2, 14.1, 26.1 | 14.6, 10.0 |
| width | 28.1, 18.1, 26.3 | 26.4, 25.4 |
| grow | 19.7, 9.8, 27.3, 21.5, 103.2, 13.2 | 33.7, 94.1, 0.0, 95.2, 0.0, 3.8 |
| panel | 314, 265, 246, 241, 81, 82 | 215, 79, 210, 0, 95, 83 |

The two builds are within run-to-run noise on every scenario; both show the same occasional 100 ms
outlier on grow and the same spread on panel (the panel is still SwiftUI).

## Change

`app/build-app.sh` uses the same incremental per-file build as tests. `RELEASE=1 app/swift-build.sh`
still builds the whole-module binary for an A/B. The updater log now prints each step's time.

Result: build 2 s when the Swift code did not change, about 5 s after a one-file edit (`build-app.sh`
4.9 s in all), then quit 0.1 s, install 0.5 s, reopen 0.1 s. Before: 86 to 94 s.

## Alternatives not taken

- Splitting the app into several modules: parallel and incremental whole-module builds, but every
  cross-module call needs public API and loses inlining unless marked; a large refactor for what the
  per-file build already gives.
- Keeping the whole-module build and speeding it up: the 27 s of SIL optimization is one thread and
  has no flag that parallelises it.
