const std = @import("std");
const testing = std.testing;
const format_mod = @import("format.zig");
const Context = format_mod.Context;
const expand = format_mod.expand;
const TemplateCache = format_mod.TemplateCache;
const colour = @import("colour.zig");
const Colour = colour.Colour;
const char_width = @import("char_width.zig");

pub const Error = error{
    OutOfMemory,
    InvalidFormat,
    UnterminatedBrace,
};

pub const Alignment = enum(u8) {
    left,
    centre,
    right,

    pub fn fromString(s: []const u8) Alignment {
        if (std.mem.eql(u8, s, "right")) return .right;
        if (std.mem.eql(u8, s, "centre") or std.mem.eql(u8, s, "center")) return .centre;
        return .left;
    }
};

pub const StatusBar = struct {
    left: []const u8 = "[#{session_name}] ",
    /// Pre-built window-list text (already expanded). Empty → no centre.
    centre: []const u8 = "",
    right: []const u8 = "\"#{=21:pane_title}\" %H:%M %d-%b-%y",
    left_length: u32 = 10,
    right_length: u32 = 40,
    fg: Colour = Colour.default_(),
    bg: Colour = Colour.default_(),
    justify: Alignment = .left,
    focus_start: ?usize = null,
    focus_end: ?usize = null,

    pub fn init() StatusBar {
        return .{};
    }

    /// Expand left/right templates and pack with a pre-built centre into a
    /// CSI-aware status line of exactly `width` visible columns.
    pub fn render(
        self: *const StatusBar,
        allocator: std.mem.Allocator,
        ctx: *const Context,
        width: u32,
    ) Error!RenderedStatus {
        return self.renderWithCache(allocator, ctx, width, null, null);
    }

    pub fn renderWithCache(
        self: *const StatusBar,
        allocator: std.mem.Allocator,
        ctx: *const Context,
        width: u32,
        left_cache: ?*TemplateCache,
        right_cache: ?*TemplateCache,
    ) Error!RenderedStatus {
        const left = try expandCached(allocator, self.left, ctx, left_cache);
        defer allocator.free(left);
        const right = try expandCached(allocator, self.right, ctx, right_cache);
        defer allocator.free(right);

        return try packLine(
            allocator,
            width,
            left,
            self.centre,
            right,
            self.left_length,
            self.right_length,
            self.fg,
            self.bg,
            self.justify,
            self.focus_start,
            self.focus_end,
        );
    }
};

fn expandCached(
    allocator: std.mem.Allocator,
    template: []const u8,
    ctx: *const Context,
    cache: ?*TemplateCache,
) Error![]const u8 {
    if (cache) |c| {
        const ops = try c.getOrCompile(allocator, template);
        return try format_mod.expandOps(allocator, ops, ctx);
    }
    return try expand(allocator, template, ctx);
}

pub const RenderedStatus = struct {
    line: []const u8,
    /// Visible column where the centre (window-list) region begins.
    centre_start: u32 = 0,
    /// Number of visible columns occupied by the centre region.
    centre_cols: u32 = 0,
    /// Visible column offset in `centre_raw` where the rendered slice begins.
    list_slice_start: u32 = 0,
    /// Visible screen column where the rendered slice begins (after any '<').
    list_screen_offset: u32 = 0,
    /// Visible columns occupied by the rendered slice (excluding '<' and '>').
    list_slice_cols: u32 = 0,

    pub fn deinit(self: *const RenderedStatus, allocator: std.mem.Allocator) void {
        allocator.free(self.line);
    }
};

/// One step of the visible-width walk shared by visibleLen and
/// truncateVisible so the ESC-skip / UTF-8-decode / width rule cannot drift
/// between measuring and truncating (bug #477).
const MeasuredChunk = struct { next: usize, cols: usize, is_escape: bool };

fn measureChunk(s: []const u8, i: usize) MeasuredChunk {
    if (s[i] == 0x1b) return .{ .next = skipEscape(s, i), .cols = 0, .is_escape = true };
    // UTF-8: decode codepoint and measure cell width using char_width.charWidth
    const cp_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
    if (i + cp_len <= s.len) {
        const cp = std.unicode.utf8Decode(s[i .. i + cp_len]) catch ' ';
        return .{ .next = i + cp_len, .cols = char_width.charWidth(cp), .is_escape = false };
    }
    return .{ .next = i + cp_len, .cols = 1, .is_escape = false };
}

/// Count visible columns, skipping CSI / OSC escape sequences.
pub fn visibleLen(s: []const u8) usize {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const m = measureChunk(s, i);
        cols += m.cols;
        i = m.next;
    }
    return cols;
}

fn skipEscape(s: []const u8, start: usize) usize {
    if (start + 1 >= s.len) return s.len;
    if (s[start + 1] == '[') {
        // CSI: ESC [ ... final-byte @-~
        var i = start + 2;
        while (i < s.len) : (i += 1) {
            if (s[i] >= 0x40 and s[i] <= 0x7e) return i + 1;
        }
        return s.len;
    }
    if (s[start + 1] == ']') {
        // OSC: ESC ] ... BEL or ST
        var i = start + 2;
        while (i < s.len) : (i += 1) {
            if (s[i] == 0x07) return i + 1;
            if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '\\') return i + 2;
        }
        return s.len;
    }
    // Other ESC sequences: skip ESC + one byte
    return start + 2;
}

/// Truncate `s` to at most `max_cols` visible columns, preserving CSI.
pub fn truncateVisible(allocator: std.mem.Allocator, s: []const u8, max_cols: usize) Error![]const u8 {
    if (max_cols == 0) return try allocator.dupe(u8, "");
    if (visibleLen(s) <= max_cols) return try allocator.dupe(u8, s);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var cols: usize = 0;
    var i: usize = 0;
    while (i < s.len and cols < max_cols) {
        const m = measureChunk(s, i);
        if (!m.is_escape) {
            if (cols + m.cols > max_cols) break;
            cols += m.cols;
        }
        const end = @min(m.next, s.len);
        try out.appendSlice(allocator, s[i..end]);
        i = end;
    }
    return try out.toOwnedSlice(allocator);
}

fn isCsiSgr(seq: []const u8) bool {
    return seq.len >= 3 and seq[0] == 0x1b and seq[1] == '[' and seq[seq.len - 1] == 'm';
}

fn isCsiSgrReset(seq: []const u8) bool {
    return std.mem.eql(u8, seq, "\x1b[m") or std.mem.eql(u8, seq, "\x1b[0m");
}

/// Extract a visible column slice `[start_col, start_col + max_cols)` from `s`,
/// replaying active SGR prefix state and padding wide glyphs clipped at either edge.
pub fn sliceVisible(allocator: std.mem.Allocator, s: []const u8, start_col: usize, max_cols: usize) Error![]const u8 {
    if (max_cols == 0) return try allocator.dupe(u8, "");

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var prefix_sgr: std.ArrayList(u8) = .empty;
    defer prefix_sgr.deinit(allocator);

    var col: usize = 0;
    var emitted_cols: usize = 0;
    var prefix_flushed = false;
    var emitted_base = false;
    var i: usize = 0;
    while (i < s.len) {
        const m = measureChunk(s, i);
        const end = @min(m.next, s.len);
        const chunk = s[i..end];
        i = end;

        if (m.is_escape) {
            if (!prefix_flushed) {
                if (isCsiSgr(chunk)) {
                    if (isCsiSgrReset(chunk)) {
                        prefix_sgr.clearRetainingCapacity();
                    } else {
                        try prefix_sgr.appendSlice(allocator, chunk);
                    }
                }
            } else if (emitted_cols < max_cols) {
                try out.appendSlice(allocator, chunk);
            }
            continue;
        }

        if (m.cols == 0) {
            if (prefix_flushed and emitted_base and emitted_cols <= max_cols) {
                try out.appendSlice(allocator, chunk);
            }
            continue;
        }

        const char_end = col + m.cols;
        if (char_end <= start_col) {
            col = char_end;
            continue;
        }
        if (emitted_cols >= max_cols) break;

        if (!prefix_flushed) {
            if (prefix_sgr.items.len > 0) {
                try out.appendSlice(allocator, prefix_sgr.items);
            }
            prefix_flushed = true;
        }

        if (col < start_col) {
            // Wide character straddles the left boundary: pad remaining visible cells.
            const clip_cols = @min(char_end - start_col, max_cols - emitted_cols);
            try appendSpaces(allocator, &out, clip_cols);
            emitted_cols += clip_cols;
            emitted_base = false;
            col = char_end;
            continue;
        }

        if (emitted_cols + m.cols > max_cols) {
            // Wide character straddles the right boundary: pad remaining cells.
            const pad_cols = max_cols - emitted_cols;
            try appendSpaces(allocator, &out, pad_cols);
            emitted_cols += pad_cols;
            emitted_base = false;
            break;
        }

        try out.appendSlice(allocator, chunk);
        emitted_cols += m.cols;
        emitted_base = true;
        col = char_end;
    }

    return try out.toOwnedSlice(allocator);
}

fn packLine(
    allocator: std.mem.Allocator,
    width: u32,
    left_raw: []const u8,
    centre_raw: []const u8,
    right_raw: []const u8,
    left_max: u32,
    right_max: u32,
    fg: Colour,
    bg: Colour,
    justify: Alignment,
    focus_start: ?usize,
    focus_end: ?usize,
) Error!RenderedStatus {
    if (width == 0) return .{ .line = try allocator.dupe(u8, "") };

    const left = try truncateVisible(allocator, left_raw, left_max);
    defer allocator.free(left);
    const right = try truncateVisible(allocator, right_raw, right_max);
    defer allocator.free(right);

    const left_cols = visibleLen(left);
    const right_cols = visibleLen(right);
    const avail: usize = if (width > left_cols + right_cols)
        width - left_cols - right_cols
    else
        0;

    const list_cols = visibleLen(centre_raw);
    var has_left_marker = false;
    var has_right_marker = false;
    var list_slice_start: usize = 0;
    var list_slice_cols: usize = 0;
    var centre_cols: usize = 0;
    var pad_left: usize = 0;
    var pad_right: usize = 0;
    var centre_start: usize = left_cols;
    var list_screen_offset: usize = left_cols;

    const centre: []const u8 = if (avail == 0 or list_cols <= avail) blk: {
        const c_slice = try truncateVisible(allocator, centre_raw, avail);
        const c_cols = visibleLen(c_slice);
        const pad_total = avail -| c_cols;
        pad_left = switch (justify) {
            .left => 0,
            .right => pad_total,
            .centre => pad_total / 2,
        };
        pad_right = pad_total -| pad_left;
        centre_start = left_cols + pad_left;
        list_screen_offset = centre_start;
        list_slice_cols = c_cols;
        centre_cols = c_cols;
        break :blk c_slice;
    } else blk: {
        // Mirror tmux/format-draw.c `format_draw_put_list`: center the
        // viewport around the focused window and emit '<' / '>' overflow
        // markers when clipped on either side (bug #634).
        const fs: usize = if (focus_start) |s| @min(s, list_cols) else switch (justify) {
            .centre => list_cols / 2,
            .left, .right => 0,
        };
        const fe: usize = if (focus_start != null)
            (if (focus_end) |e| @min(@max(e, fs), list_cols) else fs)
        else
            fs;
        const focus_centre = fs + (fe - fs) / 2;
        var start: usize = if (focus_centre < avail / 2) 0 else focus_centre - avail / 2;
        if (start + avail > list_cols) start = list_cols - avail;

        var slice_width: usize = avail;
        if (start != 0 and slice_width > 1) {
            has_left_marker = true;
            start += 1;
            slice_width -= 1;
        }
        if (start + slice_width < list_cols and slice_width > 1) {
            has_right_marker = true;
            slice_width -= 1;
        }

        const c_slice = try sliceVisible(allocator, centre_raw, start, slice_width);
        const c_cols = visibleLen(c_slice);
        list_slice_start = start;
        list_slice_cols = c_cols;
        centre_start = left_cols;
        list_screen_offset = left_cols + (if (has_left_marker) @as(usize, 1) else 0);
        centre_cols = (if (has_left_marker) @as(usize, 1) else 0) + c_cols + (if (has_right_marker) @as(usize, 1) else 0);
        break :blk c_slice;
    };
    defer allocator.free(centre);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, left);
    if (std.mem.indexOfScalar(u8, left, 0x1b) != null) {
        try colour.appendReset(allocator, &out, fg, bg);
    }
    try appendSpaces(allocator, &out, pad_left);
    if (has_left_marker) {
        try out.append(allocator, '<');
    }
    try out.appendSlice(allocator, centre);
    if (std.mem.indexOfScalar(u8, centre, 0x1b) != null) {
        try colour.appendReset(allocator, &out, fg, bg);
    }
    if (has_right_marker) {
        try out.append(allocator, '>');
    }
    try appendSpaces(allocator, &out, pad_right);
    try out.appendSlice(allocator, right);
    if (std.mem.indexOfScalar(u8, right, 0x1b) != null) {
        try colour.appendReset(allocator, &out, fg, bg);
    }

    // Ensure exactly `width` visible columns (fill if left+right overflowed).
    const used = visibleLen(out.items);
    if (used < width) {
        try appendSpaces(allocator, &out, width - used);
    } else if (used > width) {
        // left+right alone exceeded width — hard-truncate whole line
        const trimmed = try truncateVisible(allocator, out.items, width);
        defer allocator.free(trimmed);
        out.clearRetainingCapacity();
        try out.appendSlice(allocator, trimmed);
    }

    return .{
        .line = try out.toOwnedSlice(allocator),
        .centre_start = @intCast(centre_start),
        .centre_cols = @intCast(centre_cols),
        .list_slice_start = @intCast(list_slice_start),
        .list_screen_offset = @intCast(list_screen_offset),
        .list_slice_cols = @intCast(list_slice_cols),
    };
}

fn appendSpaces(allocator: std.mem.Allocator, out: *std.ArrayList(u8), n: usize) Error!void {
    try out.appendNTimes(allocator, ' ', n);
}

pub const WindowInfo = struct {
    index: u32,
    name: []const u8,
    flags: []const u8,
    is_active: bool,
    format: ?[]const u8 = null,
    current_format: ?[]const u8 = null,
};

pub const BuildInput = struct {
    session_name: []const u8,
    windows: []const WindowInfo,
    pane_title: []const u8 = "",
    pane_index: []const u8 = "0",
    host: []const u8 = "",
    host_short: []const u8 = "",
    left: []const u8 = "[#{session_name}] ",
    right: []const u8 = "\"#{=21:pane_title}\" %H:%M %d-%b-%y",
    left_length: u32 = 10,
    right_length: u32 = 40,
    fg: Colour = Colour.default_(),
    bg: Colour = Colour.default_(),
    justify: Alignment = .left,
    window_status_format: []const u8 = "#I:#W#{?window_flags,#{window_flags}, }",
    window_status_current_format: []const u8 = "#I:#W#{?window_flags,#{window_flags}, }",
    width: u32,
    left_cache: ?*TemplateCache = null,
    right_cache: ?*TemplateCache = null,
    win_fmt_cache: ?*TemplateCache = null,
    win_cur_cache: ?*TemplateCache = null,
};

/// Build a full tmux-style status line: left | window-list | right.
///
/// When `out_ranges` is non-null it is filled with the visible column range of
/// each window entry in the centre region, derived from the same per-window
/// pieces that end up rendered — so mouse hit-testing matches the real layout
/// exactly (bug #290). This is the single source of truth: `handleMouseFocus`
/// consumes these ranges instead of re-deriving the packing.
pub fn buildLine(
    allocator: std.mem.Allocator,
    input: BuildInput,
    out_ranges: ?*std.ArrayList(WindowRange),
) Error!RenderedStatus {
    var ctx = Context.init(allocator);
    defer ctx.deinit();
    ctx.default_fg = input.fg;
    ctx.default_bg = input.bg;

    try ctx.set("session_name", input.session_name);
    try ctx.set("pane_title", input.pane_title);
    try ctx.set("pane_index", input.pane_index);
    try ctx.set("host", input.host);
    try ctx.set("host_short", input.host_short);

    var centre_buf: std.ArrayList(u8) = .empty;
    defer centre_buf.deinit(allocator);
    // Pre-size for the window loop: ~16 bytes per entry plus formats.
    // Perf: avoids repeated reallocs every status frame (bug #476).
    try centre_buf.ensureTotalCapacity(allocator, input.windows.len * 32);

    if (out_ranges) |r| {
        r.clearRetainingCapacity();
        try r.ensureTotalCapacity(allocator, input.windows.len);
    }

    var centre_cursor: usize = 0;
    var focus_start: ?usize = null;
    var focus_end: ?usize = null;
    for (input.windows, 0..) |w, pos| {
        var idx_buf: [16]u8 = undefined;
        const idx_str = std.fmt.bufPrint(&idx_buf, "{d}", .{w.index}) catch "0";
        try ctx.set("window_index", idx_str);
        try ctx.set("window_name", w.name);
        try ctx.set("window_flags", w.flags);
        try ctx.set("window_active", if (w.is_active) "1" else "0");

        const default_tmpl = if (w.is_active) input.window_status_current_format else input.window_status_format;
        const tmpl = if (w.is_active) (w.current_format orelse default_tmpl) else (w.format orelse default_tmpl);
        const cache = if (w.is_active) input.win_cur_cache else input.win_fmt_cache;
        const piece = try expandCached(allocator, tmpl, &ctx, cache);
        defer allocator.free(piece);
        try centre_buf.appendSlice(allocator, piece);
        if (std.mem.indexOfScalar(u8, piece, 0x1b) != null) {
            try colour.appendReset(allocator, &centre_buf, input.fg, input.bg);
        }

        const cols = visibleLen(piece);
        const start_col = centre_cursor;
        centre_cursor += cols;
        const end_col = centre_cursor;
        if (w.is_active and focus_start == null) {
            focus_start = start_col;
            focus_end = end_col;
        }

        if (out_ranges) |r| {
            try r.append(allocator, .{
                .pos = @intCast(pos),
                .start_col = @intCast(start_col),
                .end_col = @intCast(end_col),
            });
        }
    }

    // The centre loop (above) overwrote window_index/name/flags/active for every
    // window, leaving the LAST window's values in the ctx. The active-window vars
    // used by the left/right templates must be restored before we expand them.
    for (input.windows) |w| {
        if (w.is_active) {
            var idx_buf: [16]u8 = undefined;
            const idx_str = std.fmt.bufPrint(&idx_buf, "{d}", .{w.index}) catch "0";
            try ctx.set("window_index", idx_str);
            try ctx.set("window_name", w.name);
            try ctx.set("window_flags", w.flags);
            try ctx.set("window_active", "1");
            break;
        }
    }

    var sb = StatusBar.init();
    sb.left = input.left;
    sb.right = input.right;
    sb.centre = centre_buf.items;
    sb.left_length = input.left_length;
    sb.right_length = input.right_length;
    sb.fg = input.fg;
    sb.bg = input.bg;
    sb.justify = input.justify;
    sb.focus_start = focus_start;
    sb.focus_end = focus_end;

    const res = try sb.renderWithCache(allocator, &ctx, input.width, input.left_cache, input.right_cache);

    // Convert the raw per-window offsets (counted from the start of the centre
    // buffer) into absolute, rendered column ranges matching `format_update_ranges`
    // in tmux/format-draw.c:98-130 (bug #290, #634). When the centre overflows,
    // only the visible slice `[list_slice_start, list_slice_start + list_slice_cols)`
    // maps onto screen columns starting at `list_screen_offset` (excluding '<' / '>').
    if (out_ranges) |r| {
        const slice_start = res.list_slice_start;
        const slice_end = slice_start + res.list_slice_cols;
        var write_idx: usize = 0;
        for (r.items) |range| {
            if (range.end_col <= slice_start or range.start_col >= slice_end) continue;
            const clipped_start = @max(range.start_col, slice_start);
            const clipped_end = @min(range.end_col, slice_end);
            if (clipped_start >= clipped_end) continue;
            r.items[write_idx] = .{
                .pos = range.pos,
                .start_col = res.list_screen_offset + (clipped_start - slice_start),
                .end_col = res.list_screen_offset + (clipped_end - slice_start),
            };
            write_idx += 1;
        }
        r.items.len = write_idx;
    }

    return res;
}

pub const WindowRange = struct {
    /// Position (index into `input.windows`) of the window.
    pos: u32,
    /// Visible column where this window's status entry begins.
    start_col: u32,
    /// One past the last visible column of the entry (exclusive).
    end_col: u32,
};

// ── Tests ──────────────────────────────────────────────────────────────

test "status bar default init" {
    const sb = StatusBar.init();
    try testing.expectEqualStrings("[#{session_name}] ", sb.left);
    try testing.expectEqual(.left, sb.justify);
}

test "render basic status bar" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("session_name", "dev");

    var sb = StatusBar.init();
    sb.centre = "0:editor";
    sb.right = "";
    var rendered = try sb.render(testing.allocator, &ctx, 80);
    defer rendered.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 80), visibleLen(rendered.line));
    try testing.expect(std.mem.indexOf(u8, rendered.line, "[dev]") != null);
    try testing.expect(std.mem.indexOf(u8, rendered.line, "0:editor") != null);
}

test "render right aligned" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("session_name", "s");

    var sb = StatusBar.init();
    sb.left = "";
    sb.centre = "";
    sb.right = "RIGHT";
    sb.right_length = 40;
    var rendered = try sb.render(testing.allocator, &ctx, 20);
    defer rendered.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 20), visibleLen(rendered.line));
    try testing.expect(std.mem.endsWith(u8, rendered.line, "RIGHT"));
}

test "render centre justified" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    var sb = StatusBar.init();
    sb.left = "";
    sb.centre = "MID";
    sb.right = "";
    sb.justify = .centre;
    var rendered = try sb.render(testing.allocator, &ctx, 20);
    defer rendered.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 20), visibleLen(rendered.line));
    const mid_start = std.mem.indexOf(u8, rendered.line, "MID").?;
    try testing.expect(mid_start >= 7 and mid_start <= 9);
}

test "render truncates when too wide" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("session_name", "very-long-session-name");

    var sb = StatusBar.init();
    sb.left_length = 10;
    sb.centre = "";
    sb.right = "";
    var rendered = try sb.render(testing.allocator, &ctx, 10);
    defer rendered.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 10), visibleLen(rendered.line));
}

test "render empty sections" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    var sb = StatusBar.init();
    sb.left = "";
    sb.centre = "";
    sb.right = "";
    var rendered = try sb.render(testing.allocator, &ctx, 40);
    defer rendered.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 40), visibleLen(rendered.line));
    for (rendered.line) |c| {
        try testing.expectEqual(@as(u8, ' '), c);
    }
}

test "render with conditional" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("window_index", "1");
    try ctx.set("window_name", "shell");
    try ctx.set("window_active", "1");

    var sb = StatusBar.init();
    sb.left = "";
    sb.right = "";
    // centre is pre-expanded in production; expand here for the test
    const centre = try expand(testing.allocator, "#{window_index}:#{window_name}#{?window_active,*,}", &ctx);
    defer testing.allocator.free(centre);
    sb.centre = centre;
    var rendered = try sb.render(testing.allocator, &ctx, 40);
    defer rendered.deinit(testing.allocator);

    try testing.expect(std.mem.indexOf(u8, rendered.line, "1:shell*") != null);
}

test "render left justify" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    var sb = StatusBar.init();
    sb.left = "";
    sb.centre = "LEFT";
    sb.right = "";
    sb.justify = .left;
    var rendered = try sb.render(testing.allocator, &ctx, 20);
    defer rendered.deinit(testing.allocator);

    try testing.expect(std.mem.startsWith(u8, rendered.line, "LEFT"));
}

test "render right justify" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    var sb = StatusBar.init();
    sb.left = "";
    sb.centre = "RIGHT";
    sb.right = "";
    sb.justify = .right;
    var rendered = try sb.render(testing.allocator, &ctx, 20);
    defer rendered.deinit(testing.allocator);

    const idx = std.mem.indexOf(u8, rendered.line, "RIGHT").?;
    try testing.expect(idx >= 13);
}

test "render width 1" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("session_name", "s");

    const sb = StatusBar.init();
    var rendered = try sb.render(testing.allocator, &ctx, 1);
    defer rendered.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), visibleLen(rendered.line));
}

test "render custom colours" {
    var sb = StatusBar.init();
    sb.fg = Colour.fromRgb(255, 255, 255);
    sb.bg = Colour.fromRgb(0, 0, 128);

    try testing.expectEqual(colour.Tag.rgb, sb.fg.tag);
    try testing.expectEqual(colour.Tag.rgb, sb.bg.tag);
}

test "render with format escapes" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("session_name", "test");

    var sb = StatusBar.init();
    sb.left = "###{session_name}";
    sb.left_length = 40;
    sb.centre = "";
    sb.right = "";
    var rendered = try sb.render(testing.allocator, &ctx, 40);
    defer rendered.deinit(testing.allocator);

    try testing.expect(std.mem.startsWith(u8, rendered.line, "#test"));
}

test "visibleLen skips CSI" {
    try testing.expectEqual(@as(usize, 3), visibleLen("\x1b[31mabc\x1b[m"));
}

test "visibleLen measures wide and combining characters accurately — bug #432" {
    // "日本語" is 3 CJK characters = 6 cells
    try testing.expectEqual(@as(usize, 6), visibleLen("日本語"));
    // "cafe\u{0301}" (e + combining acute) is 4 cells
    try testing.expectEqual(@as(usize, 4), visibleLen("cafe\u{0301}"));
    // Wide char + SGR styling: "ESC[1m🦀ESC[m" = 2 cells
    try testing.expectEqual(@as(usize, 2), visibleLen("\x1b[1m🦀\x1b[m"));
}

test "truncateVisible keeps styles" {
    const s = "\x1b[31mabcdef\x1b[m";
    const t = try truncateVisible(testing.allocator, s, 3);
    defer testing.allocator.free(t);
    try testing.expectEqual(@as(usize, 3), visibleLen(t));
    try testing.expect(std.mem.indexOf(u8, t, "\x1b[31m") != null);
}

test "buildLine reports exact columns for each window entry — bug #290" {
    const windows = [_]WindowInfo{
        .{ .index = 0, .name = "one", .flags = "", .is_active = false },
        .{ .index = 1, .name = "two", .flags = "", .is_active = true },
    };
    var ranges = std.ArrayList(WindowRange).empty;
    defer ranges.deinit(testing.allocator);
    const res = try buildLine(testing.allocator, .{
        .session_name = "s",
        .windows = &windows,
        .left = "",
        .right = "",
        .left_length = 0,
        .right_length = 0,
        .width = 40,
    }, &ranges);
    defer res.deinit(testing.allocator);

    // Default formats "#I:#W#{?window_flags,#{window_flags}, }" with empty
    // flags take the else branch (a space): "0:one 1:two " (bug #605).
    try testing.expectEqual(@as(usize, 2), ranges.items.len);
    try testing.expectEqual(@as(u32, 0), ranges.items[0].pos);
    try testing.expectEqual(@as(u32, 0), ranges.items[0].start_col);
    try testing.expectEqual(@as(u32, 6), ranges.items[0].end_col); // "0:one "
    try testing.expectEqual(@as(u32, 1), ranges.items[1].pos);
    try testing.expectEqual(@as(u32, 6), ranges.items[1].start_col);
    try testing.expectEqual(@as(u32, 12), ranges.items[1].end_col); // "1:two "
}

test "buildLine honours left prefix and justify — bug #290" {
    const windows = [_]WindowInfo{
        .{ .index = 0, .name = "win", .flags = "", .is_active = false },
    };
    // Left template "[s] " -> 4 cols, then entry "0:win".
    var ranges = std.ArrayList(WindowRange).empty;
    defer ranges.deinit(testing.allocator);
    const res = try buildLine(testing.allocator, .{
        .session_name = "s",
        .windows = &windows,
        .left = "[#{session_name}] ",
        .right = "",
        .left_length = 10,
        .right_length = 0,
        .width = 40,
    }, &ranges);
    defer res.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), ranges.items.len);
    try testing.expectEqual(@as(u32, 0), ranges.items[0].pos);
    try testing.expectEqual(@as(u32, 4), ranges.items[0].start_col);
    try testing.expectEqual(@as(u32, 10), ranges.items[0].end_col); // "0:win "
}

test "buildLine truncates centre to available width — bug #290" {
    const windows = [_]WindowInfo{
        .{ .index = 0, .name = "first", .flags = "", .is_active = false },
        .{ .index = 1, .name = "second", .flags = "", .is_active = false },
    };
    // Width 8: left+right empty, so centre gets 8 cols. The concatenated list
    // overflows (17 cols), so tmux-style list trimming renders "0:first>"
    // with the '>' overflow marker at col 7 excluded from click ranges.
    var ranges = std.ArrayList(WindowRange).empty;
    defer ranges.deinit(testing.allocator);
    const res = try buildLine(testing.allocator, .{
        .session_name = "s",
        .windows = &windows,
        .left = "",
        .right = "",
        .left_length = 0,
        .right_length = 0,
        .width = 8,
    }, &ranges);
    defer res.deinit(testing.allocator);

    try testing.expectEqualStrings("0:first>", res.line);
    try testing.expectEqual(@as(usize, 1), ranges.items.len);
    try testing.expectEqual(@as(u32, 0), ranges.items[0].pos);
    try testing.expectEqual(@as(u32, 0), ranges.items[0].start_col);
    try testing.expectEqual(@as(u32, 7), ranges.items[0].end_col);
}

test "buildLine drops all off-screen trailing window ranges in O(W)" {
    const windows = [_]WindowInfo{
        .{ .index = 0, .name = "alpha", .flags = "", .is_active = true },
        .{ .index = 1, .name = "bravo", .flags = "", .is_active = false },
        .{ .index = 2, .name = "charlie", .flags = "", .is_active = false },
        .{ .index = 3, .name = "delta", .flags = "", .is_active = false },
    };
    var ranges = std.ArrayList(WindowRange).empty;
    defer ranges.deinit(testing.allocator);
    // Active window "0:alpha " (cols 0..8, centre 4) in width 7 starts at
    // col 1, so both '<' and '>' markers appear: "<alpha>" with window 0
    // occupying cols 1..6 and windows 1, 2, 3 dropped completely.
    const res = try buildLine(testing.allocator, .{
        .session_name = "s",
        .windows = &windows,
        .left = "",
        .right = "",
        .left_length = 0,
        .right_length = 0,
        .width = 7,
    }, &ranges);
    defer res.deinit(testing.allocator);

    try testing.expectEqualStrings("<alpha>", res.line);
    try testing.expectEqual(@as(usize, 1), ranges.items.len);
    try testing.expectEqual(@as(u32, 0), ranges.items[0].pos);
    try testing.expectEqual(@as(u32, 1), ranges.items[0].start_col);
    try testing.expectEqual(@as(u32, 6), ranges.items[0].end_col);
}

test "buildLine with style in window-status-current-format" {
    const windows = [_]WindowInfo{
        .{ .index = 0, .name = "editor", .flags = "*", .is_active = true },
        .{ .index = 1, .name = "shell", .flags = "", .is_active = false },
    };
    var ranges = std.ArrayList(WindowRange).empty;
    defer ranges.deinit(testing.allocator);
    const res = try buildLine(testing.allocator, .{
        .session_name = "s",
        .windows = &windows,
        .left = "",
        .right = "",
        .left_length = 0,
        .right_length = 0,
        .width = 40,
        .window_status_current_format = "#[bold,fg=yellow]#I:#W#[default]",
    }, &ranges);
    defer res.deinit(testing.allocator);

    // Should be exactly 40 visible columns
    try testing.expectEqual(@as(usize, 40), visibleLen(res.line));
    // Should contain the escape sequences
    try testing.expect(std.mem.indexOf(u8, res.line, "\x1b[1m") != null); // bold
    try testing.expect(std.mem.indexOf(u8, res.line, "\x1b[38;5;3m") != null); // yellow fg (indexed)
    try testing.expect(std.mem.indexOf(u8, res.line, "\x1b[m") != null); // reset
    // Should contain the text
    try testing.expect(std.mem.indexOf(u8, res.line, "0:editor") != null);
    try testing.expect(std.mem.indexOf(u8, res.line, "1:shell") != null);
}

test "buildLine with space-separated style" {
    const windows = [_]WindowInfo{
        .{ .index = 0, .name = "editor", .flags = "*", .is_active = true },
    };
    var ranges = std.ArrayList(WindowRange).empty;
    defer ranges.deinit(testing.allocator);
    const res = try buildLine(testing.allocator, .{
        .session_name = "s",
        .windows = &windows,
        .left = "",
        .right = "",
        .left_length = 0,
        .right_length = 0,
        .width = 40,
        .window_status_current_format = "#[bold fg=yellow]#I:#W#[default]",
    }, &ranges);
    defer res.deinit(testing.allocator);

    // Should be exactly 40 visible columns
    try testing.expectEqual(@as(usize, 40), visibleLen(res.line));
    // Space-separated style now works (tmux-compatible)
    try testing.expect(std.mem.indexOf(u8, res.line, "\x1b[1m") != null); // bold
    try testing.expect(std.mem.indexOf(u8, res.line, "\x1b[38;5;3m") != null); // yellow fg (indexed)
    try testing.expect(std.mem.indexOf(u8, res.line, "\x1b[m") != null); // default reset
    // Text should still be there
    try testing.expect(std.mem.indexOf(u8, res.line, "0:editor") != null);
}

test "buildLine restores status bar bg after styled current window" {
    const windows = [_]WindowInfo{
        .{ .index = 0, .name = "editor", .flags = "*", .is_active = true },
        .{ .index = 1, .name = "shell", .flags = "", .is_active = false },
    };
    var ranges = std.ArrayList(WindowRange).empty;
    defer ranges.deinit(testing.allocator);
    const res = try buildLine(testing.allocator, .{
        .session_name = "s",
        .windows = &windows,
        .left = "",
        .right = "",
        .left_length = 0,
        .right_length = 0,
        .width = 40,
        .fg = Colour.fromIndexed(15), // white fg
        .bg = Colour.fromIndexed(4), // blue status bar bg
        .window_status_current_format = "#[bg=red,fg=white]#I:#W#[default]",
    }, &ranges);
    defer res.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 40), visibleLen(res.line));
    // Contains red bg for active window
    try testing.expect(std.mem.indexOf(u8, res.line, "\x1b[48;5;1m") != null);
    // Contains reset + blue bg restore for status bar
    try testing.expect(std.mem.indexOf(u8, res.line, "\x1b[m\x1b[38;5;15m\x1b[48;5;4m") != null or
        std.mem.indexOf(u8, res.line, "\x1b[48;5;4m") != null);
}

test "buildLine prevents style leakage when window format omits default reset" {
    const windows = [_]WindowInfo{
        .{ .index = 0, .name = "editor", .flags = "*", .is_active = true },
        .{ .index = 1, .name = "shell", .flags = "", .is_active = false },
    };
    var ranges = std.ArrayList(WindowRange).empty;
    defer ranges.deinit(testing.allocator);
    const res = try buildLine(testing.allocator, .{
        .session_name = "s",
        .windows = &windows,
        .left = "",
        .right = "",
        .left_length = 0,
        .right_length = 0,
        .width = 40,
        .bg = Colour.fromRgb(0x00, 0x5f, 0xaf),
        .window_status_current_format = "#[bg=red,fg=white]#I:#W", // no #[default]
    }, &ranges);
    defer res.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 40), visibleLen(res.line));
    // Contains red bg for active window
    try testing.expect(std.mem.indexOf(u8, res.line, "\x1b[48;5;1m") != null);
    // Automatically restored status bar bg after active window piece
    try testing.expect(std.mem.indexOf(u8, res.line, "\x1b[m\x1b[48;2;0;95;175m") != null);
}

test "truncateVisible measures wide chars and does not split mid-cell — bug #440" {
    // "日本語" is 6 columns total (3 CJK characters * 2).
    // Truncating to 4 columns should give exactly 2 CJK characters ("日本", 4 cells).
    const t1 = try truncateVisible(testing.allocator, "日本語", 4);
    defer testing.allocator.free(t1);
    try testing.expectEqualStrings("日本", t1);
    try testing.expectEqual(@as(usize, 4), visibleLen(t1));

    // Truncating to 5 columns on "日本語" cannot fit the 3rd CJK character (which needs 2 cols),
    // so it should stop at 4 columns ("日本").
    const t2 = try truncateVisible(testing.allocator, "日本語", 5);
    defer testing.allocator.free(t2);
    try testing.expectEqualStrings("日本", t2);
    try testing.expectEqual(@as(usize, 4), visibleLen(t2));
}

test "buildLine respects per-window format overrides — bug #440" {
    const windows = [_]WindowInfo{
        .{ .index = 0, .name = "main", .flags = "*", .is_active = true, .current_format = "CURR:#W" },
        .{ .index = 1, .name = "side", .flags = "", .is_active = false, .format = "CUSTOM:#W " },
        .{ .index = 2, .name = "extra", .flags = "", .is_active = false }, // uses default window_status_format
    };
    var ranges = std.ArrayList(WindowRange).empty;
    defer ranges.deinit(testing.allocator);
    const res = try buildLine(testing.allocator, .{
        .session_name = "s",
        .windows = &windows,
        .left = "",
        .right = "",
        .left_length = 0,
        .right_length = 0,
        .width = 40,
        .window_status_format = "DEF:#W ",
    }, &ranges);
    defer res.deinit(testing.allocator);

    try testing.expect(std.mem.indexOf(u8, res.line, "CURR:main") != null);
    try testing.expect(std.mem.indexOf(u8, res.line, "CUSTOM:side") != null);
    try testing.expect(std.mem.indexOf(u8, res.line, "DEF:extra") != null);
}

test "StatusBar list trimming matches tmux format-list-default — bug #634" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    var sb = StatusBar.init();
    sb.left = "";
    sb.right = "";
    sb.left_length = 0;
    sb.right_length = 0;
    sb.centre = "0123456789FOCUSabcdefghij";
    sb.focus_start = 10;
    sb.focus_end = 15;

    const res = try sb.render(testing.allocator, &ctx, 20);
    defer res.deinit(testing.allocator);

    // Mirrors tmux/regress/format-list-default.sh lines 46-50.
    try testing.expectEqualStrings("<3456789FOCUSabcdef>", res.line);
    try testing.expectEqual(@as(u32, 0), res.centre_start);
    try testing.expectEqual(@as(u32, 20), res.centre_cols);
    try testing.expectEqual(@as(u32, 3), res.list_slice_start);
    try testing.expectEqual(@as(u32, 1), res.list_screen_offset);
    try testing.expectEqual(@as(u32, 18), res.list_slice_cols);
}

test "buildLine keeps active and trailing tabs visible when earlier tab is very long — bug #634" {
    const windows = [_]WindowInfo{
        .{ .index = 0, .name = "very-long-window-title-that-would-otherwise-starve-all-other-tabs", .flags = "", .is_active = false },
        .{ .index = 1, .name = "editor", .flags = "*", .is_active = true },
        .{ .index = 2, .name = "logs", .flags = "", .is_active = false },
    };
    var ranges = std.ArrayList(WindowRange).empty;
    defer ranges.deinit(testing.allocator);

    const res = try buildLine(testing.allocator, .{
        .session_name = "s",
        .windows = &windows,
        .left = "",
        .right = "",
        .left_length = 0,
        .right_length = 0,
        .width = 40,
    }, &ranges);
    defer res.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 40), visibleLen(res.line));
    try testing.expect(std.mem.startsWith(u8, res.line, "<"));
    try testing.expect(!std.mem.endsWith(u8, res.line, ">"));
    try testing.expect(std.mem.indexOf(u8, res.line, "1:editor*") != null);
    try testing.expect(std.mem.indexOf(u8, res.line, "2:logs ") != null);

    // '<' at column 0 is outside every click range; ranges for visible tabs match exact text.
    try testing.expectEqual(@as(usize, 3), ranges.items.len);
    try testing.expectEqual(@as(u32, 1), ranges.items[0].start_col);
    for (ranges.items) |r| {
        try testing.expect(r.start_col >= 1);
        try testing.expect(r.end_col <= 40);
        try testing.expect(r.start_col < r.end_col);
    }
    const tab1_start = std.mem.indexOf(u8, res.line, "1:editor*").?;
    try testing.expectEqual(@as(u32, @intCast(tab1_start)), ranges.items[1].start_col);
    try testing.expectEqual(@as(u32, @intCast(tab1_start + "1:editor*".len)), ranges.items[1].end_col);
    const tab2_start = std.mem.indexOf(u8, res.line, "2:logs ").?;
    try testing.expectEqual(@as(u32, @intCast(tab2_start)), ranges.items[2].start_col);
    try testing.expectEqual(@as(u32, @intCast(tab2_start + "2:logs ".len)), ranges.items[2].end_col);
}

test "buildLine emits right '>' when active tab 0 is followed by long tab 1 — bug #634" {
    const windows = [_]WindowInfo{
        .{ .index = 0, .name = "shell", .flags = "*", .is_active = true },
        .{ .index = 1, .name = "extremely-long-second-window-name-exceeding-width", .flags = "", .is_active = false },
    };
    var ranges = std.ArrayList(WindowRange).empty;
    defer ranges.deinit(testing.allocator);

    const res = try buildLine(testing.allocator, .{
        .session_name = "s",
        .windows = &windows,
        .left = "",
        .right = "",
        .left_length = 0,
        .right_length = 0,
        .width = 25,
    }, &ranges);
    defer res.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 25), visibleLen(res.line));
    try testing.expect(std.mem.startsWith(u8, res.line, "0:shell*"));
    try testing.expect(std.mem.endsWith(u8, res.line, ">"));
    try testing.expectEqual(@as(usize, 2), ranges.items.len);
    try testing.expectEqual(@as(u32, 0), ranges.items[0].start_col);
    try testing.expectEqual(@as(u32, 8), ranges.items[0].end_col);
    try testing.expectEqual(@as(u32, 8), ranges.items[1].start_col);
    // '>' at col 24 must be excluded from click ranges.
    try testing.expectEqual(@as(u32, 24), ranges.items[1].end_col);
}

test "buildLine emits both '<' and '>' when active middle tab is flanked by long tabs — bug #634" {
    const windows = [_]WindowInfo{
        .{ .index = 0, .name = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .flags = "", .is_active = false },
        .{ .index = 1, .name = "mid", .flags = "*", .is_active = true },
        .{ .index = 2, .name = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", .flags = "", .is_active = false },
    };
    var ranges = std.ArrayList(WindowRange).empty;
    defer ranges.deinit(testing.allocator);

    const res = try buildLine(testing.allocator, .{
        .session_name = "s",
        .windows = &windows,
        .left = "",
        .right = "",
        .left_length = 0,
        .right_length = 0,
        .width = 25,
    }, &ranges);
    defer res.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 25), visibleLen(res.line));
    try testing.expect(std.mem.startsWith(u8, res.line, "<"));
    try testing.expect(std.mem.endsWith(u8, res.line, ">"));
    const mid_idx = std.mem.indexOf(u8, res.line, "1:mid*").?;
    try testing.expect(mid_idx > 1 and mid_idx < 18);
    try testing.expectEqual(@as(usize, 3), ranges.items.len);
    try testing.expectEqual(@as(u32, 1), ranges.items[0].start_col);
    try testing.expectEqual(@as(u32, @intCast(mid_idx)), ranges.items[1].start_col);
    try testing.expectEqual(@as(u32, @intCast(mid_idx + "1:mid*".len)), ranges.items[1].end_col);
    try testing.expectEqual(@as(u32, 24), ranges.items[2].end_col);
}

test "buildLine scrolled styled tab replays SGR prefix and resets before '>' — bug #634" {
    const windows = [_]WindowInfo{
        .{ .index = 0, .name = "leftlongtab0000000000000", .flags = "", .is_active = false },
        .{ .index = 1, .name = "activewide1234567890", .flags = "*", .is_active = true },
        .{ .index = 2, .name = "rightlongtab000000000000", .flags = "", .is_active = false },
    };
    const res = try buildLine(testing.allocator, .{
        .session_name = "s",
        .windows = &windows,
        .left = "",
        .right = "",
        .left_length = 0,
        .right_length = 0,
        .width = 12,
        .fg = Colour.fromIndexed(15),
        .bg = Colour.fromIndexed(4),
        .window_status_current_format = "#[bg=red,fg=white]#I:#W#F",
    }, null);
    defer res.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 12), visibleLen(res.line));
    // '<' comes before the active tab's red background SGR.
    const red_idx = std.mem.indexOf(u8, res.line, "\x1b[48;5;1m").?;
    const left_marker_idx = std.mem.indexOfScalar(u8, res.line, '<').?;
    try testing.expect(left_marker_idx < red_idx);
    // Reset to base status bar colours happens before trailing '>'.
    const right_marker_idx = std.mem.lastIndexOfScalar(u8, res.line, '>').?;
    const reset_idx = std.mem.lastIndexOf(u8, res.line[0..right_marker_idx], "\x1b[m\x1b[38;5;15m\x1b[48;5;4m").?;
    try testing.expect(reset_idx > red_idx and reset_idx < right_marker_idx);
}

test "sliceVisible handles wide chars on left and right boundaries and combining marks — bug #634" {
    // "日本" = 4 cols (0..4): slicing at col 1 for 2 cols splits both chars -> "  ".
    const s1 = try sliceVisible(testing.allocator, "日本語", 1, 2);
    defer testing.allocator.free(s1);
    try testing.expectEqualStrings("  ", s1);
    try testing.expectEqual(@as(usize, 2), visibleLen(s1));

    // Slicing "a日本語" at col 2 for 3 cols: '日' (cols 1..3) leaves 1 col on left + '本' (cols 3..5) fits -> " 本".
    const s2 = try sliceVisible(testing.allocator, "a日本語", 2, 3);
    defer testing.allocator.free(s2);
    try testing.expectEqualStrings(" 本", s2);
    try testing.expectEqual(@as(usize, 3), visibleLen(s2));

    // Combining mark on the last fitting base char is preserved.
    const s3 = try sliceVisible(testing.allocator, "abce\u{0301}f", 1, 3);
    defer testing.allocator.free(s3);
    try testing.expectEqualStrings("bce\u{0301}", s3);
    try testing.expectEqual(@as(usize, 3), visibleLen(s3));

    // Combining mark on a skipped left-edge char is not leaked before the first visible char.
    const s4 = try sliceVisible(testing.allocator, "e\u{0301}abc", 1, 2);
    defer testing.allocator.free(s4);
    try testing.expectEqualStrings("ab", s4);
    try testing.expectEqual(@as(usize, 2), visibleLen(s4));
}

test "buildLine handles tiny available widths without underflow — bug #634" {
    const windows = [_]WindowInfo{
        .{ .index = 0, .name = "first", .flags = "", .is_active = false },
        .{ .index = 1, .name = "second", .flags = "*", .is_active = true },
        .{ .index = 2, .name = "third", .flags = "", .is_active = false },
    };
    for ([_]u32{ 0, 1, 2, 3 }) |w| {
        var ranges = std.ArrayList(WindowRange).empty;
        defer ranges.deinit(testing.allocator);
        const res = try buildLine(testing.allocator, .{
            .session_name = "s",
            .windows = &windows,
            .left = "",
            .right = "",
            .left_length = 0,
            .right_length = 0,
            .width = w,
        }, &ranges);
        defer res.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, w), visibleLen(res.line));
    }
}
