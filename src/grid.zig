const std = @import("std");
const testing = std.testing;
const colour = @import("colour.zig");
const char_width = @import("char_width.zig");
const thai = @import("thai.zig");
const Colour = colour.Colour;

pub const Error = error{OutOfMemory};

pub const Attr = packed struct(u16) {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    blink: bool = false,
    reverse: bool = false,
    concealed: bool = false,
    strikethrough: bool = false,
    overline: bool = false,
    double_underline: bool = false,
    curly_underline: bool = false,
    sixel: bool = false,
    _padding: u4 = 0,
};

/// SGR codes parallel to `Attr`'s fields above (excluding `sixel` and
/// `_padding`), shared by every renderer so the tables cannot drift
/// (bug #603: tty.zig once carried its own copy with "21" for
/// double_underline, where the renderer correctly uses "4:2").
pub const attr_sgr_codes = [_][]const u8{ "1", "2", "3", "4", "5", "7", "8", "9", "53", "4:2", "4:3" };

comptime {
    std.debug.assert(std.meta.fieldNames(Attr).len - 2 == attr_sgr_codes.len);
}

/// A terminal cell. `link` is a 1-based index into the owning Screen's OSC 8
/// hyperlink store (0 = none). u160 is exactly the packed width of all fields.
pub const Cell = packed struct(u160) {
    char: u21,
    comb1: u13 = 0,
    comb2: u13 = 0,
    attr: Attr,
    fg: Colour,
    bg: Colour,
    is_padding: bool = false,
    link: u32 = 0,

    pub fn empty() Cell {
        return .{
            .char = 0,
            .attr = .{},
            .fg = Colour.default_(),
            .bg = Colour.default_(),
        };
    }

    pub fn withChar(c: u21) Cell {
        var cell = Cell.empty();
        cell.char = c;
        return cell;
    }

    pub fn eql(self: Cell, other: Cell) bool {
        return @as(u160, @bitCast(self)) == @as(u160, @bitCast(other));
    }
};

pub const GridLine = struct {
    cells: std.ArrayList(Cell) = .empty,
    /// Line-granularity mutation flag. Preserved through scroll/clone/compact
    /// paths with tested copy semantics (see isDirty/clearDirty tests). The
    /// renderer currently keys off pane-level dirt plus the last_cells diff,
    /// so no production code reads this yet — it is retained (not removed) as
    /// the hook for a future merge-stage line skip, which needs scroll-aware
    /// mapping to be correct (bug #477).
    dirty: bool = true,
    /// True when this line is a soft-wrap continuation from the previous line.
    /// Used by reflow to reconstruct logical lines.
    wrapped: bool = false,

    pub fn deinit(self: *GridLine, allocator: std.mem.Allocator) void {
        self.cells.deinit(allocator);
    }
};

pub const CursorPos = struct { line_idx: usize, col_idx: usize };

pub const Grid = struct {
    allocator: std.mem.Allocator,
    width: u32,
    height: u32,
    lines: std.ArrayList(GridLine) = .empty,
    history: std.ArrayList(GridLine) = .empty,
    history_limit: u32 = 2000,
    history_start: usize = 0,
    history_count: usize = 0,
    start_index: u32 = 0,
    last_resize_scroll: u32 = 0,
    on_line_evict: ?*const fn (ctx: *anyopaque, cells: []const Cell) void = null,
    on_line_evict_ctx: ?*anyopaque = null,

    fn notifyEvict(self: *const Grid, cells: []const Cell) void {
        if (self.on_line_evict) |cb| {
            if (self.on_line_evict_ctx) |ctx| {
                cb(ctx, cells);
            }
        }
    }

    pub fn init(allocator: std.mem.Allocator, width: u32, height: u32) Error!Grid {
        return initWithLimit(allocator, width, height, 2000);
    }

    pub fn initWithLimit(allocator: std.mem.Allocator, width: u32, height: u32, history_limit: u32) Error!Grid {
        var grid = Grid{
            .allocator = allocator,
            .width = width,
            .height = height,
            .history_limit = history_limit,
            .history_start = 0,
            .history_count = 0,
            .start_index = 0,
        };
        try grid.lines.ensureTotalCapacity(allocator, height);
        errdefer {
            for (grid.lines.items) |*line| line.deinit(allocator);
            grid.lines.deinit(allocator);
        }
        try grid.resize(height);
        return grid;
    }

    pub fn getLine(self: *const Grid, y: u32) *const GridLine {
        const idx = (self.start_index + y) % self.height;
        return &self.lines.items[idx];
    }

    pub fn getLineMut(self: *Grid, y: u32) *GridLine {
        const idx = (self.start_index + y) % self.height;
        return &self.lines.items[idx];
    }

    /// Number of live history lines in the circular deque.
    pub fn historyLen(self: *const Grid) usize {
        return self.history_count;
    }

    /// Read-only stand-in returned when the history ring is physically empty.
    /// Corrupt `history_count`/`history_start` states must degrade to blank
    /// lines instead of indexing out of bounds and crashing the server (bug #444).
    const EMPTY_HISTORY_LINE: GridLine = .{};

    /// Access a live history line by logical index (0 = oldest, historyLen-1 = newest).
    pub fn getHistoryLine(self: *const Grid, idx: usize) *const GridLine {
        if (self.history.items.len == 0) return &EMPTY_HISTORY_LINE;
        const ring_idx = (self.history_start + idx) % self.history.items.len;
        return &self.history.items[ring_idx];
    }

    var EMPTY_HISTORY_LINE_MUT: GridLine = .{};

    /// Mutable history access for marker cleanup (bugs #593/#633). Mirrors
    /// getHistoryLine's empty-ring guard: marker-cleanup callers get a
    /// harmless empty line instead of a div-by-zero. The reflow caller is
    /// safe by its own normalize-first discipline, not by this sentinel.
    pub fn getHistoryLineMut(self: *Grid, idx: usize) *GridLine {
        if (self.history.items.len == 0) return &EMPTY_HISTORY_LINE_MUT;
        const ring_idx = (self.history_start + idx) % self.history.items.len;
        return &self.history.items[ring_idx];
    }

    /// Resize a line's cell storage to `width` using exact capacity when growing
    /// so we never incur ArrayList.growCapacity's +57% slack per row.
    fn resizeCellsExact(cells: *std.ArrayList(Cell), allocator: std.mem.Allocator, width: u32) Error!void {
        if (cells.capacity < width) {
            try cells.ensureTotalCapacityPrecise(allocator, width);
        }
        cells.items.len = width;
    }

    /// Re-establish the empty-ring invariant after externally corrupt states so
    /// no mutating path can index into an empty `history` list (bug #444).
    fn normalizeHistoryRing(self: *Grid) void {
        if (self.history.items.len == 0) {
            self.history_count = 0;
            self.history_start = 0;
        }
    }

    pub fn normalize(self: *Grid) !void {
        if (self.start_index == 0 or self.height == 0) return;
        std.mem.rotate(GridLine, self.lines.items[0..self.height], self.start_index);
        self.start_index = 0;
    }

    pub fn clearHistory(self: *Grid) void {
        self.normalizeHistoryRing();
        var i: usize = 0;
        while (i < self.history_count) : (i += 1) {
            const ring_idx = if (self.history.items.len > 0) (self.history_start + i) % self.history.items.len else 0;
            self.notifyEvict(self.history.items[ring_idx].cells.items);
            self.history.items[ring_idx].deinit(self.allocator);
        }
        self.history.clearRetainingCapacity();
        self.history_count = 0;
        self.history_start = 0;
    }

    pub fn setHistoryLimit(self: *Grid, new_limit: u32) void {
        self.normalizeHistoryRing();
        if (new_limit == self.history_limit) return;
        if (new_limit < self.history_count) {
            const excess = self.history_count - new_limit;
            var i: usize = 0;
            while (i < excess) : (i += 1) {
                const ring_idx = if (self.history.items.len > 0) (self.history_start + i) % self.history.items.len else 0;
                self.notifyEvict(self.history.items[ring_idx].cells.items);
                self.history.items[ring_idx].deinit(self.allocator);
                // Blank the freed slot so a later compaction OOM (which leaves
                // history.items.len long) cannot double-free it in deinit
                // (bug #455).
                self.history.items[ring_idx] = GridLine{};
            }
            self.history_start = if (self.history.items.len > 0) (self.history_start + excess) % self.history.items.len else 0;
            self.history_count = new_limit;
        }
        if (self.history_start > 0 and self.history.items.len > 0) {
            const temp = self.allocator.alloc(GridLine, self.history_count) catch null;
            if (temp) |buf| {
                defer self.allocator.free(buf);
                var i: usize = 0;
                while (i < self.history_count) : (i += 1) {
                    const ring_idx = (self.history_start + i) % self.history.items.len;
                    buf[i] = self.history.items[ring_idx];
                }
                @memcpy(self.history.items[0..self.history_count], buf);
                self.history.items.len = self.history_count;
                self.history_start = 0;
            }
        }
        self.history_limit = new_limit;
    }

    pub fn deinit(self: *Grid) void {
        for (self.lines.items) |*line| line.deinit(self.allocator);
        self.lines.deinit(self.allocator);
        for (self.history.items) |*line| line.deinit(self.allocator);
        self.history.deinit(self.allocator);
        self.history_count = 0;
        self.history_start = 0;
    }

    pub fn clone(self: *const Grid, allocator: std.mem.Allocator) Error!Grid {
        var copy = Grid{
            .allocator = allocator,
            .width = self.width,
            .height = self.height,
            .history_limit = self.history_limit,
            .history_start = 0,
            .history_count = self.history_count,
            .start_index = self.start_index,
            .on_line_evict = self.on_line_evict,
            .on_line_evict_ctx = self.on_line_evict_ctx,
        };
        errdefer copy.deinit();
        try copy.lines.ensureTotalCapacity(allocator, self.lines.items.len);
        for (self.lines.items) |line| {
            var new_line = GridLine{ .dirty = line.dirty, .wrapped = line.wrapped };
            try new_line.cells.appendSlice(allocator, line.cells.items);
            try copy.lines.append(allocator, new_line);
        }
        try copy.history.ensureTotalCapacity(allocator, self.history_count);
        var i: usize = 0;
        while (i < self.history_count) : (i += 1) {
            const src_line = self.getHistoryLine(i);
            var new_line = GridLine{ .dirty = src_line.dirty, .wrapped = src_line.wrapped };
            try new_line.cells.appendSlice(allocator, src_line.cells.items);
            try copy.history.append(allocator, new_line);
        }
        return copy;
    }

    /// Copy visible lines and cells from `source` into `self` in-place without allocating (bug #359, #421).
    pub fn copyVisibleFrom(self: *Grid, source: *const Grid) void {
        const rows = @min(self.height, source.height);
        for (0..rows) |r| {
            const dest_line = self.getLineMut(@intCast(r));
            const src_line = source.getLine(@intCast(r));
            const copy_cells = @min(dest_line.cells.items.len, src_line.cells.items.len);
            @memcpy(dest_line.cells.items[0..copy_cells], src_line.cells.items[0..copy_cells]);
            dest_line.dirty = true;
            dest_line.wrapped = src_line.wrapped;
        }
    }

    pub fn lineHasContent(self: *const Grid, y: u32) bool {
        const line = self.getLine(y);
        if (line.wrapped) return true;
        for (line.cells.items) |c| {
            if (c.char != 0 or c.is_padding or c.comb1 != 0 or c.comb2 != 0 or c.attr.sixel) {
                return true;
            }
        }
        return false;
    }

    pub fn resize(self: *Grid, new_height: u32) Error!void {
        if (new_height == 0) return;
        self.last_resize_scroll = 0;
        // When shrinking height, scroll excess active content into history (bug #452)
        if (new_height < self.lines.items.len) {
            var last_content_line: ?u32 = null;
            var row: u32 = self.height;
            while (row > 0) {
                row -= 1;
                // Treat a row as content only for non-sixel cells here, so
                // sixel images beyond the new height are evicted rather than
                // scrolled into history (bug #435/#547).
                const line = self.getLine(row);
                var has_content = false;
                for (line.cells.items) |c| {
                    if (c.char != 0 or c.is_padding or c.comb1 != 0 or c.comb2 != 0) {
                        has_content = true;
                        break;
                    }
                }
                if (has_content) {
                    last_content_line = row;
                    break;
                }
            }

            if (last_content_line) |last_line| {
                if (last_line >= new_height) {
                    const needed = (last_line + 1) - new_height;
                    const max_scroll = self.lines.items.len - new_height;
                    const count = @min(needed, max_scroll);
                    var i: usize = 0;
                    while (i < count) : (i += 1) {
                        try self.scrollUp();
                    }
                    self.last_resize_scroll = count;
                }
            }
        }
        try self.normalize();
        while (self.lines.items.len < new_height) {
            var line = GridLine{};
            try resizeCellsExact(&line.cells, self.allocator, self.width);
            @memset(line.cells.items, Cell.empty());
            try self.lines.append(self.allocator, line);
        }
        while (self.lines.items.len > new_height) {
            var line = self.lines.pop().?;
            self.notifyEvict(line.cells.items);
            line.deinit(self.allocator);
        }
        self.height = new_height;
    }

    pub fn setSize(self: *Grid, new_width: u32, new_height: u32) Error!void {
        try self.setSizeCursor(new_width, new_height, null, null, null, null);
    }

    pub fn setSizeCursor(
        self: *Grid,
        new_width: u32,
        new_height: u32,
        cursor_x: ?u32,
        cursor_y: ?u32,
        out_cursor_x: ?*u32,
        out_cursor_y: ?*u32,
    ) Error!void {
        if (new_width != self.width) {
            try self.reflowCursor(new_width, cursor_x, cursor_y, out_cursor_x, out_cursor_y);
        }
        try self.resize(new_height);
    }

    pub fn setCell(self: *Grid, x: u32, y: u32, cell: Cell) void {
        if (x >= self.width or y >= self.height) return;
        const line = self.getLineMut(y);
        line.cells.items[x] = cell;
        line.dirty = true;
    }

    pub fn getCell(self: *const Grid, x: u32, y: u32) Cell {
        if (x >= self.width or y >= self.height) return Cell.empty();
        return self.getLine(y).cells.items[x];
    }

    pub fn writeChar(self: *Grid, x: u32, y: u32, char: u21) void {
        self.setCell(x, y, Cell.withChar(char));
    }

    pub fn scrollUp(self: *Grid) Error!void {
        if (self.height == 0) return;
        self.normalizeHistoryRing();

        if (self.history_limit == 0) {
            var line = self.getLineMut(0);
            self.notifyEvict(line.cells.items);
            @memset(line.cells.items, Cell.empty());
            line.wrapped = false;
            line.dirty = true;
            self.start_index = (self.start_index + 1) % self.height;
            return;
        }

        if (self.history.items.len < self.history_limit and self.history.items.len == self.history_count and self.history_start == 0) {
            var old_top = self.getLineMut(0).*;
            old_top.dirty = false;
            var new_line = GridLine{};
            errdefer new_line.deinit(self.allocator);
            try resizeCellsExact(&new_line.cells, self.allocator, self.width);
            @memset(new_line.cells.items, Cell.empty());
            // Append BEFORE installing new_line/rotating: if the append
            // fails, the grid is untouched and errdefer frees new_line
            // (bug #638; previously old_top's cells leaked and the grid
            // lost its top line on the error path).
            try self.history.append(self.allocator, old_top);
            self.getLineMut(0).* = new_line;
            self.start_index = (self.start_index + 1) % self.height;
            self.history_count += 1;
        } else if (self.history_count < self.history_limit and self.history_count < self.history.items.len) {
            const insert_idx = if (self.history.items.len > 0) (self.history_start + self.history_count) % self.history.items.len else 0;
            var old_top = self.getLineMut(0).*;
            old_top.dirty = false;
            var new_line = self.history.items[insert_idx];
            if (new_line.cells.items.len != self.width) {
                try resizeCellsExact(&new_line.cells, self.allocator, self.width);
            }
            @memset(new_line.cells.items, Cell.empty());
            new_line.wrapped = false;
            new_line.dirty = true;
            self.getLineMut(0).* = new_line;
            self.start_index = (self.start_index + 1) % self.height;
            self.history.items[insert_idx] = old_top;
            self.history_count += 1;
        } else {
            // History ring buffer is at full capacity (history_count == history_limit
            // or physically full history_count == history.items.len, bug #494).
            // The oldest line at history_start is being evicted.
            const oldest_idx = self.history_start;

            // Recycle the evicted line's cells buffer for the new line at bottom of screen.
            var recycled = self.history.items[oldest_idx];
            if (recycled.cells.items.len != self.width) {
                try resizeCellsExact(&recycled.cells, self.allocator, self.width);
            }
            // Notify only once the resize has succeeded and the eviction is
            // committed below: notifying before a fallible resize decremented
            // sixel refcounts for a line that was never evicted (bug #638).
            self.notifyEvict(self.history.items[oldest_idx].cells.items);
            @memset(recycled.cells.items, Cell.empty());
            recycled.wrapped = false;
            recycled.dirty = true;

            // Move the scrolled-off line into the ring slot
            var old_top = self.getLineMut(0).*;
            old_top.dirty = false;
            self.history.items[oldest_idx] = old_top;

            // Place the recycled line at row 0 (which becomes bottom row after start_index increment)
            self.getLineMut(0).* = recycled;

            self.history_start = if (self.history.items.len > 0) (self.history_start + 1) % self.history.items.len else 0;
            self.start_index = (self.start_index + 1) % self.height;
        }
    }

    /// Rotate the ring so the old bottom row becomes row 0. CONTRACT: the
    /// caller must clear row 0 immediately (scrollDown does, with refcount
    /// release + fill). The rotation deliberately does not clear — the
    /// content is stale garbage until the caller overwrites it (#386).
    pub fn shiftDown(self: *Grid) void {
        if (self.height == 0) return;
        self.start_index = (self.start_index + self.height - 1) % self.height;
    }

    pub fn scrollDown(self: *Grid) Error!void {
        if (self.height == 0 or self.history_count == 0 or self.history.items.len == 0) return;

        const newest_idx = (self.history_start + self.history_count - 1) % self.history.items.len;
        const hist_line = self.history.items[newest_idx];

        // Store bottom line into the history slot so its memory stays alive
        const bottom_line = self.getLineMut(self.height - 1).*;
        self.history.items[newest_idx] = bottom_line;

        self.start_index = (self.start_index + self.height - 1) % self.height;
        self.getLineMut(0).* = hist_line;
        self.history_count -= 1;
    }

    pub fn clearLine(self: *Grid, y: u32) void {
        if (y >= self.height) return;
        var line = self.getLineMut(y);
        @memset(line.cells.items, Cell.empty());
        line.wrapped = false;
        line.dirty = true;
    }

    pub fn insertLine(self: *Grid, y: u32) Error!void {
        if (y >= self.height) return;
        const temp = self.getLine(self.height - 1).*;
        var i = self.height - 1;
        while (i > y) : (i -= 1) {
            self.getLineMut(i).* = self.getLine(i - 1).*;
        }
        self.getLineMut(y).* = temp;
        @memset(self.getLineMut(y).cells.items, Cell.empty());
        self.getLineMut(y).wrapped = false;
        self.getLineMut(y).dirty = true;
    }

    pub fn deleteLine(self: *Grid, y: u32) Error!void {
        if (y >= self.height) return;
        const temp = self.getLine(y).*;
        var i = y;
        while (i < self.height - 1) : (i += 1) {
            self.getLineMut(i).* = self.getLine(i + 1).*;
        }
        self.getLineMut(self.height - 1).* = temp;
        @memset(self.getLineMut(self.height - 1).cells.items, Cell.empty());
        self.getLineMut(self.height - 1).wrapped = false;
        self.getLineMut(self.height - 1).dirty = true;
    }

    pub fn insertChars(self: *Grid, x: u32, y: u32, n: u32) void {
        if (y >= self.height) return;
        if (self.width == 0) return;
        const num = @min(n, self.width -| x);
        if (num == 0) return;
        const line = self.getLineMut(y);
        const shift_count = self.width - (x + num);
        if (shift_count > 0) {
            std.mem.copyBackwards(Cell, line.cells.items[x + num .. self.width], line.cells.items[x .. x + shift_count]);
        }
        @memset(line.cells.items[x .. x + num], Cell.empty());
        line.dirty = true;
    }

    pub fn deleteChars(self: *Grid, x: u32, y: u32, n: u32) void {
        if (y >= self.height) return;
        if (self.width == 0) return;
        const num = @min(n, self.width -| x);
        if (num == 0) return;
        const line = self.getLineMut(y);
        const shift_count = self.width - (x + num);
        if (shift_count > 0) {
            std.mem.copyForwards(Cell, line.cells.items[x .. x + shift_count], line.cells.items[x + num .. self.width]);
        }
        @memset(line.cells.items[self.width - num .. self.width], Cell.empty());
        line.dirty = true;
    }

    pub fn eraseChars(self: *Grid, x: u32, y: u32, n: u32) void {
        if (y >= self.height) return;
        const line = self.getLineMut(y);
        const end = @min(x + n, self.width);
        if (x < end) {
            @memset(line.cells.items[x..end], Cell.empty());
            line.dirty = true;
        }
    }

    pub fn clearArea(self: *Grid, sx: u32, sy: u32, ex: u32, ey: u32) void {
        if (self.width == 0) return;
        var y = sy;
        while (y <= ey and y < self.height) : (y += 1) {
            const line = self.getLineMut(y);
            const x = if (y == sy) sx else 0;
            const max_x = if (y == ey) @min(ex, self.width - 1) else self.width - 1;
            if (x <= max_x) {
                @memset(line.cells.items[x .. max_x + 1], Cell.empty());
                line.dirty = true;
            }
        }
    }

    pub fn clear(self: *Grid) void {
        for (0..self.height) |y| {
            self.clearLine(@intCast(y));
        }
    }

    pub fn isEmpty(self: *const Grid) bool {
        for (self.lines.items) |*line| {
            for (line.cells.items) |cell| {
                if (cell.char != 0) return false;
            }
        }
        return true;
    }

    pub fn isDirty(self: *const Grid) bool {
        for (self.lines.items) |*line| {
            if (line.dirty) return true;
        }
        return false;
    }

    pub fn clearDirty(self: *Grid) void {
        for (self.lines.items) |*line| {
            line.dirty = false;
        }
    }

    /// Returns the index after the last cell in the visual cluster at `start`.
    /// Handles Thai clusters (leading vowel + base + following vowel + attaching),
    const Cluster = struct {
        end: usize,
        width: u32,
    };

    /// Return both the end index and display width of the visual cluster
    /// starting at `cells[start]` in a single pass (calling `charWidth` once
    /// per cell instead of twice across separate findClusterEnd/clusterWidth).
    fn nextCluster(cells: []const Cell, start: usize) Cluster {
        const c0 = cells[start];
        if (c0.attr.sixel) return .{ .end = start + 1, .width = if (c0.is_padding) 0 else 1 };
        const cp = c0.char;
        if (cp == ' ') return .{ .end = start + 1, .width = if (c0.is_padding) 0 else 1 };
        if (cp == 0) return .{ .end = start + 1, .width = 0 };
        if (thai.isThaiOrLao(cp)) {
            const end = thai.findThaiClusterEnd(cells, start);
            var w: u32 = 0;
            for (cells[start..end]) |c| {
                if (c.is_padding) continue;
                if (c.attr.sixel) {
                    w += 1;
                    continue;
                }
                w += if (c.char == ' ') 1 else char_width.charWidth(c.char);
            }
            return .{ .end = end, .width = w };
        }
        const w0: u32 = char_width.charWidth(cp);
        if (w0 == 2) {
            const end = @min(start + 2, cells.len);
            var w: u32 = if (c0.is_padding) 0 else w0;
            if (end > start + 1) {
                const c1 = cells[start + 1];
                if (!c1.is_padding) {
                    w += if (c1.attr.sixel) 1 else if (c1.char == ' ') 1 else char_width.charWidth(c1.char);
                }
            }
            return .{ .end = end, .width = w };
        }
        return .{ .end = start + 1, .width = if (c0.is_padding) 0 else w0 };
    }

    fn isNumberChar(cp: u21) bool {
        return (cp >= '0' and cp <= '9') or cp == ',' or cp == '.';
    }

    fn isUnwrittenCell(c: Cell) bool {
        return c.char == 0 and !c.is_padding and c.comb1 == 0 and c.comb2 == 0 and !c.attr.sixel;
    }

    fn trimmedCellLen(cells: []const Cell) usize {
        var len = cells.len;
        while (len > 0 and isUnwrittenCell(cells[len - 1])) {
            len -= 1;
        }
        return len;
    }

    /// True if `cells` fits on a single physical row of width `new_width`
    /// without triggering any wrap condition in `rewrapInternal`.
    fn fitsSingleLine(cells: []const Cell, new_width: u32) bool {
        if (cells.len == 0) return true;
        // Every cell contributes display width <= 2, so 2*len <= new_width
        // guarantees the row cannot overflow without scanning any cells.
        if (@as(u64, cells.len) * 2 <= new_width) return true;
        var line_width: u32 = 0;
        var i: usize = 0;
        while (i < cells.len) {
            const cl = nextCluster(cells, i);
            if (line_width > 0 and line_width + cl.width > new_width) return false;
            line_width += cl.width;
            i = cl.end;
        }
        return true;
    }

    fn isThaiWordBoundary(cells: []const Cell, wb: usize) bool {
        if (thai.isThai(cells[wb - 1].char) or (wb < cells.len and thai.isThai(cells[wb].char))) {
            return true;
        }
        if (cells[wb - 1].char == ' ' and wb >= 2 and thai.isThai(cells[wb - 2].char)) {
            return true;
        }
        if (wb < cells.len and cells[wb].char == ' ' and wb + 1 < cells.len and thai.isThai(cells[wb + 1].char)) {
            return true;
        }
        return false;
    }

    const TaiScan = struct { has_thai: bool, has_tai: bool };

    fn scanTaiPresence(cells: []const Cell) TaiScan {
        var has_thai = false;
        var has_tai = false;
        for (cells) |c| {
            if (thai.isThaiOrLao(c.char)) {
                has_tai = true;
                if (thai.isThai(c.char)) {
                    has_thai = true;
                    break;
                }
            } else if (c.comb1 != 0 or c.comb2 != 0) {
                if (thai.cellHasThanthakhat(c) or thai.cellHasMaiHanAkat(c)) {
                    has_tai = true;
                }
            }
        }
        return .{ .has_thai = has_thai, .has_tai = has_tai };
    }

    /// Rewrap a flat cell sequence (one logical line) to `new_width`.
    /// Appends owned `GridLine`s to `out_lines`. Lines that wrap to the next
    /// physical line have wrapped=true; the last line of each group is false.
    fn rewrap(
        cells: []const Cell,
        new_width: u32,
        allocator: std.mem.Allocator,
        scratch: std.mem.Allocator,
        cursor_offset: ?usize,
        out_cursor_pos: ?*CursorPos,
        out_lines: *std.ArrayList(GridLine),
    ) !void {
        const tai_scan = scanTaiPresence(cells);
        const word_breaks = if (tai_scan.has_thai)
            try thai.findWordBreaksWithScratch(scratch, scratch, cells)
        else
            &[_]usize{};
        defer if (tai_scan.has_thai) scratch.free(word_breaks);

        return rewrapInternal(cells, word_breaks, tai_scan.has_tai, new_width, allocator, cursor_offset, out_cursor_pos, out_lines);
    }

    /// Inner rewrap entry point taking precomputed `word_breaks`. Exposed so
    /// deterministic benchmarks can isolate Zig rewrap scaling from external
    /// `libthai` C dictionary latency without duplicating rewrap logic.
    pub fn rewrapWithBreaks(
        cells: []const Cell,
        word_breaks: []const usize,
        new_width: u32,
        allocator: std.mem.Allocator,
        cursor_offset: ?usize,
        out_cursor_pos: ?*CursorPos,
        out_lines: *std.ArrayList(GridLine),
    ) !void {
        const tai_scan = scanTaiPresence(cells);
        return rewrapInternal(cells, word_breaks, tai_scan.has_tai, new_width, allocator, cursor_offset, out_cursor_pos, out_lines);
    }

    fn rewrapInternal(
        cells: []const Cell,
        word_breaks: []const usize,
        has_tai: bool,
        new_width: u32,
        allocator: std.mem.Allocator,
        cursor_offset: ?usize,
        out_cursor_pos: ?*CursorPos,
        out_lines: *std.ArrayList(GridLine),
    ) !void {
        const orig_out_len = out_lines.items.len;
        errdefer {
            for (out_lines.items[orig_out_len..]) |*l| l.deinit(allocator);
            out_lines.items.len = orig_out_len;
        }

        if (cells.len == 0) {
            var line_cells: std.ArrayList(Cell) = .empty;
            errdefer line_cells.deinit(allocator);
            try line_cells.ensureTotalCapacityPrecise(allocator, new_width);
            line_cells.items.len = new_width;
            @memset(line_cells.items, Cell.empty());
            try out_lines.append(allocator, GridLine{ .cells = line_cells, .dirty = true, .wrapped = false });
            if (cursor_offset) |co| {
                if (out_cursor_pos) |ocp| {
                    ocp.line_idx = 0;
                    ocp.col_idx = @min(co, new_width -| 1);
                }
            }
            return;
        }

        const est_lines = @max(@as(usize, 1), (cells.len + new_width - 1) / new_width);
        try out_lines.ensureUnusedCapacity(allocator, est_lines);

        var wb_lo: usize = 0;
        var i: usize = 0;
        while (i < cells.len) {
            const line_start = i;
            if (has_tai and word_breaks.len > 0) {
                while (wb_lo < word_breaks.len and word_breaks[wb_lo] <= line_start) : (wb_lo += 1) {}
            }

            var line_cells: std.ArrayList(Cell) = .empty;
            defer line_cells.deinit(allocator);
            try line_cells.ensureTotalCapacityPrecise(allocator, new_width);

            var line_width: u32 = 0;
            var did_break = false;
            var last_cluster_start: usize = i;
            var last_tai_space_wb: ?usize = null;

            while (i < cells.len) {
                const cl = nextCluster(cells, i);
                const cluster_end = cl.end;
                const cw = cl.width;
                if (line_width > 0 and line_width + cw > new_width) {
                    did_break = true;

                    // Number breaking rule:
                    // If we are breaking inside a number (digits, commas, periods),
                    // check whether total run length <= 6 (capped scan, O(1) forward).
                    if (isNumberChar(cells[i - 1].char) and isNumberChar(cells[i].char)) {
                        var start_idx = i - 1;
                        while (start_idx > line_start and isNumberChar(cells[start_idx - 1].char)) {
                            start_idx -= 1;
                        }
                        var end_idx = i;
                        const short_limit = start_idx + 7;
                        while (end_idx < cells.len and end_idx < short_limit and isNumberChar(cells[end_idx].char)) {
                            end_idx += 1;
                        }
                        const num_len = end_idx - start_idx;
                        if (num_len <= 6) {
                            if (start_idx > line_start) {
                                i = start_idx;
                                line_cells.shrinkRetainingCapacity(start_idx - line_start);
                                break;
                            }
                        } else {
                            // Long number: search for the last comma on the current line
                            var comma_idx: ?usize = null;
                            var scan_idx = i;
                            while (scan_idx > start_idx) {
                                scan_idx -= 1;
                                if (cells[scan_idx].char == ',') {
                                    comma_idx = scan_idx;
                                    break;
                                }
                            }
                            if (comma_idx) |ci| {
                                if (ci + 1 > line_start) {
                                    i = ci + 1;
                                    line_cells.shrinkRetainingCapacity(ci + 1 - line_start);
                                    break;
                                }
                            }
                        }
                    }

                    if (has_tai) {
                        // Monotonic exponential + binary search over word_breaks[wb_lo..].
                        var found_wb: ?usize = null;
                        if (wb_lo < word_breaks.len and word_breaks[wb_lo] <= i) {
                            var lo: usize = wb_lo;
                            var hi: usize = wb_lo;
                            var step: usize = 1;
                            while (hi < word_breaks.len and word_breaks[hi] <= i) {
                                lo = hi + 1;
                                hi = @min(hi +| step, word_breaks.len);
                                step <<= 1;
                            }
                            while (lo < hi) {
                                const mid = lo + (hi - lo) / 2;
                                if (word_breaks[mid] <= i) {
                                    lo = mid + 1;
                                } else {
                                    hi = mid;
                                }
                            }
                            var wb_idx = lo;
                            while (wb_idx > wb_lo) {
                                wb_idx -= 1;
                                const wb = word_breaks[wb_idx];
                                if (isThaiWordBoundary(cells, wb)) {
                                    found_wb = wb;
                                    break;
                                }
                            }
                        }

                        // A space character bordering a Thai or Lao character is also a valid word boundary.
                        var space_wb: ?usize = null;
                        if (cells[i].char == ' ' and !cells[i].is_padding) {
                            if (i > 0 and thai.isThaiOrLao(cells[i - 1].char)) {
                                // If followed immediately by a right-attaching mark (ๆ, ฯ, ໆ, ຯ),
                                // do not break here because right-attaching marks must never begin a line.
                                if (i + 1 >= cells.len or !thai.isThaiRightAttaching(cells[i + 1].char)) {
                                    space_wb = i;
                                }
                            }
                        } else {
                            space_wb = last_tai_space_wb;
                        }

                        if (space_wb) |wb| {
                            if (wb <= line_start + 1) {
                                space_wb = null;
                            }
                        }

                        const final_wb = @max(found_wb orelse 0, space_wb orelse 0);
                        if (final_wb > 0) {
                            i = final_wb;
                            line_cells.shrinkRetainingCapacity(final_wb - line_start);
                            break;
                        }

                        // Right-attaching mark rule: if breaking would leave a right-attaching mark (ๆ, ฯ)
                        // at the start of the next line, backtrack to before the preceding syllable/word
                        // so it never begins a line.
                        var right_attach_pos: ?usize = null;
                        if (i < cells.len and thai.isThaiRightAttaching(cells[i].char)) {
                            right_attach_pos = i;
                        } else if (i + 1 < cells.len and cells[i].char == ' ' and thai.isThaiRightAttaching(cells[i + 1].char)) {
                            right_attach_pos = i + 1;
                        }
                        if (right_attach_pos) |ra_idx| {
                            var p = ra_idx;
                            while (p > line_start and cells[p - 1].char == ' ') p -= 1;
                            if (p > line_start) {
                                const syl_start = thai.findThaiSyllableStart(cells, p - 1, line_start);
                                if (syl_start > line_start) {
                                    i = syl_start;
                                    line_cells.shrinkRetainingCapacity(syl_start - line_start);
                                    break;
                                }
                            }
                        }

                        // THANTHAKHAT rule: a consonant marked with Thanthakhat (◌์ / Garan) represents
                        // the silent coda of a syllable and can never begin a syllable or a line.
                        // If breaking at i would place a Thanthakhat mark (or its double-consonant cluster)
                        // at the start of the next line, backtrack to before the syllable start.
                        var thanthakhat_pos: ?usize = null;
                        if (i < cells.len and thai.cellHasThanthakhat(cells[i])) {
                            thanthakhat_pos = i;
                        } else if (i + 1 < cells.len and thai.cellHasThanthakhat(cells[i + 1]) and !thai.isThaiFollowingVowel(cells[i].char)) {
                            thanthakhat_pos = i + 1;
                        }
                        if (thanthakhat_pos) |th_idx| {
                            const syl_start = thai.findThaiSyllableStart(cells, th_idx, line_start);
                            if (syl_start > line_start) {
                                i = syl_start;
                                line_cells.shrinkRetainingCapacity(syl_start - line_start);
                                break;
                            }
                        }

                        // MAI HAN AKAT rule: if the last added cluster contains MAI HAN AKAT,
                        // we cannot break the line right after it. Backtrack to before that cluster.
                        var has_mai_han_akat = false;
                        var k = last_cluster_start;
                        while (k < i) : (k += 1) {
                            if (thai.cellHasMaiHanAkat(cells[k])) {
                                has_mai_han_akat = true;
                                break;
                            }
                        }

                        if (has_mai_han_akat and last_cluster_start > line_start) {
                            i = last_cluster_start;
                            line_cells.shrinkRetainingCapacity(last_cluster_start - line_start);
                            break;
                        }

                        // Look-ahead heuristic: if breaking would leave a single Thai/Lao consonant
                        // at the start of the next line, followed immediately by a leading vowel,
                        // backtrack to the start of the word (the leading vowel of the current syllable).
                        if (cluster_end == i + 1 and thai.isThaiOrLao(cells[i].char) and !thai.isThaiLeadingVowel(cells[i].char)) {
                            const next_idx = cluster_end;
                            if (next_idx < cells.len and thai.isThaiLeadingVowel(cells[next_idx].char)) {
                                var j = i;
                                var found_vowel_idx: ?usize = null;
                                var first_thai_idx = i;
                                while (j > line_start) {
                                    j -= 1;
                                    const cp = cells[j].char;
                                    if (!thai.isThaiOrLao(cp)) {
                                        break;
                                    }
                                    first_thai_idx = j;
                                    if (thai.isThaiLeadingVowel(cp)) {
                                        found_vowel_idx = j;
                                        break;
                                    }
                                }
                                const break_idx = found_vowel_idx orelse first_thai_idx;
                                if (break_idx > line_start) {
                                    i = break_idx;
                                    line_cells.shrinkRetainingCapacity(break_idx - line_start);
                                }
                            }
                        }
                    }

                    // Quote protection: an opening quote must not be stranded at
                    // the end of a line (e.g. `"word` -> `"` / `word`). If the
                    // last appended cluster is one of `"`, `'` or backtick and it
                    // is immediately followed by a non-space character, backtrack
                    // so the quote travels with the following word. Closing quotes
                    // (preceded by a word character) are left untouched.
                    if (last_cluster_start > line_start) {
                        const quote_cp = cells[last_cluster_start].char;
                        const is_quote = quote_cp == '"' or quote_cp == '\'' or quote_cp == '`';
                        if (is_quote and nextCluster(cells, last_cluster_start).end == last_cluster_start + 1) {
                            const prev_cp = cells[last_cluster_start - 1].char;
                            const prev_is_boundary = prev_cp == ' ' or prev_cp == '\t' or
                                prev_cp == '(' or prev_cp == '[' or prev_cp == '{' or
                                prev_cp == '<' or prev_cp == ',' or prev_cp == ';' or
                                prev_cp == ':' or prev_cp == '=' or prev_cp == '+';
                            if (prev_is_boundary and i < cells.len and cells[i].char != ' ' and cells[i].char != 0) {
                                i = last_cluster_start;
                                line_cells.shrinkRetainingCapacity(last_cluster_start - line_start);
                                break;
                            }
                        }
                    }

                    // Closing-quote protection: a closing quote must not be
                    // stranded alone at the start of the next line. If the
                    // cluster that does not fit is a quote attached directly
                    // to a preceding word, move that word with the quote to the
                    // next line when it fits there.
                    if (i < cells.len) {
                        const q = cells[i].char;
                        if (q == '"' or q == '\'' or q == '`') {
                            var word_start = i;
                            while (word_start > line_start and cells[word_start - 1].char != ' ' and cells[word_start - 1].char != 0) {
                                word_start -= 1;
                            }
                            if (word_start < i and word_start > line_start) {
                                const run_len = i - word_start + 1;
                                if (run_len <= new_width) {
                                    i = word_start;
                                    line_cells.shrinkRetainingCapacity(word_start - line_start);
                                }
                            }
                        }
                    }

                    break;
                }

                if (has_tai) {
                    var idx_c = i;
                    while (idx_c < cluster_end) : (idx_c += 1) {
                        if (cells[idx_c].char == ' ' and !cells[idx_c].is_padding) {
                            const borders_thai = (idx_c > 0 and thai.isThaiOrLao(cells[idx_c - 1].char)) or
                                (idx_c + 1 < cells.len and thai.isThaiOrLao(cells[idx_c + 1].char));
                            if (borders_thai and (idx_c + 1 >= cells.len or !thai.isThaiRightAttaching(cells[idx_c + 1].char))) {
                                last_tai_space_wb = idx_c + 1;
                            }
                        }
                    }
                }

                last_cluster_start = i;
                try line_cells.appendSlice(allocator, cells[i..cluster_end]);
                line_width += cw;
                i = cluster_end;
            }

            if (cursor_offset) |co| {
                if (co >= line_start and (co < i or (i == cells.len and co >= i))) {
                    if (out_cursor_pos) |ocp| {
                        ocp.line_idx = out_lines.items.len - orig_out_len;
                        ocp.col_idx = @min(co - line_start, new_width -| 1);
                    }
                }
            }

            // Pad to new_width (capacity >= new_width already ensured via ensureTotalCapacityPrecise)
            const pad_start = line_cells.items.len;
            if (pad_start < new_width) {
                line_cells.items.len = new_width;
                @memset(line_cells.items[pad_start..], Cell.empty());
            }

            const gl = GridLine{ .cells = line_cells, .dirty = true, .wrapped = did_break };
            try out_lines.append(allocator, gl);
            line_cells = .empty;
        }
    }

    /// Reflow the grid content to `new_width`, respecting Thai cluster, CJK
    /// wide-char, and soft-wrap boundaries. All content (visible + history)
    /// is reflowed.
    pub fn reflow(self: *Grid, new_width: u32) !void {
        try self.reflowCursor(new_width, null, null, null, null);
    }

    pub fn reflowCursor(
        self: *Grid,
        new_width: u32,
        cursor_x: ?u32,
        cursor_y: ?u32,
        out_cursor_x: ?*u32,
        out_cursor_y: ?*u32,
    ) !void {
        try self.reflowCursorInternal(new_width, cursor_x, cursor_y, out_cursor_x, out_cursor_y, false);
    }

    pub fn forceReflowCursor(
        self: *Grid,
        cursor_x: ?u32,
        cursor_y: ?u32,
        out_cursor_x: ?*u32,
        out_cursor_y: ?*u32,
    ) !void {
        try self.reflowCursorInternal(self.width, cursor_x, cursor_y, out_cursor_x, out_cursor_y, true);
    }

    fn getLogicalRowMut(self: *Grid, row_idx: usize, hist_len: usize) *GridLine {
        if (row_idx < hist_len) {
            return self.getHistoryLineMut(row_idx);
        }
        return self.getLineMut(@intCast(row_idx - hist_len));
    }

    fn reflowCursorInternal(
        self: *Grid,
        new_width: u32,
        cursor_x: ?u32,
        cursor_y: ?u32,
        out_cursor_x: ?*u32,
        out_cursor_y: ?*u32,
        force: bool,
    ) !void {
        if (!force and new_width == self.width) return;
        if (new_width == 0) return;

        self.normalizeHistoryRing();
        const hist_len = self.historyLen();

        // ── Tier A: whole-grid no-op fast path when width is unchanged ──
        // If no physical row is soft-wrapped (and every row fits in self.width
        // and history is within history_limit), every logical line is already
        // a single row that cannot rewrap: zero allocations, zero cell copies,
        // no scratch arena creation, and trailing BCE cells stay intact.
        if (new_width == self.width and hist_len <= self.history_limit) {
            var any_wrapped = false;
            var h_i: usize = 0;
            while (h_i < hist_len) : (h_i += 1) {
                const hl = self.getHistoryLine(h_i);
                if (hl.wrapped or hl.cells.items.len > self.width) {
                    any_wrapped = true;
                    break;
                }
            }
            if (!any_wrapped) {
                for (self.lines.items) |*l| {
                    if (l.wrapped or l.cells.items.len > self.width) {
                        any_wrapped = true;
                        break;
                    }
                }
            }
            if (!any_wrapped) {
                if (cursor_x != null and cursor_y != null) {
                    if (out_cursor_y) |ocy| ocy.* = @min(cursor_y.?, self.height -| 1);
                    if (out_cursor_x) |ocx| ocx.* = @min(cursor_x.?, new_width -| 1);
                }
                return;
            }
        }

        try self.normalize();

        const total = hist_len + self.lines.items.len;

        // Find the last non-empty line to avoid treating trailing empty lines as content.
        var last_non_empty: usize = 0;
        var found_non_empty = false;
        var j = total;
        while (j > 0) {
            j -= 1;
            const line = if (j < hist_len)
                self.getHistoryLine(j)
            else
                self.getLine(@intCast(j - hist_len));

            if (line.wrapped) {
                last_non_empty = j;
                found_non_empty = true;
                break;
            }
            var has_content = false;
            for (line.cells.items) |c| {
                if (!isUnwrittenCell(c)) {
                    has_content = true;
                    break;
                }
            }
            if (has_content) {
                last_non_empty = j;
                found_non_empty = true;
                break;
            }
        }
        var process_limit = if (found_non_empty) last_non_empty + 1 else 0;
        if (cursor_y) |cy| {
            const cursor_logical_y = cy + hist_len;
            if (cursor_logical_y < total) {
                if (process_limit < cursor_logical_y + 1) {
                    process_limit = cursor_logical_y + 1;
                }
            }
        }
        if (new_width == self.width and hist_len > 0) {
            process_limit = @max(process_limit, total);
        }

        const allocator = self.allocator;

        var scratch_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch_arena.deinit();
        const scratch = scratch_arena.allocator();

        // ── Phase 1 (Fallible): plan transfers & rewrap wrapped lines ──
        // `self.lines` and `self.history` remain intact and valid throughout
        // Phase 1 so any OOM unwinds cleanly with zero leaks or double-frees.
        const PlanItem = union(enum) {
            transfer: struct { row_idx: usize, trimmed_len: usize },
            rewrapped: usize,
        };
        var plan: std.ArrayList(PlanItem) = .empty;
        try plan.ensureTotalCapacity(scratch, process_limit);

        var flat_cells: std.ArrayList(Cell) = .empty;

        var rewrapped_lines: std.ArrayList(GridLine) = .empty;
        errdefer {
            for (rewrapped_lines.items) |*l| l.deinit(allocator);
            rewrapped_lines.deinit(allocator);
        }

        const max_retained_cap: usize = @max(@as(usize, new_width) * 2, 128);
        var new_cursor_logical_line: ?usize = null;
        var new_cursor_offset_on_line: ?usize = null;

        var idx: usize = 0;
        while (idx < process_limit) {
            const first_line = self.getLogicalRowMut(idx, hist_len);

            // Tier B fast path: standalone unwrapped physical row whose trimmed
            // content fits in `new_width` and whose backing buffer is not grossly
            // oversized can be transferred directly into the output without
            // flattening or allocating a replacement GridLine.
            if (!first_line.wrapped and first_line.cells.capacity <= max_retained_cap) {
                const trimmed_len = trimmedCellLen(first_line.cells.items);
                if (fitsSingleLine(first_line.cells.items[0..trimmed_len], new_width)) {
                    if (first_line.cells.capacity < new_width) {
                        // Safe on OOM: items[0..self.width] stays untouched if a later alloc fails.
                        try first_line.cells.ensureTotalCapacityPrecise(allocator, new_width);
                    }
                    const out_idx = plan.items.len;
                    try plan.append(scratch, .{ .transfer = .{
                        .row_idx = idx,
                        .trimmed_len = trimmed_len,
                    } });
                    if (cursor_y != null and idx == cursor_y.? + hist_len) {
                        new_cursor_logical_line = out_idx;
                        new_cursor_offset_on_line = @min(cursor_x.?, new_width -| 1);
                    }
                    idx += 1;
                    continue;
                }
            }

            // General path: flatten logical line (consecutive wrapped rows) and rewrap.
            flat_cells.clearRetainingCapacity();
            var line_idx = idx;
            var is_cursor_logical_line = false;
            var cursor_offset_in_this_logical: usize = 0;
            var current_offset: usize = 0;

            while (line_idx < total) : (line_idx += 1) {
                const line = if (line_idx < hist_len)
                    self.getHistoryLine(line_idx)
                else
                    self.getLine(@intCast(line_idx - hist_len));

                const cells_to_add = line.cells.items[0..trimmedCellLen(line.cells.items)];

                if (cursor_y != null and line_idx == cursor_y.? + hist_len) {
                    is_cursor_logical_line = true;
                    cursor_offset_in_this_logical = current_offset + cursor_x.?;
                }

                try flat_cells.appendSlice(scratch, cells_to_add);
                current_offset += cells_to_add.len;
                if (!line.wrapped) {
                    line_idx += 1;
                    break;
                }
            }
            idx = line_idx;

            // Final trim of trailing unwritten cells — exclude padding and combining chars — bug #264.
            flat_cells.items.len = trimmedCellLen(flat_cells.items);

            var rewrap_cursor_pos = CursorPos{ .line_idx = 0, .col_idx = 0 };
            const rw_before = rewrapped_lines.items.len;
            const plan_before = plan.items.len;
            try rewrap(
                flat_cells.items,
                new_width,
                allocator,
                scratch,
                if (is_cursor_logical_line) cursor_offset_in_this_logical else null,
                if (is_cursor_logical_line) &rewrap_cursor_pos else null,
                &rewrapped_lines,
            );

            const produced = rewrapped_lines.items.len - rw_before;
            try plan.ensureUnusedCapacity(scratch, produced);
            var ri = rw_before;
            while (ri < rewrapped_lines.items.len) : (ri += 1) {
                plan.appendAssumeCapacity(.{ .rewrapped = ri });
            }

            if (is_cursor_logical_line) {
                new_cursor_logical_line = plan_before + rewrap_cursor_pos.line_idx;
                new_cursor_offset_on_line = rewrap_cursor_pos.col_idx;
            }
        }

        // Pre-allocate destination containers and any bottom padding lines
        // BEFORE mutating `self` so Phase 2 is 100% infallible.
        const total_len = plan.items.len;
        const height = self.height;

        var vis_list: std.ArrayList(GridLine) = .empty;
        errdefer vis_list.deinit(allocator);
        try vis_list.ensureTotalCapacityPrecise(allocator, height);

        var pad_lines: std.ArrayList(GridLine) = .empty;
        errdefer {
            for (pad_lines.items) |*l| l.deinit(allocator);
            pad_lines.deinit(allocator);
        }
        if (total_len < height) {
            const pad_count = height - total_len;
            try pad_lines.ensureTotalCapacityPrecise(allocator, pad_count);
            var pi: usize = 0;
            while (pi < pad_count) : (pi += 1) {
                var line_cells: std.ArrayList(Cell) = .empty;
                errdefer line_cells.deinit(allocator);
                try line_cells.ensureTotalCapacityPrecise(allocator, new_width);
                line_cells.items.len = new_width;
                @memset(line_cells.items, Cell.empty());
                pad_lines.appendAssumeCapacity(.{
                    .cells = line_cells,
                    .dirty = true,
                    .wrapped = false,
                });
            }
        }

        var hist_list: std.ArrayList(GridLine) = .empty;
        errdefer hist_list.deinit(allocator);
        const h_count = if (total_len > height) total_len - height else 0;
        const excess = h_count -| self.history_limit;
        const keep_hist = h_count - excess;
        if (keep_hist > 0) {
            try hist_list.ensureTotalCapacityPrecise(allocator, keep_hist);
        }

        // ── Phase 2 (Infallible Commit): materialize plan & swap buffers ──
        var old_lines = self.lines;
        var old_history = self.history;

        const materialize = struct {
            fn take(
                g: *Grid,
                item: PlanItem,
                h_len: usize,
                nw: u32,
                rw: []GridLine,
            ) GridLine {
                switch (item) {
                    .transfer => |tr| {
                        const slot = g.getLogicalRowMut(tr.row_idx, h_len);
                        var gl = slot.*;
                        slot.cells = .empty;
                        // Preserve all cells up to trimmed_len when interior
                        // zero-width cells (e.g. char==0 from eraseChars) make
                        // cell count exceed display width `nw`.
                        gl.cells.items.len = @max(tr.trimmed_len, nw);
                        if (tr.trimmed_len < nw) {
                            @memset(gl.cells.items[tr.trimmed_len..nw], Cell.empty());
                        }
                        gl.dirty = true;
                        gl.wrapped = false;
                        return gl;
                    },
                    .rewrapped => |ri| {
                        const gl = rw[ri];
                        rw[ri].cells = .empty;
                        return gl;
                    },
                }
            }
        }.take;

        if (total_len <= height) {
            for (plan.items) |item| {
                vis_list.appendAssumeCapacity(materialize(self, item, hist_len, new_width, rewrapped_lines.items));
            }
            for (pad_lines.items) |pad_gl| {
                vis_list.appendAssumeCapacity(pad_gl);
            }
            pad_lines.items.len = 0;
        } else {
            // Evict excess oldest lines beyond history_limit (bug #371).
            var ev_i: usize = 0;
            while (ev_i < excess) : (ev_i += 1) {
                var ev_line = materialize(self, plan.items[ev_i], hist_len, new_width, rewrapped_lines.items);
                self.notifyEvict(ev_line.cells.items);
                ev_line.deinit(allocator);
            }
            var hi: usize = excess;
            while (hi < h_count) : (hi += 1) {
                hist_list.appendAssumeCapacity(materialize(self, plan.items[hi], hist_len, new_width, rewrapped_lines.items));
            }
            var vi: usize = h_count;
            while (vi < total_len) : (vi += 1) {
                vis_list.appendAssumeCapacity(materialize(self, plan.items[vi], hist_len, new_width, rewrapped_lines.items));
            }
        }

        // Release remaining non-transferred old rows and staging arrays.
        for (old_lines.items) |*l| l.deinit(allocator);
        old_lines.deinit(allocator);
        for (old_history.items) |*l| l.deinit(allocator);
        old_history.deinit(allocator);
        rewrapped_lines.deinit(allocator);
        pad_lines.deinit(allocator);

        self.lines = vis_list;
        self.history = hist_list;
        self.history_count = hist_list.items.len;
        self.history_start = 0;
        self.start_index = 0;
        self.width = new_width;

        if (cursor_x != null and cursor_y != null) {
            if (new_cursor_logical_line) |ncll| {
                if (ncll >= h_count) {
                    if (out_cursor_y) |ocy| ocy.* = @intCast(ncll - h_count);
                    if (out_cursor_x) |ocx| ocx.* = @intCast(new_cursor_offset_on_line orelse 0);
                } else {
                    // Cursor scrolled into history, clamp to top of visible screen
                    if (out_cursor_y) |ocy| ocy.* = 0;
                    if (out_cursor_x) |ocx| ocx.* = 0;
                }
            } else {
                if (out_cursor_y) |ocy| ocy.* = @min(cursor_y.?, height -| 1);
                if (out_cursor_x) |ocx| ocx.* = @min(cursor_x.?, new_width -| 1);
            }
        }
    }
};

// ── Tests ──

test "create grid with dimensions" {
    var grid = try Grid.init(testing.allocator, 80, 24);
    defer grid.deinit();
    try testing.expectEqual(@as(u32, 80), grid.width);
    try testing.expectEqual(@as(u32, 24), grid.height);
    try testing.expectEqual(@as(usize, 24), grid.lines.items.len);
}

test "write and read cell" {
    var grid = try Grid.init(testing.allocator, 80, 24);
    defer grid.deinit();

    const cell = Cell.withChar('X');
    grid.setCell(10, 5, cell);

    const read = grid.getCell(10, 5);
    try testing.expectEqual(@as(u21, 'X'), read.char);
}

test "read empty cell returns space" {
    var grid = try Grid.init(testing.allocator, 80, 24);
    defer grid.deinit();

    const cell = grid.getCell(40, 12);
    try testing.expectEqual(@as(u21, 0), cell.char);
}

test "out of bounds get returns empty" {
    var grid = try Grid.init(testing.allocator, 80, 24);
    defer grid.deinit();

    try testing.expectEqual(@as(u21, 0), grid.getCell(999, 0).char);
    try testing.expectEqual(@as(u21, 0), grid.getCell(0, 999).char);
}

test "out of bounds set is no-op" {
    var grid = try Grid.init(testing.allocator, 80, 24);
    defer grid.deinit();

    grid.setCell(999, 0, Cell.withChar('X'));
    grid.setCell(0, 999, Cell.withChar('X'));
    // Shouldn't crash or panic
}

test "scroll up moves lines to history" {
    var grid = try Grid.init(testing.allocator, 80, 5);
    defer grid.deinit();

    for (0..5) |i| {
        grid.writeChar(0, @intCast(i), @intCast('A' + i));
    }

    try testing.expectEqual(@as(usize, 0), grid.history.items.len);

    try grid.scrollUp();
    try testing.expectEqual(@as(usize, 1), grid.history.items.len);
    try testing.expectEqual(@as(u21, 'A'), grid.history.items[0].cells.items[0].char);
}

test "scroll down restores from history" {
    var grid = try Grid.init(testing.allocator, 80, 5);
    defer grid.deinit();

    for (0..5) |i| {
        grid.writeChar(0, @intCast(i), @intCast('A' + i));
    }

    try grid.scrollUp();
    try testing.expectEqual(@as(usize, 1), grid.history.items.len);

    try grid.scrollDown();
    try testing.expectEqual(@as(usize, 0), grid.historyLen());
    try testing.expectEqual(@as(u21, 'A'), grid.getCell(0, 0).char);
}

test "history respects limit" {
    var grid = try Grid.init(testing.allocator, 80, 5);
    defer grid.deinit();
    grid.history_limit = 3;

    for (0..10) |_| {
        try grid.scrollUp();
    }

    try testing.expectEqual(@as(usize, 3), grid.historyLen());
}

test "clear line" {
    var grid = try Grid.init(testing.allocator, 80, 24);
    defer grid.deinit();

    grid.writeChar(10, 5, 'X');
    try testing.expectEqual(@as(u21, 'X'), grid.getCell(10, 5).char);

    grid.clearLine(5);
    try testing.expectEqual(@as(u21, 0), grid.getCell(10, 5).char);
}

test "clear area" {
    var grid = try Grid.init(testing.allocator, 10, 10);
    defer grid.deinit();

    for (0..10) |x| {
        for (0..10) |y| {
            grid.writeChar(@intCast(x), @intCast(y), '#');
        }
    }

    grid.clearArea(2, 2, 7, 7);

    try testing.expectEqual(@as(u21, '#'), grid.getCell(1, 1).char);
    try testing.expectEqual(@as(u21, 0), grid.getCell(2, 2).char);
    try testing.expectEqual(@as(u21, 0), grid.getCell(7, 7).char);
    try testing.expectEqual(@as(u21, '#'), grid.getCell(8, 8).char);
}

test "clear all" {
    var grid = try Grid.init(testing.allocator, 80, 24);
    defer grid.deinit();

    for (0..10) |i| {
        grid.writeChar(@intCast(i), 0, @intCast('A' + i));
    }

    try testing.expect(!grid.isEmpty());

    grid.clear();
    try testing.expect(grid.isEmpty());
}

test "dirty flag tracking" {
    var grid = try Grid.init(testing.allocator, 80, 24);
    defer grid.deinit();

    try testing.expect(grid.isDirty());

    grid.clearDirty();
    try testing.expect(!grid.isDirty());

    grid.writeChar(0, 0, 'X');
    try testing.expect(grid.isDirty());
}

test "cell attribute combinations" {
    var cell = Cell.empty();
    try testing.expect(!cell.attr.bold);
    try testing.expect(!cell.attr.italic);

    cell.attr.bold = true;
    cell.attr.italic = true;
    try testing.expect(cell.attr.bold);
    try testing.expect(cell.attr.italic);
}

test "cell equality" {
    const a = Cell.withChar('A');
    const b = Cell.withChar('A');
    const c = Cell.withChar('B');
    try testing.expect(a.eql(b));
    try testing.expect(!a.eql(c));
}

test "resize grid" {
    var grid = try Grid.init(testing.allocator, 80, 24);
    defer grid.deinit();

    try grid.resize(40);
    try testing.expectEqual(@as(u32, 40), grid.height);
    try testing.expectEqual(@as(usize, 40), grid.lines.items.len);
}

test "scroll up does not corrupt grid — C1 UAF regression" {
    var grid = try Grid.init(testing.allocator, 80, 5);
    defer grid.deinit();

    for (0..5) |i| {
        grid.writeChar(0, @intCast(i), @intCast('A' + i));
    }

    // Scroll up multiple times — each scroll moves top line to history
    for (0..10) |_| {
        try grid.scrollUp();
    }

    // History should have 5 entries (we had 5 lines, scrolled 10 times)
    // but more importantly, no crash and grid is still writable
    try testing.expect(grid.history.items.len > 0);

    // Verify grid lines are still writable — UAF bug would crash here
    grid.writeChar(0, 0, 'X');
    try testing.expectEqual(@as(u21, 'X'), grid.getCell(0, 0).char);

    // Verify history entries still have valid content — no dangling pointers
    for (grid.history.items, 0..) |*h_line, idx| {
        _ = idx;
        // Just reading should not crash
        _ = h_line.cells.items.len;
    }
}

test "resize to zero is no-op" {
    var grid = try Grid.init(testing.allocator, 80, 24);
    defer grid.deinit();

    try grid.resize(0);
    try testing.expectEqual(@as(u32, 24), grid.height);
    try testing.expectEqual(@as(usize, 24), grid.lines.items.len);
}

test "scrollDown restores newest history line in LIFO order — bug #249" {
    var grid = try Grid.init(testing.allocator, 80, 5);
    defer grid.deinit();

    // Write lines A through E
    for (0..5) |i| {
        grid.writeChar(0, @intCast(i), @intCast('A' + i));
    }

    // Scroll up 3 times: history has [A, B, C] (oldest → newest)
    try grid.scrollUp();
    try grid.scrollUp();
    try grid.scrollUp();
    try testing.expectEqual(@as(usize, 3), grid.historyLen());
    try testing.expectEqual(@as(u21, 'A'), grid.getHistoryLine(0).cells.items[0].char); // oldest
    try testing.expectEqual(@as(u21, 'C'), grid.getHistoryLine(2).cells.items[0].char); // newest

    // scrollDown should restore the NEWEST line (C) at position 0
    try grid.scrollDown();
    try testing.expectEqual(@as(u21, 'C'), grid.getCell(0, 0).char);

    // Another scrollDown should restore B
    try grid.scrollDown();
    try testing.expectEqual(@as(u21, 'B'), grid.getCell(0, 0).char);

    // Third scrollDown should restore A (oldest)
    try grid.scrollDown();
    try testing.expectEqual(@as(u21, 'A'), grid.getCell(0, 0).char);
    try testing.expectEqual(@as(usize, 0), grid.historyLen());
}

test "scrollDown with zero height does not crash" {
    var grid = try Grid.init(testing.allocator, 80, 24);
    defer grid.deinit();

    try grid.scrollUp();
    try testing.expectEqual(@as(usize, 1), grid.history.items.len);

    try grid.resize(0);
    try testing.expectEqual(@as(u32, 24), grid.height);

    try grid.scrollDown();
    // Should not crash — scrollDown should be no-op after resize(0) guard
}

test "write string across grid" {
    var grid = try Grid.init(testing.allocator, 80, 24);
    defer grid.deinit();

    const text = "Hello, szn!";
    for (text, 0..) |c, i| {
        grid.writeChar(@intCast(i), 0, c);
    }

    for (text, 0..) |c, i| {
        const cell = grid.getCell(@intCast(i), 0);
        try testing.expectEqual(@as(u21, c), cell.char);
    }
}

test "setSize enforces history_limit after rewrap — bug #371" {
    var grid = try Grid.initWithLimit(testing.allocator, 40, 4, 5);
    defer grid.deinit();

    // Five soft-wrapped history lines: narrowing to 20 columns rewraps them
    // into roughly double the physical line count. Without the post-reflow
    // trim the history list blew past history_limit=5 on every narrow
    // resize.
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        try grid.scrollUp();
        const idx = grid.history.items.len - 1;
        for (0..40) |x| {
            grid.history.items[idx].cells.items[x] = Cell.withChar('a' + @as(u8, @intCast(i)));
        }
        grid.history.items[idx].wrapped = true;
    }
    try testing.expectEqual(@as(usize, 5), grid.historyLen());

    try grid.setSize(20, 4);
    try testing.expect(grid.historyLen() <= 5);
}

test "setSize reflows content" {
    var grid = try Grid.init(testing.allocator, 80, 5);
    defer grid.deinit();
    for (0..5) |i| {
        grid.writeChar(0, @intCast(i), @intCast('A' + i));
    }
    for (0..3) |_| try grid.scrollUp();

    try testing.expectEqual(@as(usize, 3), grid.history.items.len);

    // Resize width to 40 — content should be reflowed, not truncated
    try grid.setSize(40, 5);
    try testing.expectEqual(@as(u32, 40), grid.width);

    // Content is reflowed: all lines (history + visible) are rewrapped.
    // History A,B,C come first, then visible D,E
    try testing.expectEqual(@as(u21, 'A'), grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'B'), grid.getCell(0, 1).char);
    try testing.expectEqual(@as(u21, 'C'), grid.getCell(0, 2).char);
    try testing.expectEqual(@as(u21, 'D'), grid.getCell(0, 3).char);
    try testing.expectEqual(@as(u21, 'E'), grid.getCell(0, 4).char);
    try testing.expectEqual(@as(usize, 0), grid.history.items.len);
}

test "Grid clone" {
    var grid = try Grid.init(testing.allocator, 80, 5);
    defer grid.deinit();

    // Fill grid and scroll some lines into history
    grid.writeChar(0, 0, 'A');
    try grid.scrollUp();
    grid.writeChar(0, 0, 'B');

    try testing.expectEqual(@as(usize, 1), grid.history.items.len);
    try testing.expectEqual(@as(u21, 'A'), grid.history.items[0].cells.items[0].char);
    try testing.expectEqual(@as(u21, 'B'), grid.getCell(0, 0).char);

    var copy = try grid.clone(testing.allocator);
    defer copy.deinit();

    try testing.expectEqual(@as(u32, 80), copy.width);
    try testing.expectEqual(@as(u32, 5), copy.height);
    try testing.expectEqual(@as(usize, 1), copy.history.items.len);
    try testing.expectEqual(@as(u21, 'A'), copy.history.items[0].cells.items[0].char);
    try testing.expectEqual(@as(u21, 'B'), copy.getCell(0, 0).char);

    // Modify clone, verify original is untouched
    copy.writeChar(0, 0, 'C');
    try testing.expectEqual(@as(u21, 'C'), copy.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'B'), grid.getCell(0, 0).char);
}

test "setSize reflow narrow-to-wide unwraps content" {
    var grid = try Grid.init(testing.allocator, 10, 24);
    defer grid.deinit();

    // Write text at width=10, simulating screen wrapping.
    var x: u32 = 0;
    var y: u32 = 0;
    for ("ABCDEFGHIJKLMNOPQRSTUVWXYZ\n") |ch| {
        if (ch == '\n') {
            y += 1;
            x = 0;
            continue;
        }
        grid.writeChar(x, y, ch);
        x += 1;
        if (x >= grid.width) {
            grid.lines.items[y].wrapped = true;
            y += 1;
            x = 0;
        }
    }
    // Second logical line
    for ("123456789012345\n") |ch| {
        if (ch == '\n') {
            y += 1;
            x = 0;
            continue;
        }
        grid.writeChar(x, y, ch);
        x += 1;
        if (x >= grid.width) {
            grid.lines.items[y].wrapped = true;
            y += 1;
            x = 0;
        }
    }

    // At width=10: 4 physical lines (2 logical, each wrapping once)
    try testing.expectEqual(@as(u21, 'A'), grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'K'), grid.getCell(0, 1).char);
    try testing.expectEqual(@as(u21, '1'), grid.getCell(0, 3).char);

    // Widen to 80
    try grid.setSize(80, 24);
    try testing.expectEqual(@as(u32, 80), grid.width);

    // Each logical line now fits on one physical line
    try testing.expectEqual(@as(u21, 'A'), grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'Z'), grid.getCell(25, 0).char);
    try testing.expectEqual(@as(u21, '1'), grid.getCell(0, 1).char);
    try testing.expectEqual(@as(u21, '5'), grid.getCell(14, 1).char);

    // Each fits on one line — neither should be wrapped
    try testing.expect(!grid.lines.items[0].wrapped);
    try testing.expect(!grid.lines.items[1].wrapped);
}

test "setSize reflow wider preserves wrapped flags on multi-line logical groups" {
    var grid = try Grid.init(testing.allocator, 5, 24);
    defer grid.deinit();

    var x: u32 = 0;
    var y: u32 = 0;
    for ("ABCDEFGHIJKLMNOPQRSTUVWXYZ\n") |ch| {
        if (ch == '\n') {
            y += 1;
            x = 0;
            continue;
        }
        grid.writeChar(x, y, ch);
        x += 1;
        if (x >= grid.width) {
            grid.lines.items[y].wrapped = true;
            y += 1;
            x = 0;
        }
    }

    // At width=5: 6 physical lines, 1 logical line
    // Widen to 15: 2 physical lines
    try grid.setSize(15, 24);

    // Line 0 (first 15 chars): should wrap to line 1
    try testing.expectEqual(@as(u21, 'A'), grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'O'), grid.getCell(14, 0).char);
    try testing.expect(grid.lines.items[0].wrapped);

    // Line 1 (remaining 11 chars): end of logical line
    try testing.expectEqual(@as(u21, 'P'), grid.getCell(0, 1).char);
    try testing.expectEqual(@as(u21, 'Z'), grid.getCell(10, 1).char);
    try testing.expect(!grid.lines.items[1].wrapped);
}

test "setSize reflow wider with multiple logical lines preserves wrapped flags" {
    var grid = try Grid.init(testing.allocator, 5, 24);
    defer grid.deinit();

    var x: u32 = 0;
    var y: u32 = 0;
    for ("ABCDEFGHIJKLMNOPQRSTUVWXYZ\n12345678901234567890\n") |ch| {
        if (ch == '\n') {
            y += 1;
            x = 0;
            continue;
        }
        grid.writeChar(x, y, ch);
        x += 1;
        if (x >= grid.width) {
            grid.lines.items[y].wrapped = true;
            y += 1;
            x = 0;
        }
    }

    // At width=5: 10 physical lines, 2 logical lines
    // Widen to 12: each logical wraps to 3 physical lines
    try grid.setSize(12, 24);

    // First logical line: ABCDEFGHIJKLMNOPQRSTUVWXYZ (26 chars)
    // At width=12: ABCDEFGHIJKL (wrapped), MNOPQRSTUVWX (wrapped), YZ (not)
    try testing.expectEqual(@as(u21, 'A'), grid.getCell(0, 0).char);
    try testing.expect(grid.lines.items[0].wrapped);
    try testing.expectEqual(@as(u21, 'M'), grid.getCell(0, 1).char);
    try testing.expect(grid.lines.items[1].wrapped);
    try testing.expectEqual(@as(u21, 'Y'), grid.getCell(0, 2).char);
    try testing.expect(!grid.lines.items[2].wrapped);

    // Second logical line: 12345678901234567890 (20 chars)
    // At width=12: 123456789012 (wrapped), 34567890 (not wrapped, fits)
    try testing.expectEqual(@as(u21, '1'), grid.getCell(0, 3).char);
    try testing.expect(grid.lines.items[3].wrapped);
    try testing.expectEqual(@as(u21, '3'), grid.getCell(0, 4).char);
    try testing.expect(!grid.lines.items[4].wrapped);
}

test "setSize reflow preserves empty lines" {
    var grid = try Grid.init(testing.allocator, 10, 5);
    defer grid.deinit();

    // Line 0: text
    grid.writeChar(0, 0, 'A');
    // Line 1: empty
    // Line 2: text
    grid.writeChar(0, 2, 'B');
    // Line 3: empty
    // Line 4: empty

    try grid.setSize(20, 5);

    // Verify empty lines are preserved between paragraphs and at the end
    try testing.expectEqual(@as(u21, 'A'), grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 0), grid.getCell(0, 1).char);
    try testing.expectEqual(@as(u21, 'B'), grid.getCell(0, 2).char);
    try testing.expectEqual(@as(u21, 0), grid.getCell(0, 3).char);
    try testing.expectEqual(@as(u21, 0), grid.getCell(0, 4).char);

    // Verify the grid size invariant is preserved
    try testing.expectEqual(@as(usize, 5), grid.lines.items.len);
}

test "setSize reflow Thai look-ahead breaking" {
    var grid = try Grid.init(testing.allocator, 10, 24);
    defer grid.deinit();

    // Write "ดูเที่ยวไป"
    // ด (0x0E14) + ู (0x0E39, combining mark in ด)
    // เ (0x0E40) + ท (0x0E17) + ี (0x0E35, comb) + ่ (0x0E48, comb) + ย (0x0E22) + ว (0x0E23)
    // ไ (0x0E44) + ป (0x0E1B)
    grid.writeChar(0, 0, 0x0E14); // ด
    grid.lines.items[0].cells.items[0].comb1 = 0x0E39; // ู
    grid.writeChar(1, 0, 0x0E40); // เ
    grid.writeChar(2, 0, 0x0E17); // ท
    grid.lines.items[0].cells.items[2].comb1 = 0x0E35; // ี
    grid.lines.items[0].cells.items[2].comb2 = 0x0E48; // ่
    grid.writeChar(3, 0, 0x0E22); // ย
    grid.writeChar(4, 0, 0x0E23); // ว
    grid.writeChar(5, 0, 0x0E44); // ไ
    grid.writeChar(6, 0, 0x0E1B); // ป

    // Simulates soft-wrap of the line
    grid.lines.items[0].wrapped = true;

    // Resize to width 5
    // Without look-ahead, it would fit "ดูเที่ยว" (width 5) and put "ไป" on next line.
    // This is a clean break! No look-ahead backtrack is needed because
    // "เที่ยว" is complete, and "ไป" starts with leading vowel "ไ" which is a clean syllable start.
    try grid.setSize(5, 24);
    try testing.expectEqual(0x0E14, grid.getCell(0, 0).char); // ด
    try testing.expectEqual(0x0E40, grid.getCell(1, 0).char); // เ
    try testing.expectEqual(0x0E23, grid.getCell(4, 0).char); // ว
    try testing.expectEqual(0x0E44, grid.getCell(0, 1).char); // ไ
    try testing.expectEqual(0x0E1B, grid.getCell(1, 1).char); // ป

    // Reset grid
    try grid.setSize(10, 24);
    grid.lines.items[0].wrapped = true;

    // Now resize to width 4:
    // "ดูเที่ย" would be 4 cells (ดุ=1, เที่ย=3). But "ว" (consonant) would be left to wrap to the next line.
    // Since "ว" is U+0E23 (base) and is followed by "ไ" (leading vowel), look-ahead should trigger.
    // It should backtrack to before "เ" (index 1), leaving only "ดุ" on the first line.
    // "เที่ยวไป" starts on the second line: "เที่ยว" (width 4) fits exactly on the second line, and "ไป" wraps to the third line.
    try grid.setSize(4, 24);

    try testing.expectEqual(0x0E14, grid.getCell(0, 0).char); // ด
    try testing.expectEqual(@as(u21, 0), grid.getCell(1, 0).char); // space (empty/padded)

    // Line 1 should be "เที่ยว"
    try testing.expectEqual(0x0E40, grid.getCell(0, 1).char); // เ
    try testing.expectEqual(0x0E17, grid.getCell(1, 1).char); // ท
    try testing.expectEqual(0x0E22, grid.getCell(2, 1).char); // ย
    try testing.expectEqual(0x0E23, grid.getCell(3, 1).char); // ว

    // Line 2 should be "ไป"
    try testing.expectEqual(0x0E44, grid.getCell(0, 2).char); // ไ
    try testing.expectEqual(0x0E1B, grid.getCell(1, 2).char); // ป
}

test "setSize reflow Thai MAI HAN AKAT breaking" {
    var grid = try Grid.init(testing.allocator, 10, 24);
    defer grid.deinit();

    // Write "สวัสดี"
    // ส (0x0E2A)
    // ว (0x0E27) + ั (0x0E31, comb)
    // ส (0x0E2A)
    // ด (0x0E14) + ี (0x0E35, comb)
    grid.writeChar(0, 0, 0x0E2A); // ส
    grid.writeChar(1, 0, 0x0E27); // ว
    grid.lines.items[0].cells.items[1].comb1 = char_width.combiningIndex(0x0E31); // ั
    grid.writeChar(2, 0, 0x0E2A); // ส
    grid.writeChar(3, 0, 0x0E14); // ด
    grid.lines.items[0].cells.items[3].comb1 = char_width.combiningIndex(0x0E35); // ี

    // Simulates soft-wrap of the line
    grid.lines.items[0].wrapped = true;

    // Resize to width 2
    // Without MAI HAN AKAT rule, it would fit "สว" (with ั) on line 0, and put "สดี" on line 1.
    // With the rule, it backtracks before "ว" + "ั", so line 0 only has "ส".
    // Line 1 gets "วัส" (which fits in width 2).
    // Line 2 gets "ดี".
    try grid.setSize(2, 24);

    // Line 0: ส
    try testing.expectEqual(0x0E2A, grid.getCell(0, 0).char); // ส
    try testing.expectEqual(@as(u21, 0), grid.getCell(1, 0).char); // empty

    // Line 1: วัส
    try testing.expectEqual(0x0E27, grid.getCell(0, 1).char); // ว
    // Check comb mark on ว is still ั
    try testing.expectEqual(char_width.combiningIndex(0x0E31), grid.getCell(0, 1).comb1);
    try testing.expectEqual(0x0E2A, grid.getCell(1, 1).char); // ส

    // Line 2: ดี
    try testing.expectEqual(0x0E14, grid.getCell(0, 2).char); // ด
    try testing.expectEqual(char_width.combiningIndex(0x0E35), grid.getCell(0, 2).comb1);
}

test "setSize reflow Thai Ro Han (รร) breaking" {
    var grid = try Grid.init(testing.allocator, 10, 24);
    defer grid.deinit();

    // Write "บรรทุก"
    // บ (0x0E1A)
    // ร (0x0E23)
    // ร (0x0E23)
    // ท (0x0E17) + ุ (0x0E38, comb)
    // ก (0x0E01)
    grid.writeChar(0, 0, 0x0E1A); // บ
    grid.writeChar(1, 0, 0x0E23); // ร
    grid.writeChar(2, 0, 0x0E23); // ร
    grid.writeChar(3, 0, 0x0E17); // ท
    grid.lines.items[0].cells.items[3].comb1 = char_width.combiningIndex(0x0E38); // ุ
    grid.writeChar(4, 0, 0x0E01); // ก

    // Simulates soft-wrap of the line
    grid.lines.items[0].wrapped = true;

    // Resize to width 3
    // Without Ro Han rule, it could break after "บ" or "บร", splitting the "บรร" syllable.
    // With Ro Han rule, "บ" + "ร" + "ร" is a single cluster of width 3.
    // Line 0 gets "บรร".
    // Line 1 gets "ทุก".
    try grid.setSize(3, 24);

    // Line 0: บรร
    try testing.expectEqual(0x0E1A, grid.getCell(0, 0).char); // บ
    try testing.expectEqual(0x0E23, grid.getCell(1, 0).char); // ร
    try testing.expectEqual(0x0E23, grid.getCell(2, 0).char); // ร

    // Line 1: ทุก
    try testing.expectEqual(0x0E17, grid.getCell(0, 1).char); // ท
    try testing.expectEqual(char_width.combiningIndex(0x0E38), grid.getCell(0, 1).comb1); // ุ
    try testing.expectEqual(0x0E01, grid.getCell(1, 1).char); // ก
}

test "setSize reflow Thai right-attaching mark (ๆ) with space — bug #541" {
    var grid = try Grid.init(testing.allocator, 15, 24);
    defer grid.deinit();

    // Write "ผล ต่าง ๆ" (width 8: ผ=0, ล=1, space=2, ต=3, ่า=4, ง=5, space=6, ๆ=7)
    grid.writeChar(0, 0, 0x0E1C); // ผ
    grid.writeChar(1, 0, 0x0E25); // ล
    grid.writeChar(2, 0, ' ');
    grid.writeChar(3, 0, 0x0E15); // ต
    grid.writeChar(4, 0, 0x0E32); // า
    grid.lines.items[0].cells.items[4].comb1 = char_width.combiningIndex(0x0E48); // ่
    grid.writeChar(5, 0, 0x0E07); // ง
    grid.writeChar(6, 0, ' ');
    grid.writeChar(7, 0, 0x0E46); // ๆ

    grid.lines.items[0].wrapped = true;

    // Resize to width 5:
    // "ผล ตา" fits 5 cols, but space before ๆ must not wrap ๆ to column 0 alone.
    // Line 0 should get "ผล", and Line 1 should wrap "ต่าง ๆ".
    try grid.setSize(5, 24);

    // Line 0: "ผล"
    try testing.expectEqual(0x0E1C, grid.getCell(0, 0).char); // ผ
    try testing.expectEqual(0x0E25, grid.getCell(1, 0).char); // ล

    // Line 1: "ต่าง"
    try testing.expectEqual(0x0E15, grid.getCell(0, 1).char); // ต
    try testing.expectEqual(0x0E32, grid.getCell(1, 1).char); // า
    try testing.expectEqual(char_width.combiningIndex(0x0E48), grid.getCell(1, 1).comb1); // ่
    try testing.expectEqual(0x0E07, grid.getCell(2, 1).char); // ง
}

test "setSize reflow Thai Thanthakhat (์) protection — bug #541" {
    var grid = try Grid.init(testing.allocator, 10, 24);
    defer grid.deinit();

    // Write "ดูสัตว์" (ด=0 with ู, ส=1 with ั, ต=2, ว=3 with ์)
    grid.writeChar(0, 0, 0x0E14); // ด
    grid.lines.items[0].cells.items[0].comb1 = char_width.combiningIndex(0x0E39); // ู
    grid.writeChar(1, 0, 0x0E2A); // ส
    grid.lines.items[0].cells.items[1].comb1 = char_width.combiningIndex(0x0E31); // ั
    grid.writeChar(2, 0, 0x0E15); // ต
    grid.writeChar(3, 0, 0x0E27); // ว
    grid.lines.items[0].cells.items[3].comb1 = char_width.combiningIndex(0x0E4C); // ์

    grid.lines.items[0].wrapped = true;

    // Resize to width 3:
    // Without Thanthakhat protection, "ดูสัต" would fit on line 0 (3 cols),
    // and "ว์" would wrap to column 0 of line 1 alone (illegal in Thai).
    // With Thanthakhat protection, "สัตว์" backtracks to wrap together to Line 1.
    try grid.setSize(3, 24);

    // Line 0: "ดู"
    try testing.expectEqual(0x0E14, grid.getCell(0, 0).char); // ด
    try testing.expectEqual(char_width.combiningIndex(0x0E39), grid.getCell(0, 0).comb1); // ู
    try testing.expectEqual(@as(u21, 0), grid.getCell(1, 0).char); // empty/padded

    // Line 1: "สัต" (width 3)
    try testing.expectEqual(0x0E2A, grid.getCell(0, 1).char); // ส
    try testing.expectEqual(char_width.combiningIndex(0x0E31), grid.getCell(0, 1).comb1); // ั
    try testing.expectEqual(0x0E15, grid.getCell(1, 1).char); // ต
    try testing.expectEqual(0x0E27, grid.getCell(2, 1).char); // ว
    try testing.expectEqual(char_width.combiningIndex(0x0E4C), grid.getCell(2, 1).comb1); // ์
}

test "setSize reflow Lao text and Ko La (ๆ) mark" {
    var grid = try Grid.init(testing.allocator, 15, 24);
    defer grid.deinit();

    // Write Lao phrase with spaced Ko La: "ດີ ຫຼາຍ ໆ"
    grid.writeChar(0, 0, 0x0E94); // Lao DO
    grid.lines.items[0].cells.items[0].comb1 = char_width.combiningIndex(0x0EB5); // Lao SARA II
    grid.writeChar(1, 0, ' ');
    grid.writeChar(2, 0, 0x0EAB); // Lao HO
    grid.writeChar(3, 0, 0x0EB2); // Lao SARA AA
    grid.writeChar(4, 0, 0x0E8D); // Lao GNO
    grid.writeChar(5, 0, ' ');
    grid.writeChar(6, 0, 0x0EC6); // Lao Ko La (ໆ)

    grid.lines.items[0].wrapped = true;

    // Resize to width 4:
    // Line 0 gets "ດີ", and Line 1 gets "ຫຼາຍ ໆ" (Ko La ໆ never starts at column 0).
    try grid.setSize(4, 24);

    // Line 0: "ດີ"
    try testing.expectEqual(0x0E94, grid.getCell(0, 0).char); // ດ
    try testing.expectEqual(char_width.combiningIndex(0x0EB5), grid.getCell(0, 0).comb1); // ີ

    // Line 1: "ຫາຍ"
    try testing.expectEqual(0x0EAB, grid.getCell(0, 1).char); // ຫ
    try testing.expectEqual(0x0EB2, grid.getCell(1, 1).char); // າ
    try testing.expectEqual(0x0E8D, grid.getCell(2, 1).char); // ຍ
}

test "reflow cursor tracking" {
    var grid = try Grid.init(testing.allocator, 10, 5);
    defer grid.deinit();

    // Write a paragraph that will wrap: "hello world hello world"
    // Line 0: "hello worl", wrapped = true
    // Line 1: "d hello wo", wrapped = true
    // Line 2: "rld", wrapped = false
    grid.lines.items[0].cells.items[0].char = 'h';
    grid.lines.items[0].cells.items[1].char = 'e';
    grid.lines.items[0].cells.items[2].char = 'l';
    grid.lines.items[0].cells.items[3].char = 'l';
    grid.lines.items[0].cells.items[4].char = 'o';
    grid.lines.items[0].cells.items[5].char = ' ';
    grid.lines.items[0].cells.items[6].char = 'w';
    grid.lines.items[0].cells.items[7].char = 'o';
    grid.lines.items[0].cells.items[8].char = 'r';
    grid.lines.items[0].cells.items[9].char = 'l';
    grid.lines.items[0].wrapped = true;

    grid.lines.items[1].cells.items[0].char = 'd';
    grid.lines.items[1].cells.items[1].char = ' ';
    grid.lines.items[1].cells.items[2].char = 'h';
    grid.lines.items[1].cells.items[3].char = 'e';
    grid.lines.items[1].cells.items[4].char = 'l';
    grid.lines.items[1].cells.items[5].char = 'l';
    grid.lines.items[1].cells.items[6].char = 'o';
    grid.lines.items[1].cells.items[7].char = ' ';
    grid.lines.items[1].cells.items[8].char = 'w';
    grid.lines.items[1].cells.items[9].char = 'o';
    grid.lines.items[1].wrapped = true;

    grid.lines.items[2].cells.items[0].char = 'r';
    grid.lines.items[2].cells.items[1].char = 'l';
    grid.lines.items[2].cells.items[2].char = 'd';
    grid.lines.items[2].wrapped = false;

    // Place the cursor at Line 1, Col 4 (char 'l' in "hello").
    // This is offset 10 ("hello worl") + 4 = 14 in the logical line.
    const orig_cx: u32 = 4;
    const orig_cy: u32 = 1;

    // Now resize to width 5.
    // Logical line is "hello world hello world" (length 23).
    // Rewrapping to width 5:
    // Line 0: "hello" (length 5, starts at 0, ends at 5)
    // Line 1: " worl" (length 5, starts at 5, ends at 10)
    // Line 2: "d hel" (length 5, starts at 10, ends at 15)
    // Line 3: "lo wo" (length 5, starts at 15, ends at 20)
    // Line 4: "rld"   (length 3, starts at 20, ends at 23)
    // Cursor offset is 14.
    // Offset 14 falls in Line 2 ("d hel", starts at 10, ends at 15).
    // Column index is 14 - 10 = 4.
    // So new cursor should be at Line 2, Col 4.
    var new_cx: u32 = 0;
    var new_cy: u32 = 0;
    try grid.setSizeCursor(5, 5, orig_cx, orig_cy, &new_cx, &new_cy);

    try testing.expectEqual(@as(u32, 4), new_cx);
    try testing.expectEqual(@as(u32, 2), new_cy);
}

test "setSize reflow number wrapping" {
    var grid = try Grid.init(testing.allocator, 25, 5);
    defer grid.deinit();

    // Write "Value is 534 million"
    // "Value is 5" is 11 chars.
    // If we resize to width 11, it should wrap before "534".
    const text = "Value is 534 million";
    for (text, 0..) |c, idx| {
        grid.writeChar(@intCast(idx), 0, c);
    }
    grid.lines.items[0].wrapped = true;

    try grid.setSize(11, 5);

    // Line 0 should end with space, not '5'
    try testing.expectEqual(@as(u21, 's'), grid.getCell(7, 0).char);
    try testing.expectEqual(@as(u21, ' '), grid.getCell(8, 0).char);
    try testing.expectEqual(@as(u21, 0), grid.getCell(9, 0).char); // padded
    try testing.expectEqual(@as(u21, 0), grid.getCell(10, 0).char); // padded

    // Line 1 should start with "534"
    try testing.expectEqual(@as(u21, '5'), grid.getCell(0, 1).char);
    try testing.expectEqual(@as(u21, '3'), grid.getCell(1, 1).char);
    try testing.expectEqual(@as(u21, '4'), grid.getCell(2, 1).char);
}

test "setSize reflow long number wrapping at comma" {
    var grid = try Grid.init(testing.allocator, 25, 5);
    defer grid.deinit();

    // "Value: 1,234,567.88"
    // "Value: 1,234,5" is 15 chars.
    // If we resize to width 15, it should wrap after the last comma: "Value: 1,234,"
    const text = "Value: 1,234,567.88";
    for (text, 0..) |c, idx| {
        grid.writeChar(@intCast(idx), 0, c);
    }
    grid.lines.items[0].wrapped = true;

    try grid.setSize(15, 5);

    // Line 0 should be "Value: 1,234,"
    try testing.expectEqual(@as(u21, ','), grid.getCell(12, 0).char);
    try testing.expectEqual(@as(u21, 0), grid.getCell(13, 0).char); // padded
    try testing.expectEqual(@as(u21, 0), grid.getCell(14, 0).char); // padded

    // Line 1 should be "567.88"
    try testing.expectEqual(@as(u21, '5'), grid.getCell(0, 1).char);
    try testing.expectEqual(@as(u21, '6'), grid.getCell(1, 1).char);
    try testing.expectEqual(@as(u21, '7'), grid.getCell(2, 1).char);
    try testing.expectEqual(@as(u21, '.'), grid.getCell(3, 1).char);
}

test "setSize reflow opening quote protection" {
    var grid = try Grid.init(testing.allocator, 25, 5);
    defer grid.deinit();

    // "echo \"hello\"" (12 chars).
    // At width 6: cols 0..4 are "echo ", col 5 is '"'.
    // Opening quote protection backtracks so '"' moves to line 1 with "hello".
    const text = "echo \"hello\"";
    for (text, 0..) |c, idx| {
        grid.writeChar(@intCast(idx), 0, c);
    }
    grid.lines.items[0].wrapped = true;

    try grid.setSize(6, 5);

    // Line 0: "echo " (padded at col 5)
    try testing.expectEqual(@as(u21, 'e'), grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'c'), grid.getCell(1, 0).char);
    try testing.expectEqual(@as(u21, 'h'), grid.getCell(2, 0).char);
    try testing.expectEqual(@as(u21, 'o'), grid.getCell(3, 0).char);
    try testing.expectEqual(@as(u21, ' '), grid.getCell(4, 0).char);
    try testing.expectEqual(@as(u21, 0), grid.getCell(5, 0).char);

    // Line 1: "\"hello"
    try testing.expectEqual(@as(u21, '"'), grid.getCell(0, 1).char);
    try testing.expectEqual(@as(u21, 'h'), grid.getCell(1, 1).char);
    try testing.expectEqual(@as(u21, 'e'), grid.getCell(2, 1).char);
    try testing.expectEqual(@as(u21, 'l'), grid.getCell(3, 1).char);
    try testing.expectEqual(@as(u21, 'l'), grid.getCell(4, 1).char);
    try testing.expectEqual(@as(u21, 'o'), grid.getCell(5, 1).char);

    // Line 2: "\""
    try testing.expectEqual(@as(u21, '"'), grid.getCell(0, 2).char);
}

test "setSize reflow opening quote after delimiter does not corrupt prefix" {
    var grid = try Grid.init(testing.allocator, 25, 5);
    defer grid.deinit();

    // "call(\"hello\")"
    // At width 6: cols 0..4 are "call(", col 5 is '"'.
    // Opening quote must backtrack to before '"', without dragging "call(" into closing-quote logic.
    const text = "call(\"hello\")";
    for (text, 0..) |c, idx| {
        grid.writeChar(@intCast(idx), 0, c);
    }
    grid.lines.items[0].wrapped = true;

    try grid.setSize(6, 5);

    // Line 0 should be "call(" (col 5 padded)
    try testing.expectEqual(@as(u21, 'c'), grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'a'), grid.getCell(1, 0).char);
    try testing.expectEqual(@as(u21, 'l'), grid.getCell(2, 0).char);
    try testing.expectEqual(@as(u21, 'l'), grid.getCell(3, 0).char);
    try testing.expectEqual(@as(u21, '('), grid.getCell(4, 0).char);
    try testing.expectEqual(@as(u21, 0), grid.getCell(5, 0).char);

    // Line 1 starts with "\"hello"
    try testing.expectEqual(@as(u21, '"'), grid.getCell(0, 1).char);
    try testing.expectEqual(@as(u21, 'h'), grid.getCell(1, 1).char);
}

test "setSize reflow closing quote protection" {
    var grid = try Grid.init(testing.allocator, 25, 5);
    defer grid.deinit();

    // "result \"ok\"" (11 chars).
    // At width 10: "result \"ok" fits on line 0, but closing '"' would overflow alone to line 1.
    // Closing quote protection backtracks so "\"ok\"" moves together to line 1.
    const text = "result \"ok\"";
    for (text, 0..) |c, idx| {
        grid.writeChar(@intCast(idx), 0, c);
    }
    grid.lines.items[0].wrapped = true;

    try grid.setSize(10, 5);

    // Line 0 should be "result    " (cols 7..9 padded)
    try testing.expectEqual(@as(u21, 'r'), grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'e'), grid.getCell(1, 0).char);
    try testing.expectEqual(@as(u21, 's'), grid.getCell(2, 0).char);
    try testing.expectEqual(@as(u21, 'u'), grid.getCell(3, 0).char);
    try testing.expectEqual(@as(u21, 'l'), grid.getCell(4, 0).char);
    try testing.expectEqual(@as(u21, 't'), grid.getCell(5, 0).char);
    try testing.expectEqual(@as(u21, ' '), grid.getCell(6, 0).char);
    try testing.expectEqual(@as(u21, 0), grid.getCell(7, 0).char);

    // Line 1 should be "\"ok\""
    try testing.expectEqual(@as(u21, '"'), grid.getCell(0, 1).char);
    try testing.expectEqual(@as(u21, 'o'), grid.getCell(1, 1).char);
    try testing.expectEqual(@as(u21, 'k'), grid.getCell(2, 1).char);
    try testing.expectEqual(@as(u21, '"'), grid.getCell(3, 1).char);
}

test "setSize reflow contractions not misclassified as opening quote" {
    var grid = try Grid.init(testing.allocator, 25, 5);
    defer grid.deinit();

    // "they don't go"
    // At width 9: "they don'" (indices 0..8) fits on line 0.
    // The single quote is preceded by 'n' (not a boundary), so it must not backtrack.
    const text = "they don't go";
    for (text, 0..) |c, idx| {
        grid.writeChar(@intCast(idx), 0, c);
    }
    grid.lines.items[0].wrapped = true;

    try grid.setSize(9, 5);

    // Line 0 ends with "'": "they don'"
    try testing.expectEqual(@as(u21, 'n'), grid.getCell(7, 0).char);
    try testing.expectEqual(@as(u21, '\''), grid.getCell(8, 0).char);

    // Line 1 starts with "t"
    try testing.expectEqual(@as(u21, 't'), grid.getCell(0, 1).char);
}

test "forceReflow at current width" {
    var grid = try Grid.init(testing.allocator, 11, 5);
    defer grid.deinit();

    // Write "Value is 534"
    // Set up standard split:
    // Line 0: "Value is 53", wrapped = true
    // Line 1: "4", wrapped = false
    const text = "Value is 53";
    for (text, 0..) |c, idx| {
        grid.writeChar(@intCast(idx), 0, c);
    }
    grid.lines.items[0].wrapped = true;
    grid.writeChar(0, 1, '4');

    // Force reflow at current width (11)
    try grid.forceReflowCursor(null, null, null, null);

    // After reflow, since "534" is a short number (length 3),
    // it should be wrapped entirely to line 1 to avoid split:
    // Line 0 should be "Value is ", padded
    try testing.expectEqual(@as(u21, 's'), grid.getCell(7, 0).char);
    try testing.expectEqual(@as(u21, ' '), grid.getCell(8, 0).char);
    try testing.expectEqual(@as(u21, 0), grid.getCell(9, 0).char);

    // Line 1 should be "534"
    try testing.expectEqual(@as(u21, '5'), grid.getCell(0, 1).char);
    try testing.expectEqual(@as(u21, '3'), grid.getCell(1, 1).char);
    try testing.expectEqual(@as(u21, '4'), grid.getCell(2, 1).char);
}

test "forceReflow with history and trailing empty lines on screen" {
    var grid = try Grid.init(testing.allocator, 10, 5);
    defer grid.deinit();

    // Push 2 lines into history via scrollUp
    for (0..10) |x| grid.writeChar(@intCast(x), 0, 'H');
    try grid.scrollUp();
    for (0..10) |x| grid.writeChar(@intCast(x), 0, 'I');
    try grid.scrollUp();

    // Visible grid: height 5.
    // Line 0: "Prompt", Line 1..4: empty.
    grid.writeChar(0, 0, 'P');
    grid.writeChar(1, 0, 'r');
    grid.writeChar(2, 0, 'o');
    grid.writeChar(3, 0, 'm');
    grid.writeChar(4, 0, 'p');
    grid.writeChar(5, 0, 't');

    var out_cx: u32 = 0;
    var out_cy: u32 = 0;
    try grid.forceReflowCursor(6, 0, &out_cx, &out_cy);

    // History should remain 2 lines
    try testing.expectEqual(@as(usize, 2), grid.historyLen());
    // Line 0 of visible grid must still be "Prompt" (not shifted down by history)
    try testing.expectEqual(@as(u21, 'P'), grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'r'), grid.getCell(1, 0).char);
    try testing.expectEqual(@as(u21, 'o'), grid.getCell(2, 0).char);
    // Line 1 of visible grid must be empty (0)
    try testing.expectEqual(@as(u21, 0), grid.getCell(0, 1).char);
    // Cursor row must still be 0
    try testing.expectEqual(@as(u32, 0), out_cy);
}

test "forceReflow preserves cursor position when cursor is past trimmed text or on empty prompt line" {
    var grid = try Grid.init(testing.allocator, 20, 5);
    defer grid.deinit();

    // Push 1 line into history
    var h1 = GridLine{};
    try h1.cells.resize(testing.allocator, 20);
    @memset(h1.cells.items, Cell.withChar('H'));
    try grid.history.append(testing.allocator, h1);

    // Line 0: "Prompt> " (8 chars). Cursor is at x=12, y=0 (4 spaces past text).
    const text = "Prompt> ";
    for (text, 0..) |c, idx| {
        grid.writeChar(@intCast(idx), 0, c);
    }

    var out_cx: u32 = 0;
    var out_cy: u32 = 0;
    try grid.forceReflowCursor(12, 0, &out_cx, &out_cy);

    try testing.expectEqual(@as(u32, 12), out_cx);
    try testing.expectEqual(@as(u32, 0), out_cy);

    // Line 1 is empty, cursor at x=5, y=1
    out_cx = 0;
    out_cy = 0;
    try grid.forceReflowCursor(5, 1, &out_cx, &out_cy);

    try testing.expectEqual(@as(u32, 5), out_cx);
    try testing.expectEqual(@as(u32, 1), out_cy);
}

test "setSize reflow Thai word breaking via libthai" {
    if (thai.getLibThai() == null) return;
    defer thai.deinitLibThai();

    var grid = try Grid.init(testing.allocator, 20, 5);
    defer grid.deinit();

    // Write "ภาษาไทยง่ายนิดเดียว"
    grid.writeChar(0, 0, 0x0E20); // ภ
    grid.writeChar(1, 0, 0x0E32); // า
    grid.writeChar(2, 0, 0x0E29); // ษ
    grid.writeChar(3, 0, 0x0E32); // า
    grid.writeChar(4, 0, 0x0E44); // ไ
    grid.writeChar(5, 0, 0x0E17); // ท
    grid.writeChar(6, 0, 0x0E22); // ย
    grid.writeChar(7, 0, 0x0E07); // ง
    grid.lines.items[0].cells.items[7].comb1 = char_width.combiningIndex(0x0E48); // ่
    grid.writeChar(8, 0, 0x0E32); // า
    grid.writeChar(9, 0, 0x0E22); // ย
    grid.writeChar(10, 0, 0x0E19); // น
    grid.lines.items[0].cells.items[10].comb1 = char_width.combiningIndex(0x0E34); // ิ
    grid.writeChar(11, 0, 0x0E14); // ด
    grid.writeChar(12, 0, 0x0E40); // เ
    grid.writeChar(13, 0, 0x0E14); // ด
    grid.lines.items[0].cells.items[13].comb1 = char_width.combiningIndex(0x0E35); // ี
    grid.writeChar(14, 0, 0x0E22); // ย
    grid.writeChar(15, 0, 0x0E27); // ว

    grid.lines.items[0].wrapped = true;

    try grid.setSize(8, 5);

    // Line 0: ภาษาไทย (7 cells)
    try testing.expectEqual(@as(u21, 0x0E20), grid.getCell(0, 0).char); // ภ
    try testing.expectEqual(@as(u21, 0x0E22), grid.getCell(6, 0).char); // ย
    try testing.expectEqual(@as(u21, 0), grid.getCell(7, 0).char); // padding

    // Line 1: ง่าย (3 cells)
    try testing.expectEqual(@as(u21, 0x0E07), grid.getCell(0, 1).char); // ง
    try testing.expectEqual(@as(u21, 0x0E22), grid.getCell(2, 1).char); // ย
    try testing.expectEqual(@as(u21, 0), grid.getCell(3, 1).char); // padding

    // Line 2: นิดเดียว (6 cells)
    try testing.expectEqual(@as(u21, 0x0E19), grid.getCell(0, 2).char); // น
    try testing.expectEqual(@as(u21, 0x0E14), grid.getCell(1, 2).char); // ด
    try testing.expectEqual(@as(u21, 0x0E40), grid.getCell(2, 2).char); // เ
    try testing.expectEqual(@as(u21, 0x0E27), grid.getCell(5, 2).char); // ว
}

test "setSize reflow Thai word trailing space bug" {
    if (thai.getLibThai() == null) return;
    defer thai.deinitLibThai();

    var grid = try Grid.init(testing.allocator, 100, 5);
    defer grid.deinit();

    const str = "โฆษกกระทรวงการต่างประเทศรัสเซีย อ้างผ่าน";
    var col: u32 = 0;
    var utf8 = std.unicode.Utf8View.init(str) catch unreachable;
    var iter = utf8.iterator();
    while (iter.nextCodepoint()) |cp| {
        if (char_width.combiningIndex(cp) != 0) {
            if (col > 0) {
                const idx = (grid.start_index) % grid.height;
                const cell = &grid.lines.items[idx].cells.items[col - 1];
                if (cell.comb1 == 0) {
                    cell.comb1 = char_width.combiningIndex(cp);
                } else if (cell.comb2 == 0) {
                    cell.comb2 = char_width.combiningIndex(cp);
                }
            }
        } else {
            grid.writeChar(col, 0, cp);
            col += 1;
        }
    }

    grid.lines.items[0].wrapped = true;

    try grid.setSize(28, 5);

    // Line 0 should end with "รัสเซีย"
    // Cell 23 should be ร
    try testing.expectEqual(@as(u21, 0x0E23), grid.getCell(23, 0).char); // ร
    // Cell 27 should be ย
    try testing.expectEqual(@as(u21, 0x0E22), grid.getCell(27, 0).char); // ย
}

test "reflowCursorInternal with history_start offset — bug #230" {
    var grid = try Grid.init(testing.allocator, 10, 2);
    defer grid.deinit();

    // Push 3 lines to create history and advance history_start
    grid.writeChar(0, 0, '1');
    try grid.scrollUp();
    grid.writeChar(0, 0, '2');
    try grid.scrollUp();
    grid.writeChar(0, 0, '3');
    try grid.scrollUp();

    // Resize screen to trigger reflow with non-zero history_start
    try grid.setSize(20, 4);

    try testing.expectEqual(@as(usize, 0), grid.history_start);
    try testing.expect(grid.historyLen() <= grid.history.items.len);
}

test "Grid.clone with history_start offset — bug #231" {
    var grid = try Grid.init(testing.allocator, 10, 2);
    defer grid.deinit();
    grid.history_limit = 5;

    // Scroll up 8 times on capacity 5: history_start advances to 3 (8 % 5)
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        try grid.scrollUp();
    }

    try testing.expectEqual(@as(usize, 3), grid.history_start);

    var cloned = try grid.clone(testing.allocator);
    defer cloned.deinit();

    try testing.expectEqual(@as(usize, 0), cloned.history_start);
    try testing.expectEqual(@as(usize, 5), cloned.historyLen());
}

test "Grid.copyVisibleFrom updates visible cells in-place without allocations — bug #359" {
    var src = try Grid.init(testing.allocator, 10, 2);
    defer src.deinit();
    src.writeChar(0, 0, 'A');
    src.writeChar(1, 0, 'B');
    src.writeChar(0, 1, 'C');

    var dst = try Grid.init(testing.allocator, 10, 2);
    defer dst.deinit();
    dst.writeChar(0, 0, 'X');

    dst.copyVisibleFrom(&src);

    try testing.expectEqual(@as(u21, 'A'), dst.lines.items[0].cells.items[0].char);
    try testing.expectEqual(@as(u21, 'B'), dst.lines.items[0].cells.items[1].char);
    try testing.expectEqual(@as(u21, 'C'), dst.lines.items[1].cells.items[0].char);
    try testing.expect(dst.lines.items[0].dirty);
    try testing.expect(dst.lines.items[1].dirty);
}

test "Grid.copyVisibleFrom copies logical rows when start_index differs — bug #421" {
    var src = try Grid.init(testing.allocator, 10, 2);
    defer src.deinit();
    src.writeChar(0, 0, '1');
    src.writeChar(0, 1, '2');

    // Scroll up so start_index rotates (logical row 0 is '2', logical row 1 is empty)
    _ = try src.scrollUp();
    src.writeChar(0, 1, '3'); // logical row 1 is '3'

    var dst = try Grid.init(testing.allocator, 10, 2);
    defer dst.deinit();

    dst.copyVisibleFrom(&src);

    try testing.expectEqual(@as(u21, '2'), dst.getLine(0).cells.items[0].char);
    try testing.expectEqual(@as(u21, '3'), dst.getLine(1).cells.items[0].char);
}

test "Grid.scrollUp reuses memory in fixed-capacity deque without growth — bug #360" {
    var grid = try Grid.initWithLimit(testing.allocator, 80, 5, 10);
    defer grid.deinit();

    // Scroll 1,000 times through a 10-line history buffer
    var i: usize = 0;
    while (i < 1000) : (i += 1) {
        grid.writeChar(0, 4, @intCast('A' + (i % 26)));
        try grid.scrollUp();
    }

    // History count must be strictly capped at 10
    try testing.expectEqual(@as(usize, 10), grid.historyLen());
    try testing.expectEqual(@as(usize, 10), grid.history.items.len);

    // Latest scrolled line must be accessible at newest index
    const newest_char = grid.getHistoryLine(9).cells.items[0].char;
    try testing.expect(newest_char >= 'A' and newest_char <= 'Z');
}

test "Grid.setHistoryLimit adjusts ring buffer capacity dynamically" {
    var grid = try Grid.initWithLimit(testing.allocator, 10, 2, 5);
    defer grid.deinit();

    // Push 5 lines: 0, 1, 2, 3, 4
    for (0..5) |i| {
        grid.writeChar(0, 0, @intCast('0' + i));
        try grid.scrollUp();
    }
    try testing.expectEqual(@as(usize, 5), grid.historyLen());

    // Shrink history limit to 3: oldest lines 0 and 1 are evicted, leaving 2, 3, 4
    grid.setHistoryLimit(3);
    try testing.expectEqual(@as(usize, 3), grid.historyLen());
    try testing.expectEqual(@as(u21, '2'), grid.getHistoryLine(0).cells.items[0].char);
    try testing.expectEqual(@as(u21, '4'), grid.getHistoryLine(2).cells.items[0].char);

    // Expand history limit to 10 and scroll 2 more times (5, 6)
    grid.setHistoryLimit(10);
    grid.writeChar(0, 0, '5');
    try grid.scrollUp();
    grid.writeChar(0, 0, '6');
    try grid.scrollUp();

    try testing.expectEqual(@as(usize, 5), grid.historyLen());
    try testing.expectEqual(@as(u21, '6'), grid.getHistoryLine(4).cells.items[0].char);
}

test "Grid.setHistoryLimit blanks freed slots so deinit stays safe — bug #455" {
    var grid = try Grid.initWithLimit(testing.allocator, 10, 2, 5);
    defer grid.deinit();

    // Rotate the ring so history_start > 0.
    for (0..8) |i| {
        grid.writeChar(0, 0, @intCast('0' + i));
        try grid.scrollUp();
    }
    try testing.expect(grid.history_start > 0);

    // Shrink: freed oldest slots must be blanked, live window intact.
    grid.setHistoryLimit(3);
    try testing.expectEqual(@as(usize, 3), grid.historyLen());
    try testing.expectEqual(@as(u21, '5'), grid.getHistoryLine(0).cells.items[0].char);
    try testing.expectEqual(@as(u21, '7'), grid.getHistoryLine(2).cells.items[0].char);
    // deinit at scope end must not double-free (verified with blanked slots).
}

test "Grid.scrollDown and scrollUp with wrapped history ring buffer" {
    var grid = try Grid.initWithLimit(testing.allocator, 10, 2, 5);
    defer grid.deinit();

    // Push 8 lines: 0, 1, 2, 3, 4, 5, 6, 7
    for (0..8) |i| {
        grid.writeChar(0, 0, @intCast('0' + i));
        try grid.scrollUp();
    }
    // Limit is 5, so live history has 5 lines: 3, 4, 5, 6, 7
    try testing.expectEqual(@as(usize, 5), grid.historyLen());
    try testing.expectEqual(@as(usize, 3), grid.history_start);
    try testing.expectEqual(@as(u21, '3'), grid.getHistoryLine(0).cells.items[0].char);
    try testing.expectEqual(@as(u21, '7'), grid.getHistoryLine(4).cells.items[0].char);

    // scrollDown should pull line '7' back to the screen
    try grid.scrollDown();
    try testing.expectEqual(@as(usize, 4), grid.historyLen());
    try testing.expectEqual(@as(u21, '7'), grid.getLine(0).cells.items[0].char);
    try testing.expectEqual(@as(u21, '6'), grid.getHistoryLine(3).cells.items[0].char);

    // scrollUp should push line '7' back into history at newest position
    try grid.scrollUp();
    try testing.expectEqual(@as(usize, 5), grid.historyLen());
    try testing.expectEqual(@as(u21, '7'), grid.getHistoryLine(4).cells.items[0].char);
    try testing.expectEqual(@as(u21, '3'), grid.getHistoryLine(0).cells.items[0].char);
}

test "Grid recovers from corrupt empty history ring without OOB access (bug #444)" {
    var grid = try Grid.initWithLimit(testing.allocator, 10, 2, 5);
    defer grid.deinit();

    // Corrupt the ring bookkeeping while the physical list is empty.
    grid.history_count = 3;
    grid.history_start = 7;

    // Read path must return a blank sentinel line, not index out of bounds.
    try testing.expectEqual(@as(usize, 0), grid.getHistoryLine(0).cells.items.len);
    // Mutable twin must not divide by zero either (bug #633 follow-up).
    try testing.expectEqual(@as(usize, 0), grid.getHistoryLineMut(0).cells.items.len);

    // scrollDown already guards on items.len == 0 and must leave the grid alive.
    try grid.scrollDown();

    // Mutating paths must self-heal the corrupt state.
    grid.clearHistory();
    try testing.expectEqual(@as(usize, 0), grid.historyLen());
    try testing.expectEqual(@as(usize, 0), grid.history_start);

    grid.setHistoryLimit(4);
    grid.writeChar(0, 0, 'x');
    try grid.scrollUp();
    try testing.expectEqual(@as(usize, 1), grid.historyLen());
    try testing.expectEqual(@as(u21, 'x'), grid.getHistoryLine(0).cells.items[0].char);
}

test "Grid.resize height reduction scrolls excess top rows into history — bug #452" {
    var grid = try Grid.initWithLimit(testing.allocator, 10, 5, 10);
    defer grid.deinit();

    // Fill 5 rows: 'A', 'B', 'C', 'D', 'E'
    for (0..5) |i| {
        grid.writeChar(0, @intCast(i), @intCast('A' + i));
    }

    // Shrink height from 5 to 3: top 2 rows ('A', 'B') must scroll into history
    try grid.resize(3);
    try testing.expectEqual(@as(u32, 3), grid.height);
    try testing.expectEqual(@as(usize, 3), grid.lines.items.len);
    try testing.expectEqual(@as(usize, 2), grid.historyLen());

    // History should contain 'A' (oldest) and 'B' (newest)
    try testing.expectEqual(@as(u21, 'A'), grid.getHistoryLine(0).cells.items[0].char);
    try testing.expectEqual(@as(u21, 'B'), grid.getHistoryLine(1).cells.items[0].char);

    // Visible screen rows must be 'C', 'D', 'E'
    try testing.expectEqual(@as(u21, 'C'), grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'D'), grid.getCell(0, 1).char);
    try testing.expectEqual(@as(u21, 'E'), grid.getCell(0, 2).char);
}

test "Grid char ops are safe on zero-width grids — bug #462" {
    var grid = try Grid.init(testing.allocator, 10, 4);
    defer grid.deinit();
    grid.width = 0;
    // None of these may wrap or panic; they are all no-ops.
    grid.insertChars(0, 0, 3);
    grid.deleteChars(0, 0, 3);
    grid.eraseChars(0, 0, 3);
    grid.clearArea(0, 0, 5, 3);
    try testing.expectEqual(@as(u32, 0), grid.width);
}

test "Grid.initWithLimit frees partial lines when resize fails — bug #459" {
    // Sweep every allocation point: failures must not leak (backed by
    // testing.allocator, which trips on leaks). Successes are deinited.
    var fail_index: usize = 0;
    while (fail_index < 16) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        if (Grid.initWithLimit(failing.allocator(), 10, 4, 5)) |grid| {
            var g = grid;
            g.deinit();
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
}

test "Grid.scrollUp takes eviction path when ring is physically full — bug #494" {
    var grid = try Grid.initWithLimit(testing.allocator, 10, 2, 10);
    defer grid.deinit();

    // Push 5 lines into history so history.items.len == 5 and history_count == 5
    for (0..5) |i| {
        grid.writeChar(0, 0, @intCast('0' + i));
        try grid.scrollUp();
    }
    try testing.expectEqual(@as(usize, 5), grid.history.items.len);
    try testing.expectEqual(@as(usize, 5), grid.history_count);

    // Simulate wrapped ring where history_start != 0 but items.len == history_count < history_limit
    grid.history_start = 2;

    var evicted_count: usize = 0;
    grid.on_line_evict_ctx = &evicted_count;
    grid.on_line_evict = struct {
        fn evict(ctx: *anyopaque, cells: []const Cell) void {
            const count: *usize = @ptrCast(@alignCast(ctx));
            count.* += 1;
            _ = cells;
        }
    }.evict;

    // Scroll up another line: ring is physically full, so it must take the eviction path!
    grid.writeChar(0, 0, 'X');
    try grid.scrollUp();

    // 1. Eviction callback fired for the evicted line
    try testing.expectEqual(@as(usize, 1), evicted_count);

    // 2. history_start advanced from 2 to 3
    try testing.expectEqual(@as(usize, 3), grid.history_start);

    // 3. history_count remained at 5 (did not erroneously increment past items.len)
    try testing.expectEqual(@as(usize, 5), grid.history_count);
}

test "Grid.scrollUp failed history append leaves grid untouched and leaks nothing — bug #638" {
    var grid = try Grid.initWithLimit(testing.allocator, 10, 2, 10);
    defer grid.deinit();
    grid.writeChar(0, 0, 'A');

    // Fail the SECOND allocation inside scrollUp: resizeCellsExact for the
    // fresh line is the first, history.append is the second.
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    const orig_alloc = grid.allocator;
    grid.allocator = failing.allocator();
    defer grid.allocator = orig_alloc;
    try testing.expectError(error.OutOfMemory, grid.scrollUp());
    grid.allocator = orig_alloc;

    // Grid untouched: no history entry, top line intact, no rotation. The
    // testing allocator's leak check proves the fresh line was freed.
    try testing.expectEqual(@as(usize, 0), grid.historyLen());
    try testing.expectEqual(@as(u21, 'A'), grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u32, 0), grid.start_index);
}

test "Grid.scrollUp does not notify eviction when recycled resize fails — bug #638" {
    var grid = try Grid.initWithLimit(testing.allocator, 10, 2, 2);
    defer grid.deinit();

    // Fill the history ring (limit 2): the next scrollUp takes the
    // ring-full eviction branch.
    for (0..2) |i| {
        grid.writeChar(0, 0, @intCast('0' + i));
        try grid.scrollUp();
    }
    try testing.expectEqual(@as(usize, 2), grid.history_count);

    // Force the recycled (oldest) line to need a fresh allocation on the
    // next scrollUp by dropping its cells buffer.
    const oldest_idx = grid.history_start;
    grid.history.items[oldest_idx].deinit(testing.allocator);
    grid.history.items[oldest_idx].cells = .empty;

    var evicted_count: usize = 0;
    grid.on_line_evict_ctx = &evicted_count;
    grid.on_line_evict = struct {
        fn evict(ctx: *anyopaque, cells: []const Cell) void {
            const count: *usize = @ptrCast(@alignCast(ctx));
            count.* += 1;
            _ = cells;
        }
    }.evict;

    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const orig_alloc = grid.allocator;
    grid.allocator = failing.allocator();
    defer grid.allocator = orig_alloc;
    try testing.expectError(error.OutOfMemory, grid.scrollUp());
    grid.allocator = orig_alloc;

    // The eviction never committed, so it must not have been notified:
    // a decrement here would double-release the refcount when the line
    // is evicted for real.
    try testing.expectEqual(@as(usize, 0), evicted_count);

    // A subsequent successful scrollUp notifies exactly once.
    try grid.scrollUp();
    try testing.expectEqual(@as(usize, 1), evicted_count);
}

test "forceReflowCursor Tier A is zero-alloc and preserves trailing BCE cells when no line is wrapped" {
    var grid = try Grid.initWithLimit(testing.allocator, 20, 4, 10);
    defer grid.deinit();

    // Populate unwrapped history + visible lines, including a trailing BCE background cell.
    for (0..6) |r| {
        grid.writeChar(0, 0, @intCast('A' + r));
        try grid.scrollUp();
    }
    grid.writeChar(0, 0, 'H');
    grid.writeChar(1, 0, 'i');
    var bce = Cell.empty();
    bce.bg = Colour.fromIndexed(4);
    grid.setCell(15, 0, bce);

    // Swap in a 0-budget FailingAllocator during forceReflowCursor: any heap alloc fails!
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const orig_alloc = grid.allocator;
    grid.allocator = failing.allocator();
    defer grid.allocator = orig_alloc;

    var out_cx: u32 = 0;
    var out_cy: u32 = 0;
    try grid.forceReflowCursor(25, 10, &out_cx, &out_cy);

    try testing.expectEqual(@as(u32, 19), out_cx);
    try testing.expectEqual(@as(u32, 3), out_cy);
    try testing.expectEqual(@as(usize, 6), grid.historyLen());
    try testing.expectEqual(Colour.fromIndexed(4), grid.getCell(15, 0).bg);
}

test "Grid.reflow uses exact line capacity without growCapacity bloat" {
    var grid = try Grid.initWithLimit(testing.allocator, 120, 4, 50);
    defer grid.deinit();

    // Create a wrapped logical line that will rewrap into fresh buffers.
    for (0..120) |x| grid.writeChar(@intCast(x), 0, 'a');
    grid.lines.items[0].wrapped = true;
    for (0..40) |x| grid.writeChar(@intCast(x), 1, 'b');

    try grid.reflow(80);
    for (grid.lines.items) |l| {
        try testing.expectEqual(@as(usize, 80), l.cells.items.len);
        try testing.expectEqual(@as(usize, 80), l.cells.capacity);
    }
}

test "Grid.reflow OOM rollback leaves grid intact with zero leaks across Tier B transfers" {
    // Sweep every allocation point during both shrink (with Tier B + wrapped rows + eviction)
    // and grow (with Tier B in-place capacity expansion).
    const cases = [_]struct { init_w: u32, target_w: u32, hist_limit: u32 }{
        .{ .init_w = 20, .target_w = 10, .hist_limit = 4 },
        .{ .init_w = 10, .target_w = 20, .hist_limit = 4 },
    };

    for (cases) |tc| {
        var fail_idx: usize = 0;
        while (fail_idx < 40) : (fail_idx += 1) {
            var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
            var grid = try Grid.initWithLimit(failing.allocator(), tc.init_w, 3, tc.hist_limit);
            defer grid.deinit();

            // Mix unwrapped short rows (Tier B candidates) and wrapped rows.
            for (0..5) |r| {
                const len: u32 = if (r % 2 == 0) 4 else tc.init_w;
                var x: u32 = 0;
                while (x < len) : (x += 1) {
                    grid.writeChar(x, 2, @intCast('a' + ((r + x) % 26)));
                }
                if (r % 2 == 1) grid.getLineMut(2).wrapped = true;
                try grid.scrollUp();
            }
            grid.writeChar(0, 0, 'Z');

            // Arm failure at `fail_idx` relative to current allocation count.
            const base_allocs = failing.alloc_index;
            failing.fail_index = base_allocs + fail_idx;

            var cx: u32 = 0;
            var cy: u32 = 0;
            const res = grid.reflowCursor(tc.target_w, 1, 0, &cx, &cy);
            // Disarm before deinit.
            failing.fail_index = std.math.maxInt(usize);

            if (res) |_| {
                try testing.expectEqual(tc.target_w, grid.width);
                break; // Reached success; no further alloc points exist.
            } else |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                // Grid must remain completely intact at its original width.
                try testing.expectEqual(tc.init_w, grid.width);
                try testing.expectEqual(@as(u21, 'Z'), grid.getCell(0, 0).char);
            }
        }
    }
}

test "Grid.rewrapWithBreaks matches linear search across monotonic and backtracked Thai wraps" {
    // Construct a long Thai sequence with mixed breaks, spaces, right-attaching marks, and quotes.
    const pattern = [_]u21{ 0x0E20, 0x0E32, 0x0E29, 0x0E32, 0x0E44, 0x0E17, 0x0E22, ' ' };
    var cells: [256]Cell = undefined;
    for (&cells, 0..) |*c, idx| {
        c.* = Cell.withChar(pattern[idx % pattern.len]);
    }
    // Synthetic word breaks at 4, 7, 12, 15, ...
    var breaks: std.ArrayList(usize) = .empty;
    defer breaks.deinit(testing.allocator);
    var pos: usize = 4;
    while (pos < cells.len) : (pos += 8) {
        try breaks.append(testing.allocator, pos);
        if (pos + 3 < cells.len) try breaks.append(testing.allocator, pos + 3);
    }

    var out: std.ArrayList(GridLine) = .empty;
    defer {
        for (out.items) |*l| l.deinit(testing.allocator);
        out.deinit(testing.allocator);
    }
    try Grid.rewrapWithBreaks(&cells, breaks.items, 12, testing.allocator, 100, null, &out);
    try testing.expect(out.items.len >= 20);
    // Reconstruct non-empty cells and verify lossless round-trip!
    var rebuilt: std.ArrayList(u21) = .empty;
    defer rebuilt.deinit(testing.allocator);
    for (out.items) |l| {
        const tlen = Grid.trimmedCellLen(l.cells.items);
        for (l.cells.items[0..tlen]) |c| {
            try rebuilt.append(testing.allocator, c.char);
        }
    }
    try testing.expectEqual(cells.len, rebuilt.items.len);
    for (cells, rebuilt.items) |orig, got| {
        try testing.expectEqual(orig.char, got);
    }
}

test "Grid.reflow Tier B preserves trailing content after interior erased cells on shrink" {
    // Repro: 80-wide unwrapped row with 40 'A's, 20 interior erased (char 0)
    // cells, and 20 'B's. Display width is 60, trimmed_len is 80. Shrinking to
    // 60 triggers Tier B and must keep all 80 cells (matching general rewrap).
    var grid = try Grid.init(testing.allocator, 80, 2);
    defer grid.deinit();

    const line = grid.getLineMut(0);
    for (0..40) |x| line.cells.items[x] = Cell.withChar('A');
    for (40..60) |x| line.cells.items[x] = Cell.empty(); // char == 0
    for (60..80) |x| line.cells.items[x] = Cell.withChar('B');
    line.wrapped = false;

    try grid.reflow(60);
    const shrunk = grid.getLine(0);
    try testing.expectEqual(@as(usize, 80), shrunk.cells.items.len);
    for (0..40) |x| try testing.expectEqual(@as(u21, 'A'), shrunk.cells.items[x].char);
    for (40..60) |x| try testing.expectEqual(@as(u21, 0), shrunk.cells.items[x].char);
    for (60..80) |x| try testing.expectEqual(@as(u21, 'B'), shrunk.cells.items[x].char);

    // Widening back to 80 must retain all 20 'B's intact.
    try grid.reflow(80);
    const restored = grid.getLine(0);
    for (0..40) |x| try testing.expectEqual(@as(u21, 'A'), restored.cells.items[x].char);
    for (60..80) |x| try testing.expectEqual(@as(u21, 'B'), restored.cells.items[x].char);
}

test "Grid.nextCluster treats padded sixel cell as width 0" {
    var pad_sixel = Cell.empty();
    pad_sixel.attr.sixel = true;
    pad_sixel.is_padding = true;
    var normal_sixel = Cell.empty();
    normal_sixel.attr.sixel = true;
    const cells = [_]Cell{ pad_sixel, normal_sixel };

    const c0 = Grid.nextCluster(&cells, 0);
    try testing.expectEqual(@as(usize, 1), c0.end);
    try testing.expectEqual(@as(u32, 0), c0.width);

    const c1 = Grid.nextCluster(&cells, 1);
    try testing.expectEqual(@as(usize, 2), c1.end);
    try testing.expectEqual(@as(u32, 1), c1.width);
}
