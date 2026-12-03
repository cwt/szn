---
type: architecture_guideline
title: "szn Architecture Overview"
description: "How szn is structured: process model, server event loop, session/window/pane data model, rendering, input parsing, screen/grid, and command subsystem."
status: stable
sources:
  - src/main.zig
  - src/server/server.zig
  - src/server/loop.zig
  - src/session.zig
  - src/window.zig
  - src/screen.zig
  - src/grid.zig
  - src/hyperlink.zig
  - src/input.zig
  - src/io.zig
  - src/cmd/cmd.zig
verified: machine-confirmed
stale_after: 2027-01-01T00:00:00Z
tags: [architecture, overview, server, client, process-model]
timestamp: 2026-12-03T08:12:00Z
---

# Architecture Overview

szn is a from-scratch rewrite of tmux in Zig, targeting **Zig 0.16.0 and
0.17.x** (verified on 0.16.0 and 0.17.1). It keeps tmux's client/server shape
but replaces imsg with a tiny length-prefixed packet protocol and uses
owner-scoped allocation with deterministic teardown per session, window, and
pane instead of reference counting (the earlier `Session.arena` bump wrapper
was retired in `#542`).

> **Referencing convention:** this document names **symbols and files**, not
> line numbers. Line citations drift every time a file is edited — an earlier
> revision of this page carried ~25 of them and nearly all had rotted. To find
> a symbol, grep for its name.

## Process model

Entry point is `src/main.zig`. A single `szn` binary is both client and
server; it decides which role to take at startup.

- `detectNested()` blocks nested szn (env `SZN` set).
- `new-session`/`new` with no socket present: the process `fork()`s. The
  **child** becomes the server daemon (`runServerDaemon`), the **parent**
  becomes the interactive client that waits for the socket and connects.
- Plain `szn` with no args: `spawnDaemonAndAttach()` does the same fork.
- Attaching to an already-running server (`attach`): no fork, just connect.

> Key distinction from classic tmux: the **original process is the client**
> and the server is the forked child. The server does not spawn the client's
> attaching process.

## Server event loop

`src/server/loop.zig` is a `poll()`-based loop. `Loop` owns an
`fds: ArrayList(FdEntry)` plus reusable `pollfds`/`event_buf`. `pollOnce`
rebuilds the `pollfd[]` and calls `std.posix.poll`. `FdEntry.udata`
(`*anyopaque`) tags which pane a PTY fd belongs to.

`Server.run()` per iteration:

- `reapZombies()` drains exited children on `SIGCHLD`.
- `tickAutoscroll()` for copy-mode mouse scroll.
- Dispatches poll events: PTY events first (`handlePtyEvent`), then
  `stdin_fd`, the listener, and each client fd.

Watched fds: listener socket, each client fd, and each pane PTY master fd
(registered via `watchPanePty`). When the last session is gone the loop stops
(`loop.running = false`).

## Data model

| Type | File | Notes |
|------|------|-------|
| `Session` | `session.zig` | Backing `allocator`, `windows: ArrayList(*Window)`, `active_window`, per-session `Options` and default `window_options`. |
| `Window` | `window.zig` | `panes: ArrayList(*Pane)`, a binary-split `Layout` tree, options. |
| `Pane` | `window.zig` | `screen: Screen`, optional `pty`, optional `parser`, `dirty`, back-pointer to window. |

A pane's PTY is created in `Pane.spawn()` via `Pty.open()` + `Pty.spawn(...)`,
which `fork()`s the **shell child** — not the client. The pane id is passed to
the child via the `SZN`/`SZN_PANE` env vars. The PTY master fd is registered
with the loop.

## Rendering

`src/server/render.zig` holds `Display`, the server-side renderer that emits
escape sequences to a client fd (or captures into a buffer for one `.output`
packet).

- `renderAll()` builds a merged grid (last row reserved for the status bar),
  copies each pane's grid (including scrollback, offset by copy-mode scroll),
  remaps pane-local OSC 8 hyperlink IDs into the merged screen's store
  (`remapLink`), draws UTF-8 box borders, and positions the cursor.
- `renderContent()` keeps `last_cells` per display client and skips unchanged
  unlinked cells (incremental diff; cells carrying an OSC 8 hyperlink are
  re-emitted with explicit open/close transitions so the outer terminal retains
  link state across frames). On dirty lines, an O(w) pre-pass detects shaped
  precomposed vowel pairs (Thai SARA AM `U+0E33` and Lao SARA AM `U+0EB3`): if
  either the vowel or its preceding base consonant changes, the other half's
  cache entry in `last_cells` is invalidated with a poison sentinel (`0x1FFFFF`).
  Both cells are then re-emitted in ascending column order, preventing terminal
  font shapers (HarfBuzz in Kitty) from tearing down the cluster and leaving
  either glyph blank.
- `renderSixelImages()` forwards each pane's raw sixel DCS bytes verbatim, but
  only for images that are *fully contained* in the pane (others are erased).
  Cell↔pixel conversion uses the measured cell size; when a sixel is added
  before that is known, `Screen.addSixelImage` buffers it (`pending_sixel`) and
  the server pauses the pane's PTY feed until the `cell_size` reply arrives
  (`#204`).

`src/tty/tty.zig` provides `Term`, a lower-level emitter with cached
`cx/cy/fg/bg/attrs` to minimize redundant escapes; used in tests and as the
conceptual building block.

## Input parsing

`InputParser` in `src/input.zig` is a state machine with a fast-path
`advanceBatch` scanner for contiguous printable ASCII runs alongside its
byte-level ESC, CSI, OSC, and DCS/sixel states. Attached per pane and fed by
`Pane.feedPty` (bounded to a 64 KiB / 64-read budget per loop tick).

It handles cursor moves, erase, insert/delete line/char, scroll,
`DECSET`/`DECRST`, SGR, terminal queries (DA1/DA2, DSR, DECRQM,
`XTSMGRAPHICS` sixel negotiation), sixel DCS (accumulated then
`Screen.addSixelImage`, which buffers the image in `pending_sixel` until a
measured cell size is known — see `cell_size_needs_refresh`), OSC
title/clipboard/hyperlinks (OSC 8), and kitty keyboard (`CSI u`).

## Screen & grid

- `Cell` (`grid.zig`): `packed struct(u160)` — `char: u21`, `comb1`/`comb2`
  combining codepoints (`u13`), `attr: Attr`, `fg`/`bg: Colour`, `is_padding`,
  `link: u32` (1-based index into `Screen.hyperlinks`, `0` = none).
- `Attr` (`grid.zig`): `packed struct(u16)` of boolean style flags.
- `Colour` (`colour.zig`): `packed struct(u32)` — `tag: enum(u8)` + `u24`.
- `Grid` (`grid.zig`): ring-buffer `lines` (+ `start_index`) plus `history`
  (scrollback, `history_limit = 2000`). `GridLine` = `cells` + `dirty` +
  `wrapped` (for reflow).
- `Screen` (`screen.zig`): wraps a `Grid` + optional `alt_grid`, per-screen
  `hyperlinks: hyperlink.Store`, cursor, saved cursor, `Mode`
  (`packed struct(u32)`), `copy_mode`, `sixel_images`, kitty-kbd state.
- `SixelImage` (`screen.zig`): stores the raw DCS bytes + anchor position.

## Command subsystem

Commands are described by `CmdEntry` (`src/cmd/cmd.zig`) and assembled into a
**comptime** table (`CMD_TABLE`, exposed through `cmdTable()`) from the
`commands.*` instances — 49 entries. `parse`/`lookup`
tokenize and validate args; `dispatchCommand` (`src/server/dispatch.zig`)
calls `exec(server)` and returns a `DispatchResult`
(`.ready`/`.err`/`.exit`/`.wait`). Handlers operate directly on `*Server`.

## Directory layout

- `src/` root — core modules: `main`, `session`, `window`, `screen`, `grid`,
  `hyperlink`, `input`, `io`, `colour`, `char_width`, `key`, `key_binding`,
  `options`, `cfg`, `layout`, `choose`, `mode_copy`, `clock`, `buffer`,
  `format`, `status`, `thai`, `socket_path`, `log`, `integration`,
  `bench_exports`, `compat`
  (cross-toolchain shims for Zig 0.16/0.17 and safe raw Linux termios ioctls — see
  [Zig version compatibility](https://github.com/cwt/szn/blob/main/README.md#zig-version-compatibility)).
- `src/server/` — `server`, `loop`, `protocol`, `socket`, `pty`,
  `message_reader`, `dispatch`, `render`.
- `src/client/` — `client`, `connect`, `raw` (termios raw mode via `compat`).
- `src/tty/` — `tty`, `tty_key` (byte→`Event` incl. SGR mouse), `fd_writer`.

## Design principles (from `AGENTS.md`)

- Owner-scoped allocation per session/pane lifecycle (deterministic teardown on
  `Session.deinit`/`killWindow` and `Pane.deinit`, no reference counting).
- Global state minimized — context passed explicitly through
  `Server`/`Screen`/`Pane`. Three exceptions are documented and deliberate:
  the async-signal handler flags (`sigchldFlag`, `sigwinchFlag`, `sighupFlag`),
  which a POSIX signal handler cannot avoid; the lazily-loaded `libthai` handle
  (`thai.zig`); and the logger's fd/level state (`log.zig`). Terminal-width
  tables in `char_width.zig` are process-wide by design and are declared
  server-scoped rather than per-session — see `options.isServerScoped`.
  Run `rg -n '^var ' src/` before assuming a subsystem is context-free.
- Protocols over inheritance; IPC is a simple packet protocol, not imsg.
- Comptime command/key-binding/option tables; hardcode modern terminal
  behaviour (no terminfo, SGR mouse 1006, kitty keyboard).
