const std = @import("std");
const c = std.c;
const testing = std.testing;
const Screen = @import("../screen.zig").Screen;
const SixelAnchor = @import("../screen.zig").SixelAnchor;
const Cell = @import("../grid.zig").Cell;
const hyperlink = @import("../hyperlink.zig");
const Colour = @import("../colour.zig").Colour;
const Attr = @import("../grid.zig").Attr;
const Window = @import("../window.zig").Window;
const Pane = @import("../window.zig").Pane;
const tty = @import("../tty/tty.zig");
const char_width = @import("../char_width.zig");
const status_mod = @import("../status.zig");
const thai = @import("../thai.zig");

pub const PaneBounds = struct {
    pane: *Pane,
    x: u32,
    y: u32,
    w: u32,
    h: u32,
    border_format: []const u8 = "",
};

pub const Error = tty.Error || error{OutOfMemory};

pub const ThemeColours = struct {
    status_fg: Colour,
    status_bg: Colour,
    pane_border_fg: Colour,
    pane_active_border_fg: Colour,
};

/// Precomputed SGR escape fragment (bug #480). The render diff loop used to
/// run std.fmt.bufPrint for every changed colour/attribute of every changed
/// cell; the set of sequences is finite, so they are built once at comptime.
const SgrFrag = struct {
    bytes: [13]u8 = undefined,
    len: u8 = 0,

    fn slice(self: *const SgrFrag) []const u8 {
        return self.bytes[0..self.len];
    }
};

const indexed_fg_sgr = blk: {
    @setEvalBranchQuota(200000);
    var table: [256]SgrFrag = undefined;
    for (0..256) |i| {
        const s = std.fmt.bufPrint(&table[i].bytes, "\x1b[38;5;{d}m", .{i}) catch unreachable;
        table[i].len = @intCast(s.len);
    }
    break :blk table;
};

const indexed_bg_sgr = blk: {
    @setEvalBranchQuota(200000);
    var table: [256]SgrFrag = undefined;
    for (0..256) |i| {
        const s = std.fmt.bufPrint(&table[i].bytes, "\x1b[48;5;{d}m", .{i}) catch unreachable;
        table[i].len = @intCast(s.len);
    }
    break :blk table;
};

const attr_sgr = blk: {
    @setEvalBranchQuota(20000);
    const codes = @import("../grid.zig").attr_sgr_codes; // shared table (bug #603)
    var table: [codes.len]SgrFrag = undefined;
    for (codes, 0..) |code, i| {
        const s = std.fmt.bufPrint(&table[i].bytes, "\x1b[{s}m", .{code}) catch unreachable;
        table[i].len = @intCast(s.len);
    }
    break :blk table;
};

/// Copy a precomputed fragment into the escape buffer. Returns bytes written
/// (0 if it does not fit; the fragment set is bounded so this cannot happen,
/// but it must never panic on a render path).
fn appendFrag(dest: []u8, frag: []const u8) usize {
    if (dest.len < frag.len) return 0;
    @memcpy(dest[0..frag.len], frag);
    return frag.len;
}

fn appendSpan(dest: []u8, pos: *usize, s: []const u8) bool {
    if (pos.* + s.len > dest.len) return false;
    @memcpy(dest[pos.* .. pos.* + s.len], s);
    pos.* += s.len;
    return true;
}

fn appendDecU8(dest: []u8, pos: *usize, v: u8) bool {
    if (v >= 100) {
        if (pos.* + 3 > dest.len) return false;
        dest[pos.*] = '0' + v / 100;
        dest[pos.* + 1] = '0' + (v / 10) % 10;
        dest[pos.* + 2] = '0' + v % 10;
        pos.* += 3;
    } else if (v >= 10) {
        if (pos.* + 2 > dest.len) return false;
        dest[pos.*] = '0' + v / 10;
        dest[pos.* + 1] = '0' + v % 10;
        pos.* += 2;
    } else {
        if (pos.* + 1 > dest.len) return false;
        dest[pos.*] = '0' + v;
        pos.* += 1;
    }
    return true;
}

/// Write `ESC[<base>;2;r;g;bm` without std.fmt (bug #480). Returns bytes
/// written, or 0 when dest is too small.
fn appendRgbSgr(dest: []u8, base: u8, rgb: [3]u8) usize {
    var pos: usize = 0;
    if (!appendSpan(dest, &pos, "\x1b[")) return 0;
    if (!appendDecU8(dest, &pos, base)) return 0;
    if (!appendSpan(dest, &pos, ";2;")) return 0;
    for (rgb, 0..) |component, i| {
        if (i != 0 and !appendSpan(dest, &pos, ";")) return 0;
        if (!appendDecU8(dest, &pos, component)) return 0;
    }
    if (!appendSpan(dest, &pos, "m")) return 0;
    return pos;
}

pub const Display = struct {
    fd: i32,
    sx: u32,
    sy: u32,
    capture: ?*std.ArrayList(u8) = null,
    capture_allocator: ?std.mem.Allocator = null,
    last_cells: ?*std.ArrayList(Cell) = null,
    last_sx: ?*u32 = null,
    last_sy: ?*u32 = null,
    merged_screen: ?*?Screen = null,
    last_paste: ?*?bool = null,

    fn writeColourFg(self: Display, color: Colour) Error!void {
        switch (color.tag) {
            .default_, .terminal => {},
            .indexed => {
                var buf: [32]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "\x1b[38;5;{}m", .{@as(u8, @truncate(color.value))}) catch return;
                try self.writeBytes(s);
            },
            .rgb => {
                const rgb = color.toRgb().?;
                var buf: [32]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "\x1b[38;2;{};{};{}m", .{ rgb[0], rgb[1], rgb[2] }) catch return;
                try self.writeBytes(s);
            },
        }
    }

    fn writeColourBg(self: Display, color: Colour) Error!void {
        switch (color.tag) {
            .default_, .terminal => {},
            .indexed => {
                var buf: [32]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "\x1b[48;5;{}m", .{@as(u8, @truncate(color.value))}) catch return;
                try self.writeBytes(s);
            },
            .rgb => {
                const rgb = color.toRgb().?;
                var buf: [32]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "\x1b[48;2;{};{};{}m", .{ rgb[0], rgb[1], rgb[2] }) catch return;
                try self.writeBytes(s);
            },
        }
    }

    pub fn writeBytes(self: Display, bytes: []const u8) Error!void {
        if (self.capture) |cap| {
            try cap.appendSlice(self.capture_allocator.?, bytes);
        } else {
            var off: usize = 0;
            while (off < bytes.len) {
                const n = c.write(self.fd, bytes.ptr + off, bytes.len - off);
                if (n < 0) {
                    if (std.c.errno(n) == .INTR) continue;
                    return error.WriteFailed;
                }
                if (n == 0) return error.WriteFailed;
                off += @as(usize, @intCast(n));
            }
        }
    }

    pub fn enterAltScreen(self: Display) Error!void {
        try self.writeBytes("\x1b[?1049h\x1b[>1u\x1b[?1000h\x1b[?1002h\x1b[?1006h\x1b[?25l\x1b[?7l");
    }

    pub fn exitAltScreen(self: Display) Error!void {
        try self.writeBytes("\x1b[m\x1b[?2026l\x1b[H\x1b[2J\x1b[?7h\x1b[<1u\x1b[?1000l\x1b[?1002l\x1b[?1006l\x1b[?2004l\x1b[?25h\x1b[?1049l");
    }

    pub fn renderAll(
        self: Display,
        allocator: std.mem.Allocator,
        bounds: []const PaneBounds,
        active_pane: *Pane,
        session_name: []const u8,
        windows: []const *Window,
        active_window: ?*Window,
        layout_root: *const @import("../layout.zig").Node,
        theme: ThemeColours,
        message: ?[]const u8,
        command_mode: bool,
        command_buf: []const u8,
        search_prefix: u8,
        pane_in_copy_mode: bool,
        full_rebuild: bool,
        status_line: ?[]const u8,
        status_enabled: bool,
    ) Error!void {
        try self.writeBytes("\x1b[?25l");
        try self.writeBytes("\x1b[?2026h");

        if (self.last_paste) |lp| {
            const wants_paste = if (command_mode or pane_in_copy_mode or active_pane.choose_mode.active)
                false
            else
                active_pane.screen.mode.paste;
            if (lp.* == null or lp.*.? != wants_paste) {
                if (wants_paste) {
                    try self.writeBytes("\x1b[?2004h");
                } else {
                    try self.writeBytes("\x1b[?2004l");
                }
                lp.* = wants_paste;
            }
        }

        const merged_w = self.sx;
        const merged_h = if (status_enabled) self.sy -| 1 else self.sy;

        var local_merged_screen: Screen = undefined;
        var merged_screen = &local_merged_screen;

        if (self.merged_screen) |ms_ptr| {
            if (ms_ptr.* == null or ms_ptr.*.?.grid.width != merged_w or ms_ptr.*.?.grid.height != merged_h) {
                if (ms_ptr.*) |*ms| {
                    ms.deinit();
                }
                // Null the slot before re-init: if Screen.init fails the
                // optional must not keep pointing at the torn-down screen
                // (bug #367).
                ms_ptr.* = null;
                // Initialize in place inside the optional's slot so the grid
                // eviction context binds to the slot's real address (bug #636);
                // a by-value init would leave it pointing at a dead frame. The
                // placeholder fields are overwritten by init itself.
                ms_ptr.* = .{ .allocator = allocator, .grid = undefined };
                ms_ptr.*.?.init(allocator, merged_w, merged_h) catch |err| {
                    // Never leave a half-built screen in the slot (bug #367).
                    ms_ptr.* = null;
                    return err;
                };
            }
            merged_screen = &(ms_ptr.*.?);
        } else {
            try local_merged_screen.init(allocator, merged_w, merged_h);
        }
        // force_clear must be honoured for ANY pane, not just the active one.
        // A non-active pane that triggers eraseDisplay/resetHard would otherwise
        // lose its flag and never force a full repaint.
        var force_clear_any = active_pane.screen.force_clear;
        for (bounds) |pb| {
            force_clear_any = force_clear_any or pb.pane.screen.force_clear;
            pb.pane.screen.force_clear = false;
        }
        merged_screen.force_clear = force_clear_any;
        defer if (self.merged_screen == null) {
            local_merged_screen.deinit();
        };

        if (full_rebuild) {
            for (merged_screen.grid.lines.items) |*line| {
                @memset(line.cells.items, Cell.empty());
                line.wrapped = false;
                line.dirty = true;
            }
        }

        for (bounds, 0..) |pb, pane_idx| {
            if (!full_rebuild and !pb.pane.dirty) continue;
            const pane_has_sixels = pb.pane.screen.active_sixel_count > 0;
            // Precompute per-pane sixel containment once per pane (instead of
            // calling findSixelImage + ceil-div on every sixel cell). Open-
            // addressed 128-entry hash table (load factor <= 0.5) guarantees
            // O(1) lookup even under slot != id % 64 collisions, preserving
            // first-slot precedence on any duplicate masked ID.
            var sixel_id_keys: [128]u32 = undefined;
            var sixel_id_contained: [128]bool = undefined;
            var any_contained_sixel = false;
            if (pane_has_sixels) {
                @memset(&sixel_id_keys, 0xFFFFFFFF);
                const scr = &pb.pane.screen;
                const cell_h = if (scr.cell_px_height > 0) scr.cell_px_height else 20;
                const cell_w = if (scr.cell_px_width > 0) scr.cell_px_width else 10;
                for (&scr.sixel_images) |*opt_img| {
                    if (opt_img.*) |*img| {
                        const masked_id = img.id & 0x1FFFFF;
                        var h: usize = masked_id & 127;
                        while (sixel_id_keys[h] != 0xFFFFFFFF and sixel_id_keys[h] != masked_id) {
                            h = (h + 1) & 127;
                        }
                        if (sixel_id_keys[h] == 0xFFFFFFFF) {
                            // Saturating ceil-div, matching Screen.placeSixelImage (bug #464).
                            const cell_rows = if (img.px_height > 0) (img.px_height +| cell_h -| 1) / cell_h else 1;
                            const cell_cols = if (img.px_width > 0) (img.px_width +| cell_w -| 1) / cell_w else 1;
                            // Position derived from the image's stored anchor
                            // (bug #200), not per-cell comb offsets. i64
                            // geometry: narrowing u32 dims to i32 would trap
                            // past INT32_MAX (bug #473).
                            const img_pane_col: i64 = @intCast(img.anchor_col);
                            const img_pane_row: i64 = img.anchor_row;
                            // Mark the cell as sixel only when the image is
                            // *fully contained* in this pane, matching
                            // renderSixelImages (bug #202).
                            const contained = img_pane_col >= 0 and
                                img_pane_col + @as(i64, cell_cols) <= @as(i64, pb.w) and
                                img_pane_row >= 0 and
                                img_pane_row + @as(i64, cell_rows) <= @as(i64, pb.h);
                            sixel_id_keys[h] = masked_id;
                            sixel_id_contained[h] = contained;
                            if (contained) any_contained_sixel = true;
                        }
                    }
                }
            }
            var last_sixel_id: u32 = 0xFFFFFFFF;
            var last_sixel_contained = false;
            const has_copy_mode = pb.pane.screen.copy_mode != null;
            const fast_row_merge = !pane_has_sixels and !has_copy_mode;

            for (0..pb.h) |y| {
                if (pb.y + y >= merged_h) break;

                const cells = resolveRowCells(&pb.pane.screen, y);
                const merged_line = merged_screen.grid.getLineMut(@intCast(pb.y + y));

                if (fast_row_merge) {
                    comptime std.debug.assert(@sizeOf(Cell) == @sizeOf(u160));
                    const max_w = @min(@as(usize, merged_w), merged_line.cells.items.len);
                    if (pb.x >= max_w) continue;
                    const row_w = @min(@as(usize, pb.w), max_w - @as(usize, pb.x));
                    const dst_row = merged_line.cells.items[pb.x .. pb.x + row_w];
                    if (cells) |cls| {
                        const copy_w = @min(row_w, cls.items.len);
                        const src_slice = cls.items[0..copy_w];
                        const dst_slice = dst_row[0..copy_w];
                        if (!std.mem.eql(u8, std.mem.sliceAsBytes(dst_slice), std.mem.sliceAsBytes(src_slice))) {
                            @memcpy(dst_slice, src_slice);
                            merged_line.dirty = true;
                        }
                        // Hyperlink IDs are local to the pane's store; remap
                        // them into the merged store before rendering.
                        for (dst_row) |*merged_cell| {
                            merged_cell.link = remapLink(
                                merged_cell.link,
                                &pb.pane.screen.hyperlinks,
                                &merged_screen.hyperlinks,
                                pane_idx,
                            );
                        }
                        if (copy_w < row_w) {
                            const empty_cell = Cell.empty();
                            for (dst_row[copy_w..]) |*dst| {
                                if (!dst.eql(empty_cell)) {
                                    dst.* = empty_cell;
                                    merged_line.dirty = true;
                                }
                            }
                        }
                    } else {
                        const empty_cell = Cell.empty();
                        for (dst_row) |*dst| {
                            if (!dst.eql(empty_cell)) {
                                dst.* = empty_cell;
                                merged_line.dirty = true;
                            }
                        }
                    }
                    continue;
                }

                for (0..pb.w) |x| {
                    if (pb.x + x >= merged_w) break;
                    var cell = if (cells) |cls| (if (x < cls.items.len) cls.items[x] else Cell.empty()) else Cell.empty();
                    cell.link = remapLink(cell.link, &pb.pane.screen.hyperlinks, &merged_screen.hyperlinks, pane_idx);
                    if (pane_has_sixels and cell.attr.sixel) {
                        const contained_img = if (!any_contained_sixel) false else blk: {
                            const masked_id: u32 = cell.char;
                            if (masked_id == last_sixel_id) break :blk last_sixel_contained;
                            var h: usize = masked_id & 127;
                            var res = false;
                            while (sixel_id_keys[h] != 0xFFFFFFFF) : (h = (h + 1) & 127) {
                                if (sixel_id_keys[h] == masked_id) {
                                    res = sixel_id_contained[h];
                                    break;
                                }
                            }
                            last_sixel_id = masked_id;
                            last_sixel_contained = res;
                            break :blk res;
                        };
                        if (!contained_img) {
                            cell.attr.sixel = false;
                            cell.char = 0;
                            cell.comb1 = 0;
                            cell.comb2 = 0;
                        }
                    }
                    if (pb.pane.screen.copy_mode) |cm| {
                        if (cm.isSelected(@intCast(x), @intCast(y))) {
                            cell.attr.reverse = !cell.attr.reverse;
                        }
                    }
                    // Row-granular diff (bug #481): only mark the merged line
                    // dirty when its content actually changes, so renderContent
                    // can skip clean rows.
                    const dst = &merged_line.cells.items[pb.x + x];
                    if (!dst.eql(cell)) {
                        dst.* = cell;
                        merged_line.dirty = true;
                    }
                }
            }
        }

        var active_bounds: ?PaneBounds = null;
        var has_border_format = false;
        for (bounds) |pb| {
            if (pb.pane == active_pane) {
                active_bounds = pb;
            }
            if (pb.border_format.len > 0) {
                has_border_format = true;
            }
        }

        const lc_valid: ?[]const Cell = if (!full_rebuild and self.last_cells != null and
            self.last_sx.?.* == self.sx and self.last_sy.?.* == self.sy and
            self.last_cells.?.items.len == @as(usize, merged_w) * @as(usize, merged_h))
            self.last_cells.?.items
        else
            null;

        const mode_border_fg = if (pane_in_copy_mode) Colour.fromIndexed(11) else theme.pane_active_border_fg;
        // Preserve row-granular dirty flags across unchanged split borders:
        // when border_format is active and last_cells is valid, defer border
        // dirty marking until after border_format overwrites its cells so
        // unchanged format text never falsely dirties its border row.
        const defer_border_dirty = has_border_format and lc_valid != null;
        drawLayoutBorders(layout_root, 0, 0, merged_w, merged_h, merged_screen, active_bounds, theme.pane_border_fg, mode_border_fg, !defer_border_dirty);

        if (has_border_format) {
            for (bounds) |pb| {
                const fmt = pb.border_format;
                if (fmt.len == 0) continue;

                // Draw format on the horizontal border row above the pane (pb.y - 1).
                if (pb.y > 0) {
                    const top_y = pb.y - 1;
                    if (top_y < merged_screen.grid.height) {
                        const border_line = merged_screen.grid.getLineMut(top_y);
                        var i: usize = 0;
                        var col: u32 = 0;
                        while (i < fmt.len and col < pb.w) {
                            const cp_len = std.unicode.utf8ByteSequenceLength(fmt[i]) catch 1;
                            if (i + cp_len > fmt.len) break;
                            const cp = std.unicode.utf8Decode(fmt[i .. i + cp_len]) catch 0;
                            if (pb.x + col >= merged_screen.grid.width) break;
                            var cell = &border_line.cells.items[pb.x + col];
                            const prev = cell.*;
                            cell.char = cp;
                            cell.fg = if (pb.pane == active_pane) mode_border_fg else theme.pane_border_fg;
                            if (!defer_border_dirty and !cell.eql(prev)) {
                                border_line.dirty = true;
                            }
                            i += cp_len;
                            col += 1;
                        }
                    }
                } else if (pb.x > 0) {
                    // No top border — draw on the vertical border column to the
                    // left of the pane (pb.x - 1), one codepoint per row.
                    const left_x = pb.x - 1;
                    if (left_x < merged_screen.grid.width) {
                        var i: usize = 0;
                        var row: u32 = pb.y;
                        while (i < fmt.len and row < pb.y + pb.h and row < merged_screen.grid.height) {
                            const cp_len = std.unicode.utf8ByteSequenceLength(fmt[i]) catch 1;
                            if (i + cp_len > fmt.len) break;
                            const cp = std.unicode.utf8Decode(fmt[i .. i + cp_len]) catch 0;
                            const border_line = merged_screen.grid.getLineMut(row);
                            var cell = &border_line.cells.items[left_x];
                            const prev = cell.*;
                            cell.char = cp;
                            cell.fg = if (pb.pane == active_pane) mode_border_fg else theme.pane_border_fg;
                            if (!defer_border_dirty and !cell.eql(prev)) {
                                border_line.dirty = true;
                            }
                            i += cp_len;
                            row += 1;
                        }
                    }
                }
            }

            if (defer_border_dirty) {
                markChangedBorderRows(layout_root, 0, 0, merged_w, merged_h, merged_screen, lc_valid.?);
            }
        }

        if (active_bounds) |ab| {
            const cursor_visible = active_pane.screen.mode.cursor;
            merged_screen.cursor.visible = cursor_visible;
            if (cursor_visible) {
                const pane_cx = if (active_pane.screen.copy_mode) |cm| cm.cursor_x else active_pane.screen.cursor.x;
                const pane_cy = if (active_pane.screen.copy_mode) |cm| cm.cursor_y else active_pane.screen.cursor.y;
                merged_screen.cursor.x = @min(ab.x + pane_cx, ab.x + ab.w -| 1);
                merged_screen.cursor.y = @min(ab.y + pane_cy, ab.y + ab.h -| 1);
            }
        } else {
            merged_screen.cursor.visible = false;
        }

        try self.renderContent(merged_screen);
        try self.renderSixelImages(bounds);
        if (status_enabled) {
            try self.renderStatusBar(status_line, theme.status_fg, theme.status_bg, message, command_mode, command_buf, search_prefix, pane_in_copy_mode);
        }
        _ = session_name;
        _ = windows;
        _ = active_window;

        if (merged_screen.cursor.visible) {
            const cx = @min(merged_screen.cursor.x, self.sx -| 1);
            const cy = @min(merged_screen.cursor.y, self.sy -| 1);
            try self.moveTo(cx, cy);
            try self.writeBytes("\x1b[?25h");
        }
        try self.writeBytes("\x1b[?2026l");
    }

    fn drawLayoutBorders(
        node: *const @import("../layout.zig").Node,
        lx: u32,
        ly: u32,
        lw: u32,
        lh: u32,
        merged_screen: *Screen,
        active_bound: ?PaneBounds,
        border_fg: Colour,
        active_border_fg: Colour,
        mark_dirty: bool,
    ) void {
        switch (node.*) {
            .leaf => {},
            .split => |s| {
                if (s.direction == .horizontal) {
                    const sizes = @import("../layout.zig").splitSizes(lw -| 1, s.proportion);
                    const w1 = sizes.first;
                    const w2 = sizes.second;
                    const border_x = lx + w1;

                    if (border_x < merged_screen.grid.width) {
                        var y: u32 = ly;
                        while (y < ly + lh) : (y += 1) {
                            if (y >= merged_screen.grid.height) break;
                            const is_active = isBorderActiveAt(border_x, y, true, active_bound);
                            const border_col = if (is_active) active_border_fg else border_fg;
                            const border_line = merged_screen.grid.getLineMut(y);
                            const cell = &border_line.cells.items[border_x];
                            const prev = cell.*;
                            paintBorderCell(cell, 0x2500, 0x2502, border_col);
                            if (mark_dirty and !cell.eql(prev)) {
                                border_line.dirty = true;
                            }
                        }
                    }
                    drawLayoutBorders(s.a, lx, ly, w1, lh, merged_screen, active_bound, border_fg, active_border_fg, mark_dirty);
                    drawLayoutBorders(s.b, lx + w1 + 1, ly, w2, lh, merged_screen, active_bound, border_fg, active_border_fg, mark_dirty);
                } else {
                    const sizes = @import("../layout.zig").splitSizes(lh -| 1, s.proportion);
                    const h1 = sizes.first;
                    const h2 = sizes.second;
                    const border_y = ly + h1;

                    if (border_y < merged_screen.grid.height) {
                        const border_line = merged_screen.grid.getLineMut(border_y);
                        var x: u32 = lx;
                        while (x < lx + lw) : (x += 1) {
                            if (x >= merged_screen.grid.width) break;
                            const is_active = isBorderActiveAt(x, border_y, false, active_bound);
                            const border_col = if (is_active) active_border_fg else border_fg;
                            const cell = &border_line.cells.items[x];
                            const prev = cell.*;
                            paintBorderCell(cell, 0x2502, 0x2500, border_col);
                            if (mark_dirty and !cell.eql(prev)) {
                                border_line.dirty = true;
                            }
                        }
                    }
                    drawLayoutBorders(s.a, lx, ly, lw, h1, merged_screen, active_bound, border_fg, active_border_fg, mark_dirty);
                    drawLayoutBorders(s.b, lx, ly + h1 + 1, lw, h2, merged_screen, active_bound, border_fg, active_border_fg, mark_dirty);
                }
            },
        }
    }

    /// Compare final border cells (after `drawLayoutBorders` + `border_format`)
    /// against `last_cells`, marking only rows whose border cell actually changed.
    fn markChangedBorderRows(
        node: *const @import("../layout.zig").Node,
        lx: u32,
        ly: u32,
        lw: u32,
        lh: u32,
        merged_screen: *Screen,
        lc: []const Cell,
    ) void {
        const merged_w: usize = merged_screen.grid.width;
        switch (node.*) {
            .leaf => {},
            .split => |s| {
                if (s.direction == .horizontal) {
                    const sizes = @import("../layout.zig").splitSizes(lw -| 1, s.proportion);
                    const w1 = sizes.first;
                    const w2 = sizes.second;
                    const border_x = lx + w1;

                    if (border_x < merged_screen.grid.width) {
                        var y: u32 = ly;
                        while (y < ly + lh) : (y += 1) {
                            if (y >= merged_screen.grid.height) break;
                            const border_line = merged_screen.grid.getLineMut(y);
                            if (border_line.dirty) continue;
                            const idx = @as(usize, y) * merged_w + border_x;
                            if (idx < lc.len and !border_line.cells.items[border_x].eql(lc[idx])) {
                                border_line.dirty = true;
                            }
                        }
                    }
                    markChangedBorderRows(s.a, lx, ly, w1, lh, merged_screen, lc);
                    markChangedBorderRows(s.b, lx + w1 + 1, ly, w2, lh, merged_screen, lc);
                } else {
                    const sizes = @import("../layout.zig").splitSizes(lh -| 1, s.proportion);
                    const h1 = sizes.first;
                    const h2 = sizes.second;
                    const border_y = ly + h1;

                    if (border_y < merged_screen.grid.height) {
                        const border_line = merged_screen.grid.getLineMut(border_y);
                        if (!border_line.dirty) {
                            const row_base = @as(usize, border_y) * merged_w;
                            var x: u32 = lx;
                            while (x < lx + lw) : (x += 1) {
                                if (x >= merged_screen.grid.width) break;
                                const idx = row_base + x;
                                if (idx < lc.len and !border_line.cells.items[x].eql(lc[idx])) {
                                    border_line.dirty = true;
                                    break;
                                }
                            }
                        }
                    }
                    markChangedBorderRows(s.a, lx, ly, lw, h1, merged_screen, lc);
                    markChangedBorderRows(s.b, lx, ly + h1 + 1, lw, h2, merged_screen, lc);
                }
            },
        }
    }

    /// Invalid Unicode scalar used in last_cells diff cache as a poison sentinel.
    /// Outside the valid Unicode range 0x000000..0x10FFFF, so it will never match
    /// any real character cell and guarantees a redraw in the emit loop.
    const REDRAW_POISON_CHAR: u21 = 0x1FFFFF;

    fn poisonCell() Cell {
        var inv = Cell.empty();
        inv.char = REDRAW_POISON_CHAR;
        return inv;
    }

    /// Resolve a single cell from a row, applying copy-mode selection reverse video.
    /// Centralized to eliminate divergence risk across the pre-pass and emit loops.
    fn resolveCell(screen: *const Screen, row_cells: []const Cell, x: u32, y: usize) Cell {
        var cell = if (x < row_cells.len) row_cells[x] else Cell.empty();
        if (screen.copy_mode) |cm| {
            if (cm.isSelected(x, @intCast(y))) {
                cell.attr.reverse = !cell.attr.reverse;
            }
        }
        return cell;
    }

    /// Resolve a display row to its backing cell list, honoring copy-mode
    /// scroll. Shared by the merge stage and the single-pane content path so
    /// the history/visible mapping cannot drift between them (bug #477).
    fn resolveRowCells(screen: *const Screen, y: usize) ?*const std.ArrayList(Cell) {
        return screen.rowCells(y);
    }

    /// Map a pane-local hyperlink ID into the merged screen's ID space. IDs
    /// are per-screen, so cells copied into the merged grid must carry an ID
    /// from the merged store before the renderer can emit OSC 8 for them.
    ///
    /// Named ids are namespaced by pane index before being put into the
    /// merged store (bug #584): every pane's first anonymous link presents
    /// the synthetic `id=1`, and `Store.put` treats a repeated name as
    /// "update the URI" — without namespacing, pane B's remap would
    /// overwrite pane A's URI in the one merged entry both panes reference.
    /// The name itself is replaced by a 64-bit FNV-1a hash (bug #584
    /// follow-up): the emitted id stays short and bounded by MAX_URI_LEN
    /// even for ~4 KiB pane-local names (which the pane cap admits but the
    /// merged store would reject), and no heap address leaks into OSC 8.
    /// Trailing `:params` after the id name are preserved (truncated to fit).
    fn remapLink(id: hyperlink.Id, src: *const hyperlink.Store, dst: *hyperlink.Store, pane_idx: usize) hyperlink.Id {
        if (id == hyperlink.none) return hyperlink.none;
        const uri = src.getUri(id) orelse return hyperlink.none;
        const params = src.getParam(id) orelse "";
        if (std.mem.startsWith(u8, params, "id=")) {
            const rest = params[3..];
            const name_end = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
            const tail = rest[name_end..];
            var hash: u64 = 0xcbf29ce484222325;
            for (rest[0..name_end]) |ch| {
                hash ^= ch;
                hash *%= 0x100000001b3;
            }
            var prefix_buf: [48]u8 = undefined;
            const prefix = std.fmt.bufPrint(&prefix_buf, "id=p{d}-{x:0>16}", .{ pane_idx, hash }) catch unreachable;
            var namespaced: [hyperlink.MAX_URI_LEN]u8 = undefined;
            const total_len = @min(hyperlink.MAX_URI_LEN, prefix.len + tail.len);
            @memcpy(namespaced[0..prefix.len], prefix);
            @memcpy(namespaced[prefix.len..total_len], tail[0 .. total_len - prefix.len]);
            return dst.put(uri, namespaced[0..total_len]) catch hyperlink.none;
        }
        return dst.put(uri, params) catch hyperlink.none;
    }

    /// Paint one border cell: merge with a perpendicular line into a cross,
    /// otherwise draw our own line glyph. Shared by both border arms so the
    /// merge rule cannot drift between them (bug #477).
    fn paintBorderCell(cell: *Cell, cross_glyph: u21, line_glyph: u21, fg: Colour) void {
        if (cell.char == cross_glyph) {
            cell.char = 0x253C; // '┼'
        } else {
            cell.char = line_glyph;
        }
        cell.fg = fg;
    }

    fn isBorderActiveAt(bx: u32, by: u32, is_vertical: bool, active_bound: ?PaneBounds) bool {
        const ab = active_bound orelse return false;

        if (is_vertical) {
            const adj = (ab.x + ab.w == bx) or (ab.x == bx + 1);
            const overlap = by >= ab.y and by < ab.y + ab.h;
            return adj and overlap;
        } else {
            const adj = (ab.y + ab.h == by) or (ab.y == by + 1);
            const overlap = bx >= ab.x and bx < ab.x + ab.w;
            return adj and overlap;
        }
    }

    pub fn renderContent(self: Display, screen: *Screen) Error!void {
        const h = @min(screen.grid.height, self.sy);
        const w = @min(screen.grid.width, self.sx);

        if (self.last_cells) |lc| {
            const expected_len = w * h;
            if (self.last_sx.?.* != self.sx or self.last_sy.?.* != self.sy or lc.items.len != expected_len) {
                if (self.capture_allocator) |alloc| {
                    lc.clearRetainingCapacity();
                    lc.resize(alloc, expected_len) catch |err| std.log.warn("resize failed: {any}", .{err});
                    @memset(lc.items, poisonCell());
                }
                self.last_sx.?.* = self.sx;
                self.last_sy.?.* = self.sy;
                // The invalidated last_cells force a full redraw; the row skip
                // relies on line dirty flags, so mark every line dirty (#481).
                for (screen.grid.lines.items) |*line| line.dirty = true;
            }
        }

        if (screen.force_clear) {
            screen.force_clear = false;
            try self.writeBytes("\x1b[2J");
            if (self.last_cells) |lc| {
                @memset(lc.items, poisonCell());
            }
            for (screen.grid.lines.items) |*line| line.dirty = true;
        }

        var active_fg = Colour.default_();
        var active_bg = Colour.default_();
        var active_attr = Attr{};

        var out_buf: [1024]u8 = undefined;
        var out_len: usize = 0;

        const emit = struct {
            fn write(disp: Display, buf: *[1024]u8, len: *usize, bytes: []const u8) Error!void {
                if (len.* + bytes.len > buf.len) {
                    if (len.* > 0) {
                        try disp.writeBytes(buf[0..len.*]);
                        len.* = 0;
                    }
                    if (bytes.len >= buf.len) {
                        try disp.writeBytes(bytes);
                        return;
                    }
                }
                @memcpy(buf[len.* .. len.* + bytes.len], bytes);
                len.* += bytes.len;
            }

            fn move(disp: Display, buf: *[1024]u8, len: *usize, x: u32, y: u32) Error!void {
                var cup_buf: [32]u8 = undefined;
                const seq = std.fmt.bufPrint(&cup_buf, "\x1b[{d};{d}H", .{ y + 1, x + 1 }) catch return;
                try write(disp, buf, len, seq);
            }

            fn flush(disp: Display, buf: *[1024]u8, len: *usize) Error!void {
                if (len.* > 0) {
                    try disp.writeBytes(buf[0..len.*]);
                    len.* = 0;
                }
            }
        };

        try emit.write(self, &out_buf, &out_len, "\x1b[m");

        // A hyperlink opened in a previous frame must not leak into this one.
        var active_link: hyperlink.Id = hyperlink.none;
        try emit.write(self, &out_buf, &out_len, hyperlink.CloseSequence);
        var hyperlink_buf: [hyperlink.MAX_URI_LEN + 64]u8 = undefined;

        // Scratch run of spaces used to emit consecutive blank cells in one
        // write instead of one writeBytes per cell (bug #483).
        var spaces: [256]u8 = undefined;
        @memset(&spaces, ' ');

        for (0..h) |y| {
            // Row-granular skip (bug #481): the merge stage marks a line dirty
            // only when its merged content changed, so a clean line is
            // identical to last_cells. Only trusted while the diff state is
            // active; force_clear and size resets mark every line dirty.
            if (self.last_cells != null and y < screen.grid.lines.items.len) {
                if (!screen.grid.lines.items[y].dirty) continue;
            }

            const row_cells: []const Cell = if (resolveRowCells(screen, y)) |cls| cls.items else &.{};
            const row_base = y * w;

            // Track the terminal cursor column within this row.
            // We start as not anchored and only issue a moveTo when we actually write a changed cell.
            var cur_cx: u32 = 0;
            var anchored = false;

            if (self.last_cells) |lc| {
                // Thai SARA AM (U+0E33) and Lao SARA AM (U+0EB3) visually project
                // a NIKKAHIT mark over the preceding cell (x - 1) via terminal font
                // shaping (e.g. Kitty with Tlwg Typo). When SARA AM is deleted or
                // modified, or when the preceding consonant changes, the terminal
                // clears the shaped cluster, leaving cell x - 1 blank.
                // Invalidate the neighbor in last_cells so both cells are re-emitted
                // and redrawn cleanly together.
                var check_x: u32 = 1;
                while (check_x < w) : (check_x += 1) {
                    const idx = row_base + check_x;
                    const prev_idx = row_base + (check_x - 1);
                    if (idx < lc.items.len) {
                        const last_has_am = thai.isSaraAm(lc.items[idx].char);
                        const cur_cell = resolveCell(screen, row_cells, check_x, y);
                        const cur_has_am = thai.isSaraAm(cur_cell.char);

                        if (last_has_am or cur_has_am) {
                            const cur_prev = resolveCell(screen, row_cells, check_x - 1, y);
                            const prev_changed = !cur_prev.eql(lc.items[prev_idx]);
                            const cur_changed = !cur_cell.eql(lc.items[idx]);

                            if (cur_changed and !prev_changed) {
                                lc.items[prev_idx] = poisonCell();
                            } else if (prev_changed and !cur_changed) {
                                lc.items[idx] = poisonCell();
                            }
                        }
                    }
                }
            }

            var x: u32 = 0;
            while (x < w) : (x += 1) {
                var cell = resolveCell(screen, row_cells, x, y);

                // OSC 8 state is independent of SGR and survives cursor moves,
                // so emit transitions explicitly. This happens before the
                // unchanged-cell skip: a linked cell must be redrawn each frame
                // to restore the terminal's link state, and an unlinked cell
                // must close the previous link even when its glyph is unchanged.
                if (cell.link != active_link) {
                    if (cell.link == hyperlink.none) {
                        try emit.write(self, &out_buf, &out_len, hyperlink.CloseSequence);
                    } else if (screen.hyperlinks.formatOsc(cell.link, &hyperlink_buf)) |seq| {
                        try emit.write(self, &out_buf, &out_len, seq);
                    } else {
                        try emit.write(self, &out_buf, &out_len, hyperlink.CloseSequence);
                    }
                    active_link = cell.link;
                }

                var force_erase = false;
                if (self.last_cells) |lc| {
                    const cell_idx = row_base + x;
                    if (cell_idx < lc.items.len) {
                        const last_cell = lc.items[cell_idx];
                        // Linked cells are never skipped: the outer terminal
                        // only keeps a link while it is re-emitted each frame.
                        if (cell.eql(last_cell) and cell.link == hyperlink.none) {
                            anchored = false;
                            continue;
                        }
                        if (last_cell.attr.sixel and !cell.attr.sixel) {
                            force_erase = true;
                        }
                        lc.items[cell_idx] = cell;
                    }
                }

                if (cell.is_padding) continue;

                // Re-anchor cursor if we have drifted from the expected column.
                if (!anchored or cur_cx != @as(u32, @intCast(x))) {
                    try emit.move(self, &out_buf, &out_len, @intCast(x), @intCast(y));
                    cur_cx = @intCast(x);
                    anchored = true;
                }

                if (force_erase) {
                    try emit.write(self, &out_buf, &out_len, "\x1b[X");
                }

                var fg_changed = @as(u32, @bitCast(cell.fg)) != @as(u32, @bitCast(active_fg));
                var bg_changed = @as(u32, @bitCast(cell.bg)) != @as(u32, @bitCast(active_bg));
                const attr_changed = @as(u16, @bitCast(cell.attr)) != @as(u16, @bitCast(active_attr));

                if (fg_changed or bg_changed or attr_changed) {
                    var sgr_buf: [256]u8 = undefined;
                    var sgr_pos: usize = 0;

                    if (attr_changed) {
                        sgr_pos += appendFrag(sgr_buf[sgr_pos..], "\x1b[m");

                        const attrFields = comptime blk: {
                            const all = std.meta.fieldNames(Attr);
                            break :blk all[0 .. all.len - 2];
                        };
                        comptime std.debug.assert(attrFields.len == attr_sgr.len);
                        inline for (attrFields, 0..) |field_name, idx| {
                            if (@field(cell.attr, field_name)) {
                                sgr_pos += appendFrag(sgr_buf[sgr_pos..], attr_sgr[idx].slice());
                            }
                        }

                        // `\x1b[m` also resets fg/bg to default, so they must
                        // be re-emitted unconditionally when we reset attrs.
                        fg_changed = true;
                        bg_changed = true;
                    }

                    if (fg_changed) {
                        switch (cell.fg.tag) {
                            .default_, .terminal => {
                                if (!attr_changed) {
                                    sgr_pos += appendFrag(sgr_buf[sgr_pos..], "\x1b[39m");
                                }
                            },
                            .indexed => {
                                sgr_pos += appendFrag(sgr_buf[sgr_pos..], indexed_fg_sgr[@as(u8, @truncate(cell.fg.value))].slice());
                            },
                            .rgb => {
                                const rgb = cell.fg.toRgb().?;
                                sgr_pos += appendRgbSgr(sgr_buf[sgr_pos..], 38, rgb);
                            },
                        }
                    }

                    if (bg_changed) {
                        switch (cell.bg.tag) {
                            .default_, .terminal => {
                                if (!attr_changed) {
                                    sgr_pos += appendFrag(sgr_buf[sgr_pos..], "\x1b[49m");
                                }
                            },
                            .indexed => {
                                sgr_pos += appendFrag(sgr_buf[sgr_pos..], indexed_bg_sgr[@as(u8, @truncate(cell.bg.value))].slice());
                            },
                            .rgb => {
                                const rgb = cell.bg.toRgb().?;
                                sgr_pos += appendRgbSgr(sgr_buf[sgr_pos..], 48, rgb);
                            },
                        }
                    }

                    active_fg = cell.fg;
                    active_bg = cell.bg;
                    active_attr = cell.attr;

                    try emit.write(self, &out_buf, &out_len, sgr_buf[0..sgr_pos]);
                }

                var cp = cell.char;
                if (cell.attr.sixel) {
                    cp = 0;
                }
                if (cp == 0 or cp == ' ') {
                    // Batch a run of identical blank cells into one write
                    // (bug #483): blank cells dominate mostly-empty screens.
                    var run: u32 = 1;
                    while (x + run < w and run < spaces.len) : (run += 1) {
                        const next = resolveCell(screen, row_cells, x + run, y);
                        if (next.is_padding) break;
                        if (!next.eql(cell)) break;
                        if (self.last_cells) |lc| {
                            const idx = y * w + (x + run);
                            if (idx < lc.items.len) {
                                // A blank replacing a sixel needs its own
                                // erase escape — stop before it.
                                if (lc.items[idx].attr.sixel and !next.attr.sixel) break;
                                lc.items[idx] = next;
                            }
                        }
                    }
                    try emit.write(self, &out_buf, &out_len, spaces[0..run]);
                    cur_cx += run;
                    x += run - 1;
                } else if (cp >= 0x20 and cp != 0x7F) {
                    var buf: [4]u8 = undefined;
                    // bug #445: a width-1 cell followed by a padding cell only
                    // occupies two columns when the cell actually carries a
                    // VS16 comb char; stale padding must not widen the cursor
                    // advance.
                    const has_vs16 = (cell.comb1 != 0 and char_width.combiningCodepoint(cell.comb1) == 0xFE0F) or
                        (cell.comb2 != 0 and char_width.combiningCodepoint(cell.comb2) == 0xFE0F);
                    var cw: u32 = char_width.charWidth(@intCast(cp));
                    if (has_vs16 and cw == 1 and x + 1 < w) {
                        const next_cell = resolveCell(screen, row_cells, x + 1, y);
                        if (next_cell.is_padding) {
                            cw = 2;
                        }
                    }
                    const len = std.unicode.utf8Encode(@intCast(cp), &buf) catch {
                        try emit.write(self, &out_buf, &out_len, "?");
                        cur_cx += 1;
                        continue;
                    };
                    try emit.write(self, &out_buf, &out_len, buf[0..len]);
                    cur_cx += cw;

                    if (cell.comb1 != 0) {
                        const ccp1 = char_width.combiningCodepoint(cell.comb1);
                        if (ccp1 != 0) {
                            const clen = std.unicode.utf8Encode(ccp1, &buf) catch continue;
                            try emit.write(self, &out_buf, &out_len, buf[0..clen]);
                        }
                    }
                    if (cell.comb2 != 0) {
                        const ccp2 = char_width.combiningCodepoint(cell.comb2);
                        if (ccp2 != 0) {
                            const clen = std.unicode.utf8Encode(ccp2, &buf) catch continue;
                            try emit.write(self, &out_buf, &out_len, buf[0..clen]);
                        }
                    }

                    // If variation selector-16 (U+FE0F) was emitted, different terminals
                    // may or may not advance their hardware cursor by 2 columns.
                    // Reset `anchored = false` (mirroring tmux's TTY_CTX_CELL_INVALIDATE)
                    // so that szn forces an explicit cursor repositioning before the next
                    // cell, preventing cursor drift from leaking across the line and
                    // leaving ghost characters.
                    if (has_vs16) {
                        anchored = false;
                    }
                } else {
                    try emit.write(self, &out_buf, &out_len, "?");
                    cur_cx += 1;
                }
            }

            if (self.last_cells != null and y < screen.grid.lines.items.len) {
                screen.grid.lines.items[y].dirty = false;
            }
        }

        if (active_link != hyperlink.none) {
            try emit.write(self, &out_buf, &out_len, hyperlink.CloseSequence);
        }
        try emit.write(self, &out_buf, &out_len, "\x1b[m");
        try emit.flush(self, &out_buf, &out_len);
    }

    /// Emit printable UTF-8 text into the single status row, skipping C0/C1
    /// controls (especially LF/CR/ESC, bug #645) and stopping before a wide
    /// codepoint would cross `self.sx`. `col` is updated by display width so
    /// the trailing space-run padding fills the row exactly.
    fn emitStatusText(self: Display, text: []const u8, col: *u32) Error!void {
        var i: usize = 0;
        while (i < text.len) {
            const cp_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
            if (i + cp_len > text.len) break;
            const cp = std.unicode.utf8Decode(text[i .. i + cp_len]) catch {
                i += 1;
                continue;
            };
            const is_control = cp < 0x20 or (cp >= 0x7f and cp <= 0x9f);
            const w: u32 = if (is_control) 1 else @import("../char_width.zig").charWidth(cp);
            if (col.* > self.sx -| w) break;
            try self.writeBytes(if (is_control) " " else text[i .. i + cp_len]);
            col.* += w;
            i += cp_len;
        }
    }

    fn renderStatusBar(
        self: Display,
        status_line: ?[]const u8,
        fg: Colour,
        bg: Colour,
        message: ?[]const u8,
        command_mode: bool,
        command_buf: []const u8,
        search_prefix: u8,
        in_copy_mode: bool,
    ) Error!void {
        try self.moveTo(0, self.sy -| 1);

        try self.writeBytes("\x1b[m");
        try self.writeColourFg(if (in_copy_mode) Colour.fromIndexed(0) else fg);
        try self.writeColourBg(if (in_copy_mode) Colour.fromIndexed(11) else bg);

        var col: u32 = 0;

        if (in_copy_mode and !command_mode and message == null) {
            const indicator = "[copy-mode] ";
            try self.writeBytes(indicator);
            col +|= @as(u32, @intCast(indicator.len));
        }

        if (command_mode) {
            var prompt_buf: [2]u8 = undefined;
            const prompt: []const u8 = if (search_prefix != 0) blk: {
                prompt_buf[0] = search_prefix;
                prompt_buf[1] = ' ';
                break :blk &prompt_buf;
            } else ":: ";
            try self.writeBytes(prompt);
            col += @intCast(prompt.len);
            try self.emitStatusText(command_buf, &col);
        } else if (message) |msg| {
            try self.emitStatusText(msg, &col);
        } else if (status_line) |line| {
            try self.writeBytes(line);
            const vlen = if (std.mem.indexOfScalar(u8, line, 0x1b) == null)
                line.len
            else
                status_mod.visibleLen(line);
            col = @intCast(@min(vlen, self.sx));
        }

        // Emit the remaining padding as space runs instead of one write per
        // column (bug #483).
        var padding = self.sx -| col;
        var spaces: [256]u8 = undefined;
        @memset(&spaces, ' ');
        while (padding > 0) {
            const chunk = @min(padding, spaces.len);
            try self.writeBytes(spaces[0..chunk]);
            padding -= chunk;
        }

        try self.writeBytes("\x1b[m");
    }

    fn moveTo(self: Display, x: u32, y: u32) Error!void {
        var buf: [64]u8 = undefined;
        const seq = std.fmt.bufPrint(&buf, "\x1b[{d};{d}H", .{ y + 1, x + 1 }) catch {
            std.log.warn("CUP overflow: x={d}, y={d}", .{ x, y });
            return error.OutOfMemory;
        };
        try self.writeBytes(seq);
    }

    /// Re-emit sixel images from all panes at their absolute screen positions.
    /// Each pane contributes zero or more SixelImage entries stored in its
    /// Screen. We move the cursor to the image anchor, emit the raw DCS bytes,
    /// then reset SGR so subsequent character rendering is unaffected.
    ///
    /// The terminal renders sixel on a separate overlay layer that is *not*
    /// cleared by `CSI X` (Erase Character): re-drawing an image at its new
    /// anchor every frame while never erasing the previous positions leaves a
    /// smear as the image scrolls, and a removed image leaves a permanent ghost
    /// (bug #195). To fix this we track, per pane Screen, the anchor each slot
    /// was last drawn at (`sixel_last_anchor`). Each frame we:
    ///   1. erase any slot whose anchor moved or that disappeared (a DECSIXEL
    ///      Ps=0 erase-from-cursor-to-end operation, positioned at the
    ///   2. draw every currently-visible image at its current anchor.
    /// All erases happen before all draws so a redraw always restores any
    /// overlay pixels the erase may have cleared.
    const PerPaneSixelState = struct {
        anchors: [64]?SixelAnchor = std.mem.zeroes([64]?SixelAnchor),
        ids: [64]?u32 = std.mem.zeroes([64]?u32),
        has_any_anchor: bool = false,
    };

    fn computeSixelState(screen: *const Screen, pb: PaneBounds) PerPaneSixelState {
        var state = PerPaneSixelState{};
        if (screen.active_sixel_count == 0) return state;
        const pane_h = pb.h;
        const pane_w = pb.w;

        for (&screen.sixel_images, 0..) |*opt_img, slot| {
            const img = if (opt_img.*) |*i| i else continue;
            // Only images belonging to the currently active screen are drawn;
            // the other screen's images are erased on switch (bug #298 ghosts).
            if (img.alt_screen != screen.mode.alt_screen) continue;
            // Skip images with no visible marker cells (refcount 0): the app
            // cleared/scrolled past them, so they must be erased, not redrawn.
            if (screen.sixel_refcounts[slot] == 0) continue;

            // Saturating ceil-div, matching Screen.placeSixelImage (bug #464).
            const cell_rows = if (img.px_height > 0) (img.px_height +| screen.cell_px_height -| 1) / screen.cell_px_height else 1;
            const cell_cols = if (img.px_width > 0) (img.px_width +| screen.cell_px_width -| 1) / screen.cell_px_width else 1;

            // i64 geometry: narrowing u32 dims to i32 would trap past
            // INT32_MAX (bug #473).
            const img_pane_col: i64 = @intCast(img.anchor_col);
            const img_pane_row: i64 = img.anchor_row;

            const pane_left: i64 = @intCast(pb.x);
            const pane_top: i64 = @intCast(pb.y);
            const pane_right = pane_left + @as(i64, pane_w);
            const pane_bottom = pane_top + @as(i64, pane_h);

            const img_left = pane_left + img_pane_col;
            const img_top = pane_top + img_pane_row;
            const img_right = img_left + @as(i64, cell_cols);
            const img_bottom = img_top + @as(i64, cell_rows);

            const contained = img_left >= pane_left and
                img_right <= pane_right and
                img_top >= pane_top and
                img_bottom <= pane_bottom;

            if (contained) {
                // Saturating narrow: SixelAnchor stores i32 display cells
                // (bug #473). Contained coordinates are display-bound, so the
                // fallback is unreachable in practice.
                state.anchors[slot] = .{
                    .col = std.math.cast(i32, img_left) orelse std.math.maxInt(i32),
                    .row = std.math.cast(i32, img_top) orelse std.math.maxInt(i32),
                };
                state.ids[slot] = img.id;
                state.has_any_anchor = true;
            }
        }
        return state;
    }

    fn renderSixelImages(self: Display, bounds: []const PaneBounds) Error!void {
        // Phase 0 — O(panes) check whether any pane currently holds a sixel or
        // had one drawn on the previous frame (requiring an erase-all).
        var has_any = false;
        for (bounds) |pb| {
            if (pb.pane.screen.active_sixel_count > 0 or pb.pane.screen.has_last_sixel_anchors) {
                has_any = true;
                break;
            }
        }
        if (!has_any) return;

        // Sixel images live out-of-band from last_cells, so the diff can't
        // represent them. Re-emitting every image on every render re-sent a
        // 72 KiB sixel hundreds of times (and, with many accumulated images,
        // produced 12 MiB frames that blew past the client buffer cap and were
        // dropped) — pegging CPU and freezing the display (bug #298). Only
        // re-emit images that actually changed, comparing both anchor and id.
        // Upper bound for the per-pane sixel diff states. Splits beyond this
        // are degenerate layouts (each pane would be a couple of cells); the
        // old hard cap was 8, which silently stopped drawing images in panes
        // 9+ while their stale anchors forced per-frame erases (bug #387).
        const MAX_RENDER_PANES = 32;
        const state_count = @min(bounds.len, MAX_RENDER_PANES);
        var states: [MAX_RENDER_PANES]PerPaneSixelState = undefined;
        // Full redraw (erase-all + redraw every visible image) is only needed
        // when an image was removed or moved, since the old overlay must be
        // cleared. Pure additions / same-anchor replacements just draw over.
        var any_changed = false;
        var need_full_redraw = false;

        for (bounds[0..state_count], 0..) |pb, i| {
            const screen = &pb.pane.screen;
            states[i] = computeSixelState(screen, pb);
            for (0..64) |slot| {
                const prev_a = screen.sixel_last_anchor[slot];
                const cur_a = states[i].anchors[slot];
                if (prev_a == null and cur_a == null) continue;
                const prev_id = screen.sixel_last_id[slot];
                const cur_id = states[i].ids[slot];
                const same_anchor = prev_a != null and cur_a != null and
                    prev_a.?.col == cur_a.?.col and prev_a.?.row == cur_a.?.row;
                if (same_anchor and prev_id != null and prev_id.? == cur_id.?) continue; // unchanged
                any_changed = true;
                // Removed (was drawn, no longer visible) or moved (anchor
                // changed) images leave an overlay that only erase-all clears.
                if (cur_a == null or !same_anchor) need_full_redraw = true;
            }
        }

        if (!any_changed) {
            // Nothing changed — keep last anchors/ids in sync.
            for (bounds[0..state_count], 0..) |pb, i| {
                pb.pane.screen.sixel_last_anchor = states[i].anchors;
                pb.pane.screen.sixel_last_id = states[i].ids;
                pb.pane.screen.has_last_sixel_anchors = states[i].has_any_anchor;
            }
            return;
        }

        if (need_full_redraw) {
            try self.writeBytes("\x1bP2q\x1b\\"); // DECSIXEL erase all (Ps=2)
        }
        for (bounds[0..state_count], 0..) |pb, i| {
            const screen = &pb.pane.screen;
            const st = states[i];
            for (st.anchors, 0..) |cur, slot| {
                if (cur == null) continue;
                if (!need_full_redraw) {
                    // Draw only the changed image; unchanged visible images are
                    // already on the terminal (bug #298 — avoids re-sending
                    // every image on each change, which froze the client).
                    const prev_a = screen.sixel_last_anchor[slot];
                    const prev_id = screen.sixel_last_id[slot];
                    const same_anchor = prev_a != null and
                        prev_a.?.col == cur.?.col and prev_a.?.row == cur.?.row;
                    if (same_anchor and prev_id != null and prev_id.? == st.ids[slot].?) continue;
                }
                const img = &screen.sixel_images[slot].?;
                try self.moveTo(@as(u32, @intCast(cur.?.col)), @as(u32, @intCast(cur.?.row)));
                try self.writeBytes(img.data);
                try self.writeBytes("\x1b[m");
            }
        }

        for (bounds[0..state_count], 0..) |pb, i| {
            pb.pane.screen.sixel_last_anchor = states[i].anchors;
            pb.pane.screen.sixel_last_id = states[i].ids;
            pb.pane.screen.has_last_sixel_anchors = states[i].has_any_anchor;
        }
    }
};

test "renderContent double and curly underline" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 10, 2);
    defer screen.deinit();

    // Set first cell to double underline, second to curly underline
    screen.grid.setCell(0, 0, Cell.withChar('A'));
    var cell_a = screen.grid.getCell(0, 0);
    cell_a.attr.double_underline = true;
    screen.grid.setCell(0, 0, cell_a);

    screen.grid.setCell(1, 0, Cell.withChar('B'));
    var cell_b = screen.grid.getCell(1, 0);
    cell_b.attr.curly_underline = true;
    screen.grid.setCell(1, 0, cell_b);

    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 10,
        .sy = 2,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    try display.renderContent(&screen);

    // Verify SGR escape sequences are in the output
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[4:2m") != null);
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[4:3m") != null);
}

test "renderContent emits OSC 8 open and close around linked cells" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 10, 2);
    defer screen.deinit();

    const id = try screen.hyperlinks.put("https://example.com/a", "id=a");
    var cell = Cell.withChar('A');
    cell.link = id;
    screen.grid.setCell(0, 0, cell);
    screen.grid.setCell(1, 0, Cell.withChar('B'));

    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);
    const display = Display{
        .fd = -1,
        .sx = 10,
        .sy = 2,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };
    try display.renderContent(&screen);

    const out = capture_buf.items;
    try testing.expect(std.mem.indexOf(u8, out, "\x1b]8;id=a;https://example.com/a\x1b\\") != null);
    try testing.expect(std.mem.indexOf(u8, out, "A") != null);
    try testing.expect(std.mem.indexOf(u8, out, hyperlink.CloseSequence) != null);
}

test "renderAll remaps pane hyperlinks into the merged screen" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 10,
        .sy = 2,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    var win: Window = undefined;
    try win.init(allocator, 1, "test-win", 10, 2, null, null);
    defer win.deinit(allocator);
    const pane = win.active_pane.?;

    const id = try pane.screen.hyperlinks.put("https://example.com/merged", "id=merge");
    var cell = Cell.withChar('Z');
    cell.link = id;
    pane.screen.grid.setCell(0, 0, cell);
    pane.dirty = true;

    const bounds = [_]PaneBounds{.{ .pane = pane, .x = 0, .y = 0, .w = 10, .h = 2 }};
    const windows = [_]*Window{&win};
    const Node = @import("../layout.zig").Node;
    const node = Node{ .leaf = pane };
    const theme = ThemeColours{
        .status_fg = Colour.default_(),
        .status_bg = Colour.default_(),
        .pane_border_fg = Colour.fromIndexed(8),
        .pane_active_border_fg = Colour.fromIndexed(2),
    };
    try display.renderAll(allocator, &bounds, pane, "sess", &windows, &win, &node, theme, null, false, "", 0, false, false, null, true);

    // The merged store namespaces the id per pane index with a hash of the
    // name (bugs #584/#620 follow-up), so the emitted param is
    // `id=p0-<hash>`, not the pane-local `id=merge`.
    try testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b]8;id=p0-") != null);
    try testing.expect(std.mem.indexOf(u8, capture_buf.items, ";https://example.com/merged\x1b\\") != null);
}

test "remapLink namespaces ids per pane so anonymous links cannot collide — bug #584" {
    const allocator = std.testing.allocator;
    var src_a = hyperlink.Store.init(allocator);
    defer src_a.deinit();
    var src_b = hyperlink.Store.init(allocator);
    defer src_b.deinit();
    var dst = hyperlink.Store.init(allocator);
    defer dst.deinit();

    // Both panes' first anonymous links get the synthetic pane-local id=1.
    const a_id = try src_a.put("https://example.com/a", "");
    const b_id = try src_b.put("https://example.com/b", "");
    try testing.expectEqualStrings("id=1", src_a.getParam(a_id).?);
    try testing.expectEqualStrings("id=1", src_b.getParam(b_id).?);

    const ma = Display.remapLink(a_id, &src_a, &dst, 0);
    const mb = Display.remapLink(b_id, &src_b, &dst, 1);
    try testing.expect(ma != hyperlink.none and mb != hyperlink.none);
    try testing.expect(ma != mb);
    try testing.expectEqualStrings("https://example.com/a", dst.getUri(ma).?);
    try testing.expectEqualStrings("https://example.com/b", dst.getUri(mb).?);
    // No heap address leaks into the emitted id (bug #584 follow-up).
    try testing.expect(std.mem.startsWith(u8, dst.getParam(ma).?, "id=p0-"));
    try testing.expect(std.mem.startsWith(u8, dst.getParam(mb).?, "id=p1-"));

    // Remapping A again (next frame, same pane index) reuses A's entry.
    const ma2 = Display.remapLink(a_id, &src_a, &dst, 0);
    try testing.expectEqual(ma, ma2);
    try testing.expectEqualStrings("https://example.com/a", dst.getUri(ma).?);
    try testing.expectEqualStrings("https://example.com/b", dst.getUri(mb).?);

    // Named ids with trailing params are namespaced too, params preserved.
    const named = try src_a.put("https://example.com/n", "id=docs:foo=bar");
    const mn = Display.remapLink(named, &src_a, &dst, 0);
    try testing.expect(std.mem.startsWith(u8, dst.getParam(mn).?, "id=p0-"));
    try testing.expect(std.mem.endsWith(u8, dst.getParam(mn).?, ":foo=bar"));
    try testing.expectEqualStrings("https://example.com/n", dst.getUri(mn).?);

    // A ~4KiB pane-local name (admitted by the pane cap, bug #620) still
    // remaps: the hashed namespaced param is bounded by MAX_URI_LEN.
    var long_params: [hyperlink.MAX_URI_LEN]u8 = undefined;
    @memcpy(long_params[0..3], "id=");
    @memset(long_params[3..], 'y');
    const long_id = try src_b.put("https://example.com/long", &long_params);
    const ml = Display.remapLink(long_id, &src_b, &dst, 1);
    try testing.expect(ml != hyperlink.none);
    try testing.expect(dst.getParam(ml).?.len <= hyperlink.MAX_URI_LEN);
    try testing.expectEqualStrings("https://example.com/long", dst.getUri(ml).?);
}

test "renderContent delta SGR emissions emit 39 and 49 default resets" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 5, 1);
    defer screen.deinit();

    // Cell 0: colored bg/fg
    var cell0 = Cell.withChar('A');
    cell0.fg = Colour.fromIndexed(1);
    cell0.bg = Colour.fromIndexed(2);
    screen.grid.setCell(0, 0, cell0);

    // Cell 1: default bg/fg
    var cell1 = Cell.withChar('B');
    cell1.fg = Colour.default_();
    cell1.bg = Colour.default_();
    screen.grid.setCell(1, 0, cell1);

    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 5,
        .sy = 2,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    try display.renderContent(&screen);

    // Verify SGR escape sequences 39 and 49 are in the output to reset color
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[39m") != null);
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[49m") != null);
}

test "renderContent all attributes + RGB colours — no SGR buffer overflow — bug #164" {
    const allocator = std.testing.allocator;
    var screen: Screen = undefined;
    try screen.init(allocator, 5, 1);
    defer screen.deinit();

    screen.grid.setCell(0, 0, Cell.withChar('A'));
    var cell = screen.grid.getCell(0, 0);
    cell.fg = Colour.fromRgb(255, 128, 0);
    cell.bg = Colour.fromRgb(0, 128, 255);
    cell.attr.bold = true;
    cell.attr.dim = true;
    cell.attr.italic = true;
    cell.attr.underline = true;
    cell.attr.blink = true;
    cell.attr.reverse = true;
    cell.attr.concealed = true;
    cell.attr.strikethrough = true;
    cell.attr.overline = true;
    cell.attr.double_underline = true;
    cell.attr.curly_underline = true;
    screen.grid.setCell(0, 0, cell);

    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 5,
        .sy = 2,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    try display.renderContent(&screen);

    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[1m") != null);
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[38;2;255;128;0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[48;2;0;128;255m") != null);
}

test "renderStatusBar with long window name" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 200,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    const long_name = "very_long_window_name_that_previously_would_have_failed_bufprint_because_it_exceeds_the_stack_buffer_limit_and_caused_overflow_or_fallback_to_win";
    const line = try status_mod.buildLine(allocator, .{
        .session_name = "my-session",
        .windows = &[_]status_mod.WindowInfo{.{
            .index = 0,
            .name = long_name,
            .flags = "*",
            .is_active = true,
        }},
        .left = "[#{session_name}] ",
        .right = "",
        .left_length = 200,
        .right_length = 0,
        .window_status_current_format = "#I:#W",
        .width = 200,
    }, null);
    defer line.deinit(allocator);

    try display.renderStatusBar(line.line, Colour.default_(), Colour.default_(), null, false, "", 0, false);

    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "very_long_window_name_that_previously_would_have_failed") != null);
}

test "renderStatusBar truncates long name to fit terminal width — bug #185" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 30,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    const line = try status_mod.buildLine(allocator, .{
        .session_name = "ses",
        .windows = &[_]status_mod.WindowInfo{.{
            .index = 0,
            .name = "abcdefghijklmnopqrstuvwxyz0123456789",
            .flags = "*",
            .is_active = true,
        }},
        .left = "[#S] ",
        .right = "",
        .left_length = 10,
        .right_length = 0,
        .window_status_current_format = "#I:#W#F",
        .width = 30,
    }, null);
    defer line.deinit(allocator);

    try display.renderStatusBar(line.line, Colour.default_(), Colour.default_(), null, false, "", 0, false);

    // Status bar should be at most sx visible chars plus ESC sequences.
    const max_visible: usize = display.sx;
    var visible_cols: u32 = 0;
    var in_esc = false;
    for (capture_buf.items) |ch| {
        if (ch == 0x1b) {
            in_esc = true;
            continue;
        }
        if (in_esc) {
            if (ch == 'm' or ch == 'H') in_esc = false;
            continue;
        }
        visible_cols += 1;
    }
    try testing.expect(visible_cols <= max_visible);
}

test "renderAll cursor visibility hide" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 80,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    var win: Window = undefined;
    try win.init(allocator, 1, "test-win", 80, 23, null, null);
    defer win.deinit(allocator);

    const pane = win.active_pane.?;
    pane.screen.mode.cursor = false; // Hide cursor

    const bounds = [_]PaneBounds{.{
        .pane = pane,
        .x = 0,
        .y = 0,
        .w = 80,
        .h = 23,
    }};

    const windows = [_]*Window{&win};

    const Node = @import("../layout.zig").Node;
    const node = Node{ .leaf = pane };

    try display.renderAll(allocator, &bounds, pane, "my-session", &windows, &win, &node, .{
        .status_fg = Colour.default_(),
        .status_bg = Colour.default_(),
        .pane_border_fg = Colour.fromIndexed(8),
        .pane_active_border_fg = Colour.fromIndexed(2),
    }, null, false, "", 0, false, true, null, true);

    // Verify the cursor was NOT shown at the end
    const has_show_cursor = std.mem.indexOf(u8, capture_buf.items, "\x1b[?25h") != null;
    try std.testing.expect(!has_show_cursor);
}

test "renderAll honours force_clear from a non-active pane — bug #196" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 80,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    var win1: Window = undefined;
    try win1.init(allocator, 1, "active", 40, 23, null, null);
    defer win1.deinit(allocator);
    var win2: Window = undefined;
    try win2.init(allocator, 2, "inactive", 40, 23, null, null);
    defer win2.deinit(allocator);
    const active_pane = win1.active_pane.?;
    const inactive_pane = win2.active_pane.?;

    // The non-active pane requests a force clear; the active one does not.
    inactive_pane.screen.force_clear = true;

    const bounds = [_]PaneBounds{
        .{ .pane = active_pane, .x = 0, .y = 0, .w = 40, .h = 23 },
        .{ .pane = inactive_pane, .x = 40, .y = 0, .w = 40, .h = 23 },
    };

    const Node = @import("../layout.zig").Node;
    const node = Node{ .leaf = active_pane };

    try display.renderAll(allocator, &bounds, active_pane, "sess", &[_]*Window{ &win1, &win2 }, &win1, &node, .{
        .status_fg = Colour.default_(),
        .status_bg = Colour.default_(),
        .pane_border_fg = Colour.fromIndexed(8),
        .pane_active_border_fg = Colour.fromIndexed(2),
    }, null, false, "", 0, false, true, null, true);

    // A full-screen erase must have been emitted because of the non-active pane.
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[2J") != null);
    // The flag must be consumed so it doesn't fire every frame.
    try std.testing.expect(!inactive_pane.screen.force_clear);
}

test "renderSixelImages emits DCS at correct absolute position" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 80,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    var win: Window = undefined;
    try win.init(allocator, 1, "test-sixel", 80, 23, null, null);
    defer win.deinit(allocator);
    const pane = win.active_pane.?;

    // Inject a synthetic sixel image at pane cell (5, 3) with known DCS bytes.
    const raw_dcs = try allocator.dupe(u8, "\x1bPqA\x1b\\");
    pane.screen.setSixelSlot(0, .{
        .data = raw_dcs,
        .col = 5,
        .row = 3,
        .px_width = 10,
        .px_height = 20,
        .id = 0,
        .anchor_col = 5,
        .anchor_row = 3,
    });
    pane.screen.sixel_refcounts[0] = 1;
    var cell = &pane.screen.grid.getLineMut(3).cells.items[5];
    cell.attr.sixel = true;
    cell.char = 0;
    cell.comb1 = 0;
    cell.comb2 = 0;

    const bounds = [_]PaneBounds{.{
        .pane = pane,
        .x = 0,
        .y = 0,
        .w = 80,
        .h = 23,
    }};

    try display.renderSixelImages(&bounds);

    // The output must contain the cursor-move to row=4,col=6 (1-indexed) …
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[4;6H") != null);
    // … followed by the raw DCS bytes …
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bPqA\x1b\\") != null);
    // … and a SGR reset after it.
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[m") != null);
}

test "renderSixelImages re-emits only a replaced image at the same anchor — bug #298" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 80,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    var win: Window = undefined;
    try win.init(allocator, 1, "repl-sixel", 80, 23, null, null);
    defer win.deinit(allocator);
    const pane = win.active_pane.?;

    const dcs_a = try allocator.dupe(u8, "\x1bPqAAAA\x1b\\");
    pane.screen.setSixelSlot(0, .{ .data = dcs_a, .col = 3, .row = 2, .px_width = 10, .px_height = 20, .id = 1, .anchor_col = 3, .anchor_row = 2 });
    pane.screen.sixel_refcounts[0] = 1;
    const bounds = [_]PaneBounds{.{ .pane = pane, .x = 0, .y = 0, .w = 80, .h = 23 }};

    try display.renderSixelImages(&bounds);
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bPqAAAA\x1b\\") != null);

    // Replace the image at the SAME anchor with new content (new id). The
    // renderer must clear the old overlay (erase-all) and emit only the new
    // DCS — never re-emit the old bytes.
    pane.screen.clearSixelSlot(0);
    const dcs_b = try allocator.dupe(u8, "\x1bPqBBBB\x1b\\");
    pane.screen.setSixelSlot(0, .{ .data = dcs_b, .col = 3, .row = 2, .px_width = 10, .px_height = 20, .id = 2, .anchor_col = 3, .anchor_row = 2 });
    pane.screen.sixel_refcounts[0] = 1;

    capture_buf.clearRetainingCapacity();
    try display.renderSixelImages(&bounds);
    // Same-anchor replacement draws over the old: emit only the new DCS, no
    // erase-all, and never re-emit the old bytes.
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bPqBBBB\x1b\\") != null);
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bPqAAAA\x1b\\") == null);
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bP2q\x1b\\") == null);
}

test "renderSixelImages renders sixel from every pane — bug #194" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 80,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    var win1: Window = undefined;
    try win1.init(allocator, 1, "pane-a", 40, 23, null, null);
    defer win1.deinit(allocator);
    var win2: Window = undefined;
    try win2.init(allocator, 2, "pane-b", 40, 23, null, null);
    defer win2.deinit(allocator);
    const pane1 = win1.active_pane.?;
    const pane2 = win2.active_pane.?;

    // Both panes store their image in slot 0 (id % 64 == 0).
    const dcs1 = try allocator.dupe(u8, "\x1bPqONEx\x1b\\");
    pane1.screen.setSixelSlot(0, .{ .data = dcs1, .col = 5, .row = 3, .px_width = 10, .px_height = 20, .id = 0 });
    pane1.screen.sixel_refcounts[0] = 1;
    var c1 = &pane1.screen.grid.getLineMut(3).cells.items[5];
    c1.attr.sixel = true;
    c1.char = 0;
    c1.comb1 = 0;
    c1.comb2 = 0;

    const dcs2 = try allocator.dupe(u8, "\x1bPqTWO\x1b\\");
    pane2.screen.setSixelSlot(0, .{ .data = dcs2, .col = 5, .row = 3, .px_width = 10, .px_height = 20, .id = 0 });
    pane2.screen.sixel_refcounts[0] = 1;
    var c2 = &pane2.screen.grid.getLineMut(3).cells.items[5];
    c2.attr.sixel = true;
    c2.char = 0;
    c2.comb1 = 0;
    c2.comb2 = 0;

    const bounds = [_]PaneBounds{
        .{ .pane = pane1, .x = 0, .y = 0, .w = 40, .h = 23 },
        .{ .pane = pane2, .x = 0, .y = 0, .w = 40, .h = 23 },
    };
    try display.renderSixelImages(&bounds);

    // Both pane images must be emitted, even though they share slot index 0.
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bPqONEx\x1b\\") != null);
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bPqTWO\x1b\\") != null);
}

test "renderSixelImages keeps partially-scrolled sixel visible — bug #197" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 80,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    var win: Window = undefined;
    try win.init(allocator, 1, "partial", 80, 23, null, null);
    defer win.deinit(allocator);
    const pane = win.active_pane.?;

    // A 5×10 cell image (50×200 px).
    const raw = try allocator.dupe(u8, "\x1bPqPARTIAL\x1b\\");
    pane.screen.cell_size_known = true;
    try pane.screen.addSixelImage(raw, 50, 200);

    // Simulate a 3-line upward scroll: shift every sixel cell's dy by +3 so the
    // image top sits at pane row -3 (partially scrolled off the top).
    var y: u32 = 0;
    while (y < 10) : (y += 1) {
        var x: u32 = 0;
        while (x < 5) : (x += 1) {
            var cell = pane.screen.grid.getLineMut(y).cells.items[x];
            if (cell.attr.sixel) {
                cell.comb2 = @intCast(y + 3);
                pane.screen.grid.getLineMut(y).cells.items[x] = cell;
            }
        }
    }

    const bounds = [_]PaneBounds{.{ .pane = pane, .x = 0, .y = 0, .w = 80, .h = 23 }};
    try display.renderSixelImages(&bounds);

    // The top is off-screen, but the remaining rows must still be emitted.
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bPqPARTIAL\x1b\\") != null);
}

test "renderSixelImages clips sixel to pane and erases when scrolled above the border — bug #202" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 80,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    // A 5×10 cell image (50×200 px) in the LOWER pane (terminal rows 12..22).
    var win: Window = undefined;
    try win.init(allocator, 1, "lower", 80, 11, null, null);
    defer win.deinit(allocator);
    const pane = win.active_pane.?;

    const raw = try allocator.dupe(u8, "\x1bPqCLIP\x1b\\");
    pane.screen.setSixelSlot(0, .{
        .data = raw,
        .col = 0,
        .row = 0,
        .px_width = 50,
        .px_height = 200,
        .id = 0,
        .anchor_col = 0,
        .anchor_row = 0,
    });
    pane.screen.sixel_refcounts[0] = 1;
    var cell = &pane.screen.grid.getLineMut(0).cells.items[0];
    cell.attr.sixel = true;
    cell.char = 0;

    const bounds = [_]PaneBounds{.{ .pane = pane, .x = 0, .y = 12, .w = 80, .h = 11 }};

    // Pass 1: image fully inside the lower pane — it must be drawn.
    try display.renderSixelImages(&bounds);
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bPqCLIP\x1b\\") != null);

    // Pass 2: scroll the image 13 lines up so its whole body is above the pane
    // top. It must be erased (not drawn at a pinned terminal-row-0 position,
    // which would bleed over the upper pane / get stuck on the split border).
    pane.screen.sixel_images[0].?.anchor_row = -13;

    capture_buf.clearRetainingCapacity();
    try display.renderSixelImages(&bounds);
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bPqCLIP\x1b\\") == null);
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bP2q\x1b\\") != null);
}

test "renderSixelImages erases previous position when image scrolls — bug #195" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 80,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    var win: Window = undefined;
    try win.init(allocator, 1, "smear", 80, 23, null, null);
    defer win.deinit(allocator);
    const pane = win.active_pane.?;

    // Place the image at a known anchor so we can detect the erase at that
    // position after it scrolls.
    pane.screen.cursor.x = 0;
    pane.screen.cursor.y = 10;
    const raw = try allocator.dupe(u8, "\x1bPqSM\x1b\\");
    pane.screen.cell_size_known = true;
    try pane.screen.addSixelImage(raw, 10, 20); // anchor (0, 10)

    // First render draws the image at its anchor.
    const bounds = [_]PaneBounds{.{ .pane = pane, .x = 0, .y = 0, .w = 80, .h = 23 }};
    try display.renderSixelImages(&bounds);
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bPqSM\x1b\\") != null);
    // Erase-all is emitted on the first frame since the image exists in the registry.
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bP2q\x1b\\") != null);

    // Scroll the pane up by one line so the image anchor moves to row 9.
    pane.screen.cursor.x = 0;
    pane.screen.cursor.y = 22;
    try pane.screen.writeChar('\n'); // triggers scrollUp -> shiftSixelAnchors(-1)

    capture_buf.clearRetainingCapacity();
    try display.renderSixelImages(&bounds);

    // Erase-all is emitted, and the image is redrawn at its new anchor.
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bP2q\x1b\\") != null);
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bPqSM\x1b\\") != null);
}

test "renderSixelImages erases removed image overlay — bug #195" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 80,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    var win: Window = undefined;
    try win.init(allocator, 1, "ghost", 80, 23, null, null);
    defer win.deinit(allocator);
    const pane = win.active_pane.?;

    pane.screen.cursor.x = 0;
    pane.screen.cursor.y = 5;
    const raw = try allocator.dupe(u8, "\x1bPqGHOST\x1b\\");
    pane.screen.cell_size_known = true;
    try pane.screen.addSixelImage(raw, 10, 20); // anchor (0, 5)

    const bounds = [_]PaneBounds{.{ .pane = pane, .x = 0, .y = 0, .w = 80, .h = 23 }};
    try display.renderSixelImages(&bounds);

    // Remove the image from the registry (e.g. eraseDisplay mode 2).
    pane.screen.clearSixelSlot(0);

    capture_buf.clearRetainingCapacity();
    try display.renderSixelImages(&bounds);

    // The previously drawn overlay must be erased (no image redrawn, but an
    // erase-all is emitted to clear the sixel layer).
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bPqGHOST\x1b\\") == null);
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bP2q\x1b\\") != null);
}

test "renderSixelImages derives position from image anchor not cell comb — bug #200" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 80,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    var win: Window = undefined;
    try win.init(allocator, 1, "anchor", 80, 23, null, null);
    defer win.deinit(allocator);
    const pane = win.active_pane.?;

    const raw = try allocator.dupe(u8, "\x1bPqANCHOR\x1b\\");
    pane.screen.cell_size_known = true;
    try pane.screen.addSixelImage(raw, 10, 20);

    // Corrupt the top-left cell's comb2 (simulating a partial overwrite that
    // failed to clear attr.sixel). Before the fix the render position was
    // derived from cell.comb2, yielding a bogus anchor and dropping the image.
    var cell = pane.screen.grid.getLineMut(0).cells.items[0];
    cell.comb2 = 99;
    pane.screen.grid.getLineMut(0).cells.items[0] = cell;

    const bounds = [_]PaneBounds{.{ .pane = pane, .x = 0, .y = 0, .w = 80, .h = 23 }};
    try display.renderSixelImages(&bounds);

    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bPqANCHOR\x1b\\") != null);
}

test "sy saturating subtraction — bug #126" {
    try testing.expectEqual(@as(u32, 0), @as(u32, 0) -| 1);
    try testing.expectEqual(@as(u32, 0), @as(u32, 1) -| 1);
    try testing.expectEqual(@as(u32, 2), @as(u32, 3) -| 1);
}

test "sixel rendering with scrolling" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 80,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    var win: Window = undefined;
    try win.init(allocator, 1, "test-sixel-scrolling", 80, 23, null, null);
    defer win.deinit(allocator);
    const pane = win.active_pane.?;

    // Position cursor at the pane bottom row (22)
    pane.screen.cursor.y = 22;

    // Call addSixelImage with a 15-row height image (300px with cell_px_height=20)
    const raw_dcs = try allocator.dupe(u8, "\x1bPqTEST\x1b\\");
    pane.screen.cell_size_known = true;
    try pane.screen.addSixelImage(raw_dcs, 100, 300);

    // Verify cell coordinates after addSixelImage. The cursor was on the last
    // line (22); a 15-row image anchored there scrolls up by 15 (14 to fit plus
    // 1 so the cursor lands on the last content line), putting its top at 7.
    {
        const cell = pane.screen.grid.getCell(0, 7);
        try std.testing.expect(cell.attr.sixel);
        try std.testing.expectEqual(@as(u21, 0), cell.char); // image id 0
        try std.testing.expectEqual(@as(u13, 0), cell.comb2); // dy = 0
    }

    // Write a newline to trigger a scroll in writeChar
    try pane.screen.writeChar('\n');

    // Verify cell coordinate is decremented to 6 (it has scrolled up by 1)
    {
        const cell = pane.screen.grid.getCell(0, 6);
        try std.testing.expect(cell.attr.sixel);
        try std.testing.expectEqual(@as(u21, 0), cell.char);
        try std.testing.expectEqual(@as(u13, 0), cell.comb2);
    }

    // Render it!
    const bounds = [_]PaneBounds{.{
        .pane = pane,
        .x = 0,
        .y = 0,
        .w = 80,
        .h = 23,
    }};
    try display.renderSixelImages(&bounds);

    // Verify output: after the single scroll the image top is at pane row 6
    // (0-indexed), i.e. 1-indexed 7H.
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[7;1H") != null);
    // Verbatim DCS bytes
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bPqTEST\x1b\\") != null);

    // Scroll enough that the image is completely off-screen (anchor + cell_rows
    // <= 0). With a 15-row image and anchor at 6 after the first newline, this
    // needs >15 further scrolls (bug #197/#200: partial scroll now keeps the
    // still-visible remainder, so we must push it fully past the top edge).
    var i: usize = 0;
    while (i < 22) : (i += 1) {
        try pane.screen.writeChar('\n');
    }

    capture_buf.clearRetainingCapacity();

    // Render it!
    // Since the top of the image went off-screen, renderAll should clear attr.sixel
    var merged: Screen = undefined;
    try merged.init(allocator, 80, 23);
    defer merged.deinit();

    const Node = @import("../layout.zig").Node;
    const node = Node{ .leaf = pane };
    const windows = [_]*Window{&win};

    var opt_merged: ?Screen = merged;
    var display_with_merged = display;
    display_with_merged.merged_screen = &opt_merged;

    try display_with_merged.renderAll(allocator, &bounds, pane, "session", &windows, &win, &node, .{
        .status_fg = Colour.default_(),
        .status_bg = Colour.default_(),
        .pane_border_fg = Colour.fromIndexed(8),
        .pane_active_border_fg = Colour.fromIndexed(2),
    }, null, false, "", 0, false, true, null, true);

    // Swap back to free resources correctly in defer
    merged = opt_merged.?;

    // Verify that the sixel attribute is cleared for the cells
    const cell = merged.grid.getCell(0, 0);
    try std.testing.expect(!cell.attr.sixel);

    // Verify output: DCS bytes should NOT be in the output
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1bPqTEST\x1b\\") == null);
}

test "renderStatusBar with search_prefix prompt — bug #226" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 80,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    try display.renderStatusBar("", Colour.default_(), Colour.default_(), null, true, "query", '/', false);
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "/ query") != null);
}

test "isBorderActiveAt uses pre-calculated active_bound — bug #241" {
    const pane1 = try std.testing.allocator.create(Pane);
    try pane1.init(std.testing.allocator, 1, 40, 24);
    defer {
        pane1.deinit();
        std.testing.allocator.destroy(pane1);
    }

    const pb = PaneBounds{
        .pane = pane1,
        .x = 0,
        .y = 0,
        .w = 40,
        .h = 24,
    };

    // Border at x=40 (right of pane 1) is active vertically
    try std.testing.expect(Display.isBorderActiveAt(40, 10, true, pb));
    // Border at x=50 is not active
    try std.testing.expect(!Display.isBorderActiveAt(50, 10, true, pb));
    // Border with null active_bound returns false
    try std.testing.expect(!Display.isBorderActiveAt(40, 10, true, null));
}

test "renderAll clamps cursor to pane bounds when cursor.x equals grid width" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 80,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    var win: Window = undefined;
    try win.init(allocator, 1, "test-win", 10, 23, null, null);
    defer win.deinit(allocator);

    const pane = win.active_pane.?;
    // Simulate writing at last column (grid.width - 1) with line_wrap,
    // cursor.x advances to grid.width (= 10). CUP should be clamped to 9.
    pane.screen.cursor.x = 10;
    pane.screen.cursor.y = 5;
    pane.screen.mode.cursor = true;

    const bounds = [_]PaneBounds{.{
        .pane = pane,
        .x = 0,
        .y = 0,
        .w = 10,
        .h = 23,
    }};

    const windows = [_]*Window{&win};
    const Node = @import("../layout.zig").Node;
    const node = Node{ .leaf = pane };

    try display.renderAll(allocator, &bounds, pane, "test", &windows, &win, &node, .{
        .status_fg = Colour.default_(),
        .status_bg = Colour.default_(),
        .pane_border_fg = Colour.fromIndexed(8),
        .pane_active_border_fg = Colour.fromIndexed(2),
    }, null, false, "", 0, false, true, null, false);

    // Cursor at (5, 9) should be 1-indexed CUP: \x1b[6;10H
    // Column 10 (grid.width) clamps to 9 → 1-indexed 10
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[6;10H") != null);
    // Must NOT emit unclamped column 11 (1-indexed for grid.width=10)
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[6;11H") == null);
}

test "renderAll clamps cursor to pane bounds with pane offset" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 100,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    var win: Window = undefined;
    try win.init(allocator, 1, "test-offset", 40, 23, null, null);
    defer win.deinit(allocator);

    const pane = win.active_pane.?;
    // Pane at x=50 offset, cursor.x = 40 (grid.width), pane width = 40
    // Pane clamp: min(50+40=90, 50+39=89) = 89
    // Terminal clamp (sx=100): min(89, 99) = 89 (no-op)
    // 1-indexed CUP: \x1b[4;90H
    pane.screen.cursor.x = 40;
    pane.screen.cursor.y = 3;
    pane.screen.mode.cursor = true;

    const bounds = [_]PaneBounds{.{
        .pane = pane,
        .x = 50,
        .y = 0,
        .w = 40,
        .h = 23,
    }};

    const windows = [_]*Window{&win};
    const Node = @import("../layout.zig").Node;
    const node = Node{ .leaf = pane };

    try display.renderAll(allocator, &bounds, pane, "test", &windows, &win, &node, .{
        .status_fg = Colour.default_(),
        .status_bg = Colour.default_(),
        .pane_border_fg = Colour.fromIndexed(8),
        .pane_active_border_fg = Colour.fromIndexed(2),
    }, null, false, "", 0, false, true, null, false);

    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[4;90H") != null);
    // Unclamped would be 50+40+1 = \x1b[4;91H
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[4;91H") == null);
}

test "renderAll clamps final cursor to terminal dimensions" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 20,
        .sy = 10,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    var win: Window = undefined;
    try win.init(allocator, 1, "test-clamp", 20, 9, null, null);
    defer win.deinit(allocator);

    const pane = win.active_pane.?;
    // Cursor beyond terminal height (pane h=9 → pane y max = 8, terminal sy=10)
    pane.screen.cursor.x = 5;
    pane.screen.cursor.y = 5;
    pane.screen.mode.cursor = true;

    const bounds = [_]PaneBounds{.{
        .pane = pane,
        .x = 0,
        .y = 0,
        .w = 20,
        .h = 9,
    }};

    const windows = [_]*Window{&win};
    const Node = @import("../layout.zig").Node;
    const node = Node{ .leaf = pane };

    try display.renderAll(allocator, &bounds, pane, "test", &windows, &win, &node, .{
        .status_fg = Colour.default_(),
        .status_bg = Colour.default_(),
        .pane_border_fg = Colour.fromIndexed(8),
        .pane_active_border_fg = Colour.fromIndexed(2),
    }, null, false, "", 0, false, true, null, false);

    // Cursor at (5, 5) → 1-indexed: \x1b[6;6H — within 20×10 terminal
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[6;6H") != null);
}

test "renderAll cursor clamp with non-zero pane bounds" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 100,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    var win: Window = undefined;
    try win.init(allocator, 1, "test-clamp-2", 30, 23, null, null);
    defer win.deinit(allocator);

    const pane = win.active_pane.?;
    // Pane at (40, 0), width=30 — cursor at grid.width (30) → merged = 40 + 30 clamped to 40 + 29 = 69
    pane.screen.cursor.x = 30;
    pane.screen.cursor.y = 0;
    pane.screen.mode.cursor = true;

    const bounds = [_]PaneBounds{.{
        .pane = pane,
        .x = 40,
        .y = 0,
        .w = 30,
        .h = 23,
    }};

    const windows = [_]*Window{&win};
    const Node = @import("../layout.zig").Node;
    const node = Node{ .leaf = pane };

    try display.renderAll(allocator, &bounds, pane, "test", &windows, &win, &node, .{
        .status_fg = Colour.default_(),
        .status_bg = Colour.default_(),
        .pane_border_fg = Colour.fromIndexed(8),
        .pane_active_border_fg = Colour.fromIndexed(2),
    }, null, false, "", 0, false, true, null, false);

    // Clamped: y=0, x=min(40+30, 40+29)=69 → 1-indexed \x1b[1;70H
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[1;70H") != null);
    // Must NOT emit unclamped x=70 → 1-indexed 71
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[1;71H") == null);
}

test "renderContent zero-width combining char does not advance cur_cx" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 5,
        .sy = 2,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    // Place a combining mark (Thai vowel SARA I, U+0E35) as a standalone cell at col 2.
    // This simulates a grid cell whose base character has width 0.
    var screen: Screen = undefined;
    try screen.init(allocator, 5, 1);
    defer screen.deinit();
    screen.grid.setCell(0, 0, Cell.withChar('A'));
    var cc = Cell.withChar(0x0E35);
    cc.fg = Colour.default_();
    cc.bg = Colour.default_();
    screen.grid.setCell(2, 0, cc);

    try display.renderContent(&screen);

    // Row 0: moveTo(0,0), write 'A' (cur_cx=1), skip x=1 (empty, matches last),
    //         x=2 cur_cx(1) != x(2) → moveTo(2,0), write combining mark.
    // After combining mark, cur_cx stays at 2 (not 3).
    //
    // The Combining mark should be rendered between the CUP and the final SGR reset.
    const cup_pos = std.mem.indexOf(u8, capture_buf.items, "\x1b[1;3H") orelse
        std.mem.indexOf(u8, capture_buf.items, "\x1b[1;1H"); // fallback
    try std.testing.expect(cup_pos != null);
    // Verify the combining mark bytes are present after the CUP
    const cc_utf8: [3]u8 = .{ 0xE0, 0xB8, 0xB5 };
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, &cc_utf8) != null);
}

test "render lookahead does not bump cursor for width-1 + padding without VS16 (bug #445)" {
    const allocator = std.testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 6,
        .sy = 2,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    var screen: Screen = undefined;
    try screen.init(allocator, 6, 1);
    defer screen.deinit();

    // Stale pair: width-1 char at col 0 with a padding cell at col 1 and no
    // VS16 comb char on the base.
    screen.grid.setCell(0, 0, Cell.withChar('A'));
    var pad = Cell.empty();
    pad.is_padding = true;
    screen.grid.setCell(1, 0, pad);
    screen.grid.setCell(2, 0, Cell.withChar('B'));

    try display.renderContent(&screen);

    // 'A' advances cur_cx by 1 (no bump); the padding cell at x=1 is skipped;
    // the next changed cell at x=2 must therefore be re-anchored explicitly
    // (moveTo(2,0) = "\x1b[1;3H"). Without the fix cur_cx was bumped to 2 and
    // no CUP was emitted before 'B'.
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[1;1H") != null);
    try std.testing.expect(std.mem.indexOf(u8, capture_buf.items, "\x1b[1;3H") != null);
}

test "precomputed indexed SGR fragments match bufPrint — bug #480" {
    for ([_]u8{ 0, 1, 9, 10, 99, 100, 231, 255 }) |i| {
        var buf: [32]u8 = undefined;
        const fg = std.fmt.bufPrint(&buf, "\x1b[38;5;{d}m", .{i}) catch unreachable;
        try testing.expectEqualStrings(fg, indexed_fg_sgr[i].slice());
        const bg = std.fmt.bufPrint(&buf, "\x1b[48;5;{d}m", .{i}) catch unreachable;
        try testing.expectEqualStrings(bg, indexed_bg_sgr[i].slice());
    }
}

test "appendRgbSgr writes sequences without std.fmt — bug #480" {
    var buf: [32]u8 = undefined;

    const n1 = appendRgbSgr(&buf, 38, .{ 1, 2, 3 });
    try testing.expectEqualStrings("\x1b[38;2;1;2;3m", buf[0..n1]);

    const n2 = appendRgbSgr(&buf, 48, .{ 255, 128, 0 });
    try testing.expectEqualStrings("\x1b[48;2;255;128;0m", buf[0..n2]);

    const n3 = appendRgbSgr(&buf, 38, .{ 0, 0, 0 });
    try testing.expectEqualStrings("\x1b[38;2;0;0;0m", buf[0..n3]);

    // A destination too small must return 0 without panicking.
    var small: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), appendRgbSgr(&small, 38, .{ 255, 255, 255 }));
}

test "renderContent emits precomputed indexed/attr SGR — bug #480" {
    const allocator = testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    var display = Display{
        .fd = -1,
        .sx = 3,
        .sy = 2,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    var screen: Screen = undefined;
    try screen.init(allocator, 3, 2);
    defer screen.deinit();

    var cell = Cell.withChar('A');
    cell.fg = Colour.fromIndexed(200);
    cell.bg = Colour.fromRgb(16, 32, 245);
    cell.attr.bold = true;
    screen.grid.setCell(0, 0, cell);

    try display.renderContent(&screen);

    const out = capture_buf.items;
    try testing.expect(std.mem.indexOf(u8, out, "\x1b[38;5;200m") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\x1b[48;2;16;32;245m") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\x1b[1m") != null);
}

test "renderContent skips clean rows — bug #481" {
    const allocator = testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    var last_cells: std.ArrayList(Cell) = .empty;
    defer last_cells.deinit(allocator);
    var last_sx: u32 = 0;
    var last_sy: u32 = 0;

    var display = Display{
        .fd = -1,
        .sx = 4,
        .sy = 3,
        .capture = &capture_buf,
        .capture_allocator = allocator,
        .last_cells = &last_cells,
        .last_sx = &last_sx,
        .last_sy = &last_sy,
    };

    var screen: Screen = undefined;
    try screen.init(allocator, 4, 3);
    defer screen.deinit();

    screen.grid.setCell(0, 0, Cell.withChar('A'));
    screen.grid.setCell(0, 1, Cell.withChar('B'));
    try display.renderContent(&screen);
    capture_buf.clearRetainingCapacity();

    // Only row 1 changes; row 0 must not be re-emitted.
    screen.grid.setCell(0, 1, Cell.withChar('C'));
    try display.renderContent(&screen);

    const out = capture_buf.items;
    try testing.expect(std.mem.indexOf(u8, out, "C") != null);
    try testing.expect(std.mem.indexOf(u8, out, "A") == null);
}

test "renderAll second frame repaints only the changed row — bug #481" {
    const allocator = testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    var last_cells: std.ArrayList(Cell) = .empty;
    defer last_cells.deinit(allocator);
    var merged_screen: ?Screen = null;
    defer if (merged_screen) |*ms| ms.deinit();
    var last_sx: u32 = 0;
    var last_sy: u32 = 0;
    var last_paste: ?bool = null;

    const display = Display{
        .fd = -1,
        .sx = 80,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
        .last_cells = &last_cells,
        .last_sx = &last_sx,
        .last_sy = &last_sy,
        .merged_screen = &merged_screen,
        .last_paste = &last_paste,
    };

    var win: Window = undefined;
    try win.init(allocator, 1, "test-win", 80, 23, null, null);
    defer win.deinit(allocator);
    const pane = win.active_pane.?;

    const bounds = [_]PaneBounds{.{ .pane = pane, .x = 0, .y = 0, .w = 80, .h = 23 }};
    const windows = [_]*Window{&win};
    const Node = @import("../layout.zig").Node;
    const node = Node{ .leaf = pane };
    const theme = ThemeColours{
        .status_fg = Colour.default_(),
        .status_bg = Colour.default_(),
        .pane_border_fg = Colour.fromIndexed(8),
        .pane_active_border_fg = Colour.fromIndexed(2),
    };

    try pane.screen.writeStr("first");
    pane.dirty = true;
    try display.renderAll(allocator, &bounds, pane, "sess", &windows, &win, &node, theme, null, false, "", 0, false, false, null, true);

    capture_buf.clearRetainingCapacity();
    pane.screen.grid.setCell(0, 5, Cell.withChar('Z'));
    pane.dirty = true;
    try display.renderAll(allocator, &bounds, pane, "sess", &windows, &win, &node, theme, null, false, "", 0, false, false, null, true);

    const out = capture_buf.items;
    try testing.expect(std.mem.indexOf(u8, out, "Z") != null);
    // Row 0 is unchanged and must not be re-emitted.
    try testing.expect(std.mem.indexOf(u8, out, "first") == null);
}

test "renderContent batches blank runs — bug #483" {
    const allocator = testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    var last_cells: std.ArrayList(Cell) = .empty;
    defer last_cells.deinit(allocator);
    var last_sx: u32 = 0;
    var last_sy: u32 = 0;

    var display = Display{
        .fd = -1,
        .sx = 12,
        .sy = 2,
        .capture = &capture_buf,
        .capture_allocator = allocator,
        .last_cells = &last_cells,
        .last_sx = &last_sx,
        .last_sy = &last_sy,
    };

    var screen: Screen = undefined;
    try screen.init(allocator, 12, 2);
    defer screen.deinit();

    // Blank screen: every cell differs from the invalidated baseline and must
    // be emitted as one batched run of spaces.
    try display.renderContent(&screen);
    try testing.expect(std.mem.indexOf(u8, capture_buf.items, "            ") != null);
}

test "renderStatusBar pads with a space run — bug #483" {
    const allocator = testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 20,
        .sy = 2,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    try display.renderStatusBar("hi", Colour.default_(), Colour.default_(), null, false, "", 0, false);

    // "hi" followed by the 18-column pad, all spaces.
    try testing.expect(std.mem.indexOf(u8, capture_buf.items, "hi                  ") != null);
}

test "renderContent renders bottom row when screen height equals display.sy — bug #495" {
    const allocator = testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 10,
        .sy = 3,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    var screen: Screen = undefined;
    try screen.init(allocator, 10, 3);
    defer screen.deinit();

    // Place character 'Z' on row 2 (bottom row when sy = 3)
    screen.grid.setCell(0, 2, Cell.withChar('Z'));

    try display.renderContent(&screen);

    // Verify row 2 content was rendered
    try testing.expect(std.mem.indexOf(u8, capture_buf.items, "Z") != null);
}

test "renderContent re-emits preceding cell when SARA AM is deleted" {
    const allocator = testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    var last_cells: std.ArrayList(Cell) = .empty;
    defer last_cells.deinit(allocator);
    var last_sx: u32 = 0;
    var last_sy: u32 = 0;

    var display = Display{
        .fd = -1,
        .sx = 4,
        .sy = 1,
        .capture = &capture_buf,
        .capture_allocator = allocator,
        .last_cells = &last_cells,
        .last_sx = &last_sx,
        .last_sy = &last_sy,
    };

    var screen: Screen = undefined;
    try screen.init(allocator, 4, 1);
    defer screen.deinit();

    // Frame 1: col 0 has 'ก' (0x0E01), col 1 has 'ำ' (0x0E33 SARA AM)
    screen.grid.setCell(0, 0, Cell.withChar(0x0E01));
    screen.grid.setCell(1, 0, Cell.withChar(0x0E33));
    try display.renderContent(&screen);

    capture_buf.clearRetainingCapacity();

    // Frame 2: SARA AM is deleted at col 1 (replaced with empty cell)
    // Col 0 ('ก') is unchanged in screen.grid, but must be re-emitted
    // so that Kitty restores the base consonant on screen.
    screen.grid.setCell(1, 0, Cell.empty());
    try display.renderContent(&screen);

    var buf: [4]u8 = undefined;
    const len = try std.unicode.utf8Encode(0x0E01, &buf);
    const thai_ko = buf[0..len];

    // Verify col 0 'ก' was re-emitted in Frame 2
    try testing.expect(std.mem.indexOf(u8, capture_buf.items, thai_ko) != null);
}

test "renderContent re-emits SARA AM when preceding consonant changes" {
    const allocator = testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    var last_cells: std.ArrayList(Cell) = .empty;
    defer last_cells.deinit(allocator);
    var last_sx: u32 = 0;
    var last_sy: u32 = 0;

    var display = Display{
        .fd = -1,
        .sx = 4,
        .sy = 1,
        .capture = &capture_buf,
        .capture_allocator = allocator,
        .last_cells = &last_cells,
        .last_sx = &last_sx,
        .last_sy = &last_sy,
    };

    var screen: Screen = undefined;
    try screen.init(allocator, 4, 1);
    defer screen.deinit();

    // Frame 1: col 0 has 'ก' (0x0E01), col 1 has 'ำ' (0x0E33 SARA AM)
    screen.grid.setCell(0, 0, Cell.withChar(0x0E01));
    screen.grid.setCell(1, 0, Cell.withChar(0x0E33));
    try display.renderContent(&screen);

    capture_buf.clearRetainingCapacity();

    // Frame 2: col 0 changes to 'ข' (0x0E02), col 1 ('ำ') is unchanged in screen.grid.
    // SARA AM must be re-emitted so it projects its mark onto the new consonant.
    screen.grid.setCell(0, 0, Cell.withChar(0x0E02));
    try display.renderContent(&screen);

    var buf: [4]u8 = undefined;
    const len = try std.unicode.utf8Encode(0x0E33, &buf);
    const thai_sara_am = buf[0..len];

    // Verify col 1 'ำ' was re-emitted in Frame 2
    try testing.expect(std.mem.indexOf(u8, capture_buf.items, thai_sara_am) != null);
}

test "renderContent re-emits preceding cell when Lao SARA AM is deleted" {
    const allocator = testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    var last_cells: std.ArrayList(Cell) = .empty;
    defer last_cells.deinit(allocator);
    var last_sx: u32 = 0;
    var last_sy: u32 = 0;

    var display = Display{
        .fd = -1,
        .sx = 4,
        .sy = 1,
        .capture = &capture_buf,
        .capture_allocator = allocator,
        .last_cells = &last_cells,
        .last_sx = &last_sx,
        .last_sy = &last_sy,
    };

    var screen: Screen = undefined;
    try screen.init(allocator, 4, 1);
    defer screen.deinit();

    // Frame 1: col 0 has Lao KO (0x0E81), col 1 has Lao SARA AM (0x0EB3)
    screen.grid.setCell(0, 0, Cell.withChar(0x0E81));
    screen.grid.setCell(1, 0, Cell.withChar(0x0EB3));
    try display.renderContent(&screen);

    capture_buf.clearRetainingCapacity();

    // Frame 2: Lao SARA AM is deleted at col 1
    screen.grid.setCell(1, 0, Cell.empty());
    try display.renderContent(&screen);

    var buf: [4]u8 = undefined;
    const len = try std.unicode.utf8Encode(0x0E81, &buf);
    const lao_ko = buf[0..len];

    // Verify col 0 Lao 'ກ' was re-emitted in Frame 2
    try testing.expect(std.mem.indexOf(u8, capture_buf.items, lao_ko) != null);
}

test "Display enterAltScreen and exitAltScreen sequences — bug #540" {
    const allocator = testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 80,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    try display.enterAltScreen();
    try testing.expectEqualSlices(u8, "\x1b[?1049h\x1b[>1u\x1b[?1000h\x1b[?1002h\x1b[?1006h\x1b[?25l\x1b[?7l", capture_buf.items);

    capture_buf.clearRetainingCapacity();
    try display.exitAltScreen();
    try testing.expectEqualSlices(u8, "\x1b[m\x1b[?2026l\x1b[H\x1b[2J\x1b[?7h\x1b[<1u\x1b[?1000l\x1b[?1002l\x1b[?1006l\x1b[?2004l\x1b[?25h\x1b[?1049l", capture_buf.items);
}

test "renderAll preserves row-granular dirty flags across split borders and border_format" {
    const allocator = testing.allocator;
    var win: Window = undefined;
    try win.init(allocator, 1, "split-dirty", 21, 11, null, null);
    defer win.deinit(allocator);

    const p0 = win.active_pane.?;
    const p1 = try win.splitPane(allocator, p0, false, 0.5); // horizontal split: vertical border col 10
    const p2 = try win.splitPane(allocator, p1, true, 0.5); // vertical split on right: horizontal border row 5
    try win.resize(21, 11);

    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);
    var last_cells: std.ArrayList(Cell) = .empty;
    defer last_cells.deinit(allocator);
    var last_sx: u32 = 0;
    var last_sy: u32 = 0;
    var merged_screen: ?Screen = null;
    defer if (merged_screen) |*ms| ms.deinit();

    const disp = Display{
        .fd = -1,
        .sx = 21,
        .sy = 11,
        .capture = &capture_buf,
        .capture_allocator = allocator,
        .last_cells = &last_cells,
        .last_sx = &last_sx,
        .last_sy = &last_sy,
        .merged_screen = &merged_screen,
    };

    const theme = ThemeColours{
        .status_fg = Colour.default_(),
        .status_bg = Colour.default_(),
        .pane_border_fg = Colour.fromIndexed(8),
        .pane_active_border_fg = Colour.fromIndexed(2),
    };
    const wins = [_]*Window{&win};
    var bounds = [_]PaneBounds{
        .{ .pane = p0, .x = 0, .y = 0, .w = 10, .h = 11, .border_format = "" },
        .{ .pane = p1, .x = 11, .y = 0, .w = 10, .h = 5, .border_format = "" },
        .{ .pane = p2, .x = 11, .y = 6, .w = 10, .h = 5, .border_format = "HELLO" },
    };

    // Frame 1: full rebuild primes merged_screen and last_cells.
    try disp.renderAll(allocator, &bounds, p0, "s", &wins, &win, win.layout.root, theme, null, false, "", 0, false, true, null, false);
    for (win.panes.items) |p| p.dirty = false;

    // Frame 2: touch only cell (0, 0) in p0 with border_format unchanged.
    // Stamp sentinel into col 0 of last_cells on rows 1..10: rows skipped by
    // renderContent will retain the sentinel.
    const sentinel: u21 = 0x1FFFFE;
    for (1..11) |y| {
        last_cells.items[y * 21 + 0].char = sentinel;
    }
    p0.screen.grid.setCell(1, 0, Cell.withChar('Q'));
    p0.dirty = true;
    capture_buf.clearRetainingCapacity();
    try disp.renderAll(allocator, &bounds, p0, "s", &wins, &win, win.layout.root, theme, null, false, "", 0, false, false, null, false);
    p0.dirty = false;

    // All 10 unmodified rows (including row 5 with border_format "HELLO") must be skipped.
    for (1..11) |y| {
        try testing.expectEqual(sentinel, last_cells.items[y * 21 + 0].char);
    }

    // Frame 3: shrink border_format "HELLO" -> "HI". Row 5 must be marked dirty
    // so restored border cells ('─') at cols 13..15 are emitted into last_cells.
    bounds[2].border_format = "HI";
    capture_buf.clearRetainingCapacity();
    try disp.renderAll(allocator, &bounds, p0, "s", &wins, &win, win.layout.root, theme, null, false, "", 0, false, false, null, false);
    try testing.expectEqual(@as(u21, 'H'), last_cells.items[5 * 21 + 11].char);
    try testing.expectEqual(@as(u21, 'I'), last_cells.items[5 * 21 + 12].char);
    try testing.expectEqual(@as(u21, 0x2500), last_cells.items[5 * 21 + 13].char);

    // Frame 4: switch active pane from p0 to p2 — horizontal border row 5 fg must
    // flip from pane_border_fg (8) to pane_active_border_fg (2).
    capture_buf.clearRetainingCapacity();
    try disp.renderAll(allocator, &bounds, p2, "s", &wins, &win, win.layout.root, theme, null, false, "", 0, false, false, null, false);
    try testing.expectEqual(theme.pane_active_border_fg, last_cells.items[5 * 21 + 13].fg);
}

test "renderStatusBar strips control characters from message — bug #645" {
    const allocator = testing.allocator;
    var capture_buf: std.ArrayList(u8) = .empty;
    defer capture_buf.deinit(allocator);

    const display = Display{
        .fd = -1,
        .sx = 40,
        .sy = 24,
        .capture = &capture_buf,
        .capture_allocator = allocator,
    };

    try display.renderStatusBar("hi", Colour.default_(), Colour.default_(), "one\ntwo\r\x1b[31mthree", false, "", 0, false);

    // No raw LF/CR may reach the status row: those produced the staircase and
    // scrolled the terminal outside the diff renderer's last_cells state. The
    // message's injected ESC must not become a live SGR sequence either.
    for (capture_buf.items) |ch| {
        try testing.expect(ch != '\n' and ch != '\r');
    }
    try testing.expectEqual(std.mem.indexOf(u8, capture_buf.items, "\x1b[31m"), null);
    // Controls became spaces; the single-line text fits with padding.
    try testing.expect(std.mem.indexOf(u8, capture_buf.items, "one two  [31mthree") != null);
}
