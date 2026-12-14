const std = @import("std");
const testing = std.testing;
const colour = @import("colour.zig");
const grid = @import("grid.zig");
const char_width = @import("char_width.zig");
const hyperlink = @import("hyperlink.zig");

/// Upper bound on a sixel's DCS payload. With the server/client output buffers
/// raised to 16 MiB, sixels up to this size can be relayed in a single frame;
/// anything larger is dropped (logged) so a pathological image can't be placed
/// and then re-rendered forever (bug #298).
pub const MAX_SIXEL_DATA = 8 * 1024 * 1024;

/// A sixel image stored as the raw DCS bytes (ESC P ... ESC \) received from
/// the child process. We keep the original bytes so we can re-emit them
/// verbatim to the outer terminal, which handles actual pixel rendering.
/// The image is anchored to the cell position of the cursor at the moment the
/// DCS sequence started. `cell_w` / `cell_h` are the number of character
/// cells the image occupies (derived from pixel dimensions / cell size).
pub const SixelImage = struct {
    /// Raw DCS sequence bytes including the leading ESC P and trailing ESC \
    data: []u8,
    /// Cell column where the image starts (cursor x when DCS began)
    col: u32,
    /// Cell row where the image starts (cursor y when DCS began)
    row: i32,
    /// Width in pixels (parsed from sixel P2 parameter or 0 if unknown)
    px_width: u32,
    /// Height in pixels (counted from sixel band count * 6, or 0 if unknown)
    px_height: u32,
    /// Unique monotonically increasing Sixel image ID
    id: u32,
    /// Pane-relative top-left anchor of the image. Stored once on the image
    /// (bug #200) so the render position is reconstructable from the image
    /// itself rather than from per-cell `comb1`/`comb2` offsets, which are a
    /// consistency hazard if a cell is partially overwritten.
    anchor_col: u32 = 0,
    anchor_row: i32 = 0,
    /// True when this image was placed on the alternate screen. Used by
    /// `shiftSixelAnchors` to skip shifting alt-screen images when the
    /// main grid scrolls (and vice versa), fixing bug #219.
    alt_screen: bool = false,

    pub fn deinit(self: *SixelImage, allocator: std.mem.Allocator) void {
        allocator.free(self.data);
    }
};

/// A sixel captured from the PTY but not yet placed because the terminal's
/// real cell pixel size has not been measured yet. Held until a `cell_size`
/// response arrives (see #204) so the cursor advance / marker rows use the
/// correct footprint instead of the built-in defaults.
pub const PendingSixel = struct {
    data: []u8,
    px_width: u32,
    px_height: u32,

    pub fn deinit(self: PendingSixel, allocator: std.mem.Allocator) void {
        allocator.free(self.data);
    }
};

/// Pane-relative top-left cell anchor (clamped to >= 0) an image was last
/// drawn at. Used by the renderer to erase a moved/removed image's overlay
/// pixels (bug #195).
pub const SixelAnchor = struct {
    col: i32,
    row: i32,
};
const Cell = grid.Cell;
const Grid = grid.Grid;
const GridLine = grid.GridLine;
const Colour = colour.Colour;

pub const Error = grid.Error || error{OutOfMemory};

pub const Cursor = struct {
    x: u32 = 0,
    y: u32 = 0,
    visible: bool = true,
    style: CursorStyle = .block,
    blink: bool = true,
};

pub const CursorStyle = enum(u8) {
    block,
    underline,
    bar,
};

pub const Mode = packed struct(u32) {
    insert: bool = false,
    keypad: bool = false,
    line_wrap: bool = true,
    mouse_standard: bool = false,
    mouse_button: bool = false,
    mouse_any: bool = false,
    mouse_sgr: bool = false,
    focus: bool = false,
    paste: bool = false,
    alt_screen: bool = false,
    cursor: bool = true,
    origin: bool = false,
    sync: bool = false,
    _padding: u19 = 0,
};

pub const Screen = struct {
    allocator: std.mem.Allocator,
    grid: Grid,
    alt_grid: ?Grid = null,
    /// OSC 8 hyperlinks used by this pane. Kept per-screen (not global) so
    /// cell IDs stay local and the renderer can remap them into its merged
    /// grid without collisions between panes.
    hyperlinks: hyperlink.Store = undefined,
    cursor: Cursor = .{},
    saved_cursor: ?Cursor = null,
    /// Rendition + origin saved by DECSC alongside the cursor (bug #589):
    /// tmux's input_save_state copies the full cell and the mode word.
    saved_cell: ?Cell = null,
    saved_origin: bool = false,
    alt_cursor: Cursor = .{},
    alt_saved_cursor: ?Cursor = null,
    alt_saved_cell: ?Cell = null,
    alt_saved_origin: bool = false,
    mode: Mode = .{},
    scroll_region: ?[2]u32 = null,
    alt_scroll_region: ?[2]u32 = null,
    cur_cell: Cell = Cell.empty(),
    dirty: bool = true,
    copy_mode: ?@import("mode_copy.zig").CopyMode = null,
    clock_mode: bool = false,
    clock_utc: bool = false,
    tab_stop: u32 = 8,
    /// Sixel images received from child processes, stored in a ring buffer registry.
    sixel_images: [64]?SixelImage = std.mem.zeroes([64]?SixelImage),
    /// Number of non-null entries currently in `sixel_images` (0..64), kept in
    /// sync on every slot transition so `hasSixelImages()`, cell refcount
    /// guards, and renderer fast-paths are O(1) without scanning all 64 slots.
    active_sixel_count: u8 = 0,
    next_sixel_id: u32 = 0,
    /// Per-slot reference count: number of grid cells currently referencing
    /// this sixel image (bug #225). Replaces the O(n) cell-scan in
    /// `isImageReferenced` with an O(1) array lookup.
    sixel_refcounts: [64]usize = std.mem.zeroes([64]usize),
    /// Anchor (pane-relative top-left cell, clamped to >= 0) each registry
    /// slot's sixel image was last drawn at during the previous render frame.
    /// The renderer uses this to erase a moved/removed image's overlay pixels
    /// (bug #195): the terminal's separate sixel layer is not cleared by `ECH`,
    /// so without tracking the last anchor a scrolling image leaves a smear
    /// trail, and a removed image leaves a permanent ghost.
    sixel_last_anchor: [64]?SixelAnchor = std.mem.zeroes([64]?SixelAnchor),
    /// True when at least one entry in `sixel_last_anchor` is non-null, letting
    /// `Display.renderSixelImages` skip its 128-slot Phase 0 scan in O(1).
    has_last_sixel_anchors: bool = false,
    /// Image id each slot was last drawn with, so a replacement at the same
    /// anchor (e.g. a preview thumbnail swapping content) is detected as a
    /// change even though the position didn't move (bug #298).
    sixel_last_id: [64]?u32 = std.mem.zeroes([64]?u32),
    /// Terminal cell size in pixels, used to convert sixel pixel dimensions into
    /// character-cell extents (bug #199). Defaults match the common 10×20 metrics
    /// but should be set from the real terminal (e.g. DECSLPP / font metrics).
    cell_px_width: u32 = 10,
    cell_px_height: u32 = 20,
    /// True once `cell_px_width/height` hold a measured value rather than the
    /// built-in defaults. The early oversized-image drop in `addSixelImage`
    /// waits for this so it never mis-judges an image against stale defaults.
    cell_size_known: bool = false,
    /// A sixel buffered while `cell_size_known` is false. The server pauses
    /// this pane's PTY feed and bounds the wait with its own timer (see #204).
    pending_sixel: ?PendingSixel = null,
    /// Set true when a sixel is added, signalling the server to query the
    /// display terminal for current cell pixel dimensions before the next
    /// render. The server clears this after sending the request.
    cell_size_needs_refresh: bool = false,
    force_clear: bool = false,
    last_char: ?u21 = null,
    extkeys: u8 = 0,
    kitty_kbd_flags: u32 = 0,
    kitty_kbd_stack: [8]u32 = std.mem.zeroes([8]u32),
    kitty_kbd_stack_len: u8 = 0,

    /// Initialize `self` in-place so `grid.on_line_evict_ctx` — and the same
    /// context on `alt_grid` — bind to the screen's final address rather than
    /// a stack-local return temporary (bug #636).
    pub fn init(self: *Screen, allocator: std.mem.Allocator, width: u32, height: u32) Error!void {
        self.* = .{
            .allocator = allocator,
            .grid = try Grid.init(allocator, width, height),
            .hyperlinks = hyperlink.Store.init(allocator),
            .copy_mode = null,
        };
        self.setupGridEviction();
    }

    pub fn deinit(self: *Screen) void {
        self.hyperlinks.deinit();
        self.grid.deinit();
        if (self.alt_grid) |*g| g.deinit();
        if (self.pending_sixel) |p| p.deinit(self.allocator);
        for (&self.sixel_images) |*opt_img| {
            if (opt_img.*) |*img| {
                img.deinit(self.allocator);
            }
        }
    }

    /// Resolve a display row to its backing cells, honoring copy-mode scroll.
    /// Shared with the renderer and click hit-testing so the two cannot drift.
    pub fn rowCells(self: *const Screen, y: usize) ?*const std.ArrayList(grid.Cell) {
        const hist_len = self.grid.historyLen();
        const scroll: isize = @intCast(if (self.copy_mode) |cm| cm.scroll_offset else 0);
        const combined_idx = @as(isize, @intCast(hist_len)) - scroll + @as(isize, @intCast(y));
        if (combined_idx < 0) return null;
        if (combined_idx < hist_len) return &self.grid.getHistoryLine(@as(usize, @intCast(combined_idx))).cells;
        const visible_y = combined_idx - @as(isize, @intCast(hist_len));
        if (visible_y < self.grid.height) return &self.grid.getLine(@intCast(visible_y)).cells;
        return null;
    }

    /// Cell at a display coordinate, or null when the coordinate is off-screen.
    pub fn cellAt(self: *const Screen, x: u32, y: u32) ?grid.Cell {
        const cells = self.rowCells(y) orelse return null;
        if (x >= cells.items.len) return null;
        return cells.items[x];
    }

    /// URI of the hyperlink under a display coordinate, if any.
    pub fn hyperlinkAt(self: *const Screen, x: u32, y: u32) ?[]const u8 {
        const cell = self.cellAt(x, y) orelse return null;
        return self.hyperlinks.getUri(cell.link);
    }

    /// OSC 8 is independent of SGR: an SGR reset must not drop the active link.
    fn resetSgrState(self: *Screen) void {
        const link = self.cur_cell.link;
        self.cur_cell = grid.Cell.empty();
        self.cur_cell.link = link;
    }

    /// Set (or clear) the hyperlink applied to subsequently printed cells.
    pub fn setActiveLink(self: *Screen, id: hyperlink.Id) void {
        self.cur_cell.link = id;
    }

    /// Update cell pixel dimensions from terminal window size query response.
    /// Call this when receiving XTWINOPS response (CSI 4 ; height ; width t).
    /// Update the per-cell pixel dimensions. These are properties of the
    /// physical terminal, so the SAME value applies to every pane regardless
    /// of how the window is split. The display client computes them from the
    /// XTWINOPS window-pixel response divided by the full display grid size and
    /// sends the resulting cell dimensions here directly (no further division).
    pub fn updateCellSize(self: *Screen, cell_height_px: u32, cell_width_px: u32) void {
        if (cell_height_px > 0) self.cell_px_height = cell_height_px;
        if (cell_width_px > 0) self.cell_px_width = cell_width_px;
        // A measured value just arrived: replay any sixel we buffered while
        // waiting so it gets placed with the correct footprint (see #204).
        self.flushPendingSixel();
    }

    /// Place the sixel buffered in `pending_sixel` now that the cell size is
    /// known. Must only be called once `cell_size_known` is true. Safe to call
    /// when there is nothing pending.
    pub fn flushPendingSixel(self: *Screen) void {
        if (!self.cell_size_known) return;
        const pending = self.pending_sixel orelse return;
        self.pending_sixel = null;
        self.placeSixelImage(pending.data, pending.px_width, pending.px_height) catch |e| {
            std.log.warn("failed to replay buffered sixel: {any}", .{e});
        };
    }

    /// Store a sixel image at the current cursor position.
    /// `dcs_bytes` must be the complete raw DCS sequence (ESC P ... ESC \).
    /// Ownership is transferred — `dcs_bytes` must have been allocated with
    /// `self.allocator`. On error or drop, `dcs_bytes` is freed.
    pub fn addSixelImage(
        self: *Screen,
        dcs_bytes: []u8,
        px_width: u32,
        px_height: u32,
    ) Error!void {
        // Under the fully-contained sixel rule an image can only ever be drawn
        // when it fits entirely inside the pane. If it spans more cell rows or
        // columns than the grid has it can never be `contained`, so it would be
        // silently discarded anyway — after we'd already scrolled the whole
        // grid up and stored it. Bail out first to skip that wasted work (and
        // the scrollback destruction) and free the captured bytes.
        // Saturating cell math: absurd raster dimensions must not overflow
        // here either (bug #356 follow-up); a huge footprint is dropped below.
        const footprint_rows = if (px_height > 0) (px_height +| self.cell_px_height -| 1) / self.cell_px_height else 1;
        const footprint_cols = if (px_width > 0) (px_width +| self.cell_px_width -| 1) / self.cell_px_width else 1;
        // Only drop once we have a measured cell size; while still on the
        // built-in defaults the footprint could be wrong and we must wait for
        // the real dimensions before deciding (see #203).
        if (self.cell_size_known and (footprint_rows > self.grid.height or footprint_cols > self.grid.width)) {
            self.allocator.free(dcs_bytes);
            return;
        }
        // A sixel whose raw DCS is too large to fit in one output frame can't
        // be relayed to the client; placing it would make the renderer emit an
        // oversized frame that gets dropped and re-rendered in a loop, freezing
        // the display (bug #298). Drop it outright.
        if (dcs_bytes.len > MAX_SIXEL_DATA) {
            // Verbose diagnostic only — stripped in ReleaseFast so it doesn't
            // noise the test build (the oversized-image drop is expected
            // behaviour, exercised by the oversized-sixel regression test).
            std.log.debug("dropping oversized sixel: {d} bytes (cap {d})", .{ dcs_bytes.len, MAX_SIXEL_DATA });
            self.allocator.free(dcs_bytes);
            return;
        }

        self.cell_size_needs_refresh = true;

        // Wait for a measured cell size before placing. Until then the
        // footprint — and therefore the cursor advance and marker rows — is
        // only a guess, which is exactly what produced the "extra lines after
        // the first sixel" bug (#204). Buffer the captured bytes; the server
        // pauses this pane's PTY feed so the shell's prompt (written right
        // after the sixel DCS) cannot race the measurement and land on top of
        // where the image will go.
        if (!self.cell_size_known) {
            if (self.pending_sixel) |p| p.deinit(self.allocator);
            self.pending_sixel = .{ .data = dcs_bytes, .px_width = px_width, .px_height = px_height };
            return;
        }

        try self.placeSixelImage(dcs_bytes, px_width, px_height);
    }

    /// Place an already-captured sixel at the current cursor (used directly
    /// once the cell size is known, or to replay a buffered sixel, #204).
    /// Takes ownership of `dcs_bytes`. On error, frees `dcs_bytes` and leaves
    /// no slot, marker cells, or refcounts behind (bug #501).
    fn placeSixelImage(
        self: *Screen,
        dcs_bytes: []u8,
        px_width: u32,
        px_height: u32,
    ) Error!void {
        const id = self.next_sixel_id;
        self.next_sixel_id += 1;

        // Find a slot for the new image (bug #198: don't overwrite referenced images)
        var target_slot: ?usize = null;

        const preferred_slot = id % 64;

        // 1. Try preferred slot if empty or not referenced
        if (self.sixel_images[preferred_slot] == null or self.sixel_refcounts[preferred_slot] == 0) {
            target_slot = preferred_slot;
        }

        // 2. Otherwise, find any empty slot
        if (target_slot == null and self.active_sixel_count < self.sixel_images.len) {
            for (&self.sixel_images, 0..) |*opt_img, idx| {
                if (opt_img.* == null) {
                    target_slot = idx;
                    break;
                }
            }
        }

        // 3. If no empty slot, find any slot whose image is no longer referenced
        if (target_slot == null) {
            for (&self.sixel_images, 0..) |*opt_img, idx| {
                if (opt_img.* != null and self.sixel_refcounts[idx] == 0) {
                    target_slot = idx;
                    break;
                }
            }
        }

        // 4b. Absolute last resort: evict oldest by ID even if referenced.
        // The caller must ensure cells are cleaned up; we accept the risk
        // here because all 64 slots are full and every image is live.
        if (target_slot == null) {
            var min_id: u32 = std.math.maxInt(u32);
            var min_idx: usize = 0;
            for (&self.sixel_images, 0..) |*opt_img, idx| {
                if (opt_img.*) |*img| {
                    if (img.id < min_id) {
                        min_id = img.id;
                        min_idx = idx;
                    }
                }
            }
            target_slot = min_idx;
        }

        const slot = target_slot.?;
        // Blank the evicted image's markers first (bug #593 follow-up):
        // the 4b path evicts even a REFERENCED image, and freeing its slot
        // without clearing leaves dangling marker IDs in grid+history.
        if (self.sixel_images[slot]) |*evict_img| {
            self.clearSixelMarkerCells(evict_img.id);
        }
        self.clearSixelSlot(slot);

        // Saturating narrowing: cursor rows are grid-bound, but a huge grid
        // must degrade to INT32_MAX rather than trap in @intCast (bug #473).
        const anchor_row_i32 = std.math.cast(i32, self.cursor.y) orelse std.math.maxInt(i32);
        self.setSixelSlot(slot, SixelImage{
            .data = dcs_bytes,
            .col = self.cursor.x,
            .row = anchor_row_i32,
            .px_width = px_width,
            .px_height = px_height,
            .id = id,
            .anchor_col = self.cursor.x,
            .anchor_row = anchor_row_i32,
            .alt_screen = self.mode.alt_screen, // bug #219: tag so shiftSixelAnchors filters correctly
        });
        errdefer {
            self.clearSixelMarkerCells(id);
            self.clearSixelSlot(slot);
        }

        // Saturating ceil-div: absurd wire dimensions must not wrap small and
        // defeat the fully-contained drop below (bug #464).
        const cell_rows = if (px_height > 0) (px_height +| self.cell_px_height -| 1) / self.cell_px_height else 1;
        const cell_cols = if (px_width > 0) (px_width +| self.cell_px_width -| 1) / self.cell_px_width else 1;

        // Fully-contained rule (see addSixelImage): an image larger than the
        // pane can never be drawn. Drop it here too — the replay path
        // (flushPendingSixel) bypasses the early drop, and without this the
        // marker loop below would scroll the grid cell_rows times (bug #464).
        if (cell_rows > self.grid.height or cell_cols > self.grid.width) {
            std.log.debug("dropping oversized sixel placement: {d}x{d} cells", .{ cell_cols, cell_rows });
            self.clearSixelSlot(slot);
            return;
        }

        // Place marker cells row by row, scrolling the grid up as needed so that
        // *every* row of the image gets a complete set of marker cells even when
        // the cursor starts at (or near) the bottom line. Pre-scrolling here
        // keeps the stored anchor in lock-step with the marker rows: previously
        // an image added at the last line left only a single marker row (the
        // `grid_y >= height` check `break`ed before the others), which desynced
        // the sixel overlay from its cells and produced trailing artifacts
        // (bug: first image with cursor on the last line).
        const anchor_col = self.cursor.x;
        var y: u32 = 0;
        while (y < cell_rows) : (y += 1) {
            if (self.cursor.y >= self.grid.height) {
                try self.grid.scrollUp();
                self.shiftSixelAnchors(-1, null);
                self.cursor.y = self.grid.height - 1;
            }
            const grid_y = self.cursor.y;
            const line = self.grid.getLineMut(grid_y);
            var x: u32 = 0;
            while (x < cell_cols) : (x += 1) {
                const grid_x = anchor_col + x;
                if (grid_x >= self.grid.width) break;
                if (grid_x < line.cells.items.len) {
                    var cell = &line.cells.items[grid_x];
                    if (cell.attr.sixel) {
                        const old_id = @as(u32, cell.char & 0x1FFFFF);
                        if (self.findSixelImageSlot(old_id)) |old_slot| {
                            if (self.sixel_refcounts[old_slot] > 0) {
                                self.sixel_refcounts[old_slot] -= 1;
                            }
                        }
                    }
                    cell.attr.sixel = true;
                    cell.char = @intCast(id & 0x1FFFFF);
                    cell.comb1 = @intCast(x & 0x1FFF);
                    cell.comb2 = @intCast(y & 0x1FFF);
                    self.sixel_refcounts[slot] += 1;
                }
            }
            self.cursor.y += 1;
        }

        // Leave the cursor on the line just below the image so the next write
        // scrolls it into view if it ran past the bottom. If the image was
        // added at (or near) the last line, the cursor can end up ON the bottom
        // line / status bar. Scroll the image up one more line so the cursor
        // sits on the last *content* line, just below the image (bug: cursor
        // landed on the status bar, hiding the shell prompt).
        while (self.cursor.y >= self.grid.height) {
            try self.grid.scrollUp();
            self.shiftSixelAnchors(-1, null);
            self.cursor.y = self.grid.height - 1;
        }

        self.cursor.x = 0;

        self.dirty = true;
    }

    /// Shift registered sixel images' stored anchors by `delta_rows`
    /// whenever content scrolls (bug #200: the render position is derived
    /// from the image's anchor, which must track content as it scrolls).
    /// Only shifts images that belong to the currently active screen
    /// (bug #219: alt-screen images must not drift when the main grid scrolls).
    /// When `region` is provided ([top, bottom]), only shifts images intersecting
    /// the scroll region (bug #492).
    /// Assign or clear a sixel slot while keeping `active_sixel_count` in sync.
    /// Does not free any previously stored image — call `clearSixelSlot` first
    /// when replacing or clearing an occupied slot.
    pub fn setSixelSlot(self: *Screen, slot: usize, img: ?SixelImage) void {
        const had = self.sixel_images[slot] != null;
        const has = img != null;
        self.sixel_images[slot] = img;
        if (!had and has) {
            self.active_sixel_count += 1;
        } else if (had and !has) {
            self.active_sixel_count -= 1;
        }
    }

    /// Free any image in `slot`, clear the slot and its refcount, and keep
    /// `active_sixel_count` in sync.
    pub fn clearSixelSlot(self: *Screen, slot: usize) void {
        if (self.sixel_images[slot]) |*img| {
            img.deinit(self.allocator);
            self.sixel_images[slot] = null;
            self.active_sixel_count -= 1;
        }
        self.sixel_refcounts[slot] = 0;
    }

    /// Shift anchors for content moving by `delta_rows` inside `region`
    /// (bugs #624/#627). The predicate is anchor-based, not footprint-based:
    /// only marker rows at/after the region start move, so an image whose
    /// TOP marker stays put must not shift even if its footprint crosses
    /// the boundary. Discarded zones clamp to the first surviving marker
    /// row: downward moves clamp anchors in (hi-d, hi] to hi+1, upward
    /// moves clamp anchors in [lo, lo+d) to lo (or hi+1 when the whole
    /// region was discarded). Null region (full-screen scroll) shifts
    /// plainly — negative anchors correctly hide scrolled-off images.
    fn shiftSixelAnchors(self: *Screen, delta_rows: i32, region: ?[2]u32) void {
        if (self.active_sixel_count == 0) return;
        const is_alt = self.mode.alt_screen;
        for (&self.sixel_images) |*opt_img| {
            if (opt_img.*) |*img| {
                // Only shift images that belong to the active screen.
                if (img.alt_screen != is_alt) continue;

                if (region) |r| {
                    const lo: i32 = std.math.cast(i32, r[0]) orelse std.math.maxInt(i32);
                    const hi: i32 = std.math.cast(i32, r[1]) orelse std.math.maxInt(i32);
                    // Anchors outside [lo, hi] belong to unmoved content on
                    // either side and never shift (bug #624). Inside, the
                    // discarded zone at the far edge clamps to hi+1 — the
                    // first surviving marker row below the region — in
                    // BOTH directions (bug #627): downward moves destroy
                    // the bottom d lines, upward moves destroy [lo, lo+d).
                    if (img.anchor_row < lo or img.anchor_row > hi) continue;
                    if (delta_rows > 0) {
                        if (img.anchor_row <= hi -| delta_rows) {
                            img.anchor_row += delta_rows;
                        } else {
                            img.anchor_row = hi +| 1;
                        }
                    } else if (delta_rows < 0) {
                        const d = -delta_rows;
                        if (img.anchor_row >= lo +| d) {
                            img.anchor_row += delta_rows;
                        } else if (lo +| d <= hi) {
                            img.anchor_row = lo;
                        } else {
                            img.anchor_row = hi +| 1;
                        }
                    }
                    continue;
                }

                img.anchor_row += delta_rows;
            }
        }
    }

    /// Returns true if the sixel image with the given absolute ID is referenced
    /// by any cell.  Uses the per-slot refcount for O(1) lookup (bug #225).
    pub fn isImageReferenced(self: *const Screen, id: u32) bool {
        const idx = self.findSixelImageSlot(id) orelse return false;
        return self.sixel_refcounts[idx] > 0;
    }

    /// Returns true if any sixel image is registered or pending (O(1)).
    pub fn hasSixelImages(self: *const Screen) bool {
        return self.active_sixel_count > 0 or self.pending_sixel != null;
    }

    /// Finds a sixel image in the registry by its absolute ID.
    pub fn findSixelImage(self: *const Screen, image_id: u32) ?SixelImage {
        const idx = self.findSixelImageSlot(image_id) orelse return null;
        return self.sixel_images[idx];
    }

    /// Finds the slot index of a sixel image in the registry by its absolute ID.
    /// Probes preferred slot `image_id % 64` first in O(1), then falls back to
    /// a pointer scan across the remaining slots to handle slot collisions.
    pub fn findSixelImageSlot(self: *const Screen, image_id: u32) ?usize {
        if (self.active_sixel_count == 0) return null;
        const masked = image_id & 0x1FFFFF;
        const preferred = masked % 64;
        if (self.sixel_images[preferred]) |*img| {
            if ((img.id & 0x1FFFFF) == masked) {
                return preferred;
            }
        }
        for (&self.sixel_images, 0..) |*opt_img, idx| {
            if (idx == preferred) continue;
            if (opt_img.*) |*img| {
                if ((img.id & 0x1FFFFF) == masked) {
                    return idx;
                }
            }
        }
        return null;
    }

    // ── Refcount helpers (bug #225) ──

    /// Decrement the refcount for the sixel image occupying cell (x, y) on the
    /// main grid.  If no sixels are active or the cell has no sixel marker the
    /// call is an O(1) no-op.
    fn decrementMainGridRef(self: *Screen, x: u32, y: u32) void {
        if (self.active_sixel_count == 0) return;
        if (x >= self.grid.width or y >= self.grid.height) return;
        const cell = self.grid.getCell(x, y);
        if (!cell.attr.sixel) return;
        const id = @as(u32, cell.char & 0x1FFFFF);
        if (self.findSixelImageSlot(id)) |slot| {
            if (self.sixel_refcounts[slot] > 0) {
                self.sixel_refcounts[slot] -= 1;
            }
        }
    }

    /// Increment the refcount for the sixel image occupying cell if it has a sixel marker (bug #491).
    fn incrementCellRef(self: *Screen, cell: Cell) void {
        if (!cell.attr.sixel or self.active_sixel_count == 0) return;
        const id = @as(u32, cell.char & 0x1FFFFF);
        if (self.findSixelImageSlot(id)) |slot| {
            self.sixel_refcounts[slot] += 1;
        }
    }

    /// Decrement refcount for every cell in the given line's cells slice.
    fn decrementLineRefs(self: *Screen, cells: []const Cell) void {
        if (self.active_sixel_count == 0) return;
        for (cells) |cell| {
            if (cell.attr.sixel) {
                const id = @as(u32, cell.char & 0x1FFFFF);
                if (self.findSixelImageSlot(id)) |slot| {
                    if (self.sixel_refcounts[slot] > 0) {
                        self.sixel_refcounts[slot] -= 1;
                    }
                }
            }
        }
    }

    /// Clear all marker cells on the main grid that reference the given sixel image ID (bug #493).
    fn clearSixelMarkerCells(self: *Screen, image_id: u32) void {
        // Fast path: if the image is still registered and no cell references
        // it, skip the scan (bug #561). If it is no longer registered (e.g.
        // mid-errdefer), fall through and clear any surviving markers.
        const slot_opt = self.findSixelImageSlot(image_id);
        if (slot_opt) |slot| {
            if (self.sixel_refcounts[slot] == 0) return;
        }
        const fill = self.eraseCell();
        const id_masked = image_id & 0x1FFFFF;
        var y: u32 = 0;
        while (y < self.grid.height) : (y += 1) {
            const line = self.grid.getLineMut(y);
            var had_marker = false;
            for (line.cells.items) |*cell| {
                if (cell.attr.sixel and (cell.char & 0x1FFFFF) == id_masked) {
                    cell.* = fill;
                    had_marker = true;
                    if (slot_opt) |slot| {
                        if (self.sixel_refcounts[slot] > 0) {
                            self.sixel_refcounts[slot] -= 1;
                            if (self.sixel_refcounts[slot] == 0) {
                                line.dirty = true;
                                return;
                            }
                        }
                    }
                }
            }
            if (had_marker) {
                line.dirty = true;
            }
        }
        // Also blank marker cells retained in scrollback history (bug #593):
        // ED frees the slot outright (keeping it would let the renderer
        // re-emit the image over the erased region), so history markers
        // must not dangle into a freed slot. The refcount reaching zero
        // during the visible scan above proves no history refs exist, so
        // the early return there cannot skip live history markers.
        const hist_len = self.grid.historyLen();
        var h: usize = 0;
        while (h < hist_len) : (h += 1) {
            const hline = self.grid.getHistoryLineMut(h);
            for (hline.cells.items) |*cell| {
                if (cell.attr.sixel and (cell.char & 0x1FFFFF) == id_masked) {
                    cell.* = fill;
                }
            }
        }
        // And alt-screen markers (bugs #630/#633): evicting an
        // inactive-screen image from the shared registry must not leave
        // its alt markers — including alt HISTORY, since useAltScreen
        // swaps whole Grid structs (history ring included).
        if (self.alt_grid) |*alt| {
            for (alt.lines.items) |*line| {
                for (line.cells.items) |*cell| {
                    if (cell.attr.sixel and (cell.char & 0x1FFFFF) == id_masked) {
                        cell.* = fill;
                    }
                }
            }
            const alt_hist_len = alt.historyLen();
            var ah: usize = 0;
            while (ah < alt_hist_len) : (ah += 1) {
                const hline = alt.getHistoryLineMut(ah);
                for (hline.cells.items) |*cell| {
                    if (cell.attr.sixel and (cell.char & 0x1FFFFF) == id_masked) {
                        cell.* = fill;
                    }
                }
            }
        }
    }

    pub fn eraseCell(self: *const Screen) Cell {
        return .{
            .char = 0,
            .attr = .{},
            .fg = Colour.default_(),
            .bg = self.cur_cell.bg,
        };
    }

    fn screenEvictCallback(ctx: *anyopaque, cells: []const Cell) void {
        const self: *Screen = @ptrCast(@alignCast(ctx));
        self.decrementLineRefs(cells);
    }

    pub fn setupGridEviction(self: *Screen) void {
        self.grid.on_line_evict = screenEvictCallback;
        self.grid.on_line_evict_ctx = self;
        if (self.alt_grid) |*g| {
            g.on_line_evict = screenEvictCallback;
            g.on_line_evict_ctx = self;
        }
    }

    pub fn resize(self: *Screen, width: u32, height: u32) Error!void {
        self.setupGridEviction();
        var cx = self.cursor.x;
        var cy = self.cursor.y;
        try self.grid.setSizeCursor(width, height, self.cursor.x, self.cursor.y, &cx, &cy);
        if (self.grid.last_resize_scroll > 0) {
            self.shiftSixelAnchors(-@as(i32, @intCast(self.grid.last_resize_scroll)), null);
            cy -|= self.grid.last_resize_scroll;
        }
        if (self.alt_grid) |*g| {
            var alt_cx = self.alt_cursor.x;
            var alt_cy = self.alt_cursor.y;
            try g.setSizeCursor(width, height, self.alt_cursor.x, self.alt_cursor.y, &alt_cx, &alt_cy);
            if (g.last_resize_scroll > 0) {
                alt_cy -|= g.last_resize_scroll;
            }
            self.alt_cursor.x = @min(alt_cx, width -| 1);
            self.alt_cursor.y = @min(alt_cy, height -| 1);
        }
        self.cursor.x = @min(cx, width -| 1);
        self.cursor.y = @min(cy, height -| 1);

        // Invariants after a size change: the scroll region must sit inside
        // the new bounds (drop it when degenerate) and the saved cursor
        // (DECSC) must be clamped like the live one. Stale values here made
        // later LF/RI/DECRC index outside the grid (bug #372).
        if (self.scroll_region) |r| {
            const top = @min(r[0], height -| 1);
            const bottom = @min(r[1], height -| 1);
            if (top >= bottom or (top == 0 and bottom >= height -| 1)) {
                self.scroll_region = null;
            } else {
                self.scroll_region = .{ top, bottom };
            }
        }
        if (self.alt_scroll_region) |r| {
            const top = @min(r[0], height -| 1);
            const bottom = @min(r[1], height -| 1);
            if (top >= bottom or (top == 0 and bottom >= height -| 1)) {
                self.alt_scroll_region = null;
            } else {
                self.alt_scroll_region = .{ top, bottom };
            }
        }
        if (self.saved_cursor) |*sc| {
            sc.x = @min(sc.x, width -| 1);
            sc.y = @min(sc.y, height -| 1);
        }
        if (self.alt_saved_cursor) |*sc| {
            sc.x = @min(sc.x, width -| 1);
            sc.y = @min(sc.y, height -| 1);
        }

        // Sixel images anchored beyond the new screen height or no longer
        // referenced by visible cells are outside the visible grid. Evict them
        // so anchors do not retain invalid coordinates (bug #435).
        if (self.active_sixel_count > 0) {
            for (0..self.sixel_images.len) |idx| {
                if (self.sixel_images[idx]) |*img| {
                    // i64 comparison: narrowing height to i32 would trap past
                    // INT32_MAX (bug #473).
                    if (@as(i64, img.anchor_row) >= @as(i64, height) or self.sixel_refcounts[idx] == 0) {
                        // Blank markers before freeing (bug #630): the
                        // anchor-overflow arm can fire with live markers.
                        self.clearSixelMarkerCells(img.id);
                        self.clearSixelSlot(idx);
                    }
                }
            }
        }
    }

    pub fn forceReflow(self: *Screen) Error!void {
        var cx = self.cursor.x;
        var cy = self.cursor.y;
        try self.grid.forceReflowCursor(self.cursor.x, self.cursor.y, &cx, &cy);
        if (self.alt_grid) |*g| {
            var alt_cx = self.alt_cursor.x;
            var alt_cy = self.alt_cursor.y;
            try g.forceReflowCursor(self.alt_cursor.x, self.alt_cursor.y, &alt_cx, &alt_cy);
            self.alt_cursor.x = @min(alt_cx, g.width -| 1);
            self.alt_cursor.y = @min(alt_cy, g.height -| 1);
        }
        self.cursor.x = @min(cx, self.grid.width -| 1);
        self.cursor.y = @min(cy, self.grid.height -| 1);
    }

    fn scrollUpInRegion(self: *Screen) Error!void {
        const top = if (self.scroll_region) |r| r[0] else 0;
        const bottom = if (self.scroll_region) |r| r[1] else self.grid.height - 1;
        if (self.cursor.y != bottom) return;
        var y = top;
        while (y < bottom) : (y += 1) {
            const line = self.grid.getLineMut(y);
            const next = self.grid.getLineMut(y + 1);
            std.mem.swap(GridLine, line, next);
        }
        const last = self.grid.getLineMut(bottom);
        // bug #225: decrement refcounts for the fill cells.
        self.decrementLineRefs(last.cells.items);
        @memset(last.cells.items, self.eraseCell());
        last.wrapped = false;
        last.dirty = true;
        self.shiftSixelAnchors(-1, .{ top, bottom });
    }

    fn scrollDownInRegion(self: *Screen) Error!void {
        const top = if (self.scroll_region) |r| r[0] else 0;
        const bottom = if (self.scroll_region) |r| r[1] else self.grid.height - 1;
        if (self.cursor.y != top) return;
        var y = bottom;
        while (y > top) : (y -= 1) {
            const line = self.grid.getLineMut(y);
            const prev = self.grid.getLineMut(y - 1);
            std.mem.swap(GridLine, line, prev);
        }
        const first = self.grid.getLineMut(top);
        // bug #225: decrement refcounts for the fill cells.
        self.decrementLineRefs(first.cells.items);
        @memset(first.cells.items, self.eraseCell());
        first.wrapped = false;
        first.dirty = true;
        self.shiftSixelAnchors(1, .{ top, bottom });
    }

    /// Advance cursor down one line, respecting DECSTBM scroll regions.
    pub fn advanceLine(self: *Screen) Error!void {
        if (self.scroll_region) |r| {
            if (r[0] == 0 and r[1] >= self.grid.height -| 1) {
                self.scroll_region = null;
            } else {
                if (self.cursor.y == r[1]) {
                    try self.scrollUpInRegion();
                } else if (self.cursor.y + 1 < self.grid.height) {
                    self.cursor.y += 1;
                }
                return;
            }
        }
        if (self.cursor.y + 1 >= self.grid.height) {
            try self.grid.scrollUp();
            self.shiftSixelAnchors(-1, null);
            const bottom_line = self.grid.getLineMut(self.grid.height - 1);
            // bug #225: decrement refcounts for fill cells.
            self.decrementLineRefs(bottom_line.cells.items);
            @memset(bottom_line.cells.items, self.eraseCell());
            bottom_line.wrapped = false;
            bottom_line.dirty = true;
        } else {
            self.cursor.y += 1;
        }
    }

    pub fn writeChar(self: *Screen, char: u21) Error!void {
        if (char < 0x20) {
            self.last_char = null;
        }
        if (char == '\n') {
            if (self.cursor.x >= self.grid.width) {
                self.grid.getLineMut(self.cursor.y).wrapped = true;
            }
            try self.advanceLine();
            // A newline starts a fresh (non-wrapped) line
            self.grid.getLineMut(self.cursor.y).wrapped = false;
            self.dirty = true;
            return;
        }
        if (char == '\r') {
            if (self.cursor.x >= self.grid.width) {
                self.grid.getLineMut(self.cursor.y).wrapped = true;
            }
            self.cursor.x = 0;
            self.dirty = true;
            return;
        }
        if (char == '\t') {
            // A zero tab stop would trap on division; treat it as a no-op
            // advance. A zero-width grid has no column to land on (bug #463).
            if (self.tab_stop == 0 or self.grid.width == 0) {
                self.dirty = true;
                return;
            }
            self.cursor.x = ((self.cursor.x / self.tab_stop) + 1) * self.tab_stop;
            if (self.cursor.x >= self.grid.width) {
                self.cursor.x = self.grid.width - 1;
            }
            self.dirty = true;
            return;
        }
        if (char == 0x07) {
            // BEL — ignored for now
            return;
        }
        if (char == 0x08) {
            // BS
            if (self.cursor.x > 0) {
                self.cursor.x -= 1;
            } else if (self.cursor.y > 0 and self.grid.getLine(self.cursor.y - 1).wrapped) {
                self.cursor.y -= 1;
                self.cursor.x = self.grid.width -| 1;
            }
            return;
        }
        if (char < 0x20 and char != '\x1b') return;

        const width = char_width.charWidth(char);
        if (width > 0) {
            self.last_char = char;
        }

        if (width == 0) {
            if (self.cursor.x == 0) {
                if (self.cursor.y > 0 and self.grid.getLine(self.cursor.y - 1).wrapped) {
                    const prev_y = self.cursor.y - 1;
                    const last_col = self.grid.width - 1;
                    var prev_cell = self.grid.getCell(last_col, prev_y);
                    var target_col = last_col;
                    const was_padding = prev_cell.is_padding;
                    if (was_padding and last_col > 0) {
                        target_col = last_col - 1;
                        prev_cell = self.grid.getCell(target_col, prev_y);
                    }
                    if (prev_cell.char != ' ' and prev_cell.char != 0 and !prev_cell.attr.sixel) {
                        const cidx = char_width.combiningIndex(char);
                        if (cidx != 0) {
                            var stored = false;
                            if (prev_cell.comb1 == 0) {
                                prev_cell.comb1 = cidx;
                                stored = true;
                            } else if (prev_cell.comb2 == 0) {
                                prev_cell.comb2 = cidx;
                                stored = true;
                            }
                            self.grid.setCell(target_col, prev_y, prev_cell);

                            // bug #445: only promote when the VS16 was actually
                            // stored; a dropped VS16 must not leave a padding cell.
                            if (char == 0xFE0F and stored and !was_padding and char_width.getVariationSelectorAlwaysWide()) {
                                // bug #446: decrement refcount before erasing.
                                self.decrementMainGridRef(target_col, prev_y);
                                self.grid.setCell(target_col, prev_y, self.eraseCell());
                                self.decrementMainGridRef(0, self.cursor.y);
                                self.grid.setCell(0, self.cursor.y, prev_cell);
                                self.incrementCellRef(prev_cell); // bug #491: re-increment for moved sixel marker

                                var pad_cell = self.cur_cell;
                                pad_cell.char = 0;
                                pad_cell.is_padding = true;
                                if (self.grid.width > 1) {
                                    self.decrementMainGridRef(1, self.cursor.y);
                                    self.grid.setCell(1, self.cursor.y, pad_cell);
                                }
                                self.cursor.x = @min(2, self.grid.width);
                            }

                            self.dirty = true;
                            return;
                        }
                    }
                }
                return;
            }
            var base_x = self.cursor.x - 1;
            var prev_cell = self.grid.getCell(base_x, self.cursor.y);
            const was_padding = prev_cell.is_padding;
            if (was_padding) {
                if (self.cursor.x < 2) return;
                base_x = self.cursor.x - 2;
                prev_cell = self.grid.getCell(base_x, self.cursor.y);
            }
            if (prev_cell.char == ' ' or prev_cell.char == 0 or prev_cell.attr.sixel) return;
            const cidx = char_width.combiningIndex(char);
            if (cidx == 0) return;
            var stored = false;
            if (prev_cell.comb1 == 0) {
                prev_cell.comb1 = cidx;
                stored = true;
            } else if (prev_cell.comb2 == 0) {
                prev_cell.comb2 = cidx;
                stored = true;
            }
            // bug #225: don't decrement refcount for combining chars
            // (they modify in-place without erasing the sixel marker).
            self.grid.setCell(base_x, self.cursor.y, prev_cell);

            // bug #445: only promote when the VS16 was actually
            // stored; a dropped VS16 must not leave a padding cell.
            if (char == 0xFE0F and stored and !was_padding and char_width.getVariationSelectorAlwaysWide()) {
                if (self.cursor.x < self.grid.width) {
                    var pad_cell = self.cur_cell;
                    pad_cell.char = 0;
                    pad_cell.is_padding = true;
                    self.decrementMainGridRef(self.cursor.x, self.cursor.y);
                    self.grid.setCell(self.cursor.x, self.cursor.y, pad_cell);
                    if (self.mode.line_wrap) {
                        self.cursor.x += 1;
                    } else {
                        self.cursor.x = @min(self.cursor.x + 1, self.grid.width - 1);
                    }
                } else if (self.mode.line_wrap) {
                    // bug #446: decrement refcount before erasing.
                    self.decrementMainGridRef(base_x, self.cursor.y);
                    self.grid.setCell(base_x, self.cursor.y, self.eraseCell());
                    self.grid.getLineMut(self.cursor.y).wrapped = true;
                    self.cursor.x = 0;
                    try self.advanceLine();

                    self.decrementMainGridRef(0, self.cursor.y);
                    self.grid.setCell(0, self.cursor.y, prev_cell);
                    self.incrementCellRef(prev_cell); // bug #491: re-increment for moved sixel marker

                    var pad_cell = self.cur_cell;
                    pad_cell.char = 0;
                    pad_cell.is_padding = true;
                    if (self.grid.width > 1) {
                        self.decrementMainGridRef(1, self.cursor.y);
                        self.grid.setCell(1, self.cursor.y, pad_cell);
                    }
                    self.cursor.x = @min(2, self.grid.width);
                }
            }

            self.dirty = true;
            return;
        }

        if (width == 2) {
            if (self.mode.line_wrap and self.cursor.x + 2 > self.grid.width) {
                if (self.cursor.x < self.grid.width) {
                    self.decrementMainGridRef(self.cursor.x, self.cursor.y);
                    self.grid.setCell(self.cursor.x, self.cursor.y, self.eraseCell());
                }
                self.grid.getLineMut(self.cursor.y).wrapped = true;
                self.cursor.x = 0;
                try self.advanceLine();
            }
            if (self.cursor.x + 1 >= self.grid.width and !self.mode.line_wrap) return;
            if (self.cursor.x >= self.grid.width) return;

            // bug #225: decrement refcounts before overwriting cells.
            self.decrementMainGridRef(self.cursor.x, self.cursor.y);
            if (self.cursor.x + 1 < self.grid.width) {
                self.decrementMainGridRef(self.cursor.x + 1, self.cursor.y);
            }

            var cell = self.cur_cell;
            cell.char = char;
            self.grid.setCell(self.cursor.x, self.cursor.y, cell);

            var pad_cell = self.cur_cell;
            pad_cell.char = 0;
            pad_cell.is_padding = true;
            if (self.cursor.x + 1 < self.grid.width) {
                self.grid.setCell(self.cursor.x + 1, self.cursor.y, pad_cell);
            }
            self.dirty = true;

            if (self.mode.line_wrap) {
                self.cursor.x += 2;
            } else {
                self.cursor.x = @min(self.cursor.x + 2, self.grid.width - 1);
            }
            return;
        }

        if (self.mode.line_wrap) {
            if (self.cursor.x >= self.grid.width) {
                self.grid.getLineMut(self.cursor.y).wrapped = true;
                self.cursor.x = 0;
                try self.advanceLine();
            }
        }

        if (self.mode.insert) {
            var x = self.grid.width - 1;
            while (x > self.cursor.x) : (x -= 1) {
                // bug #225: decrement refcount for the overwritten cell.
                self.decrementMainGridRef(x, self.cursor.y);
                const prev = self.grid.getCell(x - 1, self.cursor.y);
                self.grid.setCell(x, self.cursor.y, prev);
                // bug #513: the marker that just moved here was not destroyed —
                // it was relocated — so re-increment it. This is the
                // decrement-then-re-increment pairing bug #491 established for
                // a moved marker; without it every shifted marker lost a
                // refcount and the image could be freed while markers remained.
                self.incrementCellRef(prev);
            }
        }

        // bug #225: decrement refcount before overwriting.
        self.decrementMainGridRef(self.cursor.x, self.cursor.y);

        var cell = self.cur_cell;
        cell.char = char;
        self.grid.setCell(self.cursor.x, self.cursor.y, cell);
        self.dirty = true;

        if (self.mode.line_wrap) {
            self.cursor.x += 1;
        } else {
            self.cursor.x = @min(self.cursor.x + 1, self.grid.width - 1);
        }
    }

    fn writeAsciiRun(self: *Screen, run: []const u8) Error!void {
        if (run.len == 0 or self.grid.width == 0) return;
        if (self.mode.insert) {
            for (run) |c| try self.writeChar(c);
            return;
        }

        const has_sixels = self.active_sixel_count > 0;
        var rem = run;
        while (rem.len > 0) {
            if (self.mode.line_wrap) {
                if (self.cursor.x >= self.grid.width) {
                    self.grid.getLineMut(self.cursor.y).wrapped = true;
                    self.cursor.x = 0;
                    try self.advanceLine();
                }
            } else {
                if (self.cursor.x >= self.grid.width) {
                    self.cursor.x = self.grid.width - 1;
                }
            }

            const avail = self.grid.width - self.cursor.x;
            if (avail == 0) {
                self.decrementMainGridRef(self.cursor.x, self.cursor.y);
                var cell = self.cur_cell;
                cell.char = rem[rem.len - 1];
                self.grid.setCell(self.cursor.x, self.cursor.y, cell);
                self.last_char = rem[rem.len - 1];
                self.dirty = true;
                break;
            }

            const chunk = @min(avail, rem.len);
            const line = self.grid.getLineMut(self.cursor.y);
            const dest = line.cells.items[self.cursor.x .. self.cursor.x + chunk];

            if (has_sixels) {
                for (dest) |cell| {
                    if (cell.attr.sixel) {
                        const id = @as(u32, cell.char & 0x1FFFFF);
                        if (self.findSixelImageSlot(id)) |slot| {
                            if (self.sixel_refcounts[slot] > 0) {
                                self.sixel_refcounts[slot] -= 1;
                            }
                        }
                    }
                }
            }

            for (dest, rem[0..chunk]) |*cell, ch| {
                cell.* = self.cur_cell;
                cell.char = ch;
            }

            self.cursor.x += @intCast(chunk);
            line.dirty = true;
            self.dirty = true;
            self.last_char = rem[chunk - 1];
            rem = rem[chunk..];
        }
    }

    pub fn writeStr(self: *Screen, s: []const u8) Error!void {
        var i: usize = 0;
        while (i < s.len) {
            if (s[i] >= 0x20 and s[i] <= 0x7E and !self.mode.insert) {
                var end = i;
                while (end < s.len and s[end] >= 0x20 and s[end] <= 0x7E) : (end += 1) {}
                try self.writeAsciiRun(s[i..end]);
                i = end;
            } else {
                try self.writeChar(s[i]);
                i += 1;
            }
        }
    }

    pub fn repeatLastChar(self: *Screen, count: u32) Error!void {
        const max_repeat: u32 = 4096;
        const n = @min(count, max_repeat);
        if (self.last_char) |lc| {
            var i: u32 = 0;
            while (i < n) : (i += 1) {
                try self.writeChar(lc);
            }
        }
    }

    pub fn setCursorAbs(self: *Screen, x: u32, y: u32) void {
        self.cursor.x = @min(x, self.grid.width -| 1);
        self.cursor.y = @min(y, self.grid.height -| 1);
        self.dirty = true;
    }

    pub fn cursorUp(self: *Screen, n: u32) void {
        self.cursor.x = @min(self.cursor.x, self.grid.width -| 1);
        const top = if (self.mode.origin) blk: {
            break :blk if (self.scroll_region) |r| r[0] else 0;
        } else 0;
        const count = @min(n, self.cursor.y -| top);
        self.cursor.y -= count;
        self.dirty = true;
    }

    pub fn cursorDown(self: *Screen, n: u32) void {
        self.cursor.x = @min(self.cursor.x, self.grid.width -| 1);
        const bottom: u32 = if (self.mode.origin) blk: {
            break :blk if (self.scroll_region) |r| r[1] else self.grid.height - 1;
        } else self.grid.height - 1;
        const count = @min(n, bottom -| self.cursor.y);
        self.cursor.y += count;
        self.dirty = true;
    }

    pub fn cursorForward(self: *Screen, n: u32) void {
        var count = n;
        while (count > 0) : (count -= 1) {
            if (self.cursor.x < self.grid.width -| 1) {
                self.cursor.x += 1;
            } else if (self.cursor.y + 1 < self.grid.height and self.grid.getLine(self.cursor.y).wrapped) {
                self.cursor.y += 1;
                self.cursor.x = 0;
            } else {
                self.cursor.x = self.grid.width -| 1;
                break;
            }
        }
        self.dirty = true;
    }

    pub fn cursorBack(self: *Screen, n: u32) void {
        var count = n;
        while (count > 0) : (count -= 1) {
            if (self.cursor.x >= self.grid.width) {
                self.cursor.x = self.grid.width - 1;
            } else if (self.cursor.x > 0) {
                self.cursor.x -= 1;
            } else if (self.cursor.y > 0 and self.grid.getLine(self.cursor.y - 1).wrapped) {
                self.cursor.y -= 1;
                self.cursor.x = self.grid.width -| 1;
            } else {
                break;
            }
        }
        self.dirty = true;
    }

    pub fn cursorColumn(self: *Screen, x: u32) void {
        self.cursor.x = @min(x, self.grid.width -| 1);
        self.dirty = true;
    }

    pub fn cursorLine(self: *Screen, y: u32) void {
        self.cursor.x = @min(self.cursor.x, self.grid.width -| 1);
        const origin_y = if (self.mode.origin) blk: {
            break :blk if (self.scroll_region) |r| r[0] else 0;
        } else 0;
        const actual = @min(y +| origin_y, self.grid.height -| 1);
        self.cursor.y = actual;
        self.dirty = true;
    }

    pub fn cursorPosition(self: *Screen, col: u32, row: u32) void {
        const y: u32 = if (self.mode.origin) blk: {
            if (self.scroll_region) |r| {
                break :blk @min(row +| r[0], r[1]);
            }
            break :blk @min(row, self.grid.height -| 1);
        } else @min(row, self.grid.height -| 1);
        self.cursor.y = y;
        self.cursor.x = @min(col, self.grid.width -| 1);
        self.dirty = true;
    }

    pub fn eraseLine(self: *Screen, mode: u8) void {
        const fill = self.eraseCell();
        if (self.cursor.y >= self.grid.height) {
            self.dirty = true;
            return;
        }
        const line = self.grid.getLineMut(self.cursor.y);
        if (self.grid.width == 0) {
            switch (mode) {
                0 => {
                    if (self.cursor.x == 0) line.wrapped = false;
                    line.dirty = true;
                },
                1, 2 => {
                    line.wrapped = false;
                    line.dirty = true;
                },
                else => {},
            }
            self.dirty = true;
            return;
        }
        const cx = @min(self.cursor.x, self.grid.width - 1);
        switch (mode) {
            0 => {
                if (cx < line.cells.items.len) {
                    const end = @min(@as(usize, self.grid.width), line.cells.items.len);
                    const slice = line.cells.items[cx..end];
                    // bug #225: decrement refcounts before erasing.
                    self.decrementLineRefs(slice);
                    @memset(slice, fill);
                }
                if (self.cursor.x == 0) {
                    line.wrapped = false;
                }
                line.dirty = true;
            },
            1 => {
                const end = @min(@as(usize, cx) + 1, line.cells.items.len);
                const slice = line.cells.items[0..end];
                // bug #225: decrement refcounts before erasing.
                self.decrementLineRefs(slice);
                @memset(slice, fill);
                if (cx >= self.grid.width - 1) {
                    line.wrapped = false;
                }
                line.dirty = true;
            },
            2 => {
                // bug #225: decrement refcounts for all cells in this line.
                self.decrementLineRefs(line.cells.items);
                @memset(line.cells.items, fill);
                line.wrapped = false;
                line.dirty = true;
            },
            else => {},
        }
        self.dirty = true;
    }

    pub fn eraseDisplay(self: *Screen, mode: u8) void {
        const fill = self.eraseCell();
        switch (mode) {
            0 => {
                var y = self.cursor.y;
                while (y < self.grid.height) : (y += 1) {
                    if (y == self.cursor.y) {
                        self.eraseLine(0);
                    } else {
                        const line = self.grid.getLineMut(y);
                        // bug #225: decrement refcounts for all cells in this line.
                        self.decrementLineRefs(line.cells.items);
                        @memset(line.cells.items, fill);
                        line.wrapped = false;
                        line.dirty = true;
                    }
                }
            },
            1 => {
                var y: u32 = 0;
                while (y <= self.cursor.y) : (y += 1) {
                    if (y == self.cursor.y) {
                        self.eraseLine(1);
                    } else {
                        const line = self.grid.getLineMut(y);
                        // bug #225: decrement refcounts for all cells in this line.
                        self.decrementLineRefs(line.cells.items);
                        @memset(line.cells.items, fill);
                        line.wrapped = false;
                        line.dirty = true;
                    }
                }
            },
            2 => {
                for (0..self.grid.height) |y| {
                    const line = self.grid.getLineMut(@intCast(y));
                    // bug #225: decrement refcounts for all cells in this line.
                    self.decrementLineRefs(line.cells.items);
                    @memset(line.cells.items, fill);
                    line.wrapped = false;
                    line.dirty = true;
                }
            },
            3 => {
                // CSI 3J: Clear scrollback / saved lines (xterm extension)
                self.grid.clearHistory();
            },
            else => {},
        }

        var removed_sixel = false;
        if (self.active_sixel_count > 0) {
            const cell_h = if (self.cell_px_height > 0) self.cell_px_height else 20;
            for (0..self.sixel_images.len) |idx| {
                if (self.sixel_images[idx]) |*img| {
                    // Only affect images on the active screen buffer (bug #546).
                    if (img.alt_screen != self.mode.alt_screen) continue;
                    // Saturating ceil-div, matching placeSixelImage (bug #464).
                    const cell_rows = if (img.px_height > 0) (img.px_height +| cell_h -| 1) / cell_h else 1;
                    // i64 geometry: narrowing u32 dims to i32 would trap past
                    // INT32_MAX (bug #473).
                    const remove = switch (mode) {
                        0 => (@as(i64, img.anchor_row) + @as(i64, cell_rows)) > @as(i64, self.cursor.y),
                        1 => @as(i64, img.anchor_row) <= @as(i64, self.cursor.y),
                        2 => true,
                        // CSI 3 J clears scrollback only: remove images entirely in scrollback.
                        3 => (@as(i64, img.anchor_row) + @as(i64, cell_rows)) <= 0,
                        else => false,
                    };
                    if (remove) {
                        removed_sixel = true;
                        // bug #493: clear surviving marker cells so dead IDs are not left on the grid.
                        self.clearSixelMarkerCells(img.id);
                        // bug #225: zero refcount and free evicted image.
                        self.clearSixelSlot(idx);
                    }
                }
            }
        }

        // Only force a full repaint if an image that overlapped the erased
        // region was actually removed (bug #201) — not merely because a sixel
        // happens to exist somewhere in the registry.
        if (removed_sixel) {
            self.force_clear = true;
        }
        self.dirty = true;
    }

    pub fn eraseChars(self: *Screen, n: u32) void {
        const fill = self.eraseCell();
        const cx = @min(self.cursor.x, self.grid.width -| 1);
        const end = @min(cx +| n, self.grid.width);
        if (cx < end) {
            const line = self.grid.getLineMut(self.cursor.y);
            // bug #225: decrement refcounts for erased cells.
            self.decrementLineRefs(line.cells.items[cx..end]);
            @memset(line.cells.items[cx..end], fill);
            // A full-line ECH blanks the line in place, so it is no longer a
            // wrap continuation — same policy as EL 2 (bug #369).
            if (cx == 0 and end >= self.grid.width) line.wrapped = false;
            line.dirty = true;
        }
        self.dirty = true;
    }

    /// Rotate lines `[top .. bottom + 1]` down by `count` rows in O(H): the
    /// bottom `count` lines recycle to the top of the sub-region, have their
    /// sixel refcounts decremented once, and are cleared with `fill`. Every
    /// row in `[top .. bottom]` is marked dirty so row-granular diffing never
    /// skips relocated rows.
    fn rotateRegionDown(self: *Screen, top: u32, bottom: u32, count: u32, fill: Cell) Error!void {
        if (count == 0) return;
        try self.grid.normalize();
        const region = self.grid.lines.items[top .. bottom + 1];
        const c_usize: usize = count;
        if (c_usize < region.len) {
            std.mem.rotate(GridLine, region, region.len - c_usize);
        }
        for (region[0..c_usize]) |*line| {
            self.decrementLineRefs(line.cells.items);
            @memset(line.cells.items, fill);
            line.wrapped = false;
            line.dirty = true;
        }
        for (region[c_usize..]) |*line| {
            line.dirty = true;
        }
    }

    /// Rotate lines `[top .. bottom + 1]` up by `count` rows in O(H): the top
    /// `count` lines recycle to the bottom of the sub-region, have their sixel
    /// refcounts decremented once, and are cleared with `fill`. Every row in
    /// `[top .. bottom]` is marked dirty.
    fn rotateRegionUp(self: *Screen, top: u32, bottom: u32, count: u32, fill: Cell) Error!void {
        if (count == 0) return;
        try self.grid.normalize();
        const region = self.grid.lines.items[top .. bottom + 1];
        const c_usize: usize = count;
        if (c_usize < region.len) {
            std.mem.rotate(GridLine, region, c_usize);
        }
        const keep = region.len - c_usize;
        for (region[0..keep]) |*line| {
            line.dirty = true;
        }
        for (region[keep..]) |*line| {
            self.decrementLineRefs(line.cells.items);
            @memset(line.cells.items, fill);
            line.wrapped = false;
            line.dirty = true;
        }
    }

    pub fn insertLines(self: *Screen, n: u32) Error!void {
        if (self.grid.height == 0) return;
        const top = if (self.scroll_region) |r| r[0] else 0;
        const bottom = if (self.scroll_region) |r| r[1] else self.grid.height - 1;
        // tmux: IL is a no-op outside the scroll region (bug #591).
        if (self.cursor.y < top or self.cursor.y > bottom) return;
        const y = self.cursor.y;
        const count = @min(n, bottom + 1 - y);
        // bug #278: decrement refcounts exactly once for the discarded bottom
        // lines (reused as the new blank lines at `y .. y + count`).
        try self.rotateRegionDown(y, bottom, count, self.eraseCell());
        // Sixel anchors must follow the content shift (bug #588, cf. #387).
        self.shiftSixelAnchors(@as(i32, @intCast(count)), .{ y, bottom });
        self.dirty = true;
    }

    pub fn deleteLines(self: *Screen, n: u32) Error!void {
        if (self.grid.height == 0) return;
        const top = if (self.scroll_region) |r| r[0] else 0;
        const bottom = if (self.scroll_region) |r| r[1] else self.grid.height - 1;
        // tmux: DL is a no-op outside the scroll region (bug #591).
        if (self.cursor.y < top or self.cursor.y > bottom) return;
        const y = self.cursor.y;
        const count = @min(n, bottom + 1 - y);
        // bug #279: surviving lines shift up without releasing refcounts; only
        // the `count` discarded lines rotated to the bottom release refcounts.
        try self.rotateRegionUp(y, bottom, count, self.eraseCell());
        // Sixel anchors must follow the content shift (bug #588, cf. #387).
        self.shiftSixelAnchors(-@as(i32, @intCast(count)), .{ y, bottom });
        self.dirty = true;
    }

    pub fn insertChars(self: *Screen, n: u32) void {
        const cx = @min(self.cursor.x, self.grid.width -| 1);
        const num = @min(n, self.grid.width -| cx);
        // bug #292: inserting chars shifts [cursor.x, width-1] right by `num`;
        // the markers in the rightmost `num` cells are shifted off the edge and
        // destroyed, so exactly those must have their refcounts released.
        if (self.active_sixel_count > 0 and num > 0 and self.grid.width > 0 and self.cursor.y < self.grid.height) {
            const line = self.grid.getLine(self.cursor.y);
            const start = @min(@as(usize, self.grid.width - num), line.cells.items.len);
            const end = @min(@as(usize, self.grid.width), line.cells.items.len);
            if (start < end) {
                self.decrementLineRefs(line.cells.items[start..end]);
            }
        }
        self.grid.insertChars(cx, self.cursor.y, n);
        self.dirty = true;
    }

    pub fn deleteChars(self: *Screen, n: u32) void {
        const cx = @min(self.cursor.x, self.grid.width -| 1);
        const num = @min(n, self.grid.width -| cx);
        // bug #292: deleting chars shifts [cursor.x, width-1] left by `num`;
        // the markers at [cursor.x, cursor.x+num-1] are shifted off the left
        // edge and destroyed — release their refcounts (previously the wrong
        // tail cells were decremented).
        if (self.active_sixel_count > 0 and num > 0 and self.cursor.y < self.grid.height) {
            const line = self.grid.getLine(self.cursor.y);
            const start = @min(@as(usize, cx), line.cells.items.len);
            const end = @min(@as(usize, cx + num), line.cells.items.len);
            if (start < end) {
                self.decrementLineRefs(line.cells.items[start..end]);
            }
        }
        self.grid.deleteChars(cx, self.cursor.y, n);
        self.dirty = true;
    }

    pub fn index(self: *Screen) Error!void {
        try self.advanceLine();
        self.dirty = true;
    }

    pub fn reverseIndex(self: *Screen) Error!void {
        const top = if (self.scroll_region) |r| r[0] else 0;
        if (self.cursor.y == top) {
            try self.scrollDown(1);
            return;
        }
        self.cursor.y -|= 1;
        self.dirty = true;
    }

    pub fn scrollUp(self: *Screen, n: u32) Error!void {
        if (self.scroll_region) |r| {
            if (r[0] == 0 and r[1] >= self.grid.height -| 1) {
                self.scroll_region = null;
            }
        }
        if (self.scroll_region) |r| {
            const top = r[0];
            const bottom = r[1];
            const count = @min(n, bottom + 1 - top);
            try self.rotateRegionUp(top, bottom, count, self.eraseCell());
            // Sixel images anchored within the scroll region must follow the
            // content shift so their anchors stay in sync with their cells.
            // Shift by the FULL amount: scrolling n>1 lines used to move
            // anchors by only one row (bug #387).
            self.shiftSixelAnchors(-@as(i32, @intCast(count)), .{ top, bottom });
            self.dirty = true;
        } else {
            const count = @min(n, self.grid.height);
            const fill = self.eraseCell();
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                try self.grid.scrollUp();
                self.shiftSixelAnchors(-1, null);
                const bottom_line = self.grid.getLineMut(self.grid.height - 1);
                // bug #225: decrement refcounts for the fill cells.
                self.decrementLineRefs(bottom_line.cells.items);
                @memset(bottom_line.cells.items, fill);
                bottom_line.wrapped = false;
                bottom_line.dirty = true;
            }
        }
    }

    pub fn scrollDown(self: *Screen, n: u32) Error!void {
        if (self.scroll_region) |r| {
            if (r[0] == 0 and r[1] >= self.grid.height -| 1) {
                self.scroll_region = null;
            }
        }
        if (self.scroll_region) |r| {
            const top = r[0];
            const bottom = r[1];
            const count = @min(n, bottom + 1 - top);
            try self.rotateRegionDown(top, bottom, count, self.eraseCell());
            // Mirror the non-region branch: region SD moves content down, so
            // sixel anchors must follow too. The shift was missing entirely,
            // desyncing images after any region SD (bug #387).
            self.shiftSixelAnchors(@as(i32, @intCast(count)), .{ top, bottom });
            self.dirty = true;
        } else {
            const count = @min(n, self.grid.height);
            const fill = self.eraseCell();
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                self.grid.shiftDown();
                self.shiftSixelAnchors(1, null);
                const top_line = self.grid.getLineMut(0);
                self.decrementLineRefs(top_line.cells.items);
                @memset(top_line.cells.items, fill);
                top_line.wrapped = false;
                top_line.dirty = true;
            }
            self.dirty = true;
        }
    }

    pub fn setScrollRegion(self: *Screen, top: u32, bottom: u32) void {
        const clamped_top = @min(top, self.grid.height -| 1);
        const clamped_bottom = @min(bottom, self.grid.height -| 1);
        if (clamped_top >= clamped_bottom or (clamped_top == 0 and clamped_bottom >= self.grid.height -| 1)) {
            self.scroll_region = null;
        } else {
            self.scroll_region = .{ clamped_top, clamped_bottom };
        }
        self.cursor.x = 0;
        self.cursor.y = if (self.mode.origin and self.scroll_region != null) self.scroll_region.?[0] else 0;
        self.dirty = true;
    }

    pub fn setOriginMode(self: *Screen, enable: bool) void {
        self.mode.origin = enable;
        self.cursor.x = 0;
        self.cursor.y = if (enable and self.scroll_region != null) self.scroll_region.?[0] else 0;
        self.dirty = true;
    }

    pub fn saveCursor(self: *Screen) void {
        self.saved_cursor = self.cursor;
        self.saved_cell = self.cur_cell;
        self.saved_origin = self.mode.origin;
    }

    pub fn restoreCursor(self: *Screen) void {
        if (self.saved_cursor) |saved| {
            self.cursor = saved;
            // DECSC/DECRC also restore the rendition and origin mode
            // (bug #589, matching tmux input_save/restore_state).
            if (self.saved_cell) |cell| self.cur_cell = cell;
            self.mode.origin = self.saved_origin;
            self.dirty = true;
        }
    }

    pub fn setSgr(self: *Screen, params: []const u32, sub_params: []const bool) void {
        if (params.len == 0) {
            self.resetSgrState();
            return;
        }
        var i: usize = 0;
        while (i < params.len) {
            const p = params[i];
            i += 1;
            switch (p) {
                0 => self.resetSgrState(),
                1 => self.cur_cell.attr.bold = true,
                2 => self.cur_cell.attr.dim = true,
                3 => self.cur_cell.attr.italic = true,
                4 => {
                    if (i < params.len and sub_params[i]) {
                        const sub = params[i];
                        i += 1;
                        switch (sub) {
                            0 => {
                                self.cur_cell.attr.underline = false;
                                self.cur_cell.attr.double_underline = false;
                                self.cur_cell.attr.curly_underline = false;
                            },
                            2 => self.cur_cell.attr.double_underline = true,
                            3 => self.cur_cell.attr.curly_underline = true,
                            else => self.cur_cell.attr.underline = true,
                        }
                    } else {
                        self.cur_cell.attr.underline = true;
                    }
                },
                5 => self.cur_cell.attr.blink = true,
                7 => self.cur_cell.attr.reverse = true,
                8 => self.cur_cell.attr.concealed = true,
                9 => self.cur_cell.attr.strikethrough = true,
                21 => self.cur_cell.attr.double_underline = true,
                22 => {
                    self.cur_cell.attr.bold = false;
                    self.cur_cell.attr.dim = false;
                },
                23 => self.cur_cell.attr.italic = false,
                24 => {
                    self.cur_cell.attr.underline = false;
                    self.cur_cell.attr.double_underline = false;
                    self.cur_cell.attr.curly_underline = false;
                },
                25 => self.cur_cell.attr.blink = false,
                27 => self.cur_cell.attr.reverse = false,
                28 => self.cur_cell.attr.concealed = false,
                29 => self.cur_cell.attr.strikethrough = false,
                30...37 => {
                    const idx = p - 30;
                    self.cur_cell.fg = Colour.fromIndexed(@intCast(idx));
                },
                38 => {
                    if (i < params.len) {
                        const next = params[i];
                        i += 1;
                        if (next == 5) {
                            if (i < params.len) {
                                const idx = params[i];
                                i += 1;
                                // Out-of-range palette indices are ignored
                                // (xterm behaviour) — never truncate (bug #354).
                                if (idx <= 255) self.cur_cell.fg = Colour.fromIndexed(@intCast(idx));
                            }
                        } else if (next == 2) {
                            if (i + 2 < params.len) {
                                const r = params[i] % 256;
                                const g = params[i + 1] % 256;
                                const b = params[i + 2] % 256;
                                i += 3;
                                self.cur_cell.fg = Colour.fromRgb(@intCast(r), @intCast(g), @intCast(b));
                            }
                        }
                    }
                },
                39 => self.cur_cell.fg = Colour.default_(),
                40...47 => {
                    const idx = p - 40;
                    self.cur_cell.bg = Colour.fromIndexed(@intCast(idx));
                },
                48 => {
                    if (i < params.len) {
                        const next = params[i];
                        i += 1;
                        if (next == 5) {
                            if (i < params.len) {
                                const idx = params[i];
                                i += 1;
                                // Out-of-range palette indices are ignored
                                // (xterm behaviour) — never truncate (bug #354).
                                if (idx <= 255) self.cur_cell.bg = Colour.fromIndexed(@intCast(idx));
                            }
                        } else if (next == 2) {
                            if (i + 2 < params.len) {
                                const r = params[i] % 256;
                                const g = params[i + 1] % 256;
                                const b = params[i + 2] % 256;
                                i += 3;
                                self.cur_cell.bg = Colour.fromRgb(@intCast(r), @intCast(g), @intCast(b));
                            }
                        }
                    }
                },
                49 => self.cur_cell.bg = Colour.default_(),
                90...97 => {
                    const idx = p - 90 + 8;
                    self.cur_cell.fg = Colour.fromIndexed(@intCast(idx));
                },
                100...107 => {
                    const idx = p - 100 + 8;
                    self.cur_cell.bg = Colour.fromIndexed(@intCast(idx));
                },
                else => {},
            }
        }
    }

    pub fn resetHard(self: *Screen) Error!void {
        const had_sixels = self.active_sixel_count > 0;
        // If currently on the alt screen, leave it first so the saved main
        // grid is restored rather than destroyed (bug #546).
        if (self.mode.alt_screen) {
            self.useAltScreen(false) catch |err| std.log.warn("resetHard: leaving alt screen failed: {any}", .{err});
        }
        self.cursor = .{};
        self.saved_cursor = null;
        self.saved_cell = null;
        self.saved_origin = false;
        self.mode = .{};
        self.scroll_region = null;
        self.alt_scroll_region = null;
        self.cur_cell = Cell.empty();
        self.last_char = null;
        self.extkeys = 0;
        self.kitty_kbd_flags = 0;
        self.kitty_kbd_stack_len = 0;
        if (self.pending_sixel) |p| {
            p.deinit(self.allocator);
            self.pending_sixel = null;
        }
        if (self.alt_grid) |*g| {
            g.deinit();
            self.alt_grid = null;
        }
        self.alt_cursor = .{};
        self.alt_saved_cursor = null;
        self.alt_saved_cell = null;
        self.alt_saved_origin = false;
        self.alt_scroll_region = null;
        self.copy_mode = null;
        // RIS discards scrollback too (bug #590): grid.clear() bounds itself
        // to the visible lines, so history would otherwise survive with
        // marker cells referencing the images freed below.
        self.grid.clearHistory();
        self.grid.clear();
        // bug #225: zero all refcounts before clearing images.
        @memset(&self.sixel_refcounts, 0);
        if (self.active_sixel_count > 0) {
            for (0..self.sixel_images.len) |idx| {
                self.clearSixelSlot(idx);
            }
        }
        if (had_sixels) {
            self.force_clear = true;
        }
        self.dirty = true;
    }

    pub fn clearLine(self: *Screen, y: u32) void {
        if (y < self.grid.height) {
            const line = self.grid.getLineMut(y);
            // bug #225: decrement refcounts for all cells in the cleared line.
            self.decrementLineRefs(line.cells.items);
        }
        self.grid.clearLine(y);
        self.dirty = true;
    }

    pub fn clearScreen(self: *Screen) void {
        self.grid.clear();
        if (self.active_sixel_count > 0) {
            for (0..self.sixel_images.len) |idx| {
                // Blank markers (incl. history) before freeing each slot
                // (bug #593 follow-up); clearSixelSlot zeroes the refcount.
                if (self.sixel_images[idx]) |*img| {
                    self.clearSixelMarkerCells(img.id);
                }
                self.clearSixelSlot(idx);
            }
        }
        self.dirty = true;
    }

    pub fn useAltScreen(self: *Screen, enable: bool) Error!void {
        if (enable and self.alt_grid == null) {
            var new_alt = try Grid.initWithLimit(self.allocator, self.grid.width, self.grid.height, 0);
            std.mem.swap(Grid, &self.grid, &new_alt);
            self.alt_grid = new_alt;
            self.setupGridEviction();

            std.mem.swap(Cursor, &self.cursor, &self.alt_cursor);
            var opt_saved = self.alt_saved_cursor;
            std.mem.swap(?Cursor, &self.saved_cursor, &opt_saved);
            self.alt_saved_cursor = opt_saved;
            var opt_saved_cell = self.alt_saved_cell;
            std.mem.swap(?Cell, &self.saved_cell, &opt_saved_cell);
            self.alt_saved_cell = opt_saved_cell;
            std.mem.swap(bool, &self.saved_origin, &self.alt_saved_origin);
            std.mem.swap(?[2]u32, &self.scroll_region, &self.alt_scroll_region);
        } else if (!enable and self.alt_grid != null) {
            var saved = self.alt_grid.?;
            std.mem.swap(Grid, &self.grid, &saved);
            // bug #291: the alt grid's sixel marker cells are about to be
            // freed — release their refcounts so the shared registry slots can
            // be reused (isImageReferenced checks the refcount).
            for (saved.lines.items) |*line| {
                self.decrementLineRefs(line.cells.items);
            }
            saved.deinit();
            self.alt_grid = null;
            self.setupGridEviction();

            std.mem.swap(Cursor, &self.cursor, &self.alt_cursor);
            var opt_saved = self.alt_saved_cursor;
            std.mem.swap(?Cursor, &self.saved_cursor, &opt_saved);
            self.alt_saved_cursor = opt_saved;
            var opt_saved_cell = self.alt_saved_cell;
            std.mem.swap(?Cell, &self.saved_cell, &opt_saved_cell);
            self.alt_saved_cell = opt_saved_cell;
            std.mem.swap(bool, &self.saved_origin, &self.alt_saved_origin);
            std.mem.swap(?[2]u32, &self.scroll_region, &self.alt_scroll_region);
            self.alt_scroll_region = null;

            self.alt_cursor = .{};
            self.alt_saved_cursor = null;
            self.alt_saved_cell = null;
            self.alt_saved_origin = false;

            // Bug #298: the alt screen's sixel images are now unreferenced (their
            // marker cells were freed above). Free them so they can't be re-emitted
            // as ghosts after the app (e.g. yazi) exits. last_anchor/last_id are
            // left as-is so the next render detects the removal and emits an
            // erase-all, clearing them from the terminal's sixel layer.
            self.dropScreenSixels(true);
        }
        self.mode.alt_screen = enable;
        self.dirty = true;
    }

    /// Free every registered sixel image belonging to `alt` (or all of them),
    /// clearing its slot. Used when a screen is torn down so its images can't
    /// linger and be re-emitted as ghosts (bug #298).
    fn dropScreenSixels(self: *Screen, alt: bool) void {
        if (self.active_sixel_count == 0) return;
        for (0..self.sixel_images.len) |i| {
            if (self.sixel_images[i]) |*img| {
                if (img.alt_screen == alt) {
                    self.clearSixelSlot(i);
                }
            }
        }
    }
};

// ── Tests ──

test "create screen" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    try testing.expectEqual(@as(u32, 80), screen.grid.width);
    try testing.expectEqual(@as(u32, 24), screen.grid.height);
}

test "write char advances cursor" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    try screen.writeChar('A');
    try testing.expectEqual(@as(u32, 1), screen.cursor.x);
    try testing.expectEqual(@as(u32, 0), screen.cursor.y);
    try testing.expectEqual(@as(u21, 'A'), screen.grid.getCell(0, 0).char);
}

test "write string" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    try screen.writeStr("Hello");
    try testing.expectEqual(@as(u32, 5), screen.cursor.x);
    try testing.expectEqual(@as(u21, 'H'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'o'), screen.grid.getCell(4, 0).char);
}

test "newline moves to next line" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    // LF moves down only; cursor X is preserved (CR resets X separately).
    try screen.writeStr("abc\ndef");
    try testing.expectEqual(@as(u32, 6), screen.cursor.x);
    try testing.expectEqual(@as(u32, 1), screen.cursor.y);
    try testing.expectEqual(@as(u21, 'a'), screen.grid.getCell(0, 0).char);
    // 'd' lands at col 3 (where cursor was after 'abc').
    try testing.expectEqual(@as(u21, 'd'), screen.grid.getCell(3, 1).char);
}

test "carriage return resets x" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    try screen.writeStr("hello\rX");
    try testing.expectEqual(@as(u32, 1), screen.cursor.x);
    try testing.expectEqual(@as(u21, 'X'), screen.grid.getCell(0, 0).char);
}

test "line wrapping" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();

    try screen.writeStr("123456789A");
    try testing.expectEqual(@as(u32, 10), screen.cursor.x);
    try testing.expectEqual(@as(u32, 0), screen.cursor.y);

    try screen.writeChar('B');
    try testing.expectEqual(@as(u32, 1), screen.cursor.x);
    try testing.expectEqual(@as(u32, 1), screen.cursor.y);

    try testing.expectEqual(@as(u21, '1'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'A'), screen.grid.getCell(9, 0).char);
    try testing.expectEqual(@as(u21, 'B'), screen.grid.getCell(0, 1).char);
}

test "auto-wrap marks source line as wrapped" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 5, 10);
    defer screen.deinit();

    try screen.writeStr("ABCDE");
    try testing.expect(!screen.grid.getLine(0).wrapped);

    try screen.writeChar('F');
    try testing.expect(screen.grid.getLine(0).wrapped);
    try testing.expect(!screen.grid.getLine(1).wrapped);
}

test "auto-wrap wide char marks source line as wrapped" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 10);
    defer screen.deinit();

    try screen.writeStr("123456789");
    try testing.expectEqual(@as(u32, 9), screen.cursor.x);
    try testing.expect(!screen.grid.getLine(0).wrapped);

    try screen.writeChar(0x4E2D);
    try testing.expect(screen.grid.getLine(0).wrapped);
    try testing.expect(!screen.grid.getLine(1).wrapped);
}

test "auto-wrap followed by newline does not propagate wrapped flag" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 5, 10);
    defer screen.deinit();

    // Write 6 characters (causes wrap to line 1)
    try screen.writeStr("ABCDEF");
    try testing.expect(screen.grid.getLine(0).wrapped);
    try testing.expect(!screen.grid.getLine(1).wrapped);

    // Send a newline (should terminate the logical line)
    try screen.writeChar('\n');
    try testing.expect(screen.grid.getLine(0).wrapped);
    try testing.expect(!screen.grid.getLine(1).wrapped);
    try testing.expect(!screen.grid.getLine(2).wrapped);
}

test "scrolling when full" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();

    try screen.writeStr("line1\nline2\nline3\nline4\n");
    try testing.expectEqual(@as(u21, 'e'), screen.grid.getCell(3, 0).char);
}

test "cursor positioning" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    screen.setCursorAbs(40, 12);
    try testing.expectEqual(@as(u32, 40), screen.cursor.x);
    try testing.expectEqual(@as(u32, 12), screen.cursor.y);
}

test "set cursor clamps to bounds" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    screen.setCursorAbs(999, 999);
    try testing.expectEqual(@as(u32, 79), screen.cursor.x);
    try testing.expectEqual(@as(u32, 23), screen.cursor.y);
}

test "clear line" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    try screen.writeStr("hello");
    screen.clearLine(0);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 0).char);
    try testing.expect(screen.dirty);
}

test "clear screen" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    try screen.writeStr("hello");
    screen.clearScreen();
    try testing.expect(screen.grid.isEmpty());
}

test "alt screen swap" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    try screen.writeStr("normal screen");
    try testing.expect(!screen.grid.isEmpty());

    try screen.useAltScreen(true);
    try testing.expect(screen.grid.isEmpty());
    try testing.expect(screen.mode.alt_screen);

    try screen.writeStr("alt content");
    try testing.expect(!screen.grid.isEmpty());

    try screen.useAltScreen(false);
    try testing.expect(!screen.mode.alt_screen);
    try testing.expect(!screen.grid.isEmpty());
    try testing.expectEqual(@as(u21, 'n'), screen.grid.getCell(0, 0).char);
}

test "insert mode shifts cells right" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();

    try screen.writeStr("ABCDE");

    screen.mode.insert = true;
    screen.setCursorAbs(2, 0);
    try screen.writeChar('X');

    try testing.expectEqual(@as(u21, 'A'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'B'), screen.grid.getCell(1, 0).char);
    try testing.expectEqual(@as(u21, 'X'), screen.grid.getCell(2, 0).char);
    try testing.expectEqual(@as(u21, 'C'), screen.grid.getCell(3, 0).char);
    try testing.expectEqual(@as(u21, 'D'), screen.grid.getCell(4, 0).char);
}

test "Tab moves to next tab stop" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    try screen.writeChar('\t');
    try testing.expectEqual(@as(u32, 8), screen.cursor.x);
}

test "control chars are ignored" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    try screen.writeChar(0x01);
    try testing.expectEqual(@as(u32, 0), screen.cursor.x);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 0).char);
}

test "cursorUp clamped to top" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cursor.y = 2;
    screen.cursorUp(10);
    try testing.expectEqual(@as(u32, 0), screen.cursor.y);
}

test "cursorDown clamped to bottom" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cursor.y = 20;
    screen.cursorDown(10);
    try testing.expectEqual(@as(u32, 23), screen.cursor.y);
}

test "cursorForward clamped to right" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cursor.x = 75;
    screen.cursorForward(10);
    try testing.expectEqual(@as(u32, 79), screen.cursor.x);
}

test "cursorBack won't underflow" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cursorBack(5);
    try testing.expectEqual(@as(u32, 0), screen.cursor.x);
}

test "eraseLine mode 1 clears from start to cursor" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    try screen.writeStr("ABCDE");
    screen.cursor.x = 2;
    screen.eraseLine(1);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(1, 0).char);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(2, 0).char);
    try testing.expectEqual(@as(u21, 'D'), screen.grid.getCell(3, 0).char);
}

test "eraseLine mode 2 clears entire line" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    try screen.writeStr("ABCDE");
    screen.eraseLine(2);
    try testing.expect(screen.grid.isEmpty());
}

test "eraseDisplay mode 2 clears all" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    try screen.writeStr("line1\nline2\nline3");
    screen.eraseDisplay(2);
    try testing.expect(screen.grid.isEmpty());
}

test "eraseDisplay only force_clears when an overlapping sixel is removed — bug #201" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    const dcs = try testing.allocator.dupe(u8, "\x1bPqX\x1b\\");
    screen.setSixelSlot(0, .{ .data = dcs, .col = 0, .row = 0, .px_width = 10, .px_height = 20, .id = 0 });

    // Mode 0 erases from the cursor downward; place the cursor past the image
    // so it is NOT removed. force_clear must stay false (bug #201).
    screen.cursor.y = 10;
    screen.eraseDisplay(0);
    try testing.expect(screen.sixel_images[0] != null);
    try testing.expect(!screen.force_clear);

    // Mode 2 erases everything, removing the image -> force_clear set.
    screen.eraseDisplay(2);
    try testing.expect(screen.sixel_images[0] == null);
    try testing.expect(screen.force_clear);
}

test "addSixelImage uses configurable cell pixel size — bug #199" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;
    // Non-default terminal cell metrics (8×16 instead of the hardcoded 10×20).
    screen.cell_px_width = 8;
    screen.cell_px_height = 16;

    const dcs = try testing.allocator.dupe(u8, "\x1bPqX\x1b\\");
    screen.cursor.x = 0;
    screen.cursor.y = 0;
    try screen.addSixelImage(dcs, 300, 200); // rows = (200+15)/16 = 13, cols = (300+7)/8 = 38

    // Hardcoded 20px/row would give 10 rows; the configured size must win.
    try testing.expect(screen.grid.getCell(0, 12).attr.sixel);
    try testing.expect(!screen.grid.getCell(0, 13).attr.sixel);
    try testing.expect(screen.grid.getCell(37, 0).attr.sixel);
    try testing.expect(!screen.grid.getCell(38, 0).attr.sixel);
}

test "addSixelImage drops an image larger than the pane — bug #203" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    // 2000px tall at 20px/cell = 100 rows > 24 grid rows: undisplayable.
    screen.cell_px_width = 20;
    screen.cell_px_height = 20;
    screen.cell_size_known = true;

    const dcs = try testing.allocator.dupe(u8, "\x1bPqBIG\x1b\\");
    screen.cursor.x = 0;
    screen.cursor.y = 0;
    try screen.addSixelImage(dcs, 100, 2000);

    // Nothing was stored in the registry, and the grid was left untouched
    // (no marker cells placed, no scrollback churn) for the dropped image.
    try testing.expect(screen.sixel_images[0] == null);
    try testing.expect(!screen.grid.getCell(0, 0).attr.sixel);
    try testing.expectEqual(@as(u32, 0), screen.cursor.y);
}

test "addSixelImage drops a sixel whose DCS exceeds the frame size cap — bug #298" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_px_width = 20;
    screen.cell_px_height = 20;
    screen.cell_size_known = true;

    // A 2.6 MiB sixel (e.g. a 1024×1536 PNG at native resolution) can never
    // fit in a single output frame; it must be dropped, not placed and then
    // re-rendered forever.
    const dcs = try testing.allocator.alloc(u8, MAX_SIXEL_DATA + 1);
    @memset(dcs, 'x'); // addSixelImage takes ownership and frees on drop
    screen.cursor.x = 0;
    screen.cursor.y = 0;
    try screen.addSixelImage(dcs, 100, 200);

    try testing.expect(screen.sixel_images[0] == null);
    try testing.expect(screen.pending_sixel == null);
}

test "addSixelImage buffers an image before cell size is known — bug #203" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_px_width = 20;
    screen.cell_px_height = 20;
    // Unknown (default) cell size: the image is buffered, not placed or dropped.
    screen.cell_size_known = false;

    const dcs = try testing.allocator.dupe(u8, "\x1bPqBIG\x1b\\");
    screen.cursor.x = 0;
    screen.cursor.y = 0;
    try screen.addSixelImage(dcs, 100, 2000);

    try testing.expect(screen.sixel_images[0] == null);
    try testing.expect(screen.pending_sixel != null);
    try testing.expect(!screen.grid.getCell(0, 0).attr.sixel);
    try testing.expectEqual(@as(u32, 0), screen.cursor.y);
}

test "addSixelImage replays a buffered image once cell size is known — bug #204" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_px_width = 20;
    screen.cell_px_height = 20;
    screen.cell_size_known = false;

    const dcs = try testing.allocator.dupe(u8, "\x1bPqREPLAY\x1b\\");
    screen.cursor.x = 0;
    screen.cursor.y = 0;
    try screen.addSixelImage(dcs, 100, 200); // 10 rows at 20px/cell

    try testing.expect(screen.pending_sixel != null);
    try testing.expect(screen.sixel_images[0] == null);

    // A measured cell size arrives: the buffered sixel must now be placed with
    // the correct footprint and cleared from the pending slot.
    screen.cell_px_width = 20;
    screen.cell_px_height = 20;
    screen.cell_size_known = true;
    screen.updateCellSize(20, 20);

    try testing.expect(screen.pending_sixel == null);
    try testing.expect(screen.sixel_images[0] != null);
    // 200px / 20px = 10 rows of marker cells placed, cursor advanced below.
    try testing.expect(screen.grid.getCell(0, 9).attr.sixel);
    try testing.expect(screen.grid.getCell(0, 10).attr.sixel == false);
}

test "flushPendingSixel keeps pending sixel when cell size unknown — bug #454" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = false;

    const dcs = try testing.allocator.dupe(u8, "\x1bPqPENDING\x1b\\");
    screen.cursor.x = 0;
    screen.cursor.y = 0;
    try screen.addSixelImage(dcs, 100, 200);
    try testing.expect(screen.pending_sixel != null);

    // Must not drop ownership while unknown: still pending, nothing placed.
    screen.flushPendingSixel();
    try testing.expect(screen.pending_sixel != null);
    try testing.expect(screen.sixel_images[0] == null);
}

test "TAB is safe with zero tab stop or zero grid width — bug #463" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    screen.tab_stop = 0;
    screen.cursor.x = 5;
    try screen.writeChar('\t');
    try testing.expectEqual(@as(u32, 5), screen.cursor.x);

    screen.tab_stop = 8;
    screen.grid.width = 0;
    try screen.writeChar('\t');
    try testing.expectEqual(@as(u32, 5), screen.cursor.x);
}

test "placeSixelImage drops absurd wire dimensions instead of wrapping — bug #464" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;
    screen.cell_px_width = 10;
    screen.cell_px_height = 20;

    const dcs = try testing.allocator.dupe(u8, "\x1bPqHUGE\x1b\\");
    screen.cursor.x = 0;
    screen.cursor.y = 0;
    // maxInt(u32) pixels would wrap to a small footprint with wrapping
    // arithmetic; it must be dropped without scrolling the grid.
    try screen.addSixelImage(dcs, std.math.maxInt(u32), std.math.maxInt(u32));
    try testing.expect(screen.sixel_images[0] == null);
    try testing.expect(!screen.grid.getCell(0, 0).attr.sixel);
    try testing.expectEqual(@as(usize, 0), screen.grid.historyLen());
}

test "cursor save and restore" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cursor.x = 10;
    screen.cursor.y = 5;
    screen.saveCursor();
    screen.cursor.x = 99;
    screen.cursor.y = 99;
    screen.restoreCursor();
    try testing.expectEqual(@as(u32, 10), screen.cursor.x);
    try testing.expectEqual(@as(u32, 5), screen.cursor.y);
}

test "setSgr bold + italic" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    screen.setSgr(&[_]u32{ 1, 3 }, &[_]bool{ false, false });
    try screen.writeChar('X');
    try testing.expect(screen.grid.getCell(0, 0).attr.bold);
    try testing.expect(screen.grid.getCell(0, 0).attr.italic);
}

test "setSgr empty resets" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    screen.setSgr(&[_]u32{1}, &[_]bool{false});
    screen.setSgr(&.{}, &.{});
    try testing.expect(!screen.cur_cell.attr.bold);
}

test "setSgr out-of-range colour params do not panic — bug #354" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();

    // Saturated-parser worst cases: huge palette index and RGB channels.
    // With the bug these hit @intCast truncation panics in safe builds.
    screen.setSgr(&[_]u32{ 38, 5, std.math.maxInt(u32) }, &[_]bool{ false, false, false });
    screen.setSgr(&[_]u32{ 48, 5, 300 }, &[_]bool{ false, false, false });
    screen.setSgr(&[_]u32{ 38, 2, 999, 999, 999 }, &[_]bool{ false, false, false, false, false });
    screen.setSgr(&[_]u32{ 48, 2, 300, 256, 513 }, &[_]bool{ false, false, false, false, false });

    // In-range values still apply: 38;5;196 → red-ish palette slot.
    screen.setSgr(&[_]u32{ 38, 5, 196 }, &[_]bool{ false, false, false });
    try testing.expect(screen.cur_cell.fg == Colour.fromIndexed(196));

    // RGB wraps mod 256: 300 % 256 == 44.
    screen.setSgr(&[_]u32{ 38, 2, 300, 0, 0 }, &[_]bool{ false, false, false, false, false });
    try testing.expectEqual(Colour.fromRgb(44, 0, 0), screen.cur_cell.fg);

    // Out-of-range palette index leaves the previous colour untouched.
    screen.setSgr(&[_]u32{ 38, 5, 99999 }, &[_]bool{ false, false, false });
    try testing.expectEqual(Colour.fromRgb(44, 0, 0), screen.cur_cell.fg);
}

test "origin mode clamps cursor" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();
    screen.setScrollRegion(1, 3);
    screen.setOriginMode(true);
    try testing.expectEqual(@as(u32, 1), screen.cursor.y);
}

test "LF below scroll region clamps without whole-grid scroll — bug #368" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();

    // Region rows 1..3; park the cursor below it on the last screen row.
    screen.setScrollRegion(1, 3);
    screen.cursor.x = 0;
    screen.cursor.y = 4;
    try screen.writeStr("KEEP"); // row 4 content must survive untouched

    const history_before = screen.grid.historyLen();
    try screen.index();

    // With the bug, LF fell through to grid.scrollUp: row 4 scrolled into
    // history (and everything shifted up). Now nothing moves.
    try testing.expectEqual(history_before, screen.grid.historyLen());
    try testing.expectEqual(@as(u32, 4), screen.cursor.y);
    const row = screen.grid.getLine(4);
    try testing.expectEqual(@as(u21, 'K'), row.cells.items[0].char);
    try testing.expectEqual(@as(u21, 'E'), row.cells.items[1].char);

    // Cursor below the region but not at screen bottom moves down one.
    screen.cursor.y = 2;
    try screen.index();
    try testing.expectEqual(@as(u32, 3), screen.cursor.y);
}

test "LF at region bottom scrolls only the region — bug #368" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();
    screen.setScrollRegion(1, 3);
    screen.cursor.x = 0;
    screen.cursor.y = 3;
    try screen.writeStr("R");

    const history_before = screen.grid.historyLen();
    try screen.index();

    // Region scrolled (rows 1..3), no scrollback push, cursor stays at r[1].
    try testing.expectEqual(history_before, screen.grid.historyLen());
    try testing.expectEqual(@as(u32, 3), screen.cursor.y);
}

test "resize clamps scroll region and saved cursor — bug #372" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 20, 20);
    defer screen.deinit();

    // Region rows 5..15 and a saved cursor near the bottom-right.
    screen.setScrollRegion(5, 15);
    screen.cursor.x = 18;
    screen.cursor.y = 16;
    screen.saveCursor();

    try screen.resize(10, 8);

    // Region must be inside the new height or dropped when degenerate.
    if (screen.scroll_region) |r| {
        try testing.expect(r[1] < 8);
        try testing.expect(r[0] < r[1]);
    }
    // Saved cursor must be within bounds for later DECSC restores.
    const sc = screen.saved_cursor.?;
    try testing.expect(sc.x < 10);
    try testing.expect(sc.y < 8);
}

test "scroll region with cursor up (origin mode)" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();
    screen.setScrollRegion(1, 3);
    screen.setOriginMode(true);
    screen.cursor.y = 2;
    screen.cursorUp(5);
    try testing.expectEqual(@as(u32, 1), screen.cursor.y);
}

test "scroll region with cursor down (origin mode)" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();
    screen.setScrollRegion(1, 3);
    screen.setOriginMode(true);
    screen.cursor.y = 2;
    screen.cursorDown(5);
    try testing.expectEqual(@as(u32, 3), screen.cursor.y);
}

test "index within scroll region" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();
    screen.setScrollRegion(1, 3);
    try screen.writeStr("aaa\nbbb\nccc\nddd\neee");
    screen.cursor.y = 3;
    try screen.index();
    try testing.expectEqual(@as(u32, 3), screen.cursor.y);
}

test "reverse index within scroll region" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();
    screen.setScrollRegion(1, 3);
    screen.cursor.y = 1;
    try screen.reverseIndex();
    try testing.expectEqual(@as(u32, 1), screen.cursor.y);
}

test "hard reset restores defaults" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    screen.mode.line_wrap = false;
    screen.mode.insert = true;
    screen.setSgr(&[_]u32{ 1, 31 }, &[_]bool{ false, false });
    try screen.resetHard();
    try testing.expect(screen.mode.line_wrap);
    try testing.expect(!screen.mode.insert);
    try testing.expect(!screen.cur_cell.attr.bold);
    try testing.expect(screen.grid.isEmpty());
}

test "setCursorAbs absolute positioning" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.setCursorAbs(40, 12);
    try testing.expectEqual(@as(u32, 40), screen.cursor.x);
    try testing.expectEqual(@as(u32, 12), screen.cursor.y);
}

test "BEL is ignored" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    try screen.writeChar(0x07);
    try testing.expectEqual(@as(u32, 0), screen.cursor.x);
}

test "BS moves cursor left" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    screen.cursor.x = 5;
    try screen.writeChar(0x08);
    try testing.expectEqual(@as(u32, 4), screen.cursor.x);
}

test "BS at column 0 does nothing" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();
    try screen.writeChar(0x08);
    try testing.expectEqual(@as(u32, 0), screen.cursor.x);
}

test "line wrapping with scroll region" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 5, 4);
    defer screen.deinit();

    // Scroll region: lines 1 to 2 inclusive (0-indexed: 0, 1, 2, 3)
    screen.setScrollRegion(1, 2);

    // Position cursor at r[1] (line 2), col 4 (last column)
    screen.cursor.x = 4;
    screen.cursor.y = 2;

    // Write a char to trigger line wrapping.
    try screen.writeChar('A');
    try testing.expectEqual(@as(u32, 5), screen.cursor.x);
    try testing.expectEqual(@as(u32, 2), screen.cursor.y);

    // Write next char to wrap and scroll
    try screen.writeChar('B');
    try testing.expectEqual(@as(u32, 1), screen.cursor.x);
    // Since cursor.y was at r[1] (2), it should trigger scrollUpInRegion() and remain at y = 2.
    try testing.expectEqual(@as(u32, 2), screen.cursor.y);
}

test "line wrapping outside scroll region" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 5, 4);
    defer screen.deinit();

    // Scroll region: lines 1 to 2 inclusive (0-indexed: 0, 1, 2, 3)
    screen.setScrollRegion(1, 2);

    // Position cursor at line 3 (below scroll region), col 4 (last column)
    screen.cursor.x = 4;
    screen.cursor.y = 3;

    // Write a char
    try screen.writeChar('A');
    try testing.expectEqual(@as(u32, 5), screen.cursor.x);

    // Write next char to trigger line wrapping.
    try screen.writeChar('B');
    // It should wrap, and either scroll the full grid or clamp, but NOT go out of bounds (y should not be 4).
    try testing.expect(screen.cursor.y < 4);
}

test "useAltScreen saves and restores cursor" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    // Position cursor on main screen
    screen.cursor.x = 10;
    screen.cursor.y = 5;
    screen.saveCursor();

    // Enter alt screen
    try screen.useAltScreen(true);

    // Alt screen cursor should be reset to default (0, 0)
    try testing.expectEqual(@as(u32, 0), screen.cursor.x);
    try testing.expectEqual(@as(u32, 0), screen.cursor.y);
    try testing.expect(screen.saved_cursor == null);

    // Position cursor on alt screen
    screen.cursor.x = 20;
    screen.cursor.y = 12;

    // Leave alt screen
    try screen.useAltScreen(false);

    // Main screen cursor should be restored
    try testing.expectEqual(@as(u32, 10), screen.cursor.x);
    try testing.expectEqual(@as(u32, 5), screen.cursor.y);
    try testing.expect(screen.saved_cursor != null);
    try testing.expectEqual(@as(u32, 10), screen.saved_cursor.?.x);
    try testing.expectEqual(@as(u32, 5), screen.saved_cursor.?.y);
}

test "resetHard discards scrollback history with its sixel images — bug #590" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;

    // Place a sixel, then scroll enough lines to push content into history.
    screen.cursor.y = 0;
    screen.cursor.x = 0;
    try screen.addSixelImage(try testing.allocator.dupe(u8, "\x1bPqTEST\x1b\\"), 10, 20);
    var row: usize = 0;
    while (row < 40) : (row += 1) {
        try screen.writeChar('\n');
    }
    try testing.expect(screen.grid.historyLen() > 0);

    try screen.resetHard();
    try testing.expectEqual(@as(usize, 0), screen.grid.historyLen());
    try testing.expectEqual(@as(usize, 0), screen.active_sixel_count);
}

test "ED2 blanks sixel markers retained in history when freeing the slot — bug #593" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 6);
    defer screen.deinit();
    screen.cell_size_known = true;

    screen.cursor.y = 0;
    screen.cursor.x = 0;
    try screen.addSixelImage(try testing.allocator.dupe(u8, "\x1bPqTEST\x1b\\"), 10, 20);
    const img_id = screen.sixel_images[0].?.id;

    // Scroll the image's line into history.
    var i: usize = 0;
    while (i < 10) : (i += 1) try screen.writeChar('\n');
    try testing.expect(screen.grid.historyLen() > 0);

    screen.eraseDisplay(2);
    try testing.expectEqual(@as(usize, 0), screen.active_sixel_count);

    // No dangling marker cells remain anywhere in history.
    var h: usize = 0;
    const hist_len = screen.grid.historyLen();
    while (h < hist_len) : (h += 1) {
        for (screen.grid.getHistoryLine(h).cells.items) |cell| {
            try testing.expect(!(cell.attr.sixel and (cell.char & 0x1FFFFF) == (img_id & 0x1FFFFF)));
        }
    }
}

test "saveCursor/restoreCursor round-trips rendition and origin mode — bug #589" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    // Save under bold/red with origin mode on.
    screen.setOriginMode(true);
    screen.cursor.x = 3;
    screen.cursor.y = 4;
    screen.cur_cell.attr.bold = true;
    screen.cur_cell.fg = Colour.fromIndexed(1);
    screen.saveCursor();

    // Mutate rendition and origin, move the cursor.
    screen.cur_cell.attr.bold = false;
    screen.cur_cell.fg = Colour.fromIndexed(2);
    screen.setOriginMode(false);
    screen.cursor.x = 10;
    screen.cursor.y = 12;

    screen.restoreCursor();
    try testing.expectEqual(@as(u32, 3), screen.cursor.x);
    try testing.expectEqual(@as(u32, 4), screen.cursor.y);
    try testing.expect(screen.cur_cell.attr.bold);
    try testing.expectEqual(Colour.fromIndexed(1), screen.cur_cell.fg);
    try testing.expect(screen.mode.origin);

    // The saved rendition also survives an alt-screen round-trip.
    try screen.useAltScreen(true);
    screen.cur_cell.attr.bold = false;
    try screen.useAltScreen(false);
    try testing.expect(screen.saved_cell != null);
    try testing.expect(screen.saved_cell.?.attr.bold);
}

test "insertLines/deleteLines above the scroll region are no-ops — bug #591" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();

    try screen.writeStr("00000\r\n11111\r\n22222\r\n33333\r\n44444");
    screen.setScrollRegion(1, 3);

    // Cursor above the region: IL/DL must not touch region content.
    screen.cursor.y = 0;
    try screen.insertLines(1);
    try testing.expectEqual(@as(u21, '1'), screen.grid.getCell(0, 1).char);
    try screen.deleteLines(1);
    try testing.expectEqual(@as(u21, '1'), screen.grid.getCell(0, 1).char);

    // Cursor below the region: also a no-op (already worked).
    screen.cursor.y = 4;
    try screen.insertLines(1);
    try testing.expectEqual(@as(u21, '3'), screen.grid.getCell(0, 3).char);

    // Inside the region they still work.
    screen.cursor.y = 1;
    try screen.insertLines(1);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 1).char);
}

test "scrollUp and scrollDown respect scroll region" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 15, 5);
    defer screen.deinit();

    // Populate lines
    try screen.writeStr("0000000000\r\n1111111111\r\n2222222222\r\n3333333333\r\n4444444444");

    // Set scroll region to lines 1..3 inclusive (0-indexed: 1, 2, 3)
    screen.setScrollRegion(1, 3);

    // Scroll up by 1 line inside region
    try screen.scrollUp(1);

    // Line 0 and 4 should be untouched
    try testing.expectEqual(@as(u21, '0'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, '4'), screen.grid.getCell(0, 4).char);

    // Region lines (1..3) should be scrolled:
    // old line 2 ("222...") moved to line 1
    // old line 3 ("333...") moved to line 2
    // line 3 cleared (all spaces)
    try testing.expectEqual(@as(u21, '2'), screen.grid.getCell(0, 1).char);
    try testing.expectEqual(@as(u21, '3'), screen.grid.getCell(0, 2).char);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 3).char);

    // Scroll down by 1 line inside region
    try screen.scrollDown(1);

    // Line 0 and 4 should be untouched
    try testing.expectEqual(@as(u21, '0'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, '4'), screen.grid.getCell(0, 4).char);

    // Region lines (1..3) should be scrolled down:
    // line 1 cleared
    // line 2 gets old line 1 ("222...")
    // line 3 gets old line 2 ("333...")
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 1).char);
    try testing.expectEqual(@as(u21, '2'), screen.grid.getCell(0, 2).char);
    try testing.expectEqual(@as(u21, '3'), screen.grid.getCell(0, 3).char);
}

test "scroll operations clear wrapped flag on blanked lines — bug #419" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 4);
    defer screen.deinit();

    // Mark all lines wrapped
    for (0..4) |y| {
        screen.grid.getLineMut(@intCast(y)).wrapped = true;
    }

    // Scroll up whole screen
    try screen.scrollUp(1);
    try testing.expect(!screen.grid.getLine(3).wrapped);

    // Mark bottom wrapped again and scroll up in region 1..3
    screen.grid.getLineMut(3).wrapped = true;
    screen.setScrollRegion(1, 3);
    try screen.scrollUp(1);
    try testing.expect(!screen.grid.getLine(3).wrapped);

    // Mark top wrapped again and scroll down in region 1..3
    screen.grid.getLineMut(1).wrapped = true;
    try screen.scrollDown(1);
    try testing.expect(!screen.grid.getLine(1).wrapped);

    // Scroll down whole screen
    screen.scroll_region = null;
    screen.grid.getLineMut(0).wrapped = true;
    try screen.scrollDown(1);
    try testing.expect(!screen.grid.getLine(0).wrapped);
}

test "writeChar: combining character attaches to previous cell" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    try screen.writeChar('ก');
    try testing.expectEqual(@as(u32, 1), screen.cursor.x);
    try testing.expectEqual(@as(u21, 'ก'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u13, 0), screen.grid.getCell(0, 0).comb1);
    try testing.expectEqual(@as(u13, 0), screen.grid.getCell(0, 0).comb2);

    // Thai tone mark (mai ek, U+0E48) — zero-width combining
    try screen.writeChar(0x0E48);
    // Cursor should NOT advance for combining char
    try testing.expectEqual(@as(u32, 1), screen.cursor.x);
    // Base cell should now have the combining mark in comb1
    try testing.expectEqual(@as(u21, 'ก'), screen.grid.getCell(0, 0).char);
    try testing.expect(char_width.combiningCodepoint(screen.grid.getCell(0, 0).comb1) == 0x0E48);
    try testing.expectEqual(@as(u13, 0), screen.grid.getCell(0, 0).comb2);
}

test "writeChar: two combining marks stack correctly (Thai ที่)" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    try screen.writeChar(0x0E17); // ท (tho thahan)
    try testing.expectEqual(@as(u32, 1), screen.cursor.x);

    try screen.writeChar(0x0E35); // ี (sara ii) — first combining
    try testing.expectEqual(@as(u32, 1), screen.cursor.x); // no advance
    try testing.expect(char_width.combiningCodepoint(screen.grid.getCell(0, 0).comb1) == 0x0E35);
    try testing.expectEqual(@as(u13, 0), screen.grid.getCell(0, 0).comb2);

    try screen.writeChar(0x0E48); // ่ (mai ek) — second combining
    try testing.expectEqual(@as(u32, 1), screen.cursor.x); // no advance
    // Both combining marks should be preserved
    try testing.expect(char_width.combiningCodepoint(screen.grid.getCell(0, 0).comb1) == 0x0E35);
    try testing.expect(char_width.combiningCodepoint(screen.grid.getCell(0, 0).comb2) == 0x0E48);
}

test "writeChar: combining char at column 0 is ignored" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    screen.cursor.x = 0;
    try screen.writeChar(0x0E48); // combining mark at x=0
    // Cursor should not move, no cell written
    try testing.expectEqual(@as(u32, 0), screen.cursor.x);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 0).char);
}

test "writeChar: wide character writes padding cell" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    try screen.writeChar(0x4E2D); // CJK ideograph (wide)
    try testing.expectEqual(@as(u32, 2), screen.cursor.x);
    try testing.expectEqual(@as(u21, 0x4E2D), screen.grid.getCell(0, 0).char);
    try testing.expect(!screen.grid.getCell(0, 0).is_padding);

    const pad_cell = screen.grid.getCell(1, 0);
    try testing.expect(pad_cell.is_padding);
}

test "writeChar: combining after wide character" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    try screen.writeChar(0x4E2D); // wide CJK
    try testing.expectEqual(@as(u32, 2), screen.cursor.x);

    try screen.writeChar(0x0301); // combining acute accent
    // Cursor should NOT advance
    try testing.expectEqual(@as(u32, 2), screen.cursor.x);
    // Combining should be on the base wide character, not the padding
    const base_cell = screen.grid.getCell(0, 0);
    try testing.expect(char_width.combiningCodepoint(base_cell.comb1) == 0x0301);
}

test "sixel scrolling" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;

    // Position cursor at row 10
    screen.cursor.y = 10;
    screen.cursor.x = 0;

    // Add a sixel image (height 40px = 2 rows, so it covers rows 10, 11)
    const raw_dcs = try testing.allocator.dupe(u8, "\x1bPq\x1b\\");
    try screen.addSixelImage(raw_dcs, 100, 40);

    // Verify cell coordinates
    {
        const cell = screen.grid.getCell(0, 10);
        try testing.expect(cell.attr.sixel);
        try testing.expectEqual(@as(u21, 0), cell.char); // ID = 0
        try testing.expectEqual(@as(u13, 0), cell.comb2); // dy = 0
    }
    {
        const cell = screen.grid.getCell(0, 11);
        try testing.expect(cell.attr.sixel);
        try testing.expectEqual(@as(u21, 0), cell.char);
        try testing.expectEqual(@as(u13, 1), cell.comb2); // dy = 1
    }

    // Scroll up by 1 line (screen.scrollUp)
    try screen.scrollUp(1);
    // Cells should shift up to 9 and 10
    {
        const cell = screen.grid.getCell(0, 9);
        try testing.expect(cell.attr.sixel);
        try testing.expectEqual(@as(u21, 0), cell.char);
        try testing.expectEqual(@as(u13, 0), cell.comb2);
    }
    {
        const cell = screen.grid.getCell(0, 10);
        try testing.expect(cell.attr.sixel);
        try testing.expectEqual(@as(u21, 0), cell.char);
        try testing.expectEqual(@as(u13, 1), cell.comb2);
    }
}

test "sixel clearing" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;

    // Add a sixel image at row 10 (height 40px = 2 rows, so it covers rows 10, 11)
    screen.cursor.y = 10;
    screen.cursor.x = 0;
    const raw_dcs1 = try testing.allocator.dupe(u8, "\x1bPq\x1b\\");
    try screen.addSixelImage(raw_dcs1, 100, 40);

    // Add a sixel image at row 15 (height 40px = 2 rows, so it covers rows 15, 16)
    screen.cursor.y = 15;
    screen.cursor.x = 0;
    const raw_dcs2 = try testing.allocator.dupe(u8, "\x1bPq\x1b\\");
    try screen.addSixelImage(raw_dcs2, 100, 40);

    try testing.expect(screen.sixel_images[0] != null);
    try testing.expect(screen.sixel_images[1] != null);

    // Test eraseDisplay(0) (clear from cursor down)
    // Position cursor at row 14.
    // The image at 10-11 should NOT be removed from registry (row 11 < 14).
    // The image at 15-16 should be removed since its row 15 >= 14 overlaps.
    screen.cursor.y = 14;
    screen.eraseDisplay(0);
    try testing.expect(screen.sixel_images[0] != null);
    try testing.expect(screen.sixel_images[1] == null);

    // Add back second image
    screen.cursor.y = 15;
    screen.cursor.x = 0;
    const raw_dcs3 = try testing.allocator.dupe(u8, "\x1bPq\x1b\\");
    try screen.addSixelImage(raw_dcs3, 100, 40); // this goes to ID 2 (slot 2)
    try testing.expect(screen.sixel_images[2] != null);

    // Test eraseDisplay(1) (clear from top to cursor)
    // Position cursor at row 12.
    // The image at 10 (row 10 <= 12) should be removed.
    // The image at 15 (row 15 <= 12 is false) should NOT be removed.
    screen.cursor.y = 12;
    screen.eraseDisplay(1);
    try testing.expect(screen.sixel_images[0] == null);
    try testing.expect(screen.sixel_images[2] != null);

    // Test eraseDisplay(2) (clear whole screen)
    screen.eraseDisplay(2);
    try testing.expect(screen.sixel_images[2] == null);

    // Add an image back for clearScreen test
    screen.cursor.y = 5;
    screen.cursor.x = 0;
    const raw_dcs4 = try testing.allocator.dupe(u8, "\x1bPq\x1b\\");
    try screen.addSixelImage(raw_dcs4, 100, 40); // ID 3 (slot 3)
    try testing.expect(screen.sixel_images[3] != null);

    screen.clearScreen();
    try testing.expect(screen.sixel_images[3] == null);

    // Add an image back for resetHard test
    screen.cursor.y = 5;
    screen.cursor.x = 0;
    const raw_dcs5 = try testing.allocator.dupe(u8, "\x1bPq\x1b\\");
    try screen.addSixelImage(raw_dcs5, 100, 40); // ID 4 (slot 4)
    try testing.expect(screen.sixel_images[4] != null);

    try screen.resetHard();
    try testing.expect(screen.sixel_images[4] == null);
}

test "shiftSixelAnchors only shifts images on the active screen — bug #219" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;

    // Add a sixel on the main screen (ID 0)
    screen.cursor.y = 5;
    screen.cursor.x = 0;
    const dcs_main = try testing.allocator.dupe(u8, "\x1bPqMAIN\x1b\\");
    try screen.addSixelImage(dcs_main, 10, 20);
    try testing.expect(screen.sixel_images[0] != null);
    try testing.expectEqual(@as(i32, 5), screen.sixel_images[0].?.anchor_row);
    try testing.expect(!screen.sixel_images[0].?.alt_screen);

    // Enter alt screen and add another sixel (ID 1)
    try screen.useAltScreen(true);
    screen.cursor.y = 10;
    screen.cursor.x = 0;
    const dcs_alt = try testing.allocator.dupe(u8, "\x1bPqALT\x1b\\");
    try screen.addSixelImage(dcs_alt, 10, 20);
    try testing.expect(screen.sixel_images[1] != null);
    try testing.expectEqual(@as(i32, 10), screen.sixel_images[1].?.anchor_row);
    try testing.expect(screen.sixel_images[1].?.alt_screen);

    // Scroll the main grid up by 1 — only main-screen image should shift.
    // But we're on the alt screen, so scrollUp affects the alt grid's cursor.
    // Instead, manually simulate: call shiftSixelAnchors with alt_screen=false
    // (main screen scrolling). The alt image should NOT move.
    screen.mode.alt_screen = false; // pretend we switched back
    screen.shiftSixelAnchors(-1, null);

    // Main image shifted from row 5 → 4
    try testing.expectEqual(@as(i32, 4), screen.sixel_images[0].?.anchor_row);
    // Alt image stayed at row 10 (not shifted because alt_screen=true but is_alt=false)
    try testing.expectEqual(@as(i32, 10), screen.sixel_images[1].?.anchor_row);
}

test "anchor shifting is anchor-based for multi-row images — bug #624" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;

    // 3-row image anchored at row 4 (footprint rows 4..6), 1-row at row 5.
    screen.cursor.y = 4;
    screen.cursor.x = 0;
    try screen.addSixelImage(try testing.allocator.dupe(u8, "\x1bPqTALL\x1b\\"), 10, 60);
    screen.cursor.y = 5;
    screen.cursor.x = 0;
    try screen.addSixelImage(try testing.allocator.dupe(u8, "\x1bPqONE\x1b\\"), 10, 20);
    try testing.expectEqual(@as(i32, 4), screen.sixel_images[0].?.anchor_row);
    try testing.expectEqual(@as(i32, 5), screen.sixel_images[1].?.anchor_row);

    // IL at row 5 (+2): the tall image's top marker stays at 4 (unchanged);
    // the row-5 image moves down with its content.
    screen.cursor.y = 5;
    try screen.insertLines(2);
    try testing.expectEqual(@as(i32, 4), screen.sixel_images[0].?.anchor_row);
    try testing.expectEqual(@as(i32, 7), screen.sixel_images[1].?.anchor_row);

    // DL at row 0 on an image anchored at 0 (2 rows): anchor clamps to 0
    // (first surviving marker row), never -1.
    screen.cursor.y = 0;
    screen.cursor.x = 0;
    try screen.addSixelImage(try testing.allocator.dupe(u8, "\x1bPqTOP2\x1b\\"), 10, 40);
    const top_idx: usize = blk: {
        for (screen.sixel_images, 0..) |opt, idx| {
            if (opt) |img| if (img.anchor_row == 0) break :blk idx;
        }
        unreachable;
    };
    try testing.expectEqual(@as(i32, 0), screen.sixel_images[top_idx].?.anchor_row);
    try screen.deleteLines(1);
    try testing.expectEqual(@as(i32, 0), screen.sixel_images[top_idx].?.anchor_row);

    // Region SU: 5-row image anchored at region top 5, scrollUp(2) in
    // [5,15] discards its top 2 lines — anchor clamps to 5, never 3.
    screen.setScrollRegion(5, 15);
    screen.cursor.y = 5;
    screen.cursor.x = 0;
    try screen.addSixelImage(try testing.allocator.dupe(u8, "\x1bPqFIVE\x1b\\"), 10, 100);
    const five_idx: usize = blk: {
        for (screen.sixel_images, 0..) |opt, idx| {
            if (opt) |img| if (img.px_height == 100) break :blk idx;
        }
        unreachable;
    };
    try screen.scrollUp(2);
    try testing.expectEqual(@as(i32, 5), screen.sixel_images[five_idx].?.anchor_row);
}

test "anchor discarded-zone clamps in both directions — bug #627" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;
    screen.setScrollRegion(5, 15);

    // 3-row image anchored at region bottom (15), rows 15..17.
    screen.cursor.y = 15;
    screen.cursor.x = 0;
    try screen.addSixelImage(try testing.allocator.dupe(u8, "\x1bPqEDGE\x1b\\"), 10, 60);
    const edge_idx: usize = blk: {
        for (screen.sixel_images, 0..) |opt, idx| {
            if (opt) |img| if (img.px_height == 60) break :blk idx;
        }
        unreachable;
    };
    try testing.expectEqual(@as(i32, 15), screen.sixel_images[edge_idx].?.anchor_row);

    // IL count 2 at row 5: row 15's markers are destroyed by the rotation,
    // rows 16-17 survive unmoved below the region — anchor clamps to 16.
    screen.cursor.y = 5;
    try screen.insertLines(2);
    try testing.expectEqual(@as(i32, 16), screen.sixel_images[edge_idx].?.anchor_row);

    // DL count 11 (== region length) at row 5 on a fresh 3-row image at 15:
    // whole region blanked, surviving markers are at 16-17 — anchor 16.
    screen.cursor.y = 15;
    screen.cursor.x = 0;
    try screen.addSixelImage(try testing.allocator.dupe(u8, "\x1bPqEDGE\x1b\\"), 10, 60);
    const edge2_idx: usize = blk: {
        for (screen.sixel_images, 0..) |opt, idx| {
            if (opt) |img| if (img.anchor_row == 15) break :blk idx;
        }
        unreachable;
    };
    screen.cursor.y = 5;
    try screen.deleteLines(11);
    try testing.expectEqual(@as(i32, 16), screen.sixel_images[edge2_idx].?.anchor_row);
}

test "scrollUpInRegion and advanceLine shift sixel image anchor_row — bug #434" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;

    // Set scroll region rows 5..15
    screen.setScrollRegion(5, 15);
    screen.cursor.y = 10;
    screen.cursor.x = 0;

    const dcs = try testing.allocator.dupe(u8, "\x1bPqTEST\x1b\\");
    try screen.addSixelImage(dcs, 10, 20);
    try testing.expect(screen.sixel_images[0] != null);
    try testing.expectEqual(@as(i32, 10), screen.sixel_images[0].?.anchor_row);

    // Advance line at bottom of region triggers scrollUpInRegion
    screen.cursor.y = 15;
    try screen.advanceLine();

    // Sixel anchor should have shifted from 10 to 9
    try testing.expectEqual(@as(i32, 9), screen.sixel_images[0].?.anchor_row);
}

test "insertLines and deleteLines shift sixel anchors with their content — bug #588" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;

    // Image above the region and one inside it.
    screen.cursor.y = 2;
    screen.cursor.x = 0;
    try screen.addSixelImage(try testing.allocator.dupe(u8, "\x1bPqTOP\x1b\\"), 10, 20);
    screen.cursor.y = 10;
    screen.cursor.x = 0;
    try screen.addSixelImage(try testing.allocator.dupe(u8, "\x1bPqMID\x1b\\"), 10, 20);
    try testing.expectEqual(@as(i32, 2), screen.sixel_images[0].?.anchor_row);
    try testing.expectEqual(@as(i32, 10), screen.sixel_images[1].?.anchor_row);

    screen.setScrollRegion(5, 15);

    // IL at row 5 pushes the in-region image down by 2; the image above
    // the region must not move.
    screen.cursor.y = 5;
    try screen.insertLines(2);
    try testing.expectEqual(@as(i32, 2), screen.sixel_images[0].?.anchor_row);
    try testing.expectEqual(@as(i32, 12), screen.sixel_images[1].?.anchor_row);

    // DL at row 5 pulls it back up by 1.
    try screen.deleteLines(1);
    try testing.expectEqual(@as(i32, 2), screen.sixel_images[0].?.anchor_row);
    try testing.expectEqual(@as(i32, 11), screen.sixel_images[1].?.anchor_row);
}

test "region scroll does not shift sixel anchors outside scroll region — bug #492" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;

    // Image 0 at row 2 (above region 5..15)
    screen.cursor.y = 2;
    screen.cursor.x = 0;
    const dcs0 = try testing.allocator.dupe(u8, "\x1bPqTOP\x1b\\");
    try screen.addSixelImage(dcs0, 10, 20);

    // Image 1 at row 10 (inside region 5..15)
    screen.cursor.y = 10;
    screen.cursor.x = 0;
    const dcs1 = try testing.allocator.dupe(u8, "\x1bPqMID\x1b\\");
    try screen.addSixelImage(dcs1, 10, 20);

    // Image 2 at row 20 (below region 5..15)
    screen.cursor.y = 20;
    screen.cursor.x = 0;
    const dcs2 = try testing.allocator.dupe(u8, "\x1bPqBOT\x1b\\");
    try screen.addSixelImage(dcs2, 10, 20);

    try testing.expectEqual(@as(i32, 2), screen.sixel_images[0].?.anchor_row);
    try testing.expectEqual(@as(i32, 10), screen.sixel_images[1].?.anchor_row);
    try testing.expectEqual(@as(i32, 20), screen.sixel_images[2].?.anchor_row);

    // Set scroll region rows 5..15
    screen.setScrollRegion(5, 15);

    // Advance line at bottom of region triggers scrollUpInRegion
    screen.cursor.y = 15;
    try screen.advanceLine();

    // Only image 1 (inside region) shifts from 10 to 9; images 0 and 2 must not shift!
    try testing.expectEqual(@as(i32, 2), screen.sixel_images[0].?.anchor_row);
    try testing.expectEqual(@as(i32, 9), screen.sixel_images[1].?.anchor_row);
    try testing.expectEqual(@as(i32, 20), screen.sixel_images[2].?.anchor_row);

    // Scroll up by 2 more lines in region
    try screen.scrollUp(2);
    try testing.expectEqual(@as(i32, 2), screen.sixel_images[0].?.anchor_row);
    try testing.expectEqual(@as(i32, 7), screen.sixel_images[1].?.anchor_row);
    try testing.expectEqual(@as(i32, 20), screen.sixel_images[2].?.anchor_row);

    // Scroll down by 2 lines in region
    try screen.scrollDown(2);
    try testing.expectEqual(@as(i32, 2), screen.sixel_images[0].?.anchor_row);
    try testing.expectEqual(@as(i32, 9), screen.sixel_images[1].?.anchor_row);
    try testing.expectEqual(@as(i32, 20), screen.sixel_images[2].?.anchor_row);
}

test "Screen.resize evicts sixel images beyond new height — bug #435" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;

    // Add a sixel at row 20
    screen.cursor.y = 20;
    screen.cursor.x = 0;
    const dcs = try testing.allocator.dupe(u8, "\x1bPqTEST\x1b\\");
    try screen.addSixelImage(dcs, 10, 20);
    try testing.expect(screen.sixel_images[0] != null);
    try testing.expectEqual(@as(i32, 20), screen.sixel_images[0].?.anchor_row);

    // Resize height from 24 down to 10
    try screen.resize(80, 10);

    // Out-of-bounds sixel image should have been evicted
    try testing.expect(screen.sixel_images[0] == null);
    try testing.expectEqual(@as(usize, 0), screen.sixel_refcounts[0]);
}

test "sixel registry wrapping keeps referenced images — bug #198" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;

    // 1. Add the first image (ID 0) at row 0. It will occupy cells in the grid at row 0.
    screen.cursor.y = 0;
    screen.cursor.x = 0;
    const dcs0 = try testing.allocator.dupe(u8, "\x1bPqX\x1b\\");
    try screen.addSixelImage(dcs0, 10, 20); // occupies slot 0, ID 0
    try testing.expect(screen.sixel_images[0] != null);
    try testing.expectEqual(@as(u32, 0), screen.sixel_images[0].?.id);

    // 2. Add 63 more images. They will occupy slots 1 to 63.
    // For each image, we immediately overwrite/clear its grid cells so that they are NOT referenced.
    var i: u32 = 1;
    while (i < 64) : (i += 1) {
        screen.cursor.y = 2; // draw at row 2 so we don't touch row 0
        screen.cursor.x = 0;
        const dcs = try testing.allocator.dupe(u8, "\x1bPqX\x1b\\");
        try screen.addSixelImage(dcs, 10, 20); // goes to slot i, ID i

        // Clear the cells at row 2 to make the image unreferenced.
        // Must also decrement refcounts to keep the invariant consistent.
        const line = screen.grid.getLineMut(2);
        screen.decrementLineRefs(line.cells.items);
        @memset(line.cells.items, Cell.empty());
    }

    // Double check that image 0 is still referenced and image 1 is NOT referenced.
    try testing.expect(screen.isImageReferenced(0));
    try testing.expect(!screen.isImageReferenced(1));

    // 3. Add the 65th image (ID 64). Its preferred slot is 0 (64 % 64 = 0).
    // But since ID 0 in slot 0 is still referenced, it should avoid slot 0 and use another slot (e.g. slot 1).
    screen.cursor.y = 4;
    screen.cursor.x = 0;
    const dcs64 = try testing.allocator.dupe(u8, "\x1bPqX\x1b\\");
    try screen.addSixelImage(dcs64, 10, 20); // ID 64

    // Verify that ID 0 was NOT evicted and is still in slot 0.
    try testing.expect(screen.sixel_images[0] != null);
    try testing.expectEqual(@as(u32, 0), screen.sixel_images[0].?.id);

    // Verify that the new image (ID 64) is in the registry and NOT in slot 0.
    const slot64 = screen.findSixelImageSlot(64);
    try testing.expect(slot64 != null);
    try testing.expect(slot64.? != 0);
    try testing.expect(screen.sixel_images[slot64.?] != null);
    try testing.expectEqual(@as(u32, 64), screen.sixel_images[slot64.?].?.id);
}

test "last-resort eviction blanks the evicted image's markers — bug #593 follow-up" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;

    // Live image id 0 at row 0 with real marker cells.
    screen.cursor.y = 0;
    screen.cursor.x = 0;
    try screen.addSixelImage(try testing.allocator.dupe(u8, "\x1bPqOLD\x1b\\"), 10, 20);
    try testing.expect(screen.grid.getLine(0).cells.items[0].attr.sixel);

    // Fill every other slot with a referenced dummy (refcount 1, no cells):
    // the next placement has no empty/unreferenced slot and must take the
    // 4b last-resort path, evicting the oldest (id 0) even though referenced.
    var slot: usize = 1;
    while (slot < 64) : (slot += 1) {
        screen.setSixelSlot(slot, .{
            .data = try testing.allocator.dupe(u8, "\x1bPqD\x1b\\"),
            .col = 0,
            .row = 0,
            .px_width = 10,
            .px_height = 20,
            .id = @intCast(slot),
        });
        screen.sixel_refcounts[slot] = 1;
    }

    screen.cursor.y = 4;
    screen.cursor.x = 0;
    try screen.addSixelImage(try testing.allocator.dupe(u8, "\x1bPqNEW\x1b\\"), 10, 20);

    // id 0 evicted from the registry AND its row-0 markers blanked.
    try testing.expect(screen.findSixelImageSlot(0) == null);
    var dangling = false;
    for (screen.grid.lines.items) |line| {
        for (line.cells.items) |cell| {
            if (cell.attr.sixel and (cell.char & 0x1FFFFF) == 0) dangling = true;
        }
    }
    try testing.expect(!dangling);
}

test "resize eviction blanks markers; alt markers blank too — bug #630" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;

    // Desynced-anchor construction (bug #630 review): anchor_row beyond
    // the new height while markers survive in retained rows. A dummy id-0
    // image first makes the real one's id non-zero (id-0 markers are
    // invisible to the scan and made the old half vacuous).
    screen.cursor.y = 0;
    screen.cursor.x = 0;
    try screen.addSixelImage(try testing.allocator.dupe(u8, "\x1bPqDUM\x1b\\"), 10, 20);
    screen.decrementLineRefs(screen.grid.getLine(0).cells.items);
    @memset(screen.grid.getLineMut(0).cells.items, Cell.empty());

    screen.cursor.y = 5;
    screen.cursor.x = 0;
    try screen.addSixelImage(try testing.allocator.dupe(u8, "\x1bPqLOW\x1b\\"), 10, 20);
    const low_slot = screen.findSixelImageSlot(1).?;
    const low_id = screen.sixel_images[low_slot].?.id;
    try testing.expectEqual(@as(u32, 1), low_id);
    try testing.expect(screen.grid.getLine(5).cells.items[0].attr.sixel);
    // Force the desync the shrink eviction must handle.
    screen.sixel_images[low_slot].?.anchor_row = 20;

    try screen.resize(80, 10);
    try testing.expect(screen.findSixelImageSlot(low_id) == null);
    var dangling = false;
    for (screen.grid.lines.items) |line| {
        for (line.cells.items) |cell| {
            if (cell.attr.sixel and (cell.char & 0x1FFFFF) == (low_id & 0x1FFFFF)) dangling = true;
        }
    }
    try testing.expect(!dangling);

    // Main-screen image evicted WHILE the alt screen is active: its
    // markers live in alt_grid (the swapped-out main grid) and must be
    // blanked too (bug #630).
    try screen.resize(80, 24);
    screen.cursor.y = 20;
    screen.cursor.x = 0;
    try screen.addSixelImage(try testing.allocator.dupe(u8, "\x1bPqALT\x1b\\"), 10, 20);
    const main_id = blk: {
        for (screen.sixel_images) |opt| {
            if (opt) |img| if (img.anchor_row == 20) break :blk img.id;
        }
        unreachable;
    };
    try screen.useAltScreen(true);
    try screen.resize(80, 10);
    try testing.expect(screen.findSixelImageSlot(main_id) == null);
    dangling = false;
    if (screen.alt_grid) |*alt| {
        for (alt.lines.items) |line| {
            for (line.cells.items) |cell| {
                if (cell.attr.sixel and (cell.char & 0x1FFFFF) == (main_id & 0x1FFFFF)) dangling = true;
            }
        }
    }
    try testing.expect(!dangling);
    try screen.useAltScreen(false);

    // Alt HISTORY: image scrolled into main history, alt entered (whole
    // Grid swapped, history ring included), desynced shrink eviction must
    // blank the swapped-out history markers too (bug #633).
    try screen.resize(80, 24);
    screen.cursor.y = 0;
    screen.cursor.x = 0;
    try screen.addSixelImage(try testing.allocator.dupe(u8, "\x1bPqHIST\x1b\\"), 10, 20);
    const hist_id = blk: {
        for (screen.sixel_images) |opt| {
            if (opt) |img| if (img.anchor_row == 0) break :blk img.id;
        }
        unreachable;
    };
    var li: usize = 0;
    while (li < 30) : (li += 1) try screen.writeChar('\n');
    try testing.expect(screen.grid.historyLen() > 0);

    try screen.useAltScreen(true);
    const hist_slot = screen.findSixelImageSlot(hist_id).?;
    screen.sixel_images[hist_slot].?.anchor_row = 20; // desync for eviction
    try screen.resize(80, 10);
    try testing.expect(screen.findSixelImageSlot(hist_id) == null);
    dangling = false;
    if (screen.alt_grid) |*alt| {
        var ah: usize = 0;
        const ah_len = alt.historyLen();
        while (ah < ah_len) : (ah += 1) {
            for (alt.getHistoryLine(ah).cells.items) |cell| {
                if (cell.attr.sixel and (cell.char & 0x1FFFFF) == (hist_id & 0x1FFFFF)) dangling = true;
            }
        }
    }
    try testing.expect(!dangling);
    try screen.useAltScreen(false);
}

test "sixel refcount tracks cell writes and erases — bug #225" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;

    // Place a sixel (10px × 20px = 1 row × 1 col = 1 marker cell).
    screen.cursor.y = 5;
    screen.cursor.x = 10;
    const dcs = try testing.allocator.dupe(u8, "\x1bPqX\x1b\\");
    try screen.addSixelImage(dcs, 10, 20);

    // Refcount should be 1 (one marker cell placed).
    try testing.expectEqual(@as(usize, 1), screen.sixel_refcounts[0]);
    try testing.expect(screen.isImageReferenced(0));

    // Overwrite the sixel cell with a regular character.
    screen.cursor.x = 10;
    screen.cursor.y = 5;
    try screen.writeChar('A');

    // Refcount should now be 0; image is no longer referenced.
    try testing.expectEqual(@as(usize, 0), screen.sixel_refcounts[0]);
    try testing.expect(!screen.isImageReferenced(0));

    // Place another sixel at row 3.
    screen.cursor.y = 3;
    screen.cursor.x = 0;
    const dcs2 = try testing.allocator.dupe(u8, "\x1bPqY\x1b\\");
    try screen.addSixelImage(dcs2, 10, 20);
    try testing.expectEqual(@as(usize, 1), screen.sixel_refcounts[1]);

    // eraseDisplay(2) clears everything including the sixel.
    screen.eraseDisplay(2);
    try testing.expectEqual(@as(usize, 0), screen.sixel_refcounts[1]);
}

test "Screen.init binds the grid eviction contexts to the final address — bug #636" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    // The callback context must point at this screen, not at the stack frame
    // Screen.init used to build it by value (bug #636).
    try testing.expect(screen.grid.on_line_evict != null);
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(&screen)), screen.grid.on_line_evict_ctx);

    // Entering and leaving the alt screen swaps Grids by value; both sides must
    // stay wired to this screen afterwards.
    try screen.useAltScreen(true);
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(&screen)), screen.grid.on_line_evict_ctx);
    if (screen.alt_grid) |*g| {
        try testing.expectEqual(@as(?*anyopaque, @ptrCast(&screen)), g.on_line_evict_ctx);
    }
    try screen.useAltScreen(false);
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(&screen)), screen.grid.on_line_evict_ctx);

    // The context must be usable, not merely equal: a real history eviction has
    // to reach THIS screen and drop the evicted marker line's refcount.
    screen.cell_size_known = true;
    screen.cursor.x = 0;
    screen.cursor.y = 0;
    const dcs = try testing.allocator.dupe(u8, "\x1bPqX\x1b\\");
    try screen.addSixelImage(dcs, 10, 20);
    try testing.expectEqual(@as(usize, 1), screen.sixel_refcounts[0]);

    // Push the marker line into scrollback, then evict it via the history
    // limit — Grid.notifyEvict -> screenEvictCallback -> decrementLineRefs.
    try screen.grid.scrollUp();
    try testing.expectEqual(@as(usize, 1), screen.grid.historyLen());
    screen.grid.setHistoryLimit(0);
    try testing.expectEqual(@as(usize, 0), screen.grid.historyLen());
    try testing.expectEqual(@as(usize, 0), screen.sixel_refcounts[0]);
}

test "scrollDown and reverseIndex work with empty history — bug #229" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 10, 3);
    defer screen.deinit();

    screen.grid.setCell(0, 0, Cell.withChar('A'));
    screen.grid.setCell(0, 1, Cell.withChar('B'));

    // Top of screen, empty history
    screen.cursor.x = 0;
    screen.cursor.y = 0;
    try screen.reverseIndex();

    // Line 0 should now be empty (scrolled down), Line 1 should have 'A'
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'A'), screen.grid.getCell(0, 1).char);

    // scrollDown(1) on screen with empty history
    try screen.scrollDown(1);
    // Line 2 should now have 'A'
    try testing.expectEqual(@as(u21, 'A'), screen.grid.getCell(0, 2).char);
}

test "wide character 2-col wrap clears ghost character and combining mark across wrap — bug #235" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 5, 3);
    defer screen.deinit();

    // Position cursor at x = 4 (width 5), write 'X', then write 2-col wide char '日'
    screen.cursor.x = 4;
    screen.cursor.y = 0;
    try screen.writeChar('X');

    // Reset cursor to x = 4
    screen.cursor.x = 4;
    screen.cursor.y = 0;
    try screen.writeChar(0x65E5); // '日' (width 2)

    // Cell at (4, 0) should be cleared (no ghost 'X')
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(4, 0).char);
    // '日' should be at line 1 (0, 1)
    try testing.expectEqual(@as(u21, 0x65E5), screen.grid.getCell(0, 1).char);

    // Now test combining mark attached at x=0 right after line wrap
    var screen2: Screen = undefined;
    try screen2.init(allocator, 3, 3);
    defer screen2.deinit();
    try screen2.writeChar('A');
    try screen2.writeChar('B');
    try screen2.writeChar('C');
    try screen2.writeChar('D'); // fills line 0 (width 3), wraps to line 1 x=1

    try testing.expectEqual(@as(u32, 1), screen2.cursor.x);
    try testing.expectEqual(@as(u32, 1), screen2.cursor.y);

    // Set cursor to x=0 on wrapped line 1
    screen2.cursor.x = 0;

    // Write combining mark (0x0301) at x=0 on line 1 right after line wrap
    try screen2.writeChar(0x0301);

    // Combining mark should attach to 'C' at (2, 0) of preceding wrapped line
    const cell_c = screen2.grid.getCell(2, 0);
    try testing.expectEqual(@as(u21, 'C'), cell_c.char);
    try testing.expect(cell_c.comb1 != 0);
}

test "hasSixelImages returns false when no Sixel images placed — bug #240" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 10, 5);
    defer screen.deinit();

    try testing.expect(!screen.hasSixelImages());

    const dcs = try allocator.dupe(u8, "\x1bPqX\x1b\\");
    try screen.addSixelImage(dcs, 10, 20);

    try testing.expect(screen.hasSixelImages());
}

test "sixel_refcounts resets to 0 on slot eviction — bug #253" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 10, 5);
    defer screen.deinit();

    screen.cell_size_known = true;
    screen.cell_px_width = 10;
    screen.cell_px_height = 20;

    // Fill slot 0
    const dcs1 = try allocator.dupe(u8, "\x1bPqIMG1\x1b\\");
    try screen.placeSixelImage(dcs1, 10, 20);
    try testing.expect(screen.sixel_refcounts[0] > 0);

    // Force slot 0 eviction by placing another image into slot 0
    const dcs2 = try allocator.dupe(u8, "\x1bPqIMG2\x1b\\");
    try screen.placeSixelImage(dcs2, 10, 20);

    // Refcount of slot 0 should reflect only the new image (1 cell * 1 row = 1)
    try testing.expectEqual(@as(usize, 1), screen.sixel_refcounts[0]);
}

test "repeatLastChar clamps count to prevent DoS — bug #260" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 10, 5);
    defer screen.deinit();

    // Write a character to set last_char
    try screen.writeChar('A');
    try testing.expect(screen.last_char != null);

    // Requesting max u32 repeat should not hang — it gets clamped to 4096
    try screen.repeatLastChar(std.math.maxInt(u32));

    // Should have written at most 4096 chars (the clamp), not overflow the grid
    try testing.expect(screen.cursor.x <= screen.grid.width);
    try testing.expect(screen.cursor.y < screen.grid.height);
}

test "repeatLastChar with zero count does nothing" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 10, 5);
    defer screen.deinit();

    try screen.writeChar('A');
    const orig_x = screen.cursor.x;
    const orig_y = screen.cursor.y;

    try screen.repeatLastChar(0);

    try testing.expectEqual(orig_x, screen.cursor.x);
    try testing.expectEqual(orig_y, screen.cursor.y);
}

test "useAltScreen releases alt-grid sixel refcounts — bug #291" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 5, 5);
    defer screen.deinit();
    screen.cell_size_known = true;
    screen.cell_px_width = 10;
    screen.cell_px_height = 20;

    // Enter alternate screen; subsequent writes go to the alt grid.
    try screen.useAltScreen(true);

    // Place a sixel on the alt screen: 1 marker cell, refcount 1.
    screen.cursor.y = 0;
    screen.cursor.x = 0;
    const dcs = try allocator.dupe(u8, "\x1bPqALT\x1b\\");
    try screen.addSixelImage(dcs, 10, 20);
    try testing.expect(screen.sixel_refcounts[0] > 0);

    // Exit alternate screen: the alt grid (holding the marker) is deinit'd.
    // Its refcount must be released so the image becomes evictable.
    try screen.useAltScreen(false);

    try testing.expectEqual(@as(usize, 0), screen.sixel_refcounts[0]);
    try testing.expect(!screen.isImageReferenced(0));
}

test "useAltScreen frees the alt screen's sixel images — bug #298 ghosts" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 5, 5);
    defer screen.deinit();
    screen.cell_size_known = true;
    screen.cell_px_width = 10;
    screen.cell_px_height = 20;

    try screen.useAltScreen(true);
    screen.cursor.y = 0;
    screen.cursor.x = 0;
    const dcs = try allocator.dupe(u8, "\x1bPqALT\x1b\\");
    try screen.addSixelImage(dcs, 10, 20);
    try testing.expect(screen.sixel_images[0] != null);

    // Exiting the alt screen must free the alt image so it can't be re-emitted
    // as a ghost on the main screen.
    try screen.useAltScreen(false);
    try testing.expect(screen.sixel_images[0] == null);
}

test "insertChars releases refcounts of markers shifted off the right edge — bug #292" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 5, 5);
    defer screen.deinit();

    // Seed an image in slot 0 with marker cells at (2,0) and (4,0).
    screen.setSixelSlot(0, .{
        .data = try allocator.dupe(u8, "\x1bPqX\x1b\\"),
        .col = 0,
        .row = 0,
        .px_width = 5,
        .px_height = 20,
        .id = 1,
    });
    screen.sixel_refcounts[0] = 2;
    var m1 = Cell.empty();
    m1.attr.sixel = true;
    m1.char = 1;
    screen.grid.getLineMut(0).cells.items[2] = m1;
    var m2 = Cell.empty();
    m2.attr.sixel = true;
    m2.char = 1;
    screen.grid.getLineMut(0).cells.items[4] = m2;

    // Insert 2 chars at x=0: cells shift right by 2, the marker at col 4 is
    // pushed off the right edge (destroyed). Col 2's marker survives at col 4.
    screen.cursor.x = 0;
    screen.cursor.y = 0;
    screen.insertChars(2);

    try testing.expectEqual(@as(usize, 1), screen.sixel_refcounts[0]);
    try testing.expect(screen.grid.getCell(4, 0).attr.sixel);
}

test "insert mode re-increments refcounts of markers it shifts — bug #513" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 5, 5);
    defer screen.deinit();

    // Seed an image in slot 0 with marker cells at (0,0) and (2,0).
    screen.setSixelSlot(0, .{
        .data = try allocator.dupe(u8, "\x1bPqX\x1b\\"),
        .col = 0,
        .row = 0,
        .px_width = 5,
        .px_height = 20,
        .id = 1,
    });
    screen.sixel_refcounts[0] = 2;
    var m1 = Cell.empty();
    m1.attr.sixel = true;
    m1.char = 1;
    screen.grid.getLineMut(0).cells.items[0] = m1;
    var m2 = Cell.empty();
    m2.attr.sixel = true;
    m2.char = 1;
    screen.grid.getLineMut(0).cells.items[2] = m2;

    // Insert mode: writing at x=0 shifts the tail right by one. The marker at
    // col 2 relocates to col 3, the marker at col 0 relocates to col 1, and the
    // new character overwrites col 0. Two markers remain on the grid, so the
    // refcount must be unchanged. Before the fix the two relocated markers were
    // decremented but never re-incremented, driving the count to 0.
    screen.mode.insert = true;
    screen.cursor.x = 0;
    screen.cursor.y = 0;
    try screen.writeChar('X');

    try testing.expectEqual(@as(usize, 2), screen.sixel_refcounts[0]);
    try testing.expect(screen.grid.getCell(1, 0).attr.sixel);
    try testing.expect(screen.grid.getCell(3, 0).attr.sixel);
}

test "deleteChars releases refcounts of markers shifted off the left edge — bug #292" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 5, 5);
    defer screen.deinit();

    // Seed an image in slot 0 with marker cells at (0,0) and (3,0).
    screen.setSixelSlot(0, .{
        .data = try allocator.dupe(u8, "\x1bPqX\x1b\\"),
        .col = 0,
        .row = 0,
        .px_width = 5,
        .px_height = 20,
        .id = 1,
    });
    screen.sixel_refcounts[0] = 2;
    var m1 = Cell.empty();
    m1.attr.sixel = true;
    m1.char = 1;
    screen.grid.getLineMut(0).cells.items[0] = m1;
    var m2 = Cell.empty();
    m2.attr.sixel = true;
    m2.char = 1;
    screen.grid.getLineMut(0).cells.items[3] = m2;

    // Delete 2 chars at x=0: cells shift left by 2, the marker at col 0 is
    // shifted off the left edge (destroyed). Col 3's marker survives at col 1.
    screen.cursor.x = 0;
    screen.cursor.y = 0;
    screen.deleteChars(2);

    try testing.expectEqual(@as(usize, 1), screen.sixel_refcounts[0]);
    try testing.expect(screen.grid.getCell(1, 0).attr.sixel);
}

test "insertLines decrements discarded bottom line refcount exactly once — bug #278" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 5, 5);
    defer screen.deinit();

    // Seed a sixel image in slot 0 with marker cells at (0,3) and (0,4).
    screen.setSixelSlot(0, .{
        .data = try allocator.dupe(u8, "\x1bPqX\x1b\\"),
        .col = 0,
        .row = 3,
        .px_width = 5,
        .px_height = 40,
        .id = 1,
    });
    screen.sixel_refcounts[0] = 2;
    var m1 = Cell.empty();
    m1.attr.sixel = true;
    m1.char = 1;
    screen.grid.getLineMut(3).cells.items[0] = m1;
    var m2 = Cell.empty();
    m2.attr.sixel = true;
    m2.char = 1;
    screen.grid.getLineMut(4).cells.items[0] = m2;

    // Insert 1 line at row 0: old bottom line (row 4) is discarded, so its
    // single marker is released once. Row 3's marker shifts down and survives.
    screen.cursor.x = 0;
    screen.cursor.y = 0;
    try screen.insertLines(1);

    try testing.expectEqual(@as(usize, 1), screen.sixel_refcounts[0]);
}

test "deleteLines does not decrement preserved bottom line refcount — bug #279" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 5, 5);
    defer screen.deinit();

    // Seed a sixel image in slot 0 with a single marker cell at (0,4).
    screen.setSixelSlot(0, .{
        .data = try allocator.dupe(u8, "\x1bPqX\x1b\\"),
        .col = 0,
        .row = 4,
        .px_width = 5,
        .px_height = 20,
        .id = 1,
    });
    screen.sixel_refcounts[0] = 1;
    var m = Cell.empty();
    m.attr.sixel = true;
    m.char = 1;
    screen.grid.getLineMut(4).cells.items[0] = m;

    // Delete 1 line at row 0: rows shift up, so the bottom marker (0,4) moves
    // to (0,3) and stays visible — its refcount must NOT change.
    screen.cursor.x = 0;
    screen.cursor.y = 0;
    try screen.deleteLines(1);

    try testing.expectEqual(@as(usize, 1), screen.sixel_refcounts[0]);
    try testing.expect(screen.grid.getCell(0, 3).attr.sixel);
}

fn expectSixelCountConsistent(screen: *const Screen) !void {
    var actual: u8 = 0;
    for (&screen.sixel_images) |*opt_img| {
        if (opt_img.* != null) actual += 1;
    }
    try testing.expectEqual(actual, screen.active_sixel_count);
}

test "active_sixel_count stays consistent across all lifecycle and OOM transitions" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 20, 10);
    defer screen.deinit();
    screen.cell_size_known = true;
    try expectSixelCountConsistent(&screen);

    // 1. placeSixelImage + oversized drop
    screen.cursor = .{ .x = 0, .y = 0 };
    try screen.placeSixelImage(try allocator.dupe(u8, "\x1bPqA\x1b\\"), 10, 20);
    try testing.expectEqual(@as(u8, 1), screen.active_sixel_count);
    try expectSixelCountConsistent(&screen);

    // Oversized placement must drop cleanly without leaking active_sixel_count.
    try screen.placeSixelImage(try allocator.dupe(u8, "\x1bPqBIG\x1b\\"), 10, 400);
    try testing.expectEqual(@as(u8, 1), screen.active_sixel_count);
    try expectSixelCountConsistent(&screen);

    // 2. eraseDisplay modes 0, 1, 3, 2
    screen.cursor = .{ .x = 0, .y = 5 };
    try screen.placeSixelImage(try allocator.dupe(u8, "\x1bPqB\x1b\\"), 10, 20);
    try testing.expectEqual(@as(u8, 2), screen.active_sixel_count);
    try expectSixelCountConsistent(&screen);

    screen.cursor = .{ .x = 0, .y = 5 };
    screen.eraseDisplay(0); // removes second image at row 5
    try expectSixelCountConsistent(&screen);
    try testing.expectEqual(@as(u8, 1), screen.active_sixel_count);

    screen.cursor = .{ .x = 0, .y = 0 };
    screen.eraseDisplay(1); // removes first image at row 0
    try expectSixelCountConsistent(&screen);
    try testing.expectEqual(@as(u8, 0), screen.active_sixel_count);

    // Scroll image into scrollback, then eraseDisplay(3)
    screen.cursor = .{ .x = 0, .y = 0 };
    try screen.placeSixelImage(try allocator.dupe(u8, "\x1bPqS\x1b\\"), 10, 20);
    try screen.scrollUp(2);
    screen.eraseDisplay(3);
    try expectSixelCountConsistent(&screen);
    try testing.expectEqual(@as(u8, 0), screen.active_sixel_count);

    // eraseDisplay(2)
    screen.cursor = .{ .x = 0, .y = 2 };
    try screen.placeSixelImage(try allocator.dupe(u8, "\x1bPqC\x1b\\"), 10, 20);
    screen.eraseDisplay(2);
    try expectSixelCountConsistent(&screen);
    try testing.expectEqual(@as(u8, 0), screen.active_sixel_count);

    // 3. resize evicting out-of-bounds sixel
    screen.cursor = .{ .x = 0, .y = 8 };
    try screen.placeSixelImage(try allocator.dupe(u8, "\x1bPqR\x1b\\"), 10, 20);
    try testing.expectEqual(@as(u8, 1), screen.active_sixel_count);
    try screen.resize(20, 4);
    try expectSixelCountConsistent(&screen);

    // 4. useAltScreen(true) + sixel + useAltScreen(false)
    try screen.useAltScreen(true);
    screen.cursor = .{ .x = 0, .y = 0 };
    try screen.placeSixelImage(try allocator.dupe(u8, "\x1bPqALT\x1b\\"), 10, 20);
    try expectSixelCountConsistent(&screen);
    try screen.useAltScreen(false);
    try expectSixelCountConsistent(&screen);

    // 5. clearScreen & resetHard
    screen.cursor = .{ .x = 0, .y = 0 };
    try screen.placeSixelImage(try allocator.dupe(u8, "\x1bPqCL\x1b\\"), 10, 20);
    screen.clearScreen();
    try expectSixelCountConsistent(&screen);
    try testing.expectEqual(@as(u8, 0), screen.active_sixel_count);

    screen.cursor = .{ .x = 0, .y = 0 };
    try screen.placeSixelImage(try allocator.dupe(u8, "\x1bPqRH\x1b\\"), 10, 20);
    try screen.resetHard();
    try expectSixelCountConsistent(&screen);
    try testing.expectEqual(@as(u8, 0), screen.active_sixel_count);

    // 6. placeSixelImage OOM errdefer rollback (bug #501)
    var failing = testing.FailingAllocator.init(allocator, .{ .fail_index = std.math.maxInt(usize) });
    var oom_screen: Screen = undefined;
    try oom_screen.init(failing.allocator(), 10, 2);
    defer oom_screen.deinit();
    oom_screen.cell_size_known = true;
    oom_screen.cursor = .{ .x = 0, .y = 1 };
    const dcs = try failing.allocator().dupe(u8, "\x1bPqOOM\x1b\\");
    failing.fail_index = failing.alloc_index;
    const res = oom_screen.placeSixelImage(dcs, 10, 40);
    try testing.expectError(error.OutOfMemory, res);
    try expectSixelCountConsistent(&oom_screen);
    try testing.expectEqual(@as(u8, 0), oom_screen.active_sixel_count);
}

test "findSixelImageSlot falls back across slot collisions and eraseLine updates refcounts" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 10, 4);
    defer screen.deinit();

    // Place id=1 in slot 5 (not preferred slot 1 % 64 == 1) and id=65 in slot 1 (occupying preferred slot 1).
    screen.setSixelSlot(1, .{
        .data = try allocator.dupe(u8, "\x1bPqA\x1b\\"),
        .col = 0,
        .row = 0,
        .px_width = 20,
        .px_height = 20,
        .id = 65,
    });
    screen.sixel_refcounts[1] = 2;
    screen.setSixelSlot(5, .{
        .data = try allocator.dupe(u8, "\x1bPqB\x1b\\"),
        .col = 4,
        .row = 0,
        .px_width = 30,
        .px_height = 20,
        .id = 1,
    });
    screen.sixel_refcounts[5] = 3;

    try testing.expectEqual(@as(?usize, 1), screen.findSixelImageSlot(65));
    try testing.expectEqual(@as(?usize, 5), screen.findSixelImageSlot(1));
    try testing.expectEqual(@as(?usize, null), screen.findSixelImageSlot(99));

    // Seed markers on row 0: cols 0,1 -> id=65; cols 4,5,6 -> id=1
    for ([_]usize{ 0, 1 }) |c| {
        var cell = Cell.empty();
        cell.attr.sixel = true;
        cell.char = 65;
        screen.grid.getLineMut(0).cells.items[c] = cell;
    }
    for ([_]usize{ 4, 5, 6 }) |c| {
        var cell = Cell.empty();
        cell.attr.sixel = true;
        cell.char = 1;
        screen.grid.getLineMut(0).cells.items[c] = cell;
    }

    // eraseLine(0) from x=5 clears cols 5..10 (2 markers of id=1)
    screen.cursor = .{ .x = 5, .y = 0 };
    screen.eraseLine(0);
    try testing.expectEqual(@as(usize, 1), screen.sixel_refcounts[5]);
    try testing.expectEqual(@as(usize, 2), screen.sixel_refcounts[1]);

    // eraseLine(1) up to x=0 clears col 0 (1 marker of id=65)
    screen.cursor = .{ .x = 0, .y = 0 };
    screen.eraseLine(1);
    try testing.expectEqual(@as(usize, 1), screen.sixel_refcounts[1]);
    try testing.expectEqual(@as(usize, 1), screen.sixel_refcounts[5]);
}

test "O(H) region rotation handles non-zero start_index, dirty flags, and sixel refcounts" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 6, 8);
    defer screen.deinit();

    // Scroll full screen 3 times so grid.start_index != 0 before region ops.
    try screen.scrollUp(3);
    try testing.expect(screen.grid.start_index != 0);

    // Label rows 0..7 with '0'..'7' and clear dirty flags.
    for (0..8) |r| {
        const line = screen.grid.getLineMut(@intCast(r));
        line.cells.items[0] = Cell.withChar(@intCast('0' + r));
        line.dirty = false;
    }

    // Seed a sixel with markers on rows 2 and 5 (inside scroll region [1..6]).
    screen.setSixelSlot(0, .{
        .data = try allocator.dupe(u8, "\x1bPqR\x1b\\"),
        .col = 1,
        .row = 2,
        .px_width = 10,
        .px_height = 80,
        .id = 0,
    });
    screen.sixel_refcounts[0] = 2;
    var marker = Cell.empty();
    marker.attr.sixel = true;
    marker.char = 0;
    screen.grid.getLineMut(2).cells.items[1] = marker;
    screen.grid.getLineMut(5).cells.items[1] = marker;

    screen.setScrollRegion(1, 6);
    screen.cursorPosition(0, 1);

    // insertLines(2): rows 5,6 discarded (row 5 had 1 marker -> refcount 2 -> 1);
    // rows 1,2,3,4 shift down to 3,4,5,6; rows 1,2 become blank.
    try screen.insertLines(2);
    try testing.expectEqual(@as(usize, 1), screen.sixel_refcounts[0]);
    try testing.expectEqual(@as(u21, '0'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 1).char);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 2).char);
    try testing.expectEqual(@as(u21, '1'), screen.grid.getCell(0, 3).char);
    try testing.expectEqual(@as(u21, '2'), screen.grid.getCell(0, 4).char);
    try testing.expectEqual(@as(u21, '3'), screen.grid.getCell(0, 5).char);
    try testing.expectEqual(@as(u21, '4'), screen.grid.getCell(0, 6).char);
    try testing.expectEqual(@as(u21, '7'), screen.grid.getCell(0, 7).char);
    for (1..7) |r| try testing.expect(screen.grid.getLine(@intCast(r)).dirty);
    try testing.expect(!screen.grid.getLine(0).dirty);
    try testing.expect(!screen.grid.getLine(7).dirty);

    // deleteLines(2): rows 1,2 discarded (blank); rows 3,4,5,6 shift back up to 1,2,3,4.
    try screen.deleteLines(2);
    try testing.expectEqual(@as(usize, 1), screen.sixel_refcounts[0]);
    try testing.expectEqual(@as(u21, '1'), screen.grid.getCell(0, 1).char);
    try testing.expectEqual(@as(u21, '2'), screen.grid.getCell(0, 2).char);
    try testing.expect(screen.grid.getCell(1, 2).attr.sixel);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 5).char);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 6).char);

    // Region scrollUp(2): rows 1,2 discarded (row 2 had remaining marker -> refcount 0).
    try screen.scrollUp(2);
    try testing.expectEqual(@as(usize, 0), screen.sixel_refcounts[0]);
    try testing.expectEqual(@as(u21, '3'), screen.grid.getCell(0, 1).char);
    try testing.expectEqual(@as(u21, '4'), screen.grid.getCell(0, 2).char);

    // Region scrollDown(2): rows 1,2 ('3','4') shift down to 3,4; rows 1,2 blank.
    try screen.scrollDown(2);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 1).char);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, 2).char);
    try testing.expectEqual(@as(u21, '3'), screen.grid.getCell(0, 3).char);
    try testing.expectEqual(@as(u21, '4'), screen.grid.getCell(0, 4).char);

    // Full-region count (count == region.len) clears the entire region without
    // passing amount == len to std.mem.rotate.
    try screen.deleteLines(100);
    for (1..7) |r| try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, @intCast(r)).char);
    try testing.expectEqual(@as(u21, '0'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, '7'), screen.grid.getCell(0, 7).char);
    screen.grid.getLineMut(3).cells.items[0] = Cell.withChar('X');
    try screen.insertLines(100);
    for (1..7) |r| try testing.expectEqual(@as(u21, 0), screen.grid.getCell(0, @intCast(r)).char);
}

test "eraseLine mode 0 when cursor.x equals grid.width" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 3);
    defer screen.deinit();

    try screen.writeStr("123456789A");
    try testing.expectEqual(@as(u32, 10), screen.cursor.x);

    screen.eraseLine(0);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(9, 0).char);
}

test "cursorBack steps back across soft-wrapped line boundaries" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 5, 5);
    defer screen.deinit();

    try screen.writeStr("1234567890"); // wraps: line 0 = 12345 (wrapped), line 1 = 67890 (cursor at (5,1))
    try testing.expect(screen.grid.getLine(0).wrapped);
    screen.cursor.x = 0;
    screen.cursor.y = 1;

    screen.cursorBack(1);
    try testing.expectEqual(@as(u32, 4), screen.cursor.x);
    try testing.expectEqual(@as(u32, 0), screen.cursor.y);
}

test "eraseDisplay resets wrapped flag on erased lines" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 5, 5);
    defer screen.deinit();

    try screen.writeStr("1234567890");
    try testing.expect(screen.grid.getLine(0).wrapped);

    screen.cursorPosition(0, 0);
    screen.eraseDisplay(0);

    try testing.expect(!screen.grid.getLine(0).wrapped);
    try testing.expect(!screen.grid.getLine(1).wrapped);
}

test "full-line ECH clears wrapped flag, partial ECH keeps it — bug #369" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 5, 5);
    defer screen.deinit();

    try screen.writeStr("1234567890"); // line 0 carries the wrapped flag
    try testing.expect(screen.grid.getLine(0).wrapped);

    // Partial ECH on the wrapped line: it remains a continuation.
    screen.cursor.x = 1;
    screen.cursor.y = 0;
    screen.eraseChars(2);
    try testing.expect(screen.grid.getLine(0).wrapped);

    // Full-line ECH over the same line: no longer a continuation.
    screen.cursor.x = 0;
    screen.eraseChars(screen.grid.width);
    try testing.expect(!screen.grid.getLine(0).wrapped);
}

test "eraseChars saturating parameter does not overflow — bug #485" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();

    try screen.writeStr("hello");
    screen.cursor.x = 2;
    screen.cursor.y = 0;
    screen.eraseChars(std.math.maxInt(u32));
    try testing.expectEqual(@as(u32, 2), screen.cursor.x);
    try testing.expectEqual(@as(u21, 'h'), screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'e'), screen.grid.getCell(1, 0).char);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(2, 0).char);
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(3, 0).char);
}

test "cursorDown and cursorUp clamp cursor.x when cursor.x equals grid.width" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 5, 5);
    defer screen.deinit();

    try screen.writeStr("12345"); // cursor.x = 5
    try testing.expectEqual(@as(u32, 5), screen.cursor.x);

    screen.cursorDown(1);
    try testing.expectEqual(@as(u32, 4), screen.cursor.x);
    try testing.expectEqual(@as(u32, 1), screen.cursor.y);

    screen.cursorUp(1);
    try testing.expectEqual(@as(u32, 4), screen.cursor.x);
    try testing.expectEqual(@as(u32, 0), screen.cursor.y);
}

test "CR and LF on full line set wrapped flag for seamless backward navigation" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 5, 5);
    defer screen.deinit();

    try screen.writeStr("12345"); // Fills line 0 (cursor.x = 5)
    try screen.writeStr("\r\n"); // Line editor moves to line 1 via CR/LF

    // Line 0 must be marked wrapped because 5 chars filled a 5-wide screen
    try testing.expect(screen.grid.getLine(0).wrapped);

    try screen.writeStr("67");
    screen.cursor.x = 0;
    screen.cursor.y = 1;

    // Moving back from (0, 1) steps back to (4, 0) on line 0
    screen.cursorBack(1);
    try testing.expectEqual(@as(u32, 4), screen.cursor.x);
    try testing.expectEqual(@as(u32, 0), screen.cursor.y);
}

test "cursorForward steps forward across soft-wrapped line boundaries" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 5, 5);
    defer screen.deinit();

    try screen.writeStr("1234567890"); // wraps: line 0 = 12345 (wrapped), line 1 = 67890
    try testing.expect(screen.grid.getLine(0).wrapped);

    screen.cursor.x = 4;
    screen.cursor.y = 0;

    screen.cursorForward(1);
    try testing.expectEqual(@as(u32, 0), screen.cursor.x);
    try testing.expectEqual(@as(u32, 1), screen.cursor.y);
}

test "region scroll shifts sixel anchors by full amount — bug #387" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();
    screen.cell_size_known = true;

    screen.cursor.y = 5;
    screen.cursor.x = 0;
    const dcs = try testing.allocator.dupe(u8, "\x1bPqIMG\x1b\\");
    try screen.addSixelImage(dcs, 10, 20);
    const start_row = screen.sixel_images[0].?.anchor_row;

    // Region rows 1..10; scroll the region up 4 lines at once.
    screen.setScrollRegion(1, 10);
    try screen.scrollUp(4);

    // With the bug the anchor moved by only 1 row for a 4-line scroll.
    try testing.expectEqual(start_row - 4, screen.sixel_images[0].?.anchor_row);

    // Region SD must shift anchors down too (previously missing entirely).
    try screen.scrollDown(2);
    try testing.expectEqual(start_row - 4 + 2, screen.sixel_images[0].?.anchor_row);
}

test "forceReflow and resize preserve and clamp alt_cursor — bug #420" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    try screen.useAltScreen(true);
    screen.alt_cursor = .{ .x = 50, .y = 20 };
    screen.cursor = .{ .x = 10, .y = 5 };

    // Resize screen smaller than alt_cursor position
    try screen.resize(40, 15);
    try testing.expectEqual(@as(u32, 39), screen.alt_cursor.x);
    try testing.expectEqual(@as(u32, 14), screen.alt_cursor.y);
    try testing.expectEqual(@as(u32, 10), screen.cursor.x);
    try testing.expectEqual(@as(u32, 5), screen.cursor.y);

    // forceReflow maintains alt_cursor clamping
    try screen.forceReflow();
    try testing.expect(screen.alt_cursor.x < 40);
    try testing.expect(screen.alt_cursor.y < 15);
}

test "eraseDisplay(3) clears scrollback history — bug #426" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    // Scroll up to create history
    try screen.scrollUp(5);
    try testing.expect(screen.grid.historyLen() > 0);

    // CSI 3J clears history
    screen.eraseDisplay(3);
    try testing.expectEqual(@as(usize, 0), screen.grid.historyLen());
}

test "resetHard cleans up alt_grid and copy_mode — bug #426" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 24);
    defer screen.deinit();

    try screen.useAltScreen(true);
    screen.copy_mode = @import("mode_copy.zig").CopyMode.init(.vi);
    try testing.expect(screen.alt_grid != null);
    try testing.expect(screen.copy_mode != null);

    try screen.resetHard();
    try testing.expect(screen.alt_grid == null);
    try testing.expect(screen.copy_mode == null);
}

test "variation-selector-always-wide option controls VS16 emoji width promotion" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();

    // 1. When option is disabled (default):
    char_width.setVariationSelectorAlwaysWide(false);
    defer char_width.setVariationSelectorAlwaysWide(false);

    // Write single-width base character U+1F576 (🕶) followed by U+FE0F
    try screen.writeChar(0x1F576);
    try screen.writeChar(0xFE0F);

    // Base char stays width 1, cursor at 1, no padding
    try testing.expectEqual(@as(u32, 1), screen.cursor.x);
    const cell0 = screen.grid.getCell(0, 0);
    try testing.expectEqual(@as(u21, 0x1F576), cell0.char);
    try testing.expect(!cell0.is_padding);
    try testing.expect(cell0.comb1 != 0);
    const cell1 = screen.grid.getCell(1, 0);
    try testing.expect(!cell1.is_padding);

    // 2. When option is enabled:
    char_width.setVariationSelectorAlwaysWide(true);
    screen.cursor.x = 0;
    screen.cursor.y = 1;

    try screen.writeChar(0x1F576);
    try screen.writeChar(0xFE0F);

    // Base char promoted to width 2, cursor at 2, padding inserted at 1
    try testing.expectEqual(@as(u32, 2), screen.cursor.x);
    const row1_c0 = screen.grid.getCell(0, 1);
    try testing.expectEqual(@as(u21, 0x1F576), row1_c0.char);
    try testing.expect(!row1_c0.is_padding);
    try testing.expect(row1_c0.comb1 != 0);

    const row1_c1 = screen.grid.getCell(1, 1);
    try testing.expect(row1_c1.is_padding);

    // Write subsequent character 'A', lands at column 2
    try screen.writeChar('A');
    try testing.expectEqual(@as(u32, 3), screen.cursor.x);
    const row1_c2 = screen.grid.getCell(2, 1);
    try testing.expectEqual(@as(u21, 'A'), row1_c2.char);
}

test "variation-selector-always-wide wraps cleanly when emoji at end of line" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 5, 5);
    defer screen.deinit();

    char_width.setVariationSelectorAlwaysWide(true);
    defer char_width.setVariationSelectorAlwaysWide(false);

    // Fill line up to column 4 (last column)
    try screen.writeStr("abcd");
    try testing.expectEqual(@as(u32, 4), screen.cursor.x);

    // Write single-width base char at column 4
    try screen.writeChar(0x1F576);
    // Cursor is now at 5 (end of line)
    try testing.expectEqual(@as(u32, 5), screen.cursor.x);

    // Now write VS16: 2-cell wide char cannot fit at col 4, wraps to row 1
    try screen.writeChar(0xFE0F);

    // Row 0 col 4 was cleared
    try testing.expectEqual(@as(u21, 0), screen.grid.getCell(4, 0).char);
    try testing.expect(screen.grid.getLine(0).wrapped);

    // Row 1 col 0 has 🕶, col 1 has padding, cursor at 2
    try testing.expectEqual(@as(u32, 1), screen.cursor.y);
    try testing.expectEqual(@as(u32, 2), screen.cursor.x);
    try testing.expectEqual(@as(u21, 0x1F576), screen.grid.getCell(0, 1).char);
    try testing.expect(screen.grid.getCell(1, 1).is_padding);
}

test "variation-selector-always-wide preserves sixel refcount on promotion wrap — bug #491" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 5, 5);
    defer screen.deinit();

    char_width.setVariationSelectorAlwaysWide(true);
    defer char_width.setVariationSelectorAlwaysWide(false);

    screen.cell_size_known = true;
    screen.cell_px_width = 10;
    screen.cell_px_height = 20;
    screen.next_sixel_id = 1;

    // Fill line up to column 4 (last column)
    try screen.writeStr("abcd");
    try testing.expectEqual(@as(u32, 4), screen.cursor.x);

    // Place a 1-cell sixel image at column 4
    const dcs1 = try testing.allocator.dupe(u8, "\x1bPqIMG1\x1b\\");
    try screen.placeSixelImage(dcs1, 10, 20);
    // placeSixelImage leaves cursor at x=0, y=1. Reset cursor to after the placed marker at (5, 0)
    screen.cursor.x = 5;
    screen.cursor.y = 0;
    try testing.expectEqual(@as(usize, 1), screen.sixel_refcounts[1]);

    // Now write VS16: 2-cell wide char cannot fit at col 4, wraps to row 1
    try screen.writeChar(0xFE0F);

    // Bug #547: VS16 no longer attaches to a sixel marker, so no promotion.
    try testing.expect(screen.grid.getCell(4, 0).attr.sixel);
    try testing.expect(!screen.grid.getCell(0, 1).attr.sixel);

    // Refcount unchanged.
    try testing.expectEqual(@as(usize, 1), screen.sixel_refcounts[1]);
}

test "variation-selector-always-wide preserves sixel refcount on auto-wrapped newline — bug #491" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 5, 5);
    defer screen.deinit();

    char_width.setVariationSelectorAlwaysWide(true);
    defer char_width.setVariationSelectorAlwaysWide(false);

    screen.cell_size_known = true;
    screen.cell_px_width = 10;
    screen.cell_px_height = 20;
    screen.next_sixel_id = 1;

    // Fill line up to column 4
    try screen.writeStr("abcd");
    // Place a 1-cell sixel image at col 4
    const dcs1 = try testing.allocator.dupe(u8, "\x1bPqIMG1\x1b\\");
    try screen.placeSixelImage(dcs1, 10, 20);
    // Mark line 0 wrapped and put cursor at (0, 1)
    screen.grid.getLineMut(0).wrapped = true;
    screen.cursor.x = 0;
    screen.cursor.y = 1;
    try testing.expectEqual(@as(usize, 1), screen.sixel_refcounts[1]);

    // Write VS16: attaches to (4, 0), then promotes and moves to (0, 1)
    try screen.writeChar(0xFE0F);

    // Bug #547: VS16 no longer attaches to a sixel marker, so no promotion.
    try testing.expect(screen.grid.getCell(4, 0).attr.sixel);
    try testing.expect(!screen.grid.getCell(0, 1).attr.sixel);

    // Refcount unchanged.
    try testing.expectEqual(@as(usize, 1), screen.sixel_refcounts[1]);
}

test "variation-selector-always-wide does not promote when VS16 cannot be stored (bug #445)" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 5);
    defer screen.deinit();

    char_width.setVariationSelectorAlwaysWide(true);
    defer char_width.setVariationSelectorAlwaysWide(false);

    // Fill both combining slots of the base cell.
    try screen.writeChar('e');
    try screen.writeChar(0x0301);
    try screen.writeChar(0x0327);
    try testing.expect(screen.grid.getCell(0, 0).comb1 != 0);
    try testing.expect(screen.grid.getCell(0, 0).comb2 != 0);

    // VS16 cannot be stored, so no promotion may happen.
    try screen.writeChar(0xFE0F);

    try testing.expectEqual(@as(u32, 1), screen.cursor.x);
    const cell0 = screen.grid.getCell(0, 0);
    try testing.expect(cell0.comb1 != char_width.combiningIndex(0xFE0F));
    try testing.expect(cell0.comb2 != char_width.combiningIndex(0xFE0F));
    try testing.expect(!screen.grid.getCell(1, 0).is_padding);
}

test "DECSTBM full-screen scroll region does not drop lines into scrollback — bug #451" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 80, 5);
    defer screen.deinit();

    // Full screen scroll region (0..4 on height 5) must resolve to null
    screen.setScrollRegion(0, 4);
    try testing.expect(screen.scroll_region == null);

    // Explicit sub-region should be preserved
    screen.setScrollRegion(1, 3);
    try testing.expect(screen.scroll_region != null);

    // Reset back to full screen should clear to null
    screen.setScrollRegion(0, 4);
    try testing.expect(screen.scroll_region == null);

    // Advancing lines past bottom of screen must push lines into history
    for (0..10) |i| {
        screen.grid.writeChar(0, screen.cursor.y, @intCast('0' + i));
        try screen.advanceLine();
    }
    try testing.expect(screen.grid.historyLen() > 0);
}

test "eraseDisplay 0 clears surviving marker cells of straddling sixel image — bug #493" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 10);
    defer screen.deinit();
    screen.cell_size_known = true;
    screen.cell_px_width = 10;
    screen.cell_px_height = 20;

    // Image placed at row 2 with height 80px (4 rows: 2, 3, 4, 5)
    screen.cursor.y = 2;
    screen.cursor.x = 0;
    const dcs = try testing.allocator.dupe(u8, "\x1bPqTEST\x1b\\");
    try screen.placeSixelImage(dcs, 10, 80);

    // Verify initial markers placed on rows 2, 3, 4, 5
    try testing.expect(screen.grid.getCell(0, 2).attr.sixel);
    try testing.expect(screen.grid.getCell(0, 3).attr.sixel);
    try testing.expect(screen.grid.getCell(0, 4).attr.sixel);
    try testing.expect(screen.grid.getCell(0, 5).attr.sixel);
    try testing.expectEqual(@as(usize, 4), screen.sixel_refcounts[0]);

    // Erase from row 4 onwards (ED 0)
    screen.cursor.y = 4;
    screen.cursor.x = 0;
    screen.eraseDisplay(0);

    // Sixel image is evicted and refcount is zeroed
    try testing.expect(screen.sixel_images[0] == null);
    try testing.expectEqual(@as(usize, 0), screen.sixel_refcounts[0]);

    // Crucially: surviving rows 2 and 3 must NOT have stale marker cells!
    try testing.expect(!screen.grid.getCell(0, 2).attr.sixel);
    try testing.expect(!screen.grid.getCell(0, 3).attr.sixel);
    try testing.expect(!screen.grid.getCell(0, 4).attr.sixel);
    try testing.expect(!screen.grid.getCell(0, 5).attr.sixel);
}

test "eraseDisplay 1 clears surviving marker cells of straddling sixel image — bug #493" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 10);
    defer screen.deinit();
    screen.cell_size_known = true;
    screen.cell_px_width = 10;
    screen.cell_px_height = 20;

    // Image placed at row 2 with height 80px (4 rows: 2, 3, 4, 5)
    screen.cursor.y = 2;
    screen.cursor.x = 0;
    const dcs = try testing.allocator.dupe(u8, "\x1bPqTEST\x1b\\");
    try screen.placeSixelImage(dcs, 10, 80);

    // Verify initial markers placed on rows 2, 3, 4, 5
    try testing.expect(screen.grid.getCell(0, 2).attr.sixel);
    try testing.expect(screen.grid.getCell(0, 3).attr.sixel);
    try testing.expect(screen.grid.getCell(0, 4).attr.sixel);
    try testing.expect(screen.grid.getCell(0, 5).attr.sixel);
    try testing.expectEqual(@as(usize, 4), screen.sixel_refcounts[0]);

    // Erase from top to row 3 (ED 1)
    screen.cursor.y = 3;
    screen.cursor.x = 0;
    screen.eraseDisplay(1);

    // Sixel image is evicted and refcount is zeroed
    try testing.expect(screen.sixel_images[0] == null);
    try testing.expectEqual(@as(usize, 0), screen.sixel_refcounts[0]);

    // Crucially: surviving rows 4 and 5 must NOT have stale marker cells!
    try testing.expect(!screen.grid.getCell(0, 2).attr.sixel);
    try testing.expect(!screen.grid.getCell(0, 3).attr.sixel);
    try testing.expect(!screen.grid.getCell(0, 4).attr.sixel);
    try testing.expect(!screen.grid.getCell(0, 5).attr.sixel);
}

test "placeSixelImage errdefer frees image bytes and rolls back markers on error — bug #501" {
    var screen: Screen = undefined;
    try screen.init(testing.allocator, 10, 2);
    defer screen.deinit();
    screen.cell_size_known = true;
    screen.cell_px_width = 10;
    screen.cell_px_height = 20;
    screen.grid.history_limit = 5;

    // Start cursor at row 0 of 2-row grid
    screen.cursor.x = 0;
    screen.cursor.y = 0;

    // 2 rows tall (40px). First row (y=0) placed at cursor row 0.
    // Next row (y=1) advances cursor to row 1.
    // Below-image cursor advance (lines 425-429) advances cursor to row 2 (>= height)
    // which triggers scrollUp!
    const dcs = try testing.allocator.dupe(u8, "\x1bPqTEST\x1b\\");

    // Make grid.allocator fail when scrollUp tries to allocate history
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    screen.grid.allocator = failing.allocator();

    // placeSixelImage must fail with OutOfMemory
    const res = screen.placeSixelImage(dcs, 10, 40);
    try testing.expectError(error.OutOfMemory, res);

    // Restore grid allocator for screen.deinit
    screen.grid.allocator = testing.allocator;

    // Slot and refcounts must be cleared
    try testing.expect(screen.sixel_images[0] == null);
    try testing.expectEqual(@as(usize, 0), screen.sixel_refcounts[0]);

    // Placed marker cells must have been rolled back
    try testing.expect(!screen.grid.getCell(0, 0).attr.sixel);
    try testing.expect(!screen.grid.getCell(0, 1).attr.sixel);

    // dcs must have been freed by errdefer (verified by testing.allocator leak detection at test exit)
}
