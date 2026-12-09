const std = @import("std");
const testing = std.testing;
const grid_mod = @import("grid.zig");
const char_width = @import("char_width.zig");
const Grid = grid_mod.Grid;
const Cell = grid_mod.Cell;
const key_mod = @import("key.zig");
const Key = key_mod.Key;

pub const Error = error{
    OutOfMemory,
};

pub const ModeKeys = enum(u8) {
    vi,
    emacs,
};

/// Direction for a copy-mode incremental search.
pub const SearchDir = enum { forward, backward };

pub const Selection = struct {
    start_x: u32 = 0,
    start_y: u32 = 0,
    end_x: u32 = 0,
    end_y: u32 = 0,
    active: bool = false,
    /// Scroll offset at the time the selection was started.
    /// Used to map screen-space coordinates back to grid content
    /// even if the user scrolls after starting the selection.
    start_scroll_offset: u32 = 0,
    /// Scroll offset at the time the selection end was last updated.
    end_scroll_offset: u32 = 0,
};

pub const KeyResult = enum { consumed, exit_mode, ignored };

pub const CopyMode = struct {
    cursor_x: u32 = 0,
    cursor_y: u32 = 0,
    scroll_offset: u32 = 0,
    selection: Selection = .{},
    mode_keys: ModeKeys = .vi,
    active: bool = false,
    /// True while the search prompt is open and accepting input. The actual
    /// query buffer lives in the server's command_buf so it reuses the same
    /// rendering/input path as the command prompt.
    /// Direction of the in-progress search prompt.
    search_pending_dir: SearchDir = .forward,
    /// Direction of the last completed search, used by repeat (`n`/`N`).
    last_search_dir: SearchDir = .forward,

    pub fn init(mode_keys: ModeKeys) CopyMode {
        return .{ .mode_keys = mode_keys };
    }

    pub fn enter(self: *CopyMode, grid: *const Grid) void {
        self.active = true;
        self.cursor_x = 0;
        self.cursor_y = grid.height -| 1;
        self.scroll_offset = 0;
        self.selection = .{};
    }

    pub fn exit(self: *CopyMode) void {
        self.active = false;
        self.selection.active = false;
    }

    /// Open the search prompt in the given direction. The query itself is
    /// collected by the server into its command_buf; CopyMode only tracks
    /// that a search is pending and which way it should go.
    pub fn enterSearch(self: *CopyMode, dir: SearchDir) void {
        self.search_pending_dir = dir;
    }

    /// Run a search for `query` in `dir` across the full scrollback (history
    /// + visible grid), starting just past the current cursor position.
    /// Returns true if a match was found (cursor is moved to it).
    pub fn submitSearch(self: *CopyMode, grid: *const Grid, allocator: std.mem.Allocator, query: []const u8, dir: SearchDir) bool {
        self.last_search_dir = dir;
        if (query.len == 0) return false;

        const found = if (dir == .forward)
            self.searchForward(grid, allocator, query)
        else
            self.searchBackward(grid, allocator, query);
        if (found) {
            self.selection = .{};
        }
        return found;
    }

    /// Repeat the last search (used by `n`/`N`). `reverse` flips the
    /// direction relative to the original search. The query is supplied by
    /// the caller (the server keeps the last search string).
    pub fn repeatSearch(self: *CopyMode, grid: *const Grid, allocator: std.mem.Allocator, query: []const u8, reverse: bool) bool {
        if (query.len == 0) return false;
        const dir: SearchDir = if (reverse)
            (if (self.last_search_dir == .forward) .backward else .forward)
        else
            self.last_search_dir;
        const found = if (dir == .forward)
            self.searchForward(grid, allocator, query)
        else
            self.searchBackward(grid, allocator, query);
        if (found) self.selection = .{};
        return found;
    }

    pub fn moveLeft(self: *CopyMode) void {
        if (self.cursor_x > 0) self.cursor_x -= 1;
    }

    pub fn moveRight(self: *CopyMode, grid: *const Grid) void {
        if (self.cursor_x < grid.width -| 1) self.cursor_x += 1;
    }

    pub fn moveUp(self: *CopyMode, grid: *const Grid) void {
        if (self.cursor_y > 0) {
            self.cursor_y -= 1;
        } else if (self.scroll_offset < grid.historyLen()) {
            self.scroll_offset += 1;
        }
    }

    pub fn moveDown(self: *CopyMode, grid: *const Grid) void {
        if (self.scroll_offset > 0) {
            self.scroll_offset -= 1;
        } else if (self.cursor_y < grid.height -| 1) {
            self.cursor_y += 1;
        }
    }

    pub fn moveToLineStart(self: *CopyMode) void {
        self.cursor_x = 0;
    }

    pub fn moveToLineEnd(self: *CopyMode, grid: *const Grid) void {
        self.cursor_x = grid.width -| 1;
    }

    /// Jump to the absolute top of the buffer (`g` key / emacs `<`),
    /// mirroring moveToBottom's jump to the live bottom. With the bug this
    /// only moved within the current viewport, stranding the user
    /// mid-scrollback (bug #381).
    pub fn moveToTop(self: *CopyMode, grid: *const Grid) void {
        self.scroll_offset = @intCast(grid.historyLen());
        self.cursor_y = 0;
        self.cursor_x = 0;
    }

    pub fn moveToBottom(self: *CopyMode, grid: *const Grid) void {
        self.cursor_y = grid.height -| 1;
        self.scroll_offset = 0;
    }

    pub fn pageUp(self: *CopyMode, grid: *const Grid) void {
        const page = grid.height;
        if (self.cursor_y >= page) {
            self.cursor_y -= page;
        } else {
            const remaining = page - self.cursor_y;
            self.cursor_y = 0;
            self.scroll_offset = @min(self.scroll_offset + remaining, @as(u32, @intCast(@as(usize, @min(grid.historyLen(), std.math.maxInt(u32))))));
        }
    }

    pub fn pageDown(self: *CopyMode, grid: *const Grid) void {
        const page = grid.height;
        if (self.scroll_offset >= page) {
            self.scroll_offset -= page;
        } else {
            const remaining = page - self.scroll_offset;
            self.scroll_offset = 0;
            self.cursor_y = @min(self.cursor_y + remaining, grid.height -| 1);
        }
    }

    pub fn halfPageUp(self: *CopyMode, grid: *const Grid) void {
        const half = grid.height / 2;
        if (self.cursor_y >= half) {
            self.cursor_y -= half;
        } else {
            const remaining = half - self.cursor_y;
            self.cursor_y = 0;
            self.scroll_offset = @min(self.scroll_offset + remaining, @as(u32, @intCast(@as(usize, @min(grid.historyLen(), std.math.maxInt(u32))))));
        }
    }

    pub fn halfPageDown(self: *CopyMode, grid: *const Grid) void {
        const half = grid.height / 2;
        if (self.scroll_offset >= half) {
            self.scroll_offset -= half;
        } else {
            const remaining = half - self.scroll_offset;
            self.scroll_offset = 0;
            self.cursor_y = @min(self.cursor_y + remaining, grid.height -| 1);
        }
    }

    pub fn startSelection(self: *CopyMode) void {
        self.selection = .{
            .start_x = self.cursor_x,
            .start_y = self.cursor_y,
            .end_x = self.cursor_x,
            .end_y = self.cursor_y,
            .active = true,
            .start_scroll_offset = self.scroll_offset,
            .end_scroll_offset = self.scroll_offset,
        };
    }

    pub fn updateSelection(self: *CopyMode) void {
        if (self.selection.active) {
            self.selection.end_x = self.cursor_x;
            self.selection.end_y = self.cursor_y;
            self.selection.end_scroll_offset = self.scroll_offset;
        }
    }

    /// Selection end tracks the live cursor during autoscroll. (The old
    /// signature took a `delta` it never used — bug #392.)
    pub fn adjustSelectionForAutoScroll(self: *CopyMode) void {
        self.updateSelection();
    }

    pub fn clearSelection(self: *CopyMode) void {
        self.selection.active = false;
    }

    pub fn isSelected(self: CopyMode, x: u32, y: u32) bool {
        if (!self.selection.active) return false;

        const diff_start = @as(i64, @intCast(self.scroll_offset)) - @as(i64, @intCast(self.selection.start_scroll_offset));
        const diff_end = @as(i64, @intCast(self.scroll_offset)) - @as(i64, @intCast(self.selection.end_scroll_offset));

        const sy_i64 = @as(i64, @intCast(self.selection.start_y)) + diff_start;
        const ey_i64 = @as(i64, @intCast(self.selection.end_y)) + diff_end;

        const y_i64 = @as(i64, @intCast(y));

        const sy = @min(sy_i64, ey_i64);
        const ey = @max(sy_i64, ey_i64);
        if (y_i64 < sy or y_i64 > ey) return false;

        const start_is_top = (sy == sy_i64);
        const sx = if (start_is_top) self.selection.start_x else self.selection.end_x;
        const ex = if (start_is_top) self.selection.end_x else self.selection.start_x;

        if (sy == ey) {
            const min_x = @min(sx, ex);
            const max_x = @max(sx, ex);
            return x >= min_x and x <= max_x;
        }
        if (y_i64 == sy) {
            return x >= sx;
        }
        if (y_i64 == ey) {
            return x <= ex;
        }
        return true;
    }

    fn getCellAtOffset(_: *const CopyMode, grid: *const Grid, x: u32, screen_y: u32, scroll_offset: u32) Cell {
        const hist_len = grid.historyLen();
        const scroll = @as(usize, @intCast(scroll_offset));
        if (scroll > hist_len) return Cell.empty();

        const combined_idx = (hist_len - scroll) + @as(usize, @intCast(screen_y));

        if (combined_idx < hist_len) {
            const line = grid.getHistoryLine(combined_idx);
            return if (x < line.cells.items.len) line.cells.items[x] else Cell.empty();
        }

        const visible_y = combined_idx - hist_len;
        if (visible_y < grid.height) {
            const line = grid.getLine(@intCast(visible_y));
            return if (x < line.cells.items.len) line.cells.items[x] else Cell.empty();
        }
        return Cell.empty();
    }

    fn isLineWrapped(self: *const CopyMode, grid: *const Grid, screen_y: u32, scroll_offset: u32) bool {
        _ = self;
        const hist_len = grid.historyLen();
        const scroll = @as(usize, @intCast(scroll_offset));
        if (scroll > hist_len) return false;

        const combined_idx = (hist_len - scroll) + @as(usize, @intCast(screen_y));

        if (combined_idx < hist_len) {
            return grid.getHistoryLine(combined_idx).wrapped;
        }

        const visible_y = combined_idx - hist_len;
        if (visible_y < grid.height) {
            return grid.getLine(@intCast(visible_y)).wrapped;
        }
        return false;
    }

    /// Saturating i64 magnitude → u32 for scroll math. Never traps, even on
    /// INT64_MIN (bug #470); oversized results degrade to empty cells via the
    /// `scroll > hist_len` guards in getCellAtOffset/isLineWrapped.
    fn scrollExtraU32(y_i64: i64) u32 {
        if (y_i64 == std.math.minInt(i64)) return std.math.maxInt(u32);
        const mag = -y_i64;
        return if (mag > std.math.maxInt(u32)) std.math.maxInt(u32) else @intCast(mag);
    }

    fn screenYU32(y_i64: i64) u32 {
        return std.math.cast(u32, y_i64) orelse std.math.maxInt(u32);
    }

    fn getCellAtY_i64(self: *const CopyMode, grid: *const Grid, x: u32, y_i64: i64) Cell {
        if (y_i64 < 0) {
            const extra_scroll = scrollExtraU32(y_i64);
            return self.getCellAtOffset(grid, x, 0, self.scroll_offset +| extra_scroll);
        } else {
            return self.getCellAtOffset(grid, x, screenYU32(y_i64), self.scroll_offset);
        }
    }

    fn isLineWrappedY_i64(self: *const CopyMode, grid: *const Grid, y_i64: i64) bool {
        if (y_i64 < 0) {
            const extra_scroll = scrollExtraU32(y_i64);
            return self.isLineWrapped(grid, 0, self.scroll_offset +| extra_scroll);
        } else {
            return self.isLineWrapped(grid, screenYU32(y_i64), self.scroll_offset);
        }
    }

    pub fn yankSelection(self: *const CopyMode, allocator: std.mem.Allocator, grid: *const Grid) Error![]const u8 {
        if (!self.selection.active) return try allocator.dupe(u8, "");

        const diff_start = @as(i64, @intCast(self.scroll_offset)) - @as(i64, @intCast(self.selection.start_scroll_offset));
        const diff_end = @as(i64, @intCast(self.scroll_offset)) - @as(i64, @intCast(self.selection.end_scroll_offset));

        const sy_i64 = @as(i64, @intCast(self.selection.start_y)) + diff_start;
        const ey_i64 = @as(i64, @intCast(self.selection.end_y)) + diff_end;

        const sy = @min(sy_i64, ey_i64);
        const ey = @max(sy_i64, ey_i64);
        var sx: u32 = 0;
        var ex: u32 = 0;
        if (sy_i64 == ey_i64) {
            sx = @min(self.selection.start_x, self.selection.end_x);
            ex = @max(self.selection.start_x, self.selection.end_x);
        } else if (sy_i64 < ey_i64) {
            sx = self.selection.start_x;
            ex = self.selection.end_x;
        } else {
            sx = self.selection.end_x;
            ex = self.selection.start_x;
        }

        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(allocator);

        if (ey >= sy) {
            const est_lines = @as(usize, @intCast(ey - sy + 1));
            result.ensureTotalCapacity(allocator, est_lines * grid.width) catch {};
        }

        var y_i64 = sy;
        while (y_i64 <= ey) : (y_i64 += 1) {
            const line_start = if (y_i64 == sy) sx else 0;
            const line_end = if (y_i64 == ey) @min(ex, grid.width -| 1) else grid.width -| 1;

            const line_pos = result.items.len;
            var x = line_start;
            while (x <= line_end) : (x += 1) {
                const cell = self.getCellAtY_i64(grid, x, y_i64);
                if (cell.is_padding) continue;
                // Sixel marker cells reuse char(=image id)/comb(=dx,dy);
                // encode as a blank like lineBytes does (bug #618).
                if (cell.attr.sixel) {
                    try result.append(allocator, ' ');
                    continue;
                }
                if (cell.char != 0 and cell.char != ' ') {
                    var buf: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(cell.char, &buf) catch {
                        try result.append(allocator, '?');
                        continue;
                    };
                    try result.appendSlice(allocator, buf[0..len]);

                    if (cell.comb1 != 0) {
                        const cp = char_width.combiningCodepoint(cell.comb1);
                        if (cp != 0) {
                            var comb_buf: [4]u8 = undefined;
                            const clen = std.unicode.utf8Encode(cp, &comb_buf) catch 0;
                            if (clen > 0) {
                                try result.appendSlice(allocator, comb_buf[0..clen]);
                            }
                        }
                    }
                    if (cell.comb2 != 0) {
                        const cp = char_width.combiningCodepoint(cell.comb2);
                        if (cp != 0) {
                            var comb_buf: [4]u8 = undefined;
                            const clen = std.unicode.utf8Encode(cp, &comb_buf) catch 0;
                            if (clen > 0) {
                                try result.appendSlice(allocator, comb_buf[0..clen]);
                            }
                        }
                    }
                } else {
                    try result.append(allocator, ' ');
                }
            }

            // Trim trailing spaces by shrinking result
            while (result.items.len > line_pos and result.items[result.items.len - 1] == ' ') {
                result.items.len -= 1;
            }

            const wrapped = self.isLineWrappedY_i64(grid, y_i64);
            if (y_i64 < ey and !wrapped) {
                try result.append(allocator, '\n');
            }
        }

        return try result.toOwnedSlice(allocator);
    }

    pub fn searchForward(self: *CopyMode, grid: *const Grid, allocator: std.mem.Allocator, needle: []const u8) bool {
        if (needle.len == 0) return false;

        // bug #293: use historyLen() (underflow-guarded) rather than raw
        // subtraction.
        const hist_len = grid.historyLen();
        const total = hist_len + grid.height;
        const cursor_physical = (hist_len -| self.scroll_offset) + self.cursor_y;
        // Normalize to the logical line containing the cursor (bug #555).
        var cursor_logical = cursor_physical;
        while (cursor_logical > 0) {
            const prev = if (cursor_logical - 1 < hist_len)
                grid.getHistoryLine(cursor_logical - 1)
            else
                grid.getLine(@intCast(cursor_logical - 1 - hist_len));
            if (!prev.wrapped) break;
            cursor_logical -= 1;
        }
        const cursor_offset_in_logical = (cursor_physical - cursor_logical) * grid.width + self.cursor_x;
        const start_x: usize = cursor_offset_in_logical + 1;

        var line_buf: std.ArrayList(u8) = .empty;
        defer line_buf.deinit(allocator);
        var offsets: std.ArrayList(usize) = .empty;
        defer offsets.deinit(allocator);
        line_buf.ensureTotalCapacity(allocator, grid.width * 4) catch {};
        offsets.ensureTotalCapacity(allocator, grid.width) catch {};

        // Pass 1: from just past the cursor to the end of the scrollback.
        var li = cursor_logical;
        while (li < total) : (li += 1) {
            const start_col: usize = if (li == cursor_logical) start_x else 0;
            var end_li: usize = li;
            if (searchLogicalLine(grid, allocator, &line_buf, &offsets, li, start_col, needle, &end_li)) |found_x| {
                self.placeCursorAtLogical(grid, li, found_x);
                return true;
            }
            li = end_li;
        }

        // Pass 2 (cyclic wrap): from the top down to just before the cursor
        // line. Logical lines are disjoint from pass 1, so no re-match.
        li = 0;
        while (li <= cursor_logical) : (li += 1) {
            var end_li: usize = li;
            if (searchLogicalLine(grid, allocator, &line_buf, &offsets, li, 0, needle, &end_li)) |found_x| {
                self.placeCursorAtLogical(grid, li, found_x);
                return true;
            }
            li = @min(end_li, cursor_logical);
        }

        return false;
    }

    pub fn searchBackward(self: *CopyMode, grid: *const Grid, allocator: std.mem.Allocator, needle: []const u8) bool {
        if (needle.len == 0) return false;

        const hist_len = grid.historyLen();
        const total = hist_len + grid.height;
        const cursor_logical = (hist_len -| self.scroll_offset) + self.cursor_y;
        const start_x_cells: usize = self.cursor_x;

        var line_buf: std.ArrayList(u8) = .empty;
        defer line_buf.deinit(allocator);
        var offsets: std.ArrayList(usize) = .empty;
        defer offsets.deinit(allocator);
        line_buf.ensureTotalCapacity(allocator, grid.width * 4) catch {};
        offsets.ensureTotalCapacity(allocator, grid.width) catch {};

        // Pass 1: from just before the cursor back to the start.
        var li = cursor_logical;
        var at_cursor_line = true;
        while (true) {
            // Walk backward to find the start of the logical line containing `li`.
            // A line at position P is a continuation if the line at P-1 has
            // wrapped=true (meaning it flows into P).
            while (li > 0) {
                const prev = if (li - 1 < hist_len)
                    grid.getHistoryLine(li - 1)
                else
                    grid.getLine(@intCast(li - 1 - hist_len));
                if (!prev.wrapped) break;
                li -= 1;
            }
            // `li` is now the first physical line of this logical line.
            // bug #281: `start_col` indexes cells of the whole *logical* line,
            // so a wrapped line's limit must account for the physical lines
            // walked over (`grid.width -| 1` only covered the head, hiding any
            // match in the continuation part).
            const cursor_abs_col: usize = if (at_cursor_line)
                (cursor_logical - li) * grid.width + start_x_cells
            else
                0;
            const start_col: usize = if (at_cursor_line)
                cursor_abs_col -| 1
            else
                WHOLE_LINE;
            const skip_cursor_line = at_cursor_line and cursor_abs_col == 0;
            at_cursor_line = false;
            if (!skip_cursor_line) {
                if (searchLogicalLineBackward(grid, allocator, &line_buf, &offsets, li, start_col, needle)) |found_x| {
                    self.placeCursorAtLogical(grid, li, found_x);
                    return true;
                }
            }
            if (li == 0) break;
            li -= 1;
        }

        // Pass 2 (cyclic wrap): from the bottom of the scrollback up to the
        // cursor line, not past the cursor's own column.
        li = total -| 1;
        while (li > cursor_logical) {
            // bug #281: walk `li` backward to the START of the logical line
            // containing it, mirroring pass 1. Starting from the tail of a
            // wrapped line would search only its tail — the head (e.g. the
            // first half of "foobar" split across two physical lines) would be
            // skipped entirely.
            while (li > cursor_logical) {
                const prev = if (li - 1 < hist_len)
                    grid.getHistoryLine(li - 1)
                else
                    grid.getLine(@intCast(li - 1 - hist_len));
                if (!prev.wrapped) break;
                li -= 1;
            }
            // If walking back crossed into the cursor's own logical line, pass
            // 1 already searched it — stop.
            if (li <= cursor_logical) break;
            if (searchLogicalLineBackward(grid, allocator, &line_buf, &offsets, li, WHOLE_LINE, needle)) |found_x| {
                self.placeCursorAtLogical(grid, li, found_x);
                return true;
            }
            if (li == 0) break;
            li -= 1;
        }

        // Pass 3 (cyclic wrap into the cursor's own line segment, bug #619):
        // pass 1 searched only BEFORE the cursor on this logical line, so
        // search [cursor_abs_col..] for the last match — the bottom-most
        // wrap candidate, mirroring forward search's pass 2 (#555). Find
        // the logical line's first physical line by walking wrapped links.
        {
            var start_li = cursor_logical;
            while (start_li > 0) {
                const prev = if (start_li - 1 < hist_len)
                    grid.getHistoryLine(start_li - 1)
                else
                    grid.getLine(@intCast(start_li - 1 - hist_len));
                if (!prev.wrapped) break;
                start_li -= 1;
            }
            const cursor_abs_col = (cursor_logical - start_li) * grid.width + start_x_cells;
            if (lineBytes(grid, allocator, &line_buf, &offsets, start_li)) |res| {
                if (res.ncells > 0 and needle.len <= line_buf.items.len) {
                    const byte_start = if (cursor_abs_col < offsets.items.len) offsets.items[cursor_abs_col] else line_buf.items.len;
                    if (byte_start + needle.len <= line_buf.items.len) {
                        if (std.mem.lastIndexOf(u8, line_buf.items[byte_start..], needle)) |at| {
                            self.placeCursorAtLogical(grid, start_li, byteToColumn(offsets.items, byte_start + at));
                            return true;
                        }
                    }
                }
            }
        }

        return false;
    }

    /// Map a logical line index + column back to scroll_offset/cursor_y so
    /// the match is visible (history matches pinned to the top of the screen).
    fn placeCursorAtLogical(self: *CopyMode, grid: *const Grid, logical: usize, x: usize) void {
        const hist_len = grid.historyLen();
        const physical_line = logical +| (if (grid.width > 0) x / grid.width else 0);
        const phys_x = if (grid.width > 0) x % grid.width else 0;

        if (physical_line < hist_len) {
            self.scroll_offset = std.math.cast(u32, hist_len - physical_line) orelse std.math.maxInt(u32);
            self.cursor_y = 0;
        } else {
            self.scroll_offset = 0;
            // Clamp to the viewport: a tall rewrapped logical line must not
            // place the cursor past the last row (bug #469).
            const y = physical_line - hist_len;
            const max_y: usize = grid.height -| 1;
            self.cursor_y = std.math.cast(u32, @min(y, max_y)) orelse std.math.maxInt(u32);
        }
        self.cursor_x = std.math.cast(u32, phys_x) orelse std.math.maxInt(u32);
    }

    /// Build the UTF-8 text of logical line `li` into `out`, then return the
    /// first column >= `start_col` where `needle` occurs, or null. Uses
    /// `std.mem.indexOf` over the line bytes (improvement #3) instead of an
    /// O(n*m) per-cell comparison.
    fn searchLogicalLine(
        grid: *const Grid,
        allocator: std.mem.Allocator,
        out: *std.ArrayList(u8),
        offsets: *std.ArrayList(usize),
        li: usize,
        start_col: usize,
        needle: []const u8,
        out_end_li: ?*usize,
    ) ?usize {
        const res = lineBytes(grid, allocator, out, offsets, li) orelse return null;
        if (out_end_li) |p| p.* = res.end_li;
        if (res.ncells == 0) return null;
        const bytes = out.items;
        // Map the start cell column to its byte offset.
        const byte_start = if (start_col < offsets.items.len) offsets.items[start_col] else bytes.len;
        if (byte_start + needle.len > bytes.len) return null;
        const at = std.mem.indexOf(u8, bytes[byte_start..], needle) orelse return null;
        // Convert the match byte offset back to a cell column.
        return byteToColumn(offsets.items, byte_start + at);
    }

    /// `start_col` value meaning "search the entire logical line" — larger
    /// than any possible cell index, so `searchLogicalLineBackward` starts at
    /// the last byte of the reconstructed line (bug #281).
    const WHOLE_LINE: usize = std.math.maxInt(usize);

    /// Return the last column <= `start_col` where `needle` occurs in logical
    /// line `li`, or null. `start_col` is a cell index into the *whole*
    /// logical line (continuations included), or `WHOLE_LINE` for no limit.
    fn searchLogicalLineBackward(
        grid: *const Grid,
        allocator: std.mem.Allocator,
        out: *std.ArrayList(u8),
        offsets: *std.ArrayList(usize),
        li: usize,
        start_col: usize,
        needle: []const u8,
    ) ?usize {
        const res = lineBytes(grid, allocator, out, offsets, li) orelse return null;
        const bytes = out.items;
        if (res.ncells == 0 or needle.len > bytes.len) return null;
        const byte_start = if (start_col < offsets.items.len) offsets.items[start_col] else bytes.len;
        const search_limit = @min(byte_start + needle.len, bytes.len);
        const at = std.mem.lastIndexOf(u8, bytes[0..search_limit], needle) orelse return null;
        return byteToColumn(offsets.items, at);
    }

    const LineBytesResult = struct {
        ncells: usize,
        end_li: usize,
    };

    /// Render logical line `li` (history or visible) into `out` as UTF-8,
    /// reusing `out`'s capacity, and fill `offsets` with the byte offset at
    /// which each cell's char starts (so a byte position can be mapped back
    /// to a cell column — needed for 2-width characters). Returns the number
    /// of cells written and the last physical line index consumed.
    fn lineBytes(
        grid: *const Grid,
        allocator: std.mem.Allocator,
        out: *std.ArrayList(u8),
        offsets: *std.ArrayList(usize),
        li: usize,
    ) ?LineBytesResult {
        const hist_len = grid.historyLen();
        const total_physical = hist_len + grid.height;
        if (li >= total_physical) return null;

        out.clearRetainingCapacity();
        offsets.clearRetainingCapacity();

        var curr_li = li;
        while (curr_li < total_physical) {
            const line = if (curr_li < hist_len)
                grid.getHistoryLine(curr_li)
            else
                grid.getLine(@intCast(curr_li - hist_len));

            const max_cells = @min(line.cells.items.len, @as(usize, grid.width));
            offsets.ensureUnusedCapacity(allocator, max_cells) catch return null;
            // Each cell emits at most 1 base char (up to 4 bytes) + 2 combining codepoints (up to 4 bytes each) = 12 bytes
            out.ensureUnusedCapacity(allocator, max_cells * 12) catch return null;

            var x: u32 = 0;
            while (x < max_cells) : (x += 1) {
                const cell = line.cells.items[x];
                offsets.appendAssumeCapacity(out.items.len);
                if (cell.is_padding) continue;
                if (cell.char == 0 or cell.attr.sixel) {
                    out.appendAssumeCapacity(' ');
                    continue;
                }
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cell.char, &buf) catch {
                    out.appendAssumeCapacity(' ');
                    continue;
                };
                out.appendSliceAssumeCapacity(buf[0..len]);
                if (cell.comb1 != 0) {
                    const cp1 = char_width.combiningCodepoint(cell.comb1);
                    if (cp1 != 0) {
                        const l1 = std.unicode.utf8Encode(cp1, &buf) catch 0;
                        if (l1 > 0) out.appendSliceAssumeCapacity(buf[0..l1]);
                    }
                }
                if (cell.comb2 != 0) {
                    const cp2 = char_width.combiningCodepoint(cell.comb2);
                    if (cp2 != 0) {
                        const l2 = std.unicode.utf8Encode(cp2, &buf) catch 0;
                        if (l2 > 0) out.appendSliceAssumeCapacity(buf[0..l2]);
                    }
                }
            }

            if (!line.wrapped) break;
            curr_li += 1;
        }

        return .{
            .ncells = offsets.items.len,
            .end_li = @min(curr_li, total_physical -| 1),
        };
    }

    /// Map a byte offset (into `bytes`) to the cell column it falls in, using
    /// the per-cell `offsets` table. `byte_pos` is clamped to the last cell.
    fn byteToColumn(offsets: []const usize, byte_pos: usize) usize {
        var col: usize = 0;
        while (col + 1 < offsets.len and offsets[col + 1] <= byte_pos) {
            col += 1;
        }
        return col;
    }

    pub fn handleKey(self: *CopyMode, k: Key, grid: *const Grid) KeyResult {
        if (!self.active) return .ignored;

        if (self.mode_keys == .vi) {
            return self.handleViKey(k, grid);
        }
        return self.handleEmacsKey(k, grid);
    }

    // Shared movement dispatch for both copy-mode keymaps (bug #520): arrow keys
    // and the page/home/end specials move the cursor and (re)establish the
    // selection. Returns true when it consumed the key so the caller can return
    // early; escape and other keys are left to the keymap-specific handling.
    fn applyMovement(self: *CopyMode, k: Key, grid: *const Grid) bool {
        if (k == .arrow) {
            switch (k.arrow.key) {
                .left => self.moveLeft(),
                .right => self.moveRight(grid),
                .up => self.moveUp(grid),
                .down => self.moveDown(grid),
            }
            self.updateSelection();
            return true;
        }
        if (k == .special) {
            switch (k.special.key) {
                .page_up => self.pageUp(grid),
                .page_down => self.pageDown(grid),
                .home => self.moveToLineStart(),
                .end => self.moveToLineEnd(grid),
                else => return false,
            }
            self.updateSelection();
            return true;
        }
        return false;
    }

    fn handleViKey(self: *CopyMode, k: Key, grid: *const Grid) KeyResult {
        if (k == .char) {
            const c = k.char;
            if (c.mod.ctrl or c.mod.alt) return .ignored;
            switch (c.code) {
                'h' => {
                    self.moveLeft();
                    self.updateSelection();
                    return .consumed;
                },
                'j' => {
                    self.moveDown(grid);
                    self.updateSelection();
                    return .consumed;
                },
                'k' => {
                    self.moveUp(grid);
                    self.updateSelection();
                    return .consumed;
                },
                'l' => {
                    self.moveRight(grid);
                    self.updateSelection();
                    return .consumed;
                },
                '0' => {
                    self.moveToLineStart();
                    self.updateSelection();
                    return .consumed;
                },
                '$' => {
                    self.moveToLineEnd(grid);
                    self.updateSelection();
                    return .consumed;
                },
                'g' => {
                    self.moveToTop(grid);
                    self.updateSelection();
                    return .consumed;
                },
                'G' => {
                    self.moveToBottom(grid);
                    self.updateSelection();
                    return .consumed;
                },
                'v' => {
                    if (self.selection.active) {
                        self.clearSelection();
                    } else {
                        self.startSelection();
                    }
                    return .consumed;
                },
                'y' => return .consumed,
                'q' => return .exit_mode,
                else => return .ignored,
            }
        }

        if (self.applyMovement(k, grid)) return .consumed;
        if (k == .special and k.special.key == .escape) return .exit_mode;

        return .ignored;
    }

    fn handleEmacsKey(self: *CopyMode, k: Key, grid: *const Grid) KeyResult {
        if (self.applyMovement(k, grid)) return .consumed;

        if (k == .char) {
            const c = k.char;
            if (c.mod.ctrl) {
                switch (c.code) {
                    'P' => {
                        self.pageUp(grid);
                        self.updateSelection();
                        return .consumed;
                    },
                    'N' => {
                        self.pageDown(grid);
                        self.updateSelection();
                        return .consumed;
                    },
                    'A' => {
                        self.moveToLineStart();
                        self.updateSelection();
                        return .consumed;
                    },
                    'E' => {
                        self.moveToLineEnd(grid);
                        self.updateSelection();
                        return .consumed;
                    },
                    'V' => {
                        self.pageDown(grid);
                        self.updateSelection();
                        return .consumed;
                    },
                    else => return .ignored,
                }
            }
            if (c.mod.alt) {
                switch (c.code) {
                    'V' => {
                        self.pageUp(grid);
                        self.updateSelection();
                        return .consumed;
                    },
                    '<' => {
                        self.moveToTop(grid);
                        self.updateSelection();
                        return .consumed;
                    },
                    '>' => {
                        self.moveToBottom(grid);
                        self.updateSelection();
                        return .consumed;
                    },
                    else => return .ignored,
                }
            }
        }

        if (k == .special and k.special.key == .escape) return .exit_mode;

        // tmux 3.x binds plain `q` to cancel in its unified copy-mode table
        // for both keymaps.
        if (k == .char and !k.char.mod.ctrl and !k.char.mod.alt and k.char.code == 'q') {
            return .exit_mode;
        }

        return .ignored;
    }
};

test "copy mode init" {
    const cm = CopyMode.init(.vi);
    try testing.expectEqual(ModeKeys.vi, cm.mode_keys);
    try testing.expect(!cm.active);
}

test "copy mode enter" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    try testing.expect(cm.active);
    try testing.expectEqual(@as(u32, 23), cm.cursor_y);
    try testing.expectEqual(@as(u32, 0), cm.cursor_x);
}

test "copy mode exit" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.exit();
    try testing.expect(!cm.active);
}

test "move left" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.cursor_x = 5;
    cm.moveLeft();
    try testing.expectEqual(@as(u32, 4), cm.cursor_x);
}

test "move left at column 0" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.cursor_x = 0;
    cm.moveLeft();
    try testing.expectEqual(@as(u32, 0), cm.cursor_x);
}

test "move right" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.moveRight(&g);
    try testing.expectEqual(@as(u32, 1), cm.cursor_x);
}

test "move right at last column" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.cursor_x = 79;
    cm.moveRight(&g);
    try testing.expectEqual(@as(u32, 79), cm.cursor_x);
}

test "move up" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.cursor_y = 10;
    cm.moveUp(&g);
    try testing.expectEqual(@as(u32, 9), cm.cursor_y);
}

test "move up at top scrolls history" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 5);
    defer g.deinit();

    for (0..10) |_| try g.scrollUp();

    cm.enter(&g);
    cm.cursor_y = 0;
    cm.moveUp(&g);
    try testing.expectEqual(@as(u32, 0), cm.cursor_y);
    try testing.expectEqual(@as(u32, 1), cm.scroll_offset);
}

test "move down" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.cursor_y = 10;
    cm.moveDown(&g);
    try testing.expectEqual(@as(u32, 11), cm.cursor_y);
}

test "move down at bottom" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.cursor_y = 23;
    cm.moveDown(&g);
    try testing.expectEqual(@as(u32, 23), cm.cursor_y);
}

test "move to line start" {
    var cm = CopyMode.init(.vi);
    cm.cursor_x = 42;
    cm.moveToLineStart();
    try testing.expectEqual(@as(u32, 0), cm.cursor_x);
}

test "move to line end" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.moveToLineEnd(&g);
    try testing.expectEqual(@as(u32, 79), cm.cursor_x);
}

test "move to top" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();
    cm.cursor_x = 42;
    cm.cursor_y = 10;
    cm.moveToTop(&g);
    try testing.expectEqual(@as(u32, 0), cm.cursor_x);
    try testing.expectEqual(@as(u32, 0), cm.cursor_y);
}

test "g jumps to absolute top of history — bug #381" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    // Build scrollback so historyLen() > 0.
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        try g.scrollUp();
    }
    try testing.expect(g.historyLen() > 0);

    // Start mid-scrollback like a user who scrolled a while, then press g.
    cm.enter(&g);
    cm.scroll_offset = 2;
    cm.cursor_y = 5;
    cm.cursor_x = 17;

    cm.moveToTop(&g);
    try testing.expectEqual(@as(u32, @intCast(g.historyLen())), cm.scroll_offset);
    try testing.expectEqual(@as(u32, 0), cm.cursor_y);
    try testing.expectEqual(@as(u32, 0), cm.cursor_x);
}

test "move to bottom" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.cursor_y = 0;
    cm.moveToBottom(&g);
    try testing.expectEqual(@as(u32, 23), cm.cursor_y);
}

test "page up" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.cursor_y = 20;
    cm.pageUp(&g);
    try testing.expect(cm.cursor_y < 20);
}

test "page down" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.scroll_offset = 48;
    cm.cursor_y = 0;
    cm.pageDown(&g);
    try testing.expect(cm.scroll_offset < 48);
}

test "selection start and update" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.cursor_x = 5;
    cm.cursor_y = 10;
    cm.startSelection();
    try testing.expect(cm.selection.active);
    try testing.expectEqual(@as(u32, 5), cm.selection.start_x);

    cm.cursor_x = 10;
    cm.updateSelection();
    try testing.expectEqual(@as(u32, 10), cm.selection.end_x);
}

test "selection clear" {
    var cm = CopyMode.init(.vi);
    cm.startSelection();
    cm.clearSelection();
    try testing.expect(!cm.selection.active);
}

test "selection remains anchored to content on scroll — bug #416" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.cursor_x = 0;
    cm.cursor_y = 5;
    cm.startSelection();
    cm.cursor_x = 10;
    cm.cursor_y = 7;
    cm.updateSelection();

    // At current scroll_offset = 0: row 5 to 7 is selected.
    try testing.expect(cm.isSelected(5, 5));
    try testing.expect(cm.isSelected(5, 6));
    try testing.expect(cm.isSelected(5, 7));

    // Scroll up by 2 lines: selected buffer content moves down 2 screen rows (to 7..9)
    cm.scroll_offset = 2;
    try testing.expect(!cm.isSelected(5, 5));
    try testing.expect(cm.isSelected(5, 7));
    try testing.expect(cm.isSelected(5, 8));
    try testing.expect(cm.isSelected(5, 9));
}

test "yank selection single line" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 3);
    defer g.deinit();

    g.writeChar(0, 0, 'H');
    g.writeChar(1, 0, 'i');

    cm.selection = .{
        .start_x = 0,
        .start_y = 0,
        .end_x = 1,
        .end_y = 0,
        .active = true,
    };

    const result = try cm.yankSelection(testing.allocator, &g);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("Hi", result);
}

test "yank selection encodes sixel marker cells as blanks — bug #618" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 3);
    defer g.deinit();

    g.writeChar(0, 0, 'A');
    // Sixel marker: char carries the image id, comb1/comb2 the dx/dy.
    g.lines.items[0].cells.items[1].char = 0x1234;
    g.lines.items[0].cells.items[1].attr.sixel = true;
    g.lines.items[0].cells.items[1].comb1 = 1;
    g.lines.items[0].cells.items[1].comb2 = 2;
    g.writeChar(2, 0, 'B');

    cm.selection = .{
        .start_x = 0,
        .start_y = 0,
        .end_x = 2,
        .end_y = 0,
        .active = true,
    };

    const result = try cm.yankSelection(testing.allocator, &g);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("A B", result);
}

test "yank selection wrapped lines merges lines and trims right spaces" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 3);
    defer g.deinit();

    // Line 0 (wrapped): "hello worl"
    g.writeChar(0, 0, 'h');
    g.writeChar(1, 0, 'e');
    g.writeChar(2, 0, 'l');
    g.writeChar(3, 0, 'l');
    g.writeChar(4, 0, 'o');
    g.writeChar(5, 0, ' ');
    g.writeChar(6, 0, 'w');
    g.writeChar(7, 0, 'o');
    g.writeChar(8, 0, 'r');
    g.writeChar(9, 0, 'l');
    g.lines.items[0].wrapped = true;

    // Line 1 (not wrapped): "d"
    g.writeChar(0, 1, 'd');

    cm.selection = .{
        .start_x = 0,
        .start_y = 0,
        .end_x = 0,
        .end_y = 1,
        .active = true,
    };

    const result = try cm.yankSelection(testing.allocator, &g);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("hello world", result);
}

test "yank selection includes combining characters" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 3);
    defer g.deinit();

    // Write base char 'อ' (0x0E2D)
    g.writeChar(0, 0, 0x0E2D);
    // Write combining sara i 'ิ' (0x0E34) in comb1
    g.lines.items[0].cells.items[0].comb1 = char_width.combiningIndex(0x0E34);

    cm.selection = .{
        .start_x = 0,
        .start_y = 0,
        .end_x = 0,
        .end_y = 0,
        .active = true,
    };

    const result = try cm.yankSelection(testing.allocator, &g);
    defer testing.allocator.free(result);
    // Expected UTF-8: "อิ" (0x0E2D followed by 0x0E34)
    try testing.expectEqualStrings("\xe0\xb8\xad\xe0\xb8\xb4", result);
}

test "yank empty selection" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 3);
    defer g.deinit();

    const result = try cm.yankSelection(testing.allocator, &g);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("", result);
}

test "search forward found" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 3);
    defer g.deinit();

    g.writeChar(0, 0, 'H');
    g.writeChar(1, 0, 'e');
    g.writeChar(2, 0, 'l');
    g.writeChar(3, 0, 'l');
    g.writeChar(4, 0, 'o');

    cm.cursor_x = 0;
    cm.cursor_y = 0;
    const found = cm.searchForward(&g, testing.allocator, "ello");
    try testing.expect(found);
    try testing.expectEqual(@as(u32, 1), cm.cursor_x);
}

test "search forward not found" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 3);
    defer g.deinit();

    cm.cursor_x = 0;
    cm.cursor_y = 0;
    const found = cm.searchForward(&g, testing.allocator, "xyz");
    try testing.expect(!found);
}

test "search backward found" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 3);
    defer g.deinit();

    g.writeChar(0, 0, 'H');
    g.writeChar(1, 0, 'e');
    g.writeChar(2, 0, 'l');
    g.writeChar(3, 0, 'l');
    g.writeChar(4, 0, 'o');

    cm.cursor_x = 4;
    cm.cursor_y = 0;
    const found = cm.searchBackward(&g, testing.allocator, "Hel");
    try testing.expect(found);
    try testing.expectEqual(@as(u32, 0), cm.cursor_x);
}

test "vi key h moves left" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.cursor_x = 5;
    const result = cm.handleKey(Key{ .char = .{ .code = 'h', .mod = .{} } }, &g);
    try testing.expectEqual(@as(@TypeOf(result), .consumed), result);
    try testing.expectEqual(@as(u32, 4), cm.cursor_x);
}

test "vi key j moves down" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.cursor_y = 10;
    const result = cm.handleKey(Key{ .char = .{ .code = 'j', .mod = .{} } }, &g);
    try testing.expectEqual(@as(@TypeOf(result), .consumed), result);
    try testing.expectEqual(@as(u32, 11), cm.cursor_y);
}

test "vi key k moves up" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.cursor_y = 10;
    const result = cm.handleKey(Key{ .char = .{ .code = 'k', .mod = .{} } }, &g);
    try testing.expectEqual(@as(@TypeOf(result), .consumed), result);
    try testing.expectEqual(@as(u32, 9), cm.cursor_y);
}

test "vi key l moves right" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    const result = cm.handleKey(Key{ .char = .{ .code = 'l', .mod = .{} } }, &g);
    try testing.expectEqual(@as(@TypeOf(result), .consumed), result);
    try testing.expectEqual(@as(u32, 1), cm.cursor_x);
}

test "vi key q exits" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    const result = cm.handleKey(Key{ .char = .{ .code = 'q', .mod = .{} } }, &g);
    try testing.expectEqual(@as(@TypeOf(result), .exit_mode), result);
}

test "vi key v toggles selection" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    _ = cm.handleKey(Key{ .char = .{ .code = 'v', .mod = .{} } }, &g);
    try testing.expect(cm.selection.active);

    _ = cm.handleKey(Key{ .char = .{ .code = 'v', .mod = .{} } }, &g);
    try testing.expect(!cm.selection.active);
}

test "vi key g moves to top" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.cursor_y = 10;
    _ = cm.handleKey(Key{ .char = .{ .code = 'g', .mod = .{} } }, &g);
    try testing.expectEqual(@as(u32, 0), cm.cursor_y);
}

test "vi key escape exits" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    const result = cm.handleKey(Key{ .special = .{ .key = .escape, .mod = .{} } }, &g);
    try testing.expectEqual(@as(@TypeOf(result), .exit_mode), result);
}

test "emacs key ctrl-a moves to line start" {
    var cm = CopyMode.init(.emacs);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.cursor_x = 42;
    const result = cm.handleKey(Key{ .char = .{ .code = 'A', .mod = .{ .ctrl = true } } }, &g);
    try testing.expectEqual(@as(@TypeOf(result), .consumed), result);
    try testing.expectEqual(@as(u32, 0), cm.cursor_x);
}

test "emacs key ctrl-e moves to line end" {
    var cm = CopyMode.init(.emacs);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    const result = cm.handleKey(Key{ .char = .{ .code = 'E', .mod = .{ .ctrl = true } } }, &g);
    try testing.expectEqual(@as(@TypeOf(result), .consumed), result);
    try testing.expectEqual(@as(u32, 79), cm.cursor_x);
}

test "emacs key alt-v page up" {
    var cm = CopyMode.init(.emacs);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.cursor_y = 20;
    const result = cm.handleKey(Key{ .char = .{ .code = 'V', .mod = .{ .alt = true } } }, &g);
    try testing.expectEqual(@as(@TypeOf(result), .consumed), result);
    try testing.expect(cm.cursor_y < 20);
}

test "emacs key alt-< moves to top" {
    var cm = CopyMode.init(.emacs);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.cursor_y = 15;
    const result = cm.handleKey(Key{ .char = .{ .code = '<', .mod = .{ .alt = true } } }, &g);
    try testing.expectEqual(@as(@TypeOf(result), .consumed), result);
    try testing.expectEqual(@as(u32, 0), cm.cursor_y);
}

test "emacs key escape exits" {
    var cm = CopyMode.init(.emacs);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    const result = cm.handleKey(Key{ .special = .{ .key = .escape, .mod = .{} } }, &g);
    try testing.expectEqual(@as(@TypeOf(result), .exit_mode), result);
}

test "handle key when not active returns ignored" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    const result = cm.handleKey(Key{ .char = .{ .code = 'h', .mod = .{} } }, &g);
    try testing.expectEqual(@as(@TypeOf(result), .ignored), result);
}

test "half page up" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.cursor_y = 20;
    cm.halfPageUp(&g);
    try testing.expect(cm.cursor_y < 20);
}

test "half page down" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 80, 24);
    defer g.deinit();

    cm.enter(&g);
    cm.scroll_offset = 24;
    cm.cursor_y = 0;
    cm.halfPageDown(&g);
    try testing.expect(cm.scroll_offset < 24);
}

test "yank multi-line selection" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 3);
    defer g.deinit();

    g.writeChar(0, 0, 'A');
    g.writeChar(0, 1, 'B');

    cm.selection = .{
        .start_x = 0,
        .start_y = 0,
        .end_x = 0,
        .end_y = 1,
        .active = true,
    };

    const result = try cm.yankSelection(testing.allocator, &g);
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "A") != null);
    try testing.expect(std.mem.indexOf(u8, result, "B") != null);
}

test "yank selection reverse (bottom-to-top) bounds" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 5, 2);
    defer g.deinit();

    g.writeChar(0, 0, 'A');
    g.writeChar(1, 0, 'B');
    g.writeChar(2, 0, 'C');
    g.writeChar(3, 0, 'D');
    g.writeChar(4, 0, 'E');
    g.writeChar(0, 1, 'F');
    g.writeChar(1, 1, 'G');
    g.writeChar(2, 1, 'H');
    g.writeChar(3, 1, 'I');
    g.writeChar(4, 1, 'J');

    // Reverse selection: start at (3,1), end at (1,0)
    // Should yank the same as forward selection (1,0)->(3,1): BCD + FGHI = "BCDFGHI"
    cm.selection = .{
        .start_x = 3,
        .start_y = 1,
        .end_x = 1,
        .end_y = 0,
        .active = true,
    };

    const result = try cm.yankSelection(testing.allocator, &g);
    defer testing.allocator.free(result);
    // Reverse selection from (3,1) to (1,0) should yank the same
    // range as forward selection (1,0) to (3,1): line0 cols 1-4,
    // line1 cols 0-3 => "BCDE\nFGHI"
    try testing.expectEqualStrings("BCDE\nFGHI", result);
}

test "yank selection from scrolled-back history" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 3);
    defer g.deinit();

    // Write content at top row that will scroll into history
    g.writeChar(0, 0, 'X');
    g.writeChar(1, 0, 'Y');
    g.writeChar(2, 0, 'Z');

    // Push that row into history, filling visible with empty lines
    _ = try g.scrollUp();

    // Write more content that also scrolls away
    g.writeChar(0, 0, '1');
    g.writeChar(1, 0, '2');
    _ = try g.scrollUp();
    g.writeChar(0, 0, '3');
    g.writeChar(1, 0, '4');
    _ = try g.scrollUp();

    // history now has 3 lines: [XYZ], [12], [34]
    // visible grid is empty
    try testing.expectEqual(@as(usize, 3), g.history.items.len);

    // Scroll back to see the first history line at screen_y=0
    cm.scroll_offset = 3; // show history[0] at screen_y=0
    cm.selection = .{
        .start_x = 0,
        .start_y = 0,
        .end_x = 2,
        .end_y = 0,
        .active = true,
        .start_scroll_offset = 3,
        .end_scroll_offset = 3,
    };

    const result = try cm.yankSelection(testing.allocator, &g);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("XYZ", result);
}

test "search forward empty needle" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 3);
    defer g.deinit();

    cm.cursor_x = 0;
    cm.cursor_y = 0;
    const found = cm.searchForward(&g, testing.allocator, "");
    try testing.expect(!found);
}

test "search backward empty needle" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 3);
    defer g.deinit();

    cm.cursor_x = 0;
    cm.cursor_y = 0;
    const found = cm.searchBackward(&g, testing.allocator, "");
    try testing.expect(!found);
}

test "search respects 2-width characters (byte offset != cell column)" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 1);
    defer g.deinit();

    // Cell 0 holds a 2-width char '世' (3 UTF-8 bytes, occupies cols 0-1).
    // Cell 1 is its spacing continuation. Cell 2 holds 'o'.
    g.writeChar(0, 0, '世');
    g.writeChar(2, 0, 'o');

    cm.cursor_x = 0;
    cm.cursor_y = 0;
    // Search for "o": it sits at cell column 2. A naive byte-offset cursor
    // would land at byte 3 (wrong cell), so we assert the correct column.
    const found = cm.searchForward(&g, testing.allocator, "o");
    try testing.expect(found);
    try testing.expectEqual(@as(u32, 2), cm.cursor_x);
}

test "search backward into history" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 3);
    defer g.deinit();

    // Fill three rows with distinct markers, then scroll them into history
    // by scrolling up twice (each scrollUp moves the top visible line to
    // history and reveals a fresh empty line at the bottom).
    g.writeChar(0, 0, 'A');
    g.writeChar(1, 0, 'B');
    g.writeChar(2, 0, 'C');
    g.writeChar(0, 1, 'D');
    g.writeChar(0, 2, 'E');

    try g.scrollUp();
    try g.scrollUp();

    // Cursor sits on the freshly revealed bottom line; search backward should
    // reach into the history lines that now hold A/B/C/D.
    cm.cursor_x = 0;
    cm.cursor_y = 0;
    const found = cm.searchBackward(&g, testing.allocator, "ABC");
    try testing.expect(found);
    try testing.expectEqual(@as(u32, 0), cm.cursor_x);
}

test "forward search wraps cyclically from the bottom" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 3);
    defer g.deinit();

    // "foo" only exists on the top line; cursor starts at the bottom line
    // (copy mode default), so a non-cyclic search would fail. It must wrap
    // to the top.
    g.writeChar(0, 0, 'f');
    g.writeChar(1, 0, 'o');
    g.writeChar(2, 0, 'o');

    cm.enter(&g); // cursor at bottom line, cursor_y == height-1
    try testing.expectEqual(@as(u32, 2), cm.cursor_y);
    const found = cm.searchForward(&g, testing.allocator, "foo");
    try testing.expect(found);
    try testing.expectEqual(@as(u32, 0), cm.cursor_y);
    try testing.expectEqual(@as(u32, 0), cm.cursor_x);
}

test "search matches Thai base + tone mark (combining mark)" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 3);
    defer g.deinit();

    // 'ที่' = THO THAHAN (U+0E17) with MAI EK tone mark (U+0E48), which the
    // grid stores as cell.char = 0x0E17, cell.comb1 = combiningIndex(0x0E48).
    // lineBytes must emit the combining mark too, or a query that includes it
    // (as a Thai IME produces) would never match.
    g.writeChar(0, 0, 0x0E17);
    g.getLine(0).cells.items[0].comb1 = char_width.combiningIndex(0x0E48);

    // Place the cursor on the bottom line so forward search wraps to the top.
    cm.enter(&g);
    try testing.expectEqual(@as(u32, 2), cm.cursor_y);

    var needle: [8]u8 = undefined;
    var npos: usize = 0;
    for ([_]u21{ 0x0E17, 0x0E48 }) |cp| {
        var tmp: [4]u8 = undefined;
        const l = std.unicode.utf8Encode(cp, &tmp) catch unreachable;
        @memcpy(needle[npos..][0..l], tmp[0..l]);
        npos += l;
    }
    const found = cm.searchForward(&g, testing.allocator, needle[0..npos]);
    try testing.expect(found);
    try testing.expectEqual(@as(u32, 0), cm.cursor_x);
    try testing.expectEqual(@as(u32, 0), cm.cursor_y);
}

test "search matches Thai word with vowel + tone marks" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 3);
    defer g.deinit();

    // 'สวัสดี' = ส(0E2A) วั(0E27+0E31) ส(0E2A) ดี(0E14+0E35)
    // Vowel signs are stored in comb1 of their base cell.
    g.writeChar(0, 0, 0x0E2A);
    g.writeChar(1, 0, 0x0E27);
    g.getLine(0).cells.items[1].comb1 = char_width.combiningIndex(0x0E31);
    g.writeChar(2, 0, 0x0E2A);
    g.writeChar(3, 0, 0x0E14);
    g.getLine(0).cells.items[3].comb1 = char_width.combiningIndex(0x0E35);

    cm.enter(&g); // cursor at bottom line
    try testing.expectEqual(@as(u32, 2), cm.cursor_y);

    // Build the UTF-8 query exactly as a Thai IME would: base + combining.
    var needle: [40]u8 = undefined;
    var npos: usize = 0;
    for ([_]u21{ 0x0E2A, 0x0E27, 0x0E31, 0x0E2A, 0x0E14, 0x0E35 }) |cp| {
        var tmp: [4]u8 = undefined;
        const l = std.unicode.utf8Encode(cp, &tmp) catch unreachable;
        @memcpy(needle[npos..][0..l], tmp[0..l]);
        npos += l;
    }
    const found = cm.searchForward(&g, testing.allocator, needle[0..npos]);
    try testing.expect(found);
    try testing.expectEqual(@as(u32, 0), cm.cursor_x);
    try testing.expectEqual(@as(u32, 0), cm.cursor_y);
}

test "searchForward across soft-wrapped line boundaries — bug #234" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 5, 3);
    defer g.deinit();

    // Write "hello" on line 0 (width 5), set wrapped=true, write "world" on line 1
    g.writeChar(0, 0, 'h');
    g.writeChar(1, 0, 'e');
    g.writeChar(2, 0, 'l');
    g.writeChar(3, 0, 'l');
    g.writeChar(4, 0, 'o');
    g.getLineMut(0).wrapped = true;

    g.writeChar(0, 1, 'w');
    g.writeChar(1, 1, 'o');
    g.writeChar(2, 1, 'r');
    g.writeChar(3, 1, 'l');
    g.writeChar(4, 1, 'd');

    cm.cursor_x = 0;
    cm.cursor_y = 0;

    // Search for "lowo" which spans the wrap point between "hello" and "world"
    const found = cm.searchForward(&g, testing.allocator, "lowo");
    try testing.expect(found);
    try testing.expectEqual(@as(u32, 3), cm.cursor_x);
}

test "searchForward on wrapped continuation line maps cursor_x within physical width — bug #251" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 5, 3);
    defer g.deinit();

    // Line 0 (wrapped=true): "hello"
    // Line 1: "world"
    g.writeChar(0, 0, 'h');
    g.writeChar(1, 0, 'e');
    g.writeChar(2, 0, 'l');
    g.writeChar(3, 0, 'l');
    g.writeChar(4, 0, 'o');
    g.getLineMut(0).wrapped = true;

    g.writeChar(0, 1, 'w');
    g.writeChar(1, 1, 'o');
    g.writeChar(2, 1, 'r');
    g.writeChar(3, 1, 'l');
    g.writeChar(4, 1, 'd');

    cm.cursor_x = 0;
    cm.cursor_y = 0;

    // Search for "world" which is on continuation line 1
    const found = cm.searchForward(&g, testing.allocator, "world");
    try testing.expect(found);
    // cursor_x should be 0 (column 0 on line 1), NOT 5 (out of bounds)
    try testing.expectEqual(@as(u32, 0), cm.cursor_x);
    try testing.expectEqual(@as(u32, 1), cm.cursor_y);
}

test "searchForward must not skip logical line starting after a standalone line — bug #276 regression" {
    var cm = CopyMode.init(.vi);
    // 3 columns wide, 3 visible lines:
    //   line 0: "abc"         (wrapped=false — standalone)
    //   line 1: "foo"         (wrapped=true  — continues to line 2)
    //   line 2: "bar"         (wrapped=false — end of logical line 1-2)
    var g = try Grid.init(testing.allocator, 3, 3);
    defer g.deinit();

    g.writeChar(0, 0, 'a');
    g.writeChar(1, 0, 'b');
    g.writeChar(2, 0, 'c');
    // line 0 is NOT wrapped (standalone)

    g.writeChar(0, 1, 'f');
    g.writeChar(1, 1, 'o');
    g.writeChar(2, 1, 'o');
    g.getLineMut(1).wrapped = true;

    g.writeChar(0, 2, 'b');
    g.writeChar(1, 2, 'a');
    g.writeChar(2, 2, 'r');

    cm.cursor_x = 0;
    cm.cursor_y = 0;

    // "foobar" spans lines 1+2. The old skip logic would miss this because
    // after searching line 0 it saw line 1.wrapped=true and skipped past it.
    const found = cm.searchForward(&g, testing.allocator, "foobar");
    try testing.expect(found);
    try testing.expectEqual(@as(u32, 0), cm.cursor_x);
    try testing.expectEqual(@as(u32, 1), cm.cursor_y);
}

test "searchBackward must not skip logical line ending before a standalone line — bug #276 regression" {
    var cm = CopyMode.init(.vi);
    // 3 columns wide, 3 visible lines:
    //   line 0: "foo"         (wrapped=true  — continues to line 1)
    //   line 1: "bar"         (wrapped=false — end of logical line 0-1)
    //   line 2: "xyz"         (wrapped=false — standalone)
    var g = try Grid.init(testing.allocator, 3, 3);
    defer g.deinit();

    g.writeChar(0, 0, 'f');
    g.writeChar(1, 0, 'o');
    g.writeChar(2, 0, 'o');
    g.getLineMut(0).wrapped = true;

    g.writeChar(0, 1, 'b');
    g.writeChar(1, 1, 'a');
    g.writeChar(2, 1, 'r');
    // line 1 is NOT wrapped

    g.writeChar(0, 2, 'x');
    g.writeChar(1, 2, 'y');
    g.writeChar(2, 2, 'z');

    // Start cursor at end of line 2
    cm.cursor_x = 2;
    cm.cursor_y = 2;

    // "foobar" spans lines 0+1. Backward search from line 2 should find it.
    const found = cm.searchBackward(&g, testing.allocator, "foobar");
    try testing.expect(found);
    try testing.expectEqual(@as(u32, 0), cm.cursor_x);
    try testing.expectEqual(@as(u32, 0), cm.cursor_y);
}

test "searchBackward cyclic wrap finds match in head of wrapped line at scrollback bottom — bug #281" {
    var cm = CopyMode.init(.vi);
    // 3 columns wide, 3 visible lines:
    //   line 0: "aaa"         (wrapped=false — standalone)
    //   line 1: "foo"         (wrapped=true  — continues to line 2)
    //   line 2: "bar"         (wrapped=false — end of logical line 1-2)
    // The wrapped logical line "foobar" ends at the very bottom of the
    // scrollback (line 2 = total-1). Pass 2 (cyclic wrap) previously started
    // searching from the tail (line 2 = "bar"), skipped back past the whole
    // logical line, and never searched the head (line 1 = "foo").
    var g = try Grid.init(testing.allocator, 3, 3);
    defer g.deinit();

    g.writeChar(0, 0, 'a');
    g.writeChar(1, 0, 'a');
    g.writeChar(2, 0, 'a');

    g.writeChar(0, 1, 'f');
    g.writeChar(1, 1, 'o');
    g.writeChar(2, 1, 'o');
    g.getLineMut(1).wrapped = true;

    g.writeChar(0, 2, 'b');
    g.writeChar(1, 2, 'a');
    g.writeChar(2, 2, 'r');

    // Cursor at the very top. Backward search must cyclically wrap to the
    // bottom and find "foobar" spanning lines 1-2.
    cm.cursor_x = 0;
    cm.cursor_y = 0;
    const found = cm.searchBackward(&g, testing.allocator, "foobar");
    try testing.expect(found);
    try testing.expectEqual(@as(u32, 0), cm.cursor_x);
    try testing.expectEqual(@as(u32, 1), cm.cursor_y);
}

test "searchBackward finds a match in the continuation of a wrapped line — bug #281" {
    var cm = CopyMode.init(.vi);
    // Same layout as the test above: logical line "foobar" wrapped over the
    // physical lines 1 and 2. "bar" lives entirely in the continuation, at
    // logical cell 3 — beyond `grid.width - 1`, which used to be the search
    // start limit, so backward search could never reach it (forward search
    // found it fine).
    var g = try Grid.init(testing.allocator, 3, 3);
    defer g.deinit();

    g.writeChar(0, 0, 'a');
    g.writeChar(1, 0, 'a');
    g.writeChar(2, 0, 'a');

    g.writeChar(0, 1, 'f');
    g.writeChar(1, 1, 'o');
    g.writeChar(2, 1, 'o');
    g.getLineMut(1).wrapped = true;

    g.writeChar(0, 2, 'b');
    g.writeChar(1, 2, 'a');
    g.writeChar(2, 2, 'r');

    // Cyclic-wrap path (pass 2): cursor above the wrapped line.
    cm.cursor_x = 0;
    cm.cursor_y = 0;
    try testing.expect(cm.searchBackward(&g, testing.allocator, "bar"));
    try testing.expectEqual(@as(u32, 0), cm.cursor_x);
    try testing.expectEqual(@as(u32, 2), cm.cursor_y);

    // Straight backward path (pass 1): cursor below/at the end of the line.
    cm.cursor_x = 2;
    cm.cursor_y = 2;
    cm.scroll_offset = 0;
    try testing.expect(cm.searchBackward(&g, testing.allocator, "ba"));
    try testing.expectEqual(@as(u32, 0), cm.cursor_x);
    try testing.expectEqual(@as(u32, 2), cm.cursor_y);
}

test "searchBackward does not match past the cursor inside a wrapped line — bug #281" {
    var cm = CopyMode.init(.vi);
    // "foobar" wrapped over lines 0-1, with the cursor on the continuation
    // line at column 1 (logical cell 4). Searching backward for "ar" (logical
    // cell 4, AT the cursor) must not match in pass 1 — but the cyclic wrap
    // (bug #619, mirroring tmux's search_jump wrap recursion re-searching
    // the original line whole) lands back on it. "oo" (cell 1) matches in
    // pass 1 as before.
    var g = try Grid.init(testing.allocator, 3, 3);
    defer g.deinit();

    g.writeChar(0, 0, 'f');
    g.writeChar(1, 0, 'o');
    g.writeChar(2, 0, 'o');
    g.getLineMut(0).wrapped = true;

    g.writeChar(0, 1, 'b');
    g.writeChar(1, 1, 'a');
    g.writeChar(2, 1, 'r');

    cm.cursor_x = 1;
    cm.cursor_y = 1;
    try testing.expect(cm.searchBackward(&g, testing.allocator, "ar"));
    try testing.expectEqual(@as(u32, 1), cm.cursor_x);
    try testing.expectEqual(@as(u32, 1), cm.cursor_y);

    cm.cursor_x = 1;
    cm.cursor_y = 1;
    cm.scroll_offset = 0;
    try testing.expect(cm.searchBackward(&g, testing.allocator, "oo"));
    try testing.expectEqual(@as(u32, 1), cm.cursor_x);
    try testing.expectEqual(@as(u32, 0), cm.cursor_y);
}

test "searchBackward wraps into the cursor line segment at/after the cursor — bug #619" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 3);
    defer g.deinit();

    const word = "foo bar";
    for (word, 0..) |ch, x| g.writeChar(@intCast(x), 0, ch);

    // Cursor on 'b' (col 4): the only "bar" match starts AT the cursor, so
    // pass 1 misses it and the wrap must land back on it.
    cm.cursor_x = 4;
    cm.cursor_y = 0;
    try testing.expect(cm.searchBackward(&g, testing.allocator, "bar"));
    try testing.expectEqual(@as(u32, 4), cm.cursor_x);
    try testing.expectEqual(@as(u32, 0), cm.cursor_y);

    // From col 0 the wrap still finds the (only) match ahead on the line.
    cm.cursor_x = 0;
    cm.cursor_y = 0;
    try testing.expect(cm.searchBackward(&g, testing.allocator, "bar"));
    try testing.expectEqual(@as(u32, 4), cm.cursor_x);
}

test "searchForward tolerates inconsistent history state — bug #293" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 3);
    defer g.deinit();

    g.writeChar(0, 0, 'A');
    try g.scrollUp();

    // Corrupt the history ring state so history_start exceeds items.len (the
    // transient condition historyLen() was written to guard against). The
    // search must not underflow-panic and must simply find nothing.
    g.history_start = g.history.items.len + 5;

    cm.cursor_x = 0;
    cm.cursor_y = 0;
    const found = cm.searchForward(&g, testing.allocator, "nomatch");
    try testing.expect(!found);

    // Restore a consistent history_start so grid.deinit() can free its lines.
    g.history_start = 0;
}

test "copy_mode getCellAtOffset with wrapped history ring buffer (history_start > 0)" {
    var g = try Grid.initWithLimit(testing.allocator, 10, 3, 5);
    defer g.deinit();

    // Fill 5 lines of initial content and scroll into history
    for ("ABCDE") |ch| {
        g.writeChar(0, 0, @intCast(ch));
        try g.scrollUp();
    }
    try testing.expectEqual(@as(usize, 5), g.historyLen());
    try testing.expectEqual(@as(usize, 0), g.history_start);

    // Push 3 more lines to wrap the ring buffer: 'F', 'G', 'H'
    for ("FGH") |ch| {
        g.writeChar(0, 0, @intCast(ch));
        try g.scrollUp();
    }
    // Ring buffer now has history_start = 3, live history: 'D', 'E', 'F', 'G', 'H'
    try testing.expectEqual(@as(usize, 5), g.historyLen());
    try testing.expectEqual(@as(usize, 3), g.history_start);

    var cm = CopyMode.init(.vi);
    // When scroll_offset = 1: top row (screen_y=0) should show newest history line 'H'
    try testing.expectEqual(@as(u21, 'H'), cm.getCellAtOffset(&g, 0, 0, 1).char);
    // When scroll_offset = 2: top row should show 'G'
    try testing.expectEqual(@as(u21, 'G'), cm.getCellAtOffset(&g, 0, 0, 2).char);
    // When scroll_offset = 3: top row should show 'F'
    try testing.expectEqual(@as(u21, 'F'), cm.getCellAtOffset(&g, 0, 0, 3).char);
    // When scroll_offset = 4: top row should show 'E'
    try testing.expectEqual(@as(u21, 'E'), cm.getCellAtOffset(&g, 0, 0, 4).char);
    // When scroll_offset = 5: top row should show 'D' (oldest live history line)
    try testing.expectEqual(@as(u21, 'D'), cm.getCellAtOffset(&g, 0, 0, 5).char);
}

test "placeCursorAtLogical clamps tall rewrapped hits to the viewport — bug #469" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 4, 3);
    defer g.deinit();

    // A logical line far beyond the viewport must land on the last row,
    // never past it, with no scroll offset.
    cm.placeCursorAtLogical(&g, 100, 500);
    try testing.expectEqual(@as(u32, 0), cm.scroll_offset);
    try testing.expect(cm.cursor_y < g.height);
    try testing.expectEqual(@as(u32, g.height - 1), cm.cursor_y);
    try testing.expect(cm.cursor_x < g.width);
}

test "extreme i64 offsets degrade to empty cells instead of trapping — bug #470" {
    var cm = CopyMode.init(.vi);
    var g = try Grid.init(testing.allocator, 10, 3);
    defer g.deinit();

    g.writeChar(0, 0, 'A');
    // INT64_MIN negation and huge positive offsets must not trap.
    try testing.expectEqual(@as(u21, 0), cm.getCellAtY_i64(&g, 0, std.math.minInt(i64)).char);
    try testing.expectEqual(@as(u21, 0), cm.getCellAtY_i64(&g, 0, std.math.maxInt(i64)).char);
    try testing.expect(!cm.isLineWrappedY_i64(&g, std.math.minInt(i64)));
}
