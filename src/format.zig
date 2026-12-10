const std = @import("std");
const testing = std.testing;
const colour_mod = @import("colour.zig");
const compat = @import("compat.zig");

pub const FormatError = error{
    OutOfMemory,
    InvalidFormat,
    UnterminatedBrace,
};

extern "c" fn time(t: ?*i64) i64;
extern "c" fn localtime_r(timep: ?*const i64, result: *Tm) ?*Tm;
extern "c" fn strftime(buf: [*]u8, maxsize: usize, fmt: [*:0]const u8, tm: *const Tm) usize;

// libc POSIX regex for #{s///} substitution (bug #607). regex_t layouts
// differ per libc (32B Darwin, 64B glibc) and are never inspected here —
// an oversized opaque buffer suffices. regoff_t is 8 bytes on Darwin and
// musl (ssize_t/_Addr) but 4 bytes (int) in glibc's traditional regex, so
// the match struct is OS-selected. Flag values verified identical on
// Darwin/glibc/musl (compile namespace: EXTENDED=1, ICASE=2; exec
// namespace: NOTBOL=1).
const CRegex = struct { buf: [256]u8 align(16) };
const CRegoff = if (@import("builtin").os.tag == .linux and @import("builtin").abi == .gnu) c_int else isize;
const CRegmatch = extern struct { rm_so: CRegoff, rm_eo: CRegoff };
extern "c" fn regcomp(preg: *CRegex, pattern: [*:0]const u8, cflags: c_int) c_int;
extern "c" fn regexec(preg: *const CRegex, string: [*:0]const u8, nmatch: usize, pmatch: [*]CRegmatch, eflags: c_int) c_int;
extern "c" fn regfree(preg: *CRegex) void;
const REG_EXTENDED: c_int = 1;
const REG_ICASE: c_int = 2;
const REG_NOTBOL: c_int = 1;

const Tm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    // glibc, musl and Darwin all append these on LP64 (56 bytes total).
    // Omitting them lets localtime_r write 20 bytes past this struct (bug #596).
    tm_gmtoff: c_long,
    tm_zone: [*:0]const u8,
};

comptime {
    if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(Tm) == 56);
}

pub const Context = struct {
    arena: std.heap.ArenaAllocator,
    map: std.StringHashMapUnmanaged([]const u8) = .empty,
    default_fg: colour_mod.Colour = colour_mod.Colour.default_(),
    default_bg: colour_mod.Colour = colour_mod.Colour.default_(),

    pub fn init(allocator: std.mem.Allocator) Context {
        return .{
            .arena = std.heap.ArenaAllocator.init(allocator),
            .map = .empty,
            .default_fg = colour_mod.Colour.default_(),
            .default_bg = colour_mod.Colour.default_(),
        };
    }

    pub fn deinit(self: *Context) void {
        self.arena.deinit();
    }

    pub fn set(self: *Context, key: []const u8, value: []const u8) !void {
        const alloc = self.arena.allocator();
        if (self.map.getEntry(key)) |entry| {
            entry.value_ptr.* = try alloc.dupe(u8, value);
            return;
        }
        const k = try alloc.dupe(u8, key);
        const v = try alloc.dupe(u8, value);
        try self.map.put(alloc, k, v);
    }

    pub fn get(self: *const Context, key: []const u8) ?[]const u8 {
        return self.map.get(key);
    }
};

/// Compiled template op. Slices point into the original template string.
pub const Op = union(enum) {
    literal: []const u8,
    brace: []const u8,
    style: []const u8,
    alias: u8,
};

/// Cache of compiled ops for a stable template string (e.g. an option value).
pub const TemplateCache = struct {
    source_ptr: ?[*]const u8 = null,
    source_len: usize = 0,
    cached_template: std.ArrayList(u8) = .empty,
    ops: std.ArrayList(Op) = .empty,

    pub fn deinit(self: *TemplateCache, allocator: std.mem.Allocator) void {
        self.cached_template.deinit(allocator);
        self.ops.deinit(allocator);
        self.* = .{};
    }

    pub fn getOrCompile(self: *TemplateCache, allocator: std.mem.Allocator, template: []const u8) FormatError![]const Op {
        if (self.source_ptr) |ptr| {
            if (self.source_len == template.len and ptr == template.ptr and self.ops.items.len > 0) {
                if (std.mem.eql(u8, self.cached_template.items, template)) {
                    return self.ops.items;
                }
            }
        }
        self.cached_template.clearRetainingCapacity();
        self.cached_template.appendSlice(allocator, template) catch return error.OutOfMemory;
        self.ops.clearRetainingCapacity();
        try compileInto(allocator, self.cached_template.items, &self.ops);
        self.source_ptr = template.ptr;
        self.source_len = template.len;
        return self.ops.items;
    }
};

fn compileInto(allocator: std.mem.Allocator, template: []const u8, ops: *std.ArrayList(Op)) FormatError!void {
    var i: usize = 0;
    var lit_start: usize = 0;
    while (i < template.len) {
        if (template[i] != '#') {
            i += 1;
            continue;
        }
        if (i > lit_start) {
            try ops.append(allocator, .{ .literal = template[lit_start..i] });
        }
        if (i + 1 >= template.len) {
            try ops.append(allocator, .{ .literal = template[i .. i + 1] });
            i += 1;
            lit_start = i;
            continue;
        }
        switch (template[i + 1]) {
            '#' => {
                try ops.append(allocator, .{ .literal = "#" });
                i += 2;
                lit_start = i;
            },
            ',' => {
                try ops.append(allocator, .{ .literal = "," });
                i += 2;
                lit_start = i;
            },
            '{' => {
                const rest = template[i + 2 ..];
                const close = findClosingBrace(rest) orelse return error.UnterminatedBrace;
                try ops.append(allocator, .{ .brace = rest[0..close] });
                i += 2 + close + 1;
                lit_start = i;
            },
            '[' => {
                const rest = template[i + 2 ..];
                const close = std.mem.indexOfScalar(u8, rest, ']') orelse return error.InvalidFormat;
                try ops.append(allocator, .{ .style = rest[0..close] });
                i += 2 + close + 1;
                lit_start = i;
            },
            else => {
                const ch = template[i + 1];
                if (aliasName(ch) != null) {
                    try ops.append(allocator, .{ .alias = ch });
                    i += 2;
                    lit_start = i;
                } else {
                    try ops.append(allocator, .{ .literal = template[i .. i + 1] });
                    i += 1;
                    lit_start = i;
                }
            },
        }
    }
    if (lit_start < template.len) {
        try ops.append(allocator, .{ .literal = template[lit_start..] });
    }
}

fn aliasName(ch: u8) ?[]const u8 {
    return switch (ch) {
        'S' => "session_name",
        'I' => "window_index",
        'W' => "window_name",
        'P' => "pane_index",
        'T' => "pane_title",
        'H' => "host",
        'h' => "host_short",
        'F' => "window_flags",
        'D' => "pane_id",
        else => null,
    };
}

pub fn expand(allocator: std.mem.Allocator, template: []const u8, ctx: *const Context) FormatError![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    // Pre-size: expansions are usually near template size (bug #476).
    try result.ensureTotalCapacity(allocator, template.len);
    try expandInto(allocator, &result, template, ctx, true);
    return try result.toOwnedSlice(allocator);
}

/// Expand using a pre-compiled op list (from TemplateCache).
pub fn expandOps(allocator: std.mem.Allocator, ops: []const Op, ctx: *const Context) FormatError![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    try expandOpsInto(allocator, &result, ops, ctx, true);
    return try result.toOwnedSlice(allocator);
}

fn expandInto(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    template: []const u8,
    ctx: *const Context,
    do_strftime: bool,
) FormatError!void {
    var ops: std.ArrayList(Op) = .empty;
    defer ops.deinit(allocator);
    try compileInto(allocator, template, &ops);
    try expandOpsInto(allocator, out, ops.items, ctx, do_strftime);
}

fn expandOpsInto(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    ops: []const Op,
    ctx: *const Context,
    do_strftime: bool,
) FormatError!void {
    for (ops) |op| {
        switch (op) {
            .literal => |lit| {
                if (do_strftime) {
                    try appendWithStrftime(allocator, out, lit);
                } else {
                    try out.appendSlice(allocator, lit);
                }
            },
            .brace => |content| {
                try expandContentInto(allocator, out, content, ctx);
            },
            .style => |content| {
                try expandStyleInto(allocator, out, content, ctx);
            },
            .alias => |ch| {
                if (aliasName(ch)) |name| {
                    try appendVariable(allocator, out, name, ctx);
                }
            },
        }
    }
}

fn appendVariable(allocator: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8, ctx: *const Context) FormatError!void {
    if (ctx.get(name)) |value| {
        try out.appendSlice(allocator, value);
    }
}

fn appendWithStrftime(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) FormatError!void {
    var i: usize = 0;
    var tm_cache: ?Tm = null;
    while (i < text.len) {
        if (text[i] == '%' and i + 1 < text.len) {
            if (text[i + 1] == '%') {
                try out.append(allocator, '%');
                i += 2;
                continue;
            }
            // Parse a full conversion spec: %[flags][width]conv (bug #614).
            // Padding flags (-, _, 0, ^, #) are handed to strftime whole,
            // as tmux does, instead of being mistaken for the specifier.
            var spec_end = i + 1;
            while (spec_end < text.len and std.mem.indexOfScalar(u8, "-_0^#", text[spec_end]) != null) spec_end += 1;
            while (spec_end < text.len and std.ascii.isDigit(text[spec_end])) spec_end += 1;
            if (spec_end >= text.len) {
                // Incomplete spec at end of text: emit literally.
                try out.appendSlice(allocator, text[i..]);
                break;
            }
            spec_end += 1; // include the conversion character
            var fmt_buf: [20]u8 = undefined;
            const fmt_len = spec_end - i;
            if (fmt_len + 1 > fmt_buf.len) {
                try out.appendSlice(allocator, text[i..spec_end]);
                i = spec_end;
                continue;
            }
            @memcpy(fmt_buf[0..fmt_len], text[i..spec_end]);
            fmt_buf[fmt_len] = 0;
            if (tm_cache == null) {
                const now = time(null);
                var tm: Tm = undefined;
                if (localtime_r(&now, &tm) != null) {
                    tm_cache = tm;
                } else {
                    tm_cache = std.mem.zeroes(Tm);
                }
            }
            var result_buf: [64]u8 = undefined;
            const n = strftime(&result_buf, result_buf.len, @ptrCast(&fmt_buf), &tm_cache.?);
            if (n > 0) {
                try out.appendSlice(allocator, result_buf[0..n]);
            } else {
                // strftime failed (buffer too small or error) — emit the
                // whole spec literally.
                try out.appendSlice(allocator, text[i..spec_end]);
            }
            i = spec_end;
            continue;
        }
        try out.append(allocator, text[i]);
        i += 1;
    }
}

fn expandStyleInto(allocator: std.mem.Allocator, out: *std.ArrayList(u8), content: []const u8, ctx: *const Context) FormatError!void {
    var start: usize = 0;
    var i: usize = 0;
    while (i <= content.len) : (i += 1) {
        // Escaped comma `#,` is also a separator (bug #609): tmux converts
        // it inside #[…] styles too, so `#[fg=white#,bg=red]` inside a
        // conditional must not glue the `#` onto the colour name.
        if (i + 1 < content.len and content[i] == '#' and content[i + 1] == ',') {
            const part = std.mem.trim(u8, content[start..i], " \t");
            start = i + 2;
            i += 1; // loop post-increment steps over the comma
            if (part.len == 0) continue;
            try applyStyleAttr(allocator, out, part, ctx);
            continue;
        }
        // Split on commas or whitespace (tmux-compatible: #[bold fg=yellow] and
        // #[bold,fg=yellow] both work).
        if (i < content.len and content[i] != ',' and content[i] != ' ' and content[i] != '\t' and content[i] != '\n' and content[i] != '\r') continue;
        const part = std.mem.trim(u8, content[start..i], " \t");
        start = i + 1;
        if (part.len == 0) continue;
        try applyStyleAttr(allocator, out, part, ctx);
    }
}

fn applyStyleAttr(allocator: std.mem.Allocator, out: *std.ArrayList(u8), attr: []const u8, ctx: *const Context) FormatError!void {
    if (std.mem.eql(u8, attr, "default") or std.mem.eql(u8, attr, "none")) {
        try colour_mod.appendReset(allocator, out, ctx.default_fg, ctx.default_bg);
        return;
    }
    if (std.mem.eql(u8, attr, "bold") or std.mem.eql(u8, attr, "bright")) {
        try out.appendSlice(allocator, "\x1b[1m");
        return;
    }
    if (std.mem.eql(u8, attr, "nobold") or std.mem.eql(u8, attr, "nobright")) {
        try out.appendSlice(allocator, "\x1b[22m");
        return;
    }
    if (std.mem.eql(u8, attr, "dim")) {
        try out.appendSlice(allocator, "\x1b[2m");
        return;
    }
    if (std.mem.eql(u8, attr, "nodim")) {
        try out.appendSlice(allocator, "\x1b[22m");
        return;
    }
    if (std.mem.eql(u8, attr, "italics") or std.mem.eql(u8, attr, "italic")) {
        try out.appendSlice(allocator, "\x1b[3m");
        return;
    }
    if (std.mem.eql(u8, attr, "noitalics") or std.mem.eql(u8, attr, "noitalic")) {
        try out.appendSlice(allocator, "\x1b[23m");
        return;
    }
    if (std.mem.eql(u8, attr, "underscore") or std.mem.eql(u8, attr, "underline")) {
        try out.appendSlice(allocator, "\x1b[4m");
        return;
    }
    if (std.mem.eql(u8, attr, "nounderscore") or std.mem.eql(u8, attr, "nounderline")) {
        try out.appendSlice(allocator, "\x1b[24m");
        return;
    }
    if (std.mem.eql(u8, attr, "reverse")) {
        try out.appendSlice(allocator, "\x1b[7m");
        return;
    }
    if (std.mem.eql(u8, attr, "noreverse")) {
        try out.appendSlice(allocator, "\x1b[27m");
        return;
    }
    if (std.mem.eql(u8, attr, "hidden")) {
        try out.appendSlice(allocator, "\x1b[8m");
        return;
    }
    if (std.mem.eql(u8, attr, "nohidden")) {
        try out.appendSlice(allocator, "\x1b[28m");
        return;
    }
    if (std.mem.startsWith(u8, attr, "fg=")) {
        try appendColourSgr(allocator, out, attr[3..], true, ctx);
        return;
    }
    if (std.mem.startsWith(u8, attr, "bg=")) {
        try appendColourSgr(allocator, out, attr[3..], false, ctx);
        return;
    }
}

fn appendColourSgr(allocator: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8, is_fg: bool, ctx: *const Context) FormatError!void {
    if (std.ascii.eqlIgnoreCase(name, "default")) {
        const col = if (is_fg) ctx.default_fg else ctx.default_bg;
        if (col.tag != .default_ and col.tag != .terminal) {
            try col.appendSgr(allocator, out, is_fg);
        } else {
            try out.appendSlice(allocator, if (is_fg) "\x1b[39m" else "\x1b[49m");
        }
        return;
    }
    const col = colour_mod.parse(name) catch return;
    try col.appendSgr(allocator, out, is_fg);
}

fn findClosingBrace(input: []const u8) ?usize {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '#') {
            if (i + 1 < input.len and input[i + 1] == '{') {
                depth += 1;
                i += 2;
                continue;
            }
            if (i + 1 < input.len and input[i + 1] == '#') {
                i += 2;
                continue;
            }
            if (i + 1 < input.len and input[i + 1] == '}') {
                i += 2;
                continue;
            }
        }
        if (input[i] == '}') {
            if (depth == 0) return i;
            depth -= 1;
        }
        i += 1;
    }
    return null;
}

fn expandContentInto(allocator: std.mem.Allocator, out: *std.ArrayList(u8), content: []const u8, ctx: *const Context) FormatError!void {
    if (content.len == 0) return;

    if (content[0] == '?') {
        try expandConditionalInto(allocator, out, content[1..], ctx);
        return;
    }

    if (content[0] == 'l' and content.len > 1 and content[1] == ':') {
        try expandLiteralInto(allocator, out, content[2..]);
        return;
    }

    if (content[0] == '!' and content.len > 1 and content[1] == '!') {
        if (content.len > 2 and content[2] == ':') {
            try expandBoolInto(allocator, out, content[3..], ctx, true);
            return;
        }
    }

    if (content[0] == '!' and content.len > 1 and content[1] == ':') {
        try expandBoolInto(allocator, out, content[2..], ctx, false);
        return;
    }

    if (content.len >= 2 and content[0] == '=' and content[1] == '=' and content.len > 2 and content[2] == ':') {
        try expandCompareBinaryInto(allocator, out, content[3..], ctx, .eq);
        return;
    }

    if (content.len >= 2 and content[0] == '!' and content[1] == '=' and content.len > 2 and content[2] == ':') {
        try expandCompareBinaryInto(allocator, out, content[3..], ctx, .neq);
        return;
    }

    if (content.len >= 2 and content[0] == '<' and content[1] == '=' and content.len > 2 and content[2] == ':') {
        try expandCompareBinaryInto(allocator, out, content[3..], ctx, .le);
        return;
    }

    if (content.len >= 2 and content[0] == '>' and content[1] == '=' and content.len > 2 and content[2] == ':') {
        try expandCompareBinaryInto(allocator, out, content[3..], ctx, .ge);
        return;
    }

    if (content[0] == '<' and content.len > 1 and content[1] == ':') {
        try expandCompareBinaryInto(allocator, out, content[2..], ctx, .lt);
        return;
    }

    if (content[0] == '>' and content.len > 1 and content[1] == ':') {
        try expandCompareBinaryInto(allocator, out, content[2..], ctx, .gt);
        return;
    }

    if (content.len >= 2 and content[0] == '&' and content[1] == '&' and content.len > 2 and content[2] == ':') {
        try expandAndOrInto(allocator, out, content[3..], ctx, true);
        return;
    }

    if (content.len >= 2 and content[0] == '|' and content[1] == '|' and content.len > 2 and content[2] == ':') {
        try expandAndOrInto(allocator, out, content[3..], ctx, false);
        return;
    }

    if (content[0] == 's' and content.len > 1 and content[1] == '/') {
        try expandSubstituteInto(allocator, out, content[1..], ctx);
        return;
    }

    if (content[0] == '=' and content.len > 1 and (std.ascii.isDigit(content[1]) or content[1] == '-')) {
        try expandTruncateInto(allocator, out, content[1..], ctx);
        return;
    }

    if (content[0] == 'n' and content.len == 1) {
        try out.append(allocator, '0');
        return;
    }

    try appendVariable(allocator, out, content, ctx);
}

/// Scratch buffer for intermediate expansions that need a temporary owned string.
fn expandTemp(allocator: std.mem.Allocator, template: []const u8, ctx: *const Context) FormatError![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    // Nested expansions should not re-apply strftime on already-expanded text.
    try expandInto(allocator, &result, template, ctx, false);
    return try result.toOwnedSlice(allocator);
}

fn freeArgs(allocator: std.mem.Allocator, args: *std.ArrayList([]const u8)) void {
    // Args are slices into the original input — do not free individual items.
    args.deinit(allocator);
}

fn splitArgs(allocator: std.mem.Allocator, content: []const u8, args: *std.ArrayList([]const u8)) FormatError!void {
    var start: usize = 0;
    var brace_depth: usize = 0;
    var bracket_depth: usize = 0;
    var i: usize = 0;

    while (i < content.len) {
        if (content[i] == '#' and i + 1 < content.len) {
            if (content[i + 1] == '{') {
                brace_depth += 1;
                i += 2;
                continue;
            }
            if (content[i + 1] == '[') {
                bracket_depth += 1;
                i += 2;
                continue;
            }
            // skip two-byte escapes ##, #}, #,
            if (content[i + 1] == '#' or content[i + 1] == '}' or content[i + 1] == ',') {
                i += 2;
                continue;
            }
        }
        if (content[i] == '}') {
            if (brace_depth > 0) brace_depth -= 1;
            i += 1;
            continue;
        }
        if (content[i] == ']') {
            if (bracket_depth > 0) bracket_depth -= 1;
            i += 1;
            continue;
        }
        if (content[i] == ',' and brace_depth == 0 and bracket_depth == 0) {
            try args.append(allocator, content[start..i]);
            start = i + 1;
        }
        i += 1;
    }

    if (start < content.len) {
        try args.append(allocator, content[start..]);
    } else if (start == content.len and content.len > 0 and content[content.len - 1] == ',') {
        try args.append(allocator, "");
    }
}

/// Evaluate a conditional's condition the way tmux does (bug #605): a bare
/// variable name is looked up in the context first (`#{?window_active,…}`);
/// only if absent is it expanded as a template, and an expansion that
/// changes nothing (a literal, not a variable) counts as false.
fn conditionIsTrue(allocator: std.mem.Allocator, cond: []const u8, ctx: *const Context) FormatError!bool {
    if (ctx.get(cond)) |v| return isTruthy(v);
    const expanded = try expandTemp(allocator, cond, ctx);
    defer allocator.free(expanded);
    if (std.mem.eql(u8, expanded, cond)) return false;
    return isTruthy(expanded);
}

fn expandConditionalInto(allocator: std.mem.Allocator, out: *std.ArrayList(u8), content: []const u8, ctx: *const Context) FormatError!void {
    var args: std.ArrayList([]const u8) = .empty;
    defer freeArgs(allocator, &args);

    try splitArgs(allocator, content, &args);

    if (args.items.len == 0) return;

    if (args.items.len == 1) {
        const cond_value = try expandTemp(allocator, args.items[0], ctx);
        defer allocator.free(cond_value);
        if (isTruthy(cond_value)) try out.appendSlice(allocator, cond_value);
        return;
    }

    // tmux chained conditionals (bug #606): evaluate (condition, value)
    // pairs in sequence; a trailing unpaired arg is the fallback, and with
    // no fallback an all-false chain yields the empty string.
    var i: usize = 0;
    while (i + 1 < args.items.len) : (i += 2) {
        if (try conditionIsTrue(allocator, args.items[i], ctx)) {
            try expandInto(allocator, out, args.items[i + 1], ctx, false);
            return;
        }
    }
    if (i < args.items.len) {
        try expandInto(allocator, out, args.items[i], ctx, false);
    }
}

fn expandLiteralInto(allocator: std.mem.Allocator, out: *std.ArrayList(u8), content: []const u8) FormatError!void {
    var i: usize = 0;
    while (i < content.len) {
        if (content[i] == '#' and i + 1 < content.len) {
            switch (content[i + 1]) {
                '#' => {
                    try out.append(allocator, '#');
                    i += 2;
                    continue;
                },
                ',' => {
                    try out.append(allocator, ',');
                    i += 2;
                    continue;
                },
                '{' => {
                    try out.appendSlice(allocator, "#{");
                    i += 2;
                    continue;
                },
                '}' => {
                    try out.append(allocator, '}');
                    i += 2;
                    continue;
                },
                else => {},
            }
        }
        try out.append(allocator, content[i]);
        i += 1;
    }
}

fn expandBoolInto(allocator: std.mem.Allocator, out: *std.ArrayList(u8), content: []const u8, ctx: *const Context, double_neg: bool) FormatError!void {
    const value = try expandTemp(allocator, content, ctx);
    defer allocator.free(value);
    const truthy = isTruthy(value);
    const result = if (double_neg) truthy else !truthy;
    try out.append(allocator, if (result) '1' else '0');
}

const CompareOp = enum { eq, neq, lt, gt, le, ge };

fn expandCompareBinaryInto(allocator: std.mem.Allocator, out: *std.ArrayList(u8), content: []const u8, ctx: *const Context, op: CompareOp) FormatError!void {
    var args: std.ArrayList([]const u8) = .empty;
    defer freeArgs(allocator, &args);

    try splitArgs(allocator, content, &args);

    if (args.items.len < 2) {
        try out.append(allocator, '0');
        return;
    }

    const left = try expandTemp(allocator, args.items[0], ctx);
    defer allocator.free(left);
    const right = try expandTemp(allocator, args.items[1], ctx);
    defer allocator.free(right);

    // Numeric comparison when both sides parse as integers (bug #556).
    const left_int = std.fmt.parseInt(i64, left, 10) catch null;
    const right_int = std.fmt.parseInt(i64, right, 10) catch null;
    const result = if (left_int != null and right_int != null) blk: {
        const l = left_int.?;
        const r = right_int.?;
        break :blk switch (op) {
            .eq => l == r,
            .neq => l != r,
            .lt => l < r,
            .gt => l > r,
            .le => l <= r,
            .ge => l >= r,
        };
    } else blk: {
        const cmp = std.mem.order(u8, left, right);
        break :blk switch (op) {
            .eq => cmp == .eq,
            .neq => cmp != .eq,
            .lt => cmp == .lt,
            .gt => cmp == .gt,
            .le => cmp != .gt,
            .ge => cmp != .lt,
        };
    };

    try out.append(allocator, if (result) '1' else '0');
}

fn expandAndOrInto(allocator: std.mem.Allocator, out: *std.ArrayList(u8), content: []const u8, ctx: *const Context, is_and: bool) FormatError!void {
    var args: std.ArrayList([]const u8) = .empty;
    defer freeArgs(allocator, &args);

    try splitArgs(allocator, content, &args);

    if (args.items.len == 0) {
        try out.append(allocator, '0');
        return;
    }

    for (args.items) |arg| {
        const value = try expandTemp(allocator, arg, ctx);
        defer allocator.free(value);
        if (is_and) {
            if (!isTruthy(value)) {
                try out.append(allocator, '0');
                return;
            }
        } else {
            if (isTruthy(value)) {
                try out.append(allocator, '1');
                return;
            }
        }
    }
    try out.append(allocator, if (is_and) '1' else '0');
}

fn expandSubstituteInto(allocator: std.mem.Allocator, out: *std.ArrayList(u8), content: []const u8, ctx: *const Context) FormatError!void {
    if (content.len < 2) return;

    const delim = content[0];
    var parts: [3]usize = .{ 0, 0, 0 };
    var part_count: usize = 0;
    var i: usize = 1;

    while (i < content.len and part_count < 3) {
        if (content[i] == delim) {
            parts[part_count] = i;
            part_count += 1;
            if (part_count >= 3) break;
        }
        i += 1;
    }

    if (part_count < 2) return;

    const pattern_raw = content[1..parts[0]];
    const replacement_raw = content[parts[0] + 1 .. parts[1]];
    const var_name_start = parts[1] + 1;
    // Parse the whole tail after the 2nd delimiter as [flags]:var, also
    // accepting the trailing-slash forms s/a/b/i/:var and s/a/b//:var
    // (bug #626) — capping at the 3rd delimiter misread those segments.
    const segment = content[var_name_start..];
    var flags_str: []const u8 = "";
    var var_name = segment;
    if (segment.len > 0 and segment[0] == ':') {
        var_name = segment[1..];
    } else if (std.mem.indexOfScalar(u8, segment, ':')) |ci| {
        flags_str = segment[0..ci];
        while (flags_str.len > 0 and flags_str[flags_str.len - 1] == delim) flags_str = flags_str[0 .. flags_str.len - 1];
        var_name = segment[ci + 1 ..];
    }

    const expanded_name = try expandTemp(allocator, var_name, ctx);
    defer allocator.free(expanded_name);

    const value_src = if (ctx.get(expanded_name)) |v| v else expanded_name;
    if (pattern_raw.len == 0) {
        try out.appendSlice(allocator, value_src);
        return;
    }
    // tmux expands pattern and replacement before substituting (bug #607).
    const pattern = try expandTemp(allocator, pattern_raw, ctx);
    defer allocator.free(pattern);
    const replacement = try expandTemp(allocator, replacement_raw, ctx);
    defer allocator.free(replacement);

    try regexSub(allocator, out, pattern, replacement, value_src, std.mem.indexOfScalar(u8, flags_str, 'i') != null);
}

/// POSIX ERE substitution ported from tmux's regsub.c (bug #607): every
/// non-overlapping match is replaced by `replacement`, where `\digit`
/// splices that capture group (the digit itself when unmatched) and
/// backslash-anything else yields the following character. Compile
/// failure leaves the text unchanged, matching tmux format_sub.
fn regexSub(allocator: std.mem.Allocator, out: *std.ArrayList(u8), pattern: []const u8, replacement: []const u8, text: []const u8, icase: bool) FormatError!void {
    if (text.len == 0) return;
    if (pattern.len == 0) {
        try out.appendSlice(allocator, text);
        return;
    }
    const pat_z = try compat.dupeZ(allocator, pattern);
    defer allocator.free(pat_z);
    const text_z = try compat.dupeZ(allocator, text);
    defer allocator.free(text_z);

    var re: CRegex = undefined;
    const cflags: c_int = REG_EXTENDED | (if (icase) REG_ICASE else 0);
    if (regcomp(&re, pat_z.ptr, cflags) != 0) {
        try out.appendSlice(allocator, text);
        return;
    }
    defer regfree(&re);

    var m: [10]CRegmatch = undefined;
    var start: i64 = 0;
    var last: i64 = 0;
    const end: i64 = @intCast(text.len);
    var empty = pattern[0] == '^';

    while (start <= end) {
        const eflags: c_int = if (start == 0) 0 else REG_NOTBOL;
        if (regexec(&re, text_z.ptr + @as(usize, @intCast(start)), m.len, &m, eflags) != 0) {
            try out.appendSlice(allocator, text[@intCast(last)..]);
            break;
        }
        const m_so: i64 = @intCast(m[0].rm_so);
        const m_eo: i64 = @intCast(m[0].rm_eo);
        try out.appendSlice(allocator, text[@intCast(last)..@intCast(start + m_so)]);
        if (empty or start + m_so != last or m_so != m_eo) {
            try regsubExpand(allocator, out, replacement, text[@intCast(start)..], &m);
            last = start + m_eo;
            start += m_eo;
            empty = false;
        } else {
            last = start + m_eo;
            start += m_eo + 1;
            empty = true;
        }
    }
}

fn regsubExpand(allocator: std.mem.Allocator, out: *std.ArrayList(u8), with: []const u8, text: []const u8, m: []const CRegmatch) FormatError!void {
    var i: usize = 0;
    while (i < with.len) : (i += 1) {
        const ch = with[i];
        if (ch == '\\' and i + 1 < with.len) {
            i += 1;
            const d = with[i];
            if (d >= '0' and d <= '9') {
                const g: usize = d - '0';
                if (g < m.len and m[g].rm_so >= 0 and m[g].rm_so != m[g].rm_eo) {
                    try out.appendSlice(allocator, text[@intCast(m[g].rm_so)..@intCast(m[g].rm_eo)]);
                    continue;
                }
            }
            try out.append(allocator, d);
        } else {
            try out.append(allocator, ch);
        }
    }
}

fn expandTruncateInto(allocator: std.mem.Allocator, out: *std.ArrayList(u8), content: []const u8, ctx: *const Context) FormatError!void {
    var i: usize = 0;
    var negative = false;

    if (i < content.len and content[i] == '-') {
        negative = true;
        i += 1;
    }

    var n: usize = 0;
    while (i < content.len and std.ascii.isDigit(content[i])) {
        n = n *% 10 +% (content[i] - '0');
        i += 1;
    }

    if (i >= content.len or content[i] != ':') return;

    const var_content = content[i + 1 ..];
    const expanded = try expandTemp(allocator, var_content, ctx);
    defer allocator.free(expanded);

    const value = if (ctx.get(expanded)) |v| v else expanded;

    if (n == 0) return;

    var count: usize = 0;
    var idx: usize = 0;
    while (idx < value.len) {
        if (count >= n) break;
        const len = std.unicode.utf8ByteSequenceLength(value[idx]) catch 1;
        count += 1;
        idx = @min(idx + len, value.len);
    }

    if (!negative) {
        idx = @min(idx, value.len);
        try out.appendSlice(allocator, value[0..idx]);
        return;
    }

    var total_chars: usize = 0;
    var j: usize = 0;
    while (j < value.len) {
        const len = std.unicode.utf8ByteSequenceLength(value[j]) catch 1;
        total_chars += 1;
        j = @min(j + len, value.len);
    }
    if (total_chars <= n) {
        try out.appendSlice(allocator, value);
        return;
    }

    const skip = total_chars - n;
    var cur: usize = 0;
    var k: usize = 0;
    while (k < value.len and cur < skip) {
        const len = std.unicode.utf8ByteSequenceLength(value[k]) catch 1;
        cur += 1;
        k = @min(k + len, value.len);
    }
    k = @min(k, value.len);
    try out.appendSlice(allocator, value[k..]);
}

fn isTruthy(value: []const u8) bool {
    if (value.len == 0) return false;
    if (std.mem.eql(u8, value, "0")) return false;
    return true;
}

// ── Tests ──────────────────────────────────────────────────────────────

test "expand plain text" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    const result = try expand(testing.allocator, "hello world", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("hello world", result);
}

test "expand variable" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("name", "szn");

    const result = try expand(testing.allocator, "hello #{name}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("hello szn", result);
}

test "expand missing variable returns empty" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    const result = try expand(testing.allocator, "hello #{missing}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("hello ", result);
}

test "expand multiple variables" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("a", "foo");
    try ctx.set("b", "bar");

    const result = try expand(testing.allocator, "#{a}-#{b}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("foo-bar", result);
}

test "expand escaped hash" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    const result = try expand(testing.allocator, "a##b", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("a#b", result);
}

test "expand escaped comma" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    const result = try expand(testing.allocator, "a#,b", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("a,b", result);
}

test "conditional true" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("active", "1");

    const result = try expand(testing.allocator, "#{?active,yes,no}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("yes", result);
}

test "conditional chained pairs — bug #606" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("a", "0");
    try ctx.set("b", "1");

    // a is false, so the second pair (b, B) wins over the fallback.
    const r1 = try expand(testing.allocator, "#{?#{a},A,#{b},B,none}", &ctx);
    defer testing.allocator.free(r1);
    try testing.expectEqualStrings("B", r1);

    // All conditions false: trailing unpaired arg is the fallback.
    try ctx.set("b", "0");
    const r2 = try expand(testing.allocator, "#{?#{a},A,#{b},B,none}", &ctx);
    defer testing.allocator.free(r2);
    try testing.expectEqualStrings("none", r2);

    // First pair true short-circuits.
    try ctx.set("a", "1");
    const r3 = try expand(testing.allocator, "#{?#{a},A,#{b},B,none}", &ctx);
    defer testing.allocator.free(r3);
    try testing.expectEqualStrings("A", r3);

    // No fallback and all false: empty.
    try ctx.set("a", "0");
    const r4 = try expand(testing.allocator, "#{?#{a},A,#{b},B}", &ctx);
    defer testing.allocator.free(r4);
    try testing.expectEqualStrings("", r4);

    // Bare names chain too.
    try ctx.set("b", "yes");
    const r5 = try expand(testing.allocator, "#{?a,A,b,B,none}", &ctx);
    defer testing.allocator.free(r5);
    try testing.expectEqualStrings("B", r5);
}

test "conditional bare name resolves variable value — bug #605" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("window_active", "0");
    try ctx.set("window_flags", "");

    // Bare names must use the variable's value, not their own literal text:
    // both are falsy here despite being non-empty strings.
    const r1 = try expand(testing.allocator, "#{?window_active,*,}", &ctx);
    defer testing.allocator.free(r1);
    try testing.expectEqualStrings("", r1);

    const r2 = try expand(testing.allocator, "#{?window_flags,#{window_flags}, }", &ctx);
    defer testing.allocator.free(r2);
    try testing.expectEqualStrings(" ", r2);

    // Truthy bare name still fires, and an unknown bare name is false.
    try ctx.set("window_active", "1");
    const r3 = try expand(testing.allocator, "#{?window_active,*,}", &ctx);
    defer testing.allocator.free(r3);
    try testing.expectEqualStrings("*", r3);

    const r4 = try expand(testing.allocator, "#{?no_such_var,yes,no}", &ctx);
    defer testing.allocator.free(r4);
    try testing.expectEqualStrings("no", r4);
}

test "conditional false" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("active", "0");

    const result = try expand(testing.allocator, "#{?#{active},yes,no}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("no", result);
}

test "conditional empty is false" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("active", "");

    const result = try expand(testing.allocator, "#{?#{active},yes,no}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("no", result);
}

test "conditional missing variable is false" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    const result = try expand(testing.allocator, "#{?#{missing},yes,no}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("no", result);
}

test "conditional with nested expansion" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("flag", "1");
    try ctx.set("name", "test");

    const result = try expand(testing.allocator, "#{?flag,#{name},none}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("test", result);
}

test "conditional two args true returns value" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("x", "hello");

    const result = try expand(testing.allocator, "#{?x,found}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("found", result);
}

test "conditional two args false returns empty" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("x", "0");

    const result = try expand(testing.allocator, "#{?#{x},found}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("", result);
}

test "conditional single arg truthy returns value" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("x", "hello");

    const result = try expand(testing.allocator, "#{?#{x}}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("hello", result);
}

test "compare equal true" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("a", "hello");

    const result = try expand(testing.allocator, "#{==:#{a},hello}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("1", result);
}

test "compare equal false" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("a", "hello");

    const result = try expand(testing.allocator, "#{==:#{a},world}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("0", result);
}

test "compare not equal" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("a", "hello");

    const result = try expand(testing.allocator, "#{!=:#{a},world}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("1", result);
}

test "compare less than" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    const result = try expand(testing.allocator, "#{<:abc,def}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("1", result);
}

test "compare greater than" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    const result = try expand(testing.allocator, "#{>:def,abc}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("1", result);
}

test "compare less or equal" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    const r1 = try expand(testing.allocator, "#{<=:abc,abc}", &ctx);
    defer testing.allocator.free(r1);
    try testing.expectEqualStrings("1", r1);

    const r2 = try expand(testing.allocator, "#{<=:abc,def}", &ctx);
    defer testing.allocator.free(r2);
    try testing.expectEqualStrings("1", r2);
}

test "compare greater or equal" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    const r1 = try expand(testing.allocator, "#{>=:abc,abc}", &ctx);
    defer testing.allocator.free(r1);
    try testing.expectEqualStrings("1", r1);

    const r2 = try expand(testing.allocator, "#{>=:def,abc}", &ctx);
    defer testing.allocator.free(r2);
    try testing.expectEqualStrings("1", r2);
}

test "logical and both true" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("a", "1");
    try ctx.set("b", "1");

    const result = try expand(testing.allocator, "#{&&:#{a},#{b}}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("1", result);
}

test "logical and one false" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("a", "1");
    try ctx.set("b", "0");

    const result = try expand(testing.allocator, "#{&&:#{a},#{b}}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("0", result);
}

test "logical or one true" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("a", "0");
    try ctx.set("b", "1");

    const result = try expand(testing.allocator, "#{||:#{a},#{b}}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("1", result);
}

test "logical or both false" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("a", "0");
    try ctx.set("b", "0");

    const result = try expand(testing.allocator, "#{||:#{a},#{b}}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("0", result);
}

test "logical not true" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("a", "1");

    const result = try expand(testing.allocator, "#{!:#{a}}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("0", result);
}

test "logical not false" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("a", "0");

    const result = try expand(testing.allocator, "#{!:#{a}}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("1", result);
}

test "double negation truthy" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("a", "hello");

    const result = try expand(testing.allocator, "#{!!:#{a}}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("1", result);
}

test "double negation falsy" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    const result = try expand(testing.allocator, "#{!!:#{missing}}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("0", result);
}

test "literal passthrough" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    const result = try expand(testing.allocator, "#{l:#{name}}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("#{name}", result);
}

test "literal escapes" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    const result = try expand(testing.allocator, "#{l:##{}test}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("#{test}", result);
}

test "substitute simple" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("path", "foo:bar:baz");

    const result = try expand(testing.allocator, "#{s/:/_/:path}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("foo_bar_baz", result);
}

test "substitute no match" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("path", "hello");

    const result = try expand(testing.allocator, "#{s/x/y/:path}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("hello", result);
}

test "substitute uses POSIX regex with backreferences — bug #607" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("path", "aaa bbb");

    // Character-class pattern (literal replaceOwned would no-op).
    const r1 = try expand(testing.allocator, "#{s/a+/X/:path}", &ctx);
    defer testing.allocator.free(r1);
    try testing.expectEqualStrings("X bbb", r1);

    // Capture-group backreference in the replacement.
    const r2 = try expand(testing.allocator, "#{s/(a+)(b+)/\\2\\1/:path}", &ctx);
    defer testing.allocator.free(r2);
    try testing.expectEqualStrings("aaa bbb", r2); // no "ab" adjacency -> unchanged

    try ctx.set("path", "aaabbb");
    const r3 = try expand(testing.allocator, "#{s/(a+)(b+)/\\2-\\1/:path}", &ctx);
    defer testing.allocator.free(r3);
    try testing.expectEqualStrings("bbb-aaa", r3);

    // Case-insensitive via the flags segment.
    try ctx.set("path", "Hello HELLO");
    const r4 = try expand(testing.allocator, "#{s/hello/x/i:path}", &ctx);
    defer testing.allocator.free(r4);
    try testing.expectEqualStrings("x x", r4);

    // Anchored pattern only matches at the start (REG_NOTBOL past 0).
    try ctx.set("path", "baaa");
    const r5 = try expand(testing.allocator, "#{s/^a/X/:path}", &ctx);
    defer testing.allocator.free(r5);
    try testing.expectEqualStrings("baaa", r5);

    // Trailing-slash forms (bug #626): flags segment before the colon.
    try ctx.set("path", "Hello HELLO");
    const r4b = try expand(testing.allocator, "#{s/hello/x/i/:path}", &ctx);
    defer testing.allocator.free(r4b);
    try testing.expectEqualStrings("x x", r4b);

    try ctx.set("path", "aaa");
    const r4c = try expand(testing.allocator, "#{s/a/b//:path}", &ctx);
    defer testing.allocator.free(r4c);
    try testing.expectEqualStrings("bbb", r4c);

    // Degenerate empty tail (bug #626 review nit).
    const r4d = try expand(testing.allocator, "#{s/a/b/}", &ctx);
    defer testing.allocator.free(r4d);
    try testing.expectEqualStrings("", r4d);

    // Invalid regex leaves the value unchanged (tmux format_sub behaviour).
    try ctx.set("path", "keepme");
    const r6 = try expand(testing.allocator, "#{s/[/x/:path}", &ctx);
    defer testing.allocator.free(r6);
    try testing.expectEqualStrings("keepme", r6);
}

test "substitute empty pattern does not panic — bug #397" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("session_name", "my_session");

    const result = try expand(testing.allocator, "#{s//x/:session_name}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("my_session", result);
}

test "truncate positive" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("name", "hello world");

    const result = try expand(testing.allocator, "#{=5:name}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("hello", result);
}

test "truncate negative (from end)" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("name", "hello world");

    const result = try expand(testing.allocator, "#{=-5:name}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("world", result);
}

test "truncate shorter than value" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("name", "hi");

    const result = try expand(testing.allocator, "#{=10:name}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("hi", result);
}

test "nested conditionals" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("a", "1");
    try ctx.set("b", "0");

    const result = try expand(testing.allocator, "#{?#{a},#{?#{b},both,only-a},none}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("only-a", result);
}

test "conditional with compare" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("session_name", "main");

    const result = try expand(testing.allocator, "#{?#{==:#{session_name},main},yes,no}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("yes", result);
}

test "empty template" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    const result = try expand(testing.allocator, "", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("", result);
}

test "hash at end of string" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    const result = try expand(testing.allocator, "test#", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("test#", result);
}

test "unterminated brace" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    try testing.expectError(error.UnterminatedBrace, expand(testing.allocator, "#{unclosed", &ctx));
}

test "context set and get" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    try ctx.set("key", "value");
    try testing.expectEqualStrings("value", ctx.get("key").?);
}

test "context overwrite" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    try ctx.set("key", "old");
    try ctx.set("key", "new");
    try testing.expectEqualStrings("new", ctx.get("key").?);
}

test "context missing key" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    try testing.expect(ctx.get("missing") == null);
}

test "and with three args" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("a", "1");
    try ctx.set("b", "1");
    try ctx.set("c", "1");

    const result = try expand(testing.allocator, "#{&&:#{a},#{b},#{c}}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("1", result);
}

test "or with three args all false" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("a", "0");
    try ctx.set("b", "0");
    try ctx.set("c", "0");

    const result = try expand(testing.allocator, "#{||:#{a},#{b},#{c}}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("0", result);
}

test "complex status line" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("session_name", "dev");
    try ctx.set("window_index", "0");
    try ctx.set("window_name", "editor");
    try ctx.set("window_active", "1");

    const result = try expand(testing.allocator, "[#{session_name}] #{window_index}:#{window_name}#{?window_active,*,}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("[dev] 0:editor*", result);
}

test "compare with nested variables" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("x", "abc");
    try ctx.set("y", "abc");

    const result = try expand(testing.allocator, "#{==:#{x},#{y}}", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("1", result);
}

test "single-char aliases" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("session_name", "dev");
    try ctx.set("window_index", "2");
    try ctx.set("window_name", "vim");
    try ctx.set("window_flags", "*");

    const result = try expand(testing.allocator, "[#S] #I:#W#F", &ctx);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("[dev] 2:vim*", result);
}

test "style sequence fg" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("window_name", "x");

    const result = try expand(testing.allocator, "#[fg=red]#W#[default]", &ctx);
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "\x1b[") != null);
    try testing.expect(std.mem.indexOf(u8, result, "x") != null);
}

test "style escaped comma separates attributes — bug #609" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("pane_in_mode", "1");

    // The tmux manual's conditional-style example: the foreground must not
    // be dropped by the `#,` separator gluing `#` to the colour name.
    const result = try expand(testing.allocator, "#{?pane_in_mode,#[fg=white#,bg=red],#[bg=blue]}", &ctx);
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "\x1b[38;5;") != null); // fg=white survived
    try testing.expect(std.mem.indexOf(u8, result, "\x1b[48;5;1m") != null); // bg=red
    try testing.expect(std.mem.indexOf(u8, result, "48;5;4") == null); // else-branch not taken
}

test "template cache reuses ops" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("session_name", "a");

    const tmpl = "[#S]";
    var cache: TemplateCache = .{};
    defer cache.deinit(testing.allocator);

    const ops1 = try cache.getOrCompile(testing.allocator, tmpl);
    const ops2 = try cache.getOrCompile(testing.allocator, tmpl);
    try testing.expect(ops1.ptr == ops2.ptr);

    const r = try expandOps(testing.allocator, ops1, &ctx);
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("[a]", r);
}

test "template cache detects aliased buffer change — bug #414" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();
    try ctx.set("session_name", "alpha");
    try ctx.set("window_name", "beta");

    var buf = [_]u8{ '[', '#', 'S', ']' };
    var cache: TemplateCache = .{};
    defer cache.deinit(testing.allocator);

    const ops1 = try cache.getOrCompile(testing.allocator, &buf);
    const r1 = try expandOps(testing.allocator, ops1, &ctx);
    defer testing.allocator.free(r1);
    try testing.expectEqualStrings("[alpha]", r1);

    // Mutate the same buffer in-place (simulating recycled memory at same address/length)
    buf[2] = 'W';

    const ops2 = try cache.getOrCompile(testing.allocator, &buf);
    const r2 = try expandOps(testing.allocator, ops2, &ctx);
    defer testing.allocator.free(r2);
    try testing.expectEqualStrings("[beta]", r2);
}

test "strftime hour minute present" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    const result = try expand(testing.allocator, "%H:%M", &ctx);
    defer testing.allocator.free(result);
    try testing.expect(result.len >= 4);
    try testing.expect(result[2] == ':');
}

test "strftime padding flags are honoured — bug #614" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    const r_d = try expand(testing.allocator, "%d", &ctx);
    defer testing.allocator.free(r_d);
    try testing.expectEqual(@as(usize, 2), r_d.len);

    // %-d: no padding — equals %d with the zero pad stripped.
    const r_minus = try expand(testing.allocator, "%-d", &ctx);
    defer testing.allocator.free(r_minus);
    try testing.expectEqualStrings(std.mem.trimStart(u8, r_d, "0"), r_minus);

    // %0d: zero-padded, identical to %d.
    const r_zero = try expand(testing.allocator, "%0d", &ctx);
    defer testing.allocator.free(r_zero);
    try testing.expectEqualStrings(r_d, r_zero);

    // %_d: space-padded to width 2, same digits after trimming.
    const r_und = try expand(testing.allocator, "%_d", &ctx);
    defer testing.allocator.free(r_und);
    try testing.expectEqual(@as(usize, 2), r_und.len);
    try testing.expectEqualStrings(std.mem.trimStart(u8, r_d, "0"), std.mem.trimStart(u8, r_und, " "));
}

test "expandTruncateInto with malformed UTF-8 does not panic — bug #484" {
    var ctx = Context.init(testing.allocator);
    defer ctx.deinit();

    // Value ending with truncated 2-byte lead byte (0xC3)
    try ctx.set("title_c3", "abc\xC3");
    // Value ending with truncated 3-byte sequence (0xE2 0x82)
    try ctx.set("title_e2", "abc\xE2\x82");

    // Positive truncation: truncate to 4 chars
    const r1 = try expand(testing.allocator, "#{=4:title_c3}", &ctx);
    defer testing.allocator.free(r1);
    try testing.expectEqualStrings("abc\xC3", r1);

    const r2 = try expand(testing.allocator, "#{=4:title_e2}", &ctx);
    defer testing.allocator.free(r2);
    try testing.expectEqualStrings("abc\xE2\x82", r2);

    // Negative truncation: keep last 2 chars
    const r3 = try expand(testing.allocator, "#{=-2:title_c3}", &ctx);
    defer testing.allocator.free(r3);
    try testing.expect(r3.len > 0);

    const r4 = try expand(testing.allocator, "#{=-2:title_e2}", &ctx);
    defer testing.allocator.free(r4);
    try testing.expect(r4.len > 0);
}
