---
type: project_priority
title: "szn Functional Clone Progress"
description: "Progress tracker toward a fully functional tmux clone."
status: stable
sources:
  - src/
  - build.zig.zon
verified: machine-confirmed
stale_after: 2026-12-31T00:00:00Z
tags: [progress, roadmap, parity, milestones]
timestamp: 2026-12-14T03:48:42Z
---

# szn — Functional Clone Progress

Track progress toward a fully functional tmux clone.
Based on code audit as of 2026-06-21.

## Current State: 1,218 passing tests (1,218 total), v0.14.4 release (bundles #636–#645). Dual Zig 0.16/0.17 toolchain support from a single source tree (including safe raw Linux `TCGETS`/`TCSETS` termios wrappers in `src/compat.zig`), end-to-end OSC 8 hyperlinks with per-screen storage (`src/hyperlink.zig`), merged-screen re-emission, and bare left-click `xdg-open`, 5-phase algorithmic performance architecture overhaul (O(N) text reflow with Tier A/B fast paths, head-offset `io.ByteQueue` & `MessageReader`, O(1) sixel refcount guards and per-pane containment table, bounded 64 KiB PTY drain, 100 ms `tcgetpgrp` throttle, diff-guarded split borders, O(H) region rotation, and 2-level BMP `charWidth` lookup table), `zig build bench` microbenchmark harness (`tools/bench_algo.zig`), mouse drag-to-resize on interior split borders, 10 ms default `escape-time`, custom title preservation + `ESC k` support (#563), `OSC 0/2` `pane_title` separation + tmux-style status window-list viewport scrolling with `<`/`>` markers (#634), in-place `Window.init` fixing dangling stack pointers (#635), `runServerDaemon` initial-session race fix (#566), isolated `bench.sh` parity (#567), lifecycle memory reclamation (#542), Lao script reflow, RPM packaging, hot-path batch parsing (`advanceBatch`, `writeStr`), VS16 emoji presentation width (`variation-selector-always-wide`), hardened Sixel engine, and 643 bug tracker entries with 0 open (#1–#300, #303–#645; the 2026-12-10 sweep filed and fixed #581–#623, #636 fixed the `Screen.init`/`Pane.init` by-value follow-up to #635, #637 fixed the pre-existing `Pane.restoreSavedGrid` fallback that dropped the grid eviction context, and the 2026-12-14 full closed-bug re-audit filed #638 (scrollUp OOM error-path leak/premature evict notify), #639 (`catch {}` logging regression vs #339), and #640 (CmdEntry dispatch guideline exception); #641 (detach write discard), #642 (last managed AutoHashMap), and #643 (unbounded layout depth, capped at creation in `Layout.splitPane`); #644 (read-only scrollable command-output view for `show-options` et al.) and #645 (status-message control-character sanitization and display-width clamping) fixed).

Thai & Lao text rendering & reflow correctness sweep (#502–#505, SARA AM diff-cache cluster repair): compound-vowel cluster integrity (`เ-าะ` patterns no longer split at reflow boundaries), atomic state transitions for runtime `libthai` loading in `src/thai.zig`, and two-way SARA AM diff repair (`Display.renderContent` pre-pass covering Thai `U+0E33` and Lao `U+0EB3` with deduplicated `resolveCell` and isolated `thai.isSaraAm`).

**Dual-toolchain support (2026-10-05):** szn now compiles on **both Zig 0.16.0
and 0.17.x** from one source tree. Zig 0.17 removed or renamed a number of std
APIs; each was replaced with a spelling that exists in *both* releases
(`bufPrintSentinel`, `meta.fieldNames`, `mem.zeroes`, `allocSentinel`,
`ascii.eqlIgnoreCase`, `= .empty`), and the cases needing shared shims
(`Allocator.dupeZ`, `std.ascii.indexOfIgnoreCase`, optimize-tag checks,
`monotonicNs`, and safe `tcgetattr`/`tcsetattr` issuing raw Linux
`TCGETS`/`TCSETS` ioctls to avoid glibc's 60B vs Zig's 44B `termios` stack
overflow under `link_libc`) were routed through `src/compat.zig`. The only
comptime version branches are `@hasField` gates in `build.zig`
(`Build.build_root`, `.Debug` tag, `Build.args`).
`zig build test` passes **1,218/1,218 on 0.16.0 and on 0.17.1** (`detectNested` self-skips inside szn; re-verified 2026-12-28 with `-Doptimize=ReleaseFast` on a clean cache).

---

## Migration Phase Audit

| Phase | Description | Status | Tests | Notes |
|-------|-------------|--------|-------|-------|
| 0 | Scaffolding + Test Harness | ✅ Done | — | build.zig, test.zig, log.zig (`err.zig` was removed — see bug #36) |
| 1 | Grid + Colour + Screen | ✅ Done | ~90 | Cell, Grid, Screen, Colour all complete |
| 2 | Key + Session + Window + Layout | ✅ Done | ~40 | Key parse/format, Session, Window, Pane, Layout tree |
| 3 | Options + Config | ✅ Done | ~25 | Options store, config parser (set, bind, source, if-shell) |
| 4 | TTY Output Engine | ✅ Done | ~35 | Term writer, cursor, SGR, clearing, scroll region, alt screen |
| 5 | TTY Input Parsing | ✅ Done | ~25 | InputReader: keys, mouse, UTF-8, focus, paste, kitty |
| 6 | Input Escape Parser | ✅ Done | ~80 | CSI, OSC, DCS, DECSET, SGR, scroll regions, alt screen |
| 7 | Format + Status | ✅ Done | ~30 | format.zig and status.zig complete |
| 8 | Mode + Key Bindings | ✅ Done | ~40 | copy mode and key bindings structure complete |
| 9 | Client-Server IPC | ✅ Done | ~30 | IPC protocols, unix sockets, and live client-server communication complete |
| 10 | Commands | ✅ Done | ~74 | All 49 commands registered in `CMD_TABLE` (including set-window-option / setw, copy-mode, paste-buffer, find-window, show-messages, and list-keys) |
| 11 | Full Integration | ✅ Done | ~30 | integration.zig integration test suite complete |

**Total: 1,218 / 1,218 tests passing (verified 2026-12-28, Zig 0.16.0 and 0.17.1, `-Doptimize=ReleaseFast`; `detectNested` self-skips inside szn). All Phases 0–11 fully complete.**

> The per-phase **Tests** column above is a snapshot taken when each phase
> landed, not a partition of the current total — later phases and audit sweeps
> added tests to earlier modules, so those figures do not sum to the current
> total.

---

## Feature Gaps (by priority)

### P0 — Usable Daily Driver (All Completed)

* **Prefix key interception**: ✅ Done (integrated in `Server.handleStdin`).
* **Key binding dispatch**: ✅ Done (integrated via `KeyDispatcher` and `executeAction`).
* **Pane splitting (real)**: ✅ Done (wired `layout.zig` into `Window.splitPane`).
* **Pane rendering (multi)**: ✅ Done (supported by `Display.renderAll` rendering grid splits).
* **Detach / attach**: ✅ Done (integrated with IPC socket protocols).
* **IPC command protocol**: ✅ Done (wired in `Server.handleClient` to parse and run commands).

---

## Milestones

### M1: Interactive Multi-Pane (target: usable daily driver)

- [x] Prefix key (`C-b`) detection in main loop
- [x] Key binding table + dispatch
- [x] Real pane splitting with layout resize
- [x] Multi-pane rendering with borders
- [x] select-pane, select-window commands
- [x] Basic IPC protocol and command dispatch

### M2: Configurable & Scriptable

- [x] Option stores & inheritance (Session -> Window option stores)
- [x] Load config file at startup (`~/.szn.conf` or `~/.tmux.conf`)
- [x] Config commands (`bind-key`, `unbind-key`, `set-option`, `show-options`, `source-file`, `resize-pane`)
- [x] SGR mouse reporting (1006) and click-to-focus
- [x] Escape sequence input buffering
