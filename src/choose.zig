const std = @import("std");
const testing = std.testing;
const grid_mod = @import("grid.zig");
const char_width_mod = @import("char_width.zig");
const Cell = grid_mod.Cell;
const Grid = grid_mod.Grid;
const key_mod = @import("key.zig");
const Key = key_mod.Key;

pub const ChooseTarget = enum {
    buffer,
    command,
    /// Read-only scrollable view of multi-line command output (bug #644).
    /// `q`/Escape closes it; Enter does not select a line.
    command_output,
};

pub const ChooseItem = struct {
    name: []const u8,
    data: []const u8,
};

pub const ChooseMode = struct {
    items: std.ArrayList(ChooseItem) = .empty,
    cursor: u32 = 0,
    scroll: u32 = 0,
    active: bool = false,
    target: ChooseTarget = .buffer,
    /// Number of rows per page-down / page-up, refreshed by renderIntoGrid.
    page_size: u32 = 10,

    pub fn deinit(self: *ChooseMode, allocator: std.mem.Allocator) void {
        self.clear(allocator);
        self.items.deinit(allocator);
    }

    pub fn clear(self: *ChooseMode, allocator: std.mem.Allocator) void {
        for (self.items.items) |*item| {
            allocator.free(item.name);
            allocator.free(item.data);
        }
        self.items.clearRetainingCapacity();
        self.active = false;
    }

    pub fn enter(self: *ChooseMode, allocator: std.mem.Allocator, items: []const ChooseItem) !void {
        for (self.items.items) |*item| {
            allocator.free(item.name);
            allocator.free(item.data);
        }
        self.items.clearRetainingCapacity();
        self.active = true;
        self.cursor = 0;
        self.scroll = 0;
        self.target = .buffer;

        errdefer {
            for (self.items.items) |*item| {
                allocator.free(item.name);
                allocator.free(item.data);
            }
            self.items.clearRetainingCapacity();
            self.active = false;
        }

        // Pre-size: one slot per item, no growth reallocs (bug #476).
        try self.items.ensureTotalCapacity(allocator, items.len);
        for (items) |item| {
            const n = try allocator.dupe(u8, item.name);
            errdefer allocator.free(n);
            const d = try allocator.dupe(u8, item.data);
            errdefer allocator.free(d);
            try self.items.append(allocator, .{ .name = n, .data = d });
        }
    }

    pub fn renderIntoGrid(self: *ChooseMode, grid: *Grid) void {
        const header = switch (self.target) {
            .command => "-- commands --",
            .command_output => "-- output (q to close) --",
            .buffer => "-- buffers --",
        };
        const hdr_y = 0;
        const start_y = hdr_y + 1;
        const max_visible = grid.height -| 1;
        self.page_size = @max(max_visible, 1);

        if (max_visible > 0) {
            if (self.cursor < self.scroll) {
                self.scroll = self.cursor;
            } else if (self.cursor >= self.scroll + max_visible) {
                self.scroll = self.cursor - max_visible + 1;
            }
        }

        grid.clear();
        for (header, 0..) |ch, col| {
            grid.setCell(@intCast(col), hdr_y, .{ .char = ch, .attr = .{ .bold = true }, .fg = .default_(), .bg = .default_() });
        }

        const available = @min(max_visible, self.items.items.len -| self.scroll);
        var i: u32 = 0;
        while (i < available) : (i += 1) {
            const item_idx = self.scroll + i;
            const item = self.items.items[item_idx];
            const prefix = if (item_idx == self.cursor) "> " else "  ";
            var col: u32 = 0;
            for (prefix) |ch| {
                const a: grid_mod.Attr = if (item_idx == self.cursor) .{ .bold = true, .reverse = true } else .{};
                grid.setCell(col, start_y + i, .{ .char = ch, .attr = a, .fg = .default_(), .bg = .default_() });
                col += 1;
            }
            if (std.unicode.Utf8View.init(item.name)) |u8v| {
                var it = u8v.iterator();
                while (it.nextCodepoint()) |cp| {
                    if (col >= grid.width) break;
                    const w = char_width_mod.charWidth(cp);
                    const a: grid_mod.Attr = if (item_idx == self.cursor) .{ .reverse = true } else .{};
                    grid.setCell(col, start_y + i, .{ .char = cp, .attr = a, .fg = .default_(), .bg = .default_() });
                    col += @max(w, 1);
                }
            } else |_| {
                for (item.name) |ch| {
                    if (col >= grid.width) break;
                    const a: grid_mod.Attr = if (item_idx == self.cursor) .{ .reverse = true } else .{};
                    grid.setCell(col, start_y + i, .{ .char = ch, .attr = a, .fg = .default_(), .bg = .default_() });
                    col += 1;
                }
            }
        }
    }

    pub const Action = enum { consumed, selected, cancelled };

    /// Handle a key in choose mode. Takes no allocator: navigation never
    /// allocates (bug #477: dropped the unused allocator param).
    pub fn handleKey(self: *ChooseMode, k: Key) Action {
        if (!self.active) return .cancelled;
        const last: u32 = @intCast(self.items.items.len -| 1);
        if (k == .special) {
            if (k.special.key == .escape) {
                self.active = false;
                return .cancelled;
            }
            if (k.special.key == .enter) {
                if (self.target == .command_output) return .consumed;
                if (self.cursor < self.items.items.len) {
                    return .selected;
                }
                self.active = false;
                return .cancelled;
            }
            if (k.special.key == .page_up) {
                self.cursor = self.cursor -| @min(self.page_size, self.cursor);
                return .consumed;
            }
            if (k.special.key == .page_down) {
                self.cursor = @min(self.cursor +| self.page_size, last);
                return .consumed;
            }
            if (k.special.key == .home) {
                self.cursor = 0;
                return .consumed;
            }
            if (k.special.key == .end) {
                self.cursor = last;
                return .consumed;
            }
        }
        if (k == .arrow) {
            if (k.arrow.key == .up) {
                if (self.cursor > 0) self.cursor -= 1;
                return .consumed;
            }
            if (k.arrow.key == .down) {
                if (self.cursor + 1 < self.items.items.len) self.cursor += 1;
                return .consumed;
            }
        }
        if (k == .char) {
            if (k.char.code == 'q') {
                self.active = false;
                return .cancelled;
            }
            if (k.char.code == '\r' or k.char.code == '\n') {
                if (self.target == .command_output) return .consumed;
                if (self.cursor < self.items.items.len) {
                    return .selected;
                }
                self.active = false;
                return .cancelled;
            }
            if (self.target == .command_output) {
                if (k.char.code == 'k' and self.cursor > 0) {
                    self.cursor -= 1;
                    return .consumed;
                }
                if (k.char.code == 'j' and self.cursor + 1 < self.items.items.len) {
                    self.cursor += 1;
                    return .consumed;
                }
            }
        }
        return .consumed;
    }

    pub fn selectedItem(self: *const ChooseMode) ?ChooseItem {
        if (self.cursor >= self.items.items.len) return null;
        return self.items.items[self.cursor];
    }
};

test "choose mode navigation" {
    var cm = ChooseMode{};
    defer cm.deinit(testing.allocator);

    const items = [_]ChooseItem{
        .{ .name = "a", .data = "1" },
        .{ .name = "b", .data = "2" },
        .{ .name = "c", .data = "3" },
    };
    try cm.enter(testing.allocator, &items);

    try testing.expectEqual(@as(u32, 0), cm.cursor);

    _ = cm.handleKey(Key{ .arrow = .{ .key = .down } });
    try testing.expectEqual(@as(u32, 1), cm.cursor);

    _ = cm.handleKey(Key{ .arrow = .{ .key = .up } });
    try testing.expectEqual(@as(u32, 0), cm.cursor);

    const result = cm.handleKey(Key{ .char = .{ .code = '\r', .mod = .{} } });
    try testing.expectEqual(@as(@TypeOf(result), .selected), result);
    try testing.expectEqualStrings("a", cm.selectedItem().?.name);
}

test "choose mode command output view pages and dismisses — bug #644" {
    var cm = ChooseMode{};
    defer cm.deinit(testing.allocator);

    const items = [_]ChooseItem{
        .{ .name = "line0", .data = "" },
        .{ .name = "line1", .data = "" },
        .{ .name = "line2", .data = "" },
        .{ .name = "line3", .data = "" },
        .{ .name = "line4", .data = "" },
    };
    try cm.enter(testing.allocator, &items);
    cm.target = .command_output;

    var grid = try Grid.init(testing.allocator, 40, 3); // header + 2 visible rows
    defer grid.deinit();
    cm.renderIntoGrid(&grid);
    try testing.expectEqual(@as(u32, 2), cm.page_size);

    // Enter never selects a line in the read-only output view.
    try testing.expectEqual(@as(ChooseMode.Action, .consumed), cm.handleKey(Key{ .special = .{ .key = .enter } }));
    try testing.expect(cm.active);

    try testing.expectEqual(@as(ChooseMode.Action, .consumed), cm.handleKey(Key{ .special = .{ .key = .page_down } }));
    try testing.expectEqual(@as(u32, 2), cm.cursor);
    try testing.expectEqual(@as(ChooseMode.Action, .consumed), cm.handleKey(Key{ .special = .{ .key = .page_up } }));
    try testing.expectEqual(@as(u32, 0), cm.cursor);

    try testing.expectEqual(@as(ChooseMode.Action, .cancelled), cm.handleKey(Key{ .char = .{ .code = 'q' } }));
    try testing.expect(!cm.active);
}

test "choose mode cancel" {
    var cm = ChooseMode{};
    defer cm.deinit(testing.allocator);

    try cm.enter(testing.allocator, &.{
        .{ .name = "test", .data = "data" },
    });

    const result = cm.handleKey(Key{ .char = .{ .code = 'q', .mod = .{} } });
    try testing.expectEqual(@as(@TypeOf(result), .cancelled), result);
    try testing.expect(!cm.active);
}

test "choose mode scrolling" {
    var cm = ChooseMode{};
    defer cm.deinit(testing.allocator);

    const items = [_]ChooseItem{
        .{ .name = "a", .data = "1" },
        .{ .name = "b", .data = "2" },
        .{ .name = "c", .data = "3" },
        .{ .name = "d", .data = "4" },
        .{ .name = "e", .data = "5" },
    };
    try cm.enter(testing.allocator, &items);

    var grid = try Grid.init(testing.allocator, 80, 3); // 3 rows -> 1 header + 2 visible items
    defer grid.deinit();

    // Render 1: cursor is at 0, scroll should be 0
    cm.renderIntoGrid(&grid);
    try testing.expectEqual(@as(u32, 0), cm.scroll);

    // Go down to index 1 (visible)
    _ = cm.handleKey(Key{ .arrow = .{ .key = .down } });
    cm.renderIntoGrid(&grid);
    try testing.expectEqual(@as(u32, 0), cm.scroll);

    // Go down to index 2 (scrolls viewport)
    _ = cm.handleKey(Key{ .arrow = .{ .key = .down } });
    cm.renderIntoGrid(&grid);
    try testing.expectEqual(@as(u32, 1), cm.scroll);

    // Go down to index 3 (scrolls viewport)
    _ = cm.handleKey(Key{ .arrow = .{ .key = .down } });
    cm.renderIntoGrid(&grid);
    try testing.expectEqual(@as(u32, 2), cm.scroll);

    // Go up to index 2 (within viewport, scroll remains same)
    _ = cm.handleKey(Key{ .arrow = .{ .key = .up } });
    cm.renderIntoGrid(&grid);
    try testing.expectEqual(@as(u32, 2), cm.scroll);

    // Go up to index 1 (scrolls viewport up)
    _ = cm.handleKey(Key{ .arrow = .{ .key = .up } });
    cm.renderIntoGrid(&grid);
    try testing.expectEqual(@as(u32, 1), cm.scroll);
}
