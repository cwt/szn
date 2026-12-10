const std = @import("std");
const testing = std.testing;
const colour = @import("colour.zig");
const options_mod = @import("options.zig");
const Options = options_mod.Options;
const OptionValue = options_mod.OptionValue;
const key = @import("key.zig");
const Key = key.Key;

pub const Error = options_mod.Error || colour.ParseError || error{ InvalidCsi, UnknownKey, MissingValue, InvalidBind, MissingQuotes };

pub const Directive = union(enum) {
    set: SetOpt,
    bind_key: BindKey,
    unbind_key: UnbindKey,
    set_environment: SetEnv,
    source_file: []const u8,
    if_shell: IfShell,
};

pub const SetOpt = struct {
    flags: struct {
        global: bool = false,
        session: bool = false,
        window: bool = false,
        server: bool = false,
        unset: bool = false,
        quiet: bool = false,
    },
    option: []const u8,
    value: OptionValue,
};

pub const BindKey = struct {
    flags: struct {
        reverse: bool = false,
        key_table: ?[]const u8 = null,
    },
    key: Key,
    command: []const u8,
};

pub const UnbindKey = struct {
    flags: struct {
        key_table: ?[]const u8 = null,
    },
    key: Key,
};

pub const SetEnv = struct {
    flags: struct {
        global: bool = false,
    },
    name: []const u8,
    value: ?[]const u8,
};

pub const IfShell = struct {
    condition: []const u8,
    command: []const u8,
};

pub const ParseResult = struct {
    directives: std.ArrayList(Directive),
    errors: std.ArrayList([]const u8),

    pub fn deinit(self: *ParseResult, allocator: std.mem.Allocator) void {
        for (self.directives.items) |*d| {
            switch (d.*) {
                .set => |s| {
                    allocator.free(s.option);
                    if (s.value == .string) allocator.free(s.value.string);
                },
                .bind_key => |b| {
                    allocator.free(b.command);
                    if (b.flags.key_table) |kt| allocator.free(kt);
                },
                .unbind_key => |u| {
                    if (u.flags.key_table) |kt| allocator.free(kt);
                },
                .set_environment => |e| {
                    allocator.free(e.name);
                    if (e.value) |v| allocator.free(v);
                },
                .source_file => |p| allocator.free(p),
                .if_shell => |i| {
                    allocator.free(i.condition);
                    allocator.free(i.command);
                },
            }
        }
        self.directives.deinit(allocator);
        for (self.errors.items) |e| allocator.free(e);
        self.errors.deinit(allocator);
    }
};

pub fn parseConfig(allocator: std.mem.Allocator, input: []const u8) Error!ParseResult {
    var result = ParseResult{
        .directives = .empty,
        .errors = .empty,
    };
    errdefer result.deinit(allocator);

    var lines = std.mem.tokenizeScalar(u8, input, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");

        // Skip empty and comments
        if (line.len == 0 or line[0] == '#') continue;

        // Strip trailing comment (inline #)
        const cmd_line = stripInlineComment(line);

        if (std.mem.startsWith(u8, cmd_line, "set ") or std.mem.startsWith(u8, cmd_line, "set-option ")) {
            const prefix_len = if (std.mem.startsWith(u8, cmd_line, "set-option ")) @as(usize, 11) else @as(usize, 4);
            parseSet(allocator, cmd_line[prefix_len..], &result, false) catch |e| {
                const msg = try std.fmt.allocPrint(allocator, "set error: {}: {s}", .{ e, cmd_line });
                try result.errors.append(allocator, msg);
            };
        } else if (std.mem.startsWith(u8, cmd_line, "setw ") or std.mem.startsWith(u8, cmd_line, "set-window-option ")) {
            const prefix_len = if (std.mem.startsWith(u8, cmd_line, "set-window-option ")) @as(usize, 18) else @as(usize, 5);
            parseSet(allocator, cmd_line[prefix_len..], &result, true) catch |e| {
                const msg = try std.fmt.allocPrint(allocator, "setw error: {}: {s}", .{ e, cmd_line });
                try result.errors.append(allocator, msg);
            };
        } else if (std.mem.startsWith(u8, cmd_line, "bind ")) {
            parseBindKey(allocator, cmd_line[5..], &result) catch |e| {
                const msg = try std.fmt.allocPrint(allocator, "bind error: {}: {s}", .{ e, cmd_line });
                try result.errors.append(allocator, msg);
            };
        } else if (std.mem.startsWith(u8, cmd_line, "bind-key ")) {
            parseBindKey(allocator, cmd_line[9..], &result) catch |e| {
                const msg = try std.fmt.allocPrint(allocator, "bind-key error: {}: {s}", .{ e, cmd_line });
                try result.errors.append(allocator, msg);
            };
        } else if (std.mem.startsWith(u8, cmd_line, "unbind-key ")) {
            parseUnbindKey(allocator, cmd_line[11..], &result) catch |e| {
                const msg = try std.fmt.allocPrint(allocator, "unbind-key error: {}: {s}", .{ e, cmd_line });
                try result.errors.append(allocator, msg);
            };
        } else if (std.mem.startsWith(u8, cmd_line, "set-environment ")) {
            parseSetEnv(allocator, cmd_line[15..], &result) catch |e| {
                const msg = try std.fmt.allocPrint(allocator, "set-environment error: {}: {s}", .{ e, cmd_line });
                try result.errors.append(allocator, msg);
            };
        } else if (std.mem.startsWith(u8, cmd_line, "source-file ")) {
            const path = try allocator.dupe(u8, std.mem.trim(u8, cmd_line[12..], " \t"));
            try result.directives.append(allocator, Directive{ .source_file = path });
        } else if (std.mem.startsWith(u8, cmd_line, "if-shell ")) {
            parseIfShell(allocator, cmd_line[9..], &result) catch |e| {
                const msg = try std.fmt.allocPrint(allocator, "if-shell error: {}: {s}", .{ e, cmd_line });
                try result.errors.append(allocator, msg);
            };
        } else {
            const msg = try std.fmt.allocPrint(allocator, "unknown directive: {s}", .{cmd_line});
            try result.errors.append(allocator, msg);
        }
    }

    return result;
}

fn stripInlineComment(line: []const u8) []const u8 {
    var in_double_quote = false;
    var in_single_quote = false;
    var escaped = false;
    for (line, 0..) |c, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (c == '\\' and !in_single_quote) {
            escaped = true;
            continue;
        }
        if (c == '"' and !in_single_quote) {
            in_double_quote = !in_double_quote;
            continue;
        }
        if (c == '\'' and !in_double_quote) {
            in_single_quote = !in_single_quote;
            continue;
        }
        // A comment starts only at a token boundary (bug #613): line start
        // or after blanks, matching tmux's lexer. A mid-token # (e.g. in
        // `[#S]` or `fg=#ff0000`) is literal value text.
        if (c == '#' and !in_double_quote and !in_single_quote and
            (i == 0 or line[i - 1] == ' ' or line[i - 1] == '\t'))
        {
            return std.mem.trim(u8, line[0..i], " \t");
        }
    }
    return line;
}

fn parseSet(allocator: std.mem.Allocator, args: []const u8, result: *ParseResult, default_window: bool) Error!void {
    const trimmed = std.mem.trim(u8, args, " \t");
    var flags = SetOpt{ .flags = .{ .window = default_window }, .option = undefined, .value = undefined };
    var remaining = trimmed;

    // Parse flags: -g, -s, -w, -u, or combined like -gu, -gw, -sgu
    while (remaining.len > 0 and remaining[0] == '-') {
        if (remaining.len < 2 or remaining[1] == ' ' or remaining[1] == '\t') break;
        const flag_end = std.mem.indexOfAny(u8, remaining, " \t") orelse remaining.len;
        const flag_str = remaining[1..flag_end];
        var is_flag = true;
        for (flag_str) |ch| {
            switch (ch) {
                'g' => flags.flags.global = true,
                's' => {
                    flags.flags.session = true;
                    flags.flags.window = false;
                },
                'w' => {
                    flags.flags.window = true;
                    flags.flags.session = false;
                },
                'u' => flags.flags.unset = true,
                'q' => flags.flags.quiet = true,
                else => {
                    is_flag = false;
                    break;
                },
            }
        }
        if (!is_flag) break;
        remaining = std.mem.trim(u8, remaining[flag_end..], " \t");
    }

    if (remaining.len == 0) return error.MissingValue;
    const space_pos = std.mem.indexOfAny(u8, remaining, " \t");
    if (space_pos) |sp| {
        flags.option = try allocator.dupe(u8, remaining[0..sp]);
        errdefer allocator.free(flags.option);
        const val_str = std.mem.trim(u8, remaining[sp + 1 ..], " \t");
        flags.value = parseValue(allocator, val_str) catch .{ .string = try allocator.dupe(u8, val_str) };
    } else {
        flags.option = try allocator.dupe(u8, remaining);
        errdefer allocator.free(flags.option);
        flags.value = .{ .string = try allocator.dupe(u8, "") };
    }
    errdefer {
        allocator.free(flags.option);
        if (flags.value == .string) allocator.free(flags.value.string);
    }

    try result.directives.append(allocator, Directive{ .set = flags });
}

pub fn parseValue(allocator: std.mem.Allocator, s: []const u8) Error!OptionValue {
    // Boolean values
    if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "on")) return OptionValue{ .flag = true };
    if (std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "off")) return OptionValue{ .flag = false };

    // Quoted string (double or single quotes)
    if (s.len >= 2 and s[0] == '"' and findUnescapedQuote(s, 1) == s.len - 1) {
        const inner = s[1 .. s.len - 1];
        const unescaped = try unescapeQuoted(allocator, inner);
        return OptionValue{ .string = unescaped };
    }
    if (s.len >= 2 and s[0] == '\'' and std.mem.indexOfScalarPos(u8, s, 1, '\'') == s.len - 1) {
        const inner = s[1 .. s.len - 1];
        return OptionValue{ .string = try allocator.dupe(u8, inner) };
    }

    // Number
    if (s.len > 0 and (s[0] == '-' or std.ascii.isDigit(s[0]))) {
        if (std.fmt.parseInt(i64, s, 10)) |n| {
            return OptionValue{ .number = n };
        } else |_| {}
    }

    // Colour (hex or colourN)
    if (s.len > 0 and s[0] == '#') {
        if (colour.parse(s)) |c| return OptionValue{ .colour = c } else |_| {}
    }
    if (std.ascii.startsWithIgnoreCase(s, "colour") or std.ascii.startsWithIgnoreCase(s, "color")) {
        if (colour.parse(s)) |c| return OptionValue{ .colour = c } else |_| {}
    }

    // Key
    if (key.parseKeyName(s)) |k| return OptionValue{ .key = k } else |_| {}

    // Default to string
    return OptionValue{ .string = try allocator.dupe(u8, s) };
}

/// Strip leading blanks. Thin wrapper over the stdlib trim so call sites
/// stay readable (bug #476: replaces the hand-rolled O(n*m) loop).
fn trimLeft(slice: []const u8, chars: []const u8) []const u8 {
    return std.mem.trimStart(u8, slice, chars);
}

fn parseKeyFlags(allocator: std.mem.Allocator, args: []const u8, reverse_opt: ?*bool) Error!struct { remaining: []const u8, key_table: ?[]const u8 } {
    var remaining = args;
    var key_table: ?[]const u8 = null;
    errdefer if (key_table) |kt| allocator.free(kt);

    while (remaining.len > 0 and remaining[0] == '-') {
        if (std.mem.startsWith(u8, remaining, "-T")) {
            remaining = trimLeft(remaining[2..], " \t");
            const space = std.mem.indexOfAny(u8, remaining, " \t") orelse return error.InvalidBind;
            const table_name = remaining[0..space];
            // Only root/prefix tables exist; reject others instead of
            // silently binding in the prefix table (bug #608, mirroring
            // the interactive parser in cmd.zig).
            if (!std.mem.eql(u8, table_name, "root") and !std.mem.eql(u8, table_name, "prefix")) {
                return error.InvalidBind;
            }
            if (key_table) |kt| allocator.free(kt);
            key_table = try allocator.dupe(u8, table_name);
            remaining = trimLeft(remaining[space..], " \t");
        } else if (std.mem.startsWith(u8, remaining, "-n")) {
            if (key_table) |kt| allocator.free(kt);
            key_table = try allocator.dupe(u8, "root");
            remaining = trimLeft(remaining[2..], " \t");
        } else if (reverse_opt != null and std.mem.startsWith(u8, remaining, "-r")) {
            reverse_opt.?.* = true;
            remaining = trimLeft(remaining[2..], " \t");
        } else {
            break;
        }
    }
    return .{ .remaining = remaining, .key_table = key_table };
}

fn parseBindKey(allocator: std.mem.Allocator, args: []const u8, result: *ParseResult) Error!void {
    const trimmed = std.mem.trim(u8, args, " \t");
    var reverse = false;
    const flags_res = try parseKeyFlags(allocator, trimmed, &reverse);
    const key_table = flags_res.key_table;
    errdefer if (key_table) |kt| allocator.free(kt);
    const remaining = flags_res.remaining;

    // Now remaining contains: "key command"
    const space = std.mem.indexOfAny(u8, remaining, " \t") orelse return error.InvalidBind;
    const key_str = remaining[0..space];
    const cmd_str = trimLeft(remaining[space..], " \t");

    const parsed_key = try key.parseKeyName(key_str);
    const command = try allocator.dupe(u8, cmd_str);
    errdefer allocator.free(command);

    try result.directives.append(allocator, Directive{
        .bind_key = BindKey{
            .flags = .{
                .reverse = reverse,
                .key_table = key_table,
            },
            .key = parsed_key,
            .command = command,
        },
    });
}

fn parseUnbindKey(allocator: std.mem.Allocator, args: []const u8, result: *ParseResult) Error!void {
    const trimmed = std.mem.trim(u8, args, " \t");
    const flags_res = try parseKeyFlags(allocator, trimmed, null);
    const key_table = flags_res.key_table;
    errdefer if (key_table) |kt| allocator.free(kt);
    const remaining = flags_res.remaining;

    const parsed_key = try key.parseKeyName(remaining);

    try result.directives.append(allocator, Directive{
        .unbind_key = UnbindKey{
            .flags = .{
                .key_table = key_table,
            },
            .key = parsed_key,
        },
    });
}

fn parseSetEnv(allocator: std.mem.Allocator, args: []const u8, result: *ParseResult) Error!void {
    const trimmed = std.mem.trim(u8, args, " \t");
    var remaining = trimmed;
    var global = false;

    if (remaining.len >= 2 and remaining[0] == '-' and remaining[1] == 'g') {
        global = true;
        remaining = std.mem.trim(u8, if (remaining.len > 2) remaining[2..] else "", " \t");
    }

    if (std.mem.indexOfScalar(u8, remaining, '=')) |eq_pos| {
        const name = try allocator.dupe(u8, remaining[0..eq_pos]);
        errdefer allocator.free(name);
        const val_str = remaining[eq_pos + 1 ..];
        const value = try allocator.dupe(u8, val_str);
        errdefer allocator.free(value);
        try result.directives.append(allocator, Directive{ .set_environment = SetEnv{ .flags = .{ .global = global }, .name = name, .value = value } });
    } else if (std.mem.indexOfAny(u8, remaining, " \t")) |sp_pos| {
        const name = try allocator.dupe(u8, remaining[0..sp_pos]);
        errdefer allocator.free(name);
        const val_str = std.mem.trim(u8, remaining[sp_pos + 1 ..], " \t");
        const value = try allocator.dupe(u8, val_str);
        errdefer allocator.free(value);
        try result.directives.append(allocator, Directive{ .set_environment = SetEnv{ .flags = .{ .global = global }, .name = name, .value = value } });
    } else {
        const name = try allocator.dupe(u8, remaining);
        errdefer allocator.free(name);
        try result.directives.append(allocator, Directive{ .set_environment = SetEnv{ .flags = .{ .global = global }, .name = name, .value = null } });
    }
}

fn unescapeQuoted(allocator: std.mem.Allocator, s: []const u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '\\') == null) return allocator.dupe(u8, s);
    var result: std.ArrayList(u8) = .empty;
    try result.ensureTotalCapacity(allocator, s.len);
    errdefer result.deinit(allocator);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len) {
            if (s[i + 1] == '"') {
                try result.append(allocator, '"');
                i += 2;
                continue;
            } else if (s[i + 1] == '\\') {
                try result.append(allocator, '\\');
                i += 2;
                continue;
            }
        }
        try result.append(allocator, s[i]);
        i += 1;
    }
    return result.toOwnedSlice(allocator);
}

fn findUnescapedQuote(s: []const u8, start: usize) ?usize {
    var i = start;
    while (i < s.len) {
        if (s[i] == '"') {
            // Count preceding backslashes; odd means escaped.
            var bs: usize = 0;
            var j = i;
            while (j > 0 and s[j - 1] == '\\') : (j -= 1) {
                bs += 1;
            }
            if (bs % 2 == 0) return i;
            i += 1;
        } else {
            i += 1;
        }
    }
    return null;
}

fn parseIfShell(allocator: std.mem.Allocator, args: []const u8, result: *ParseResult) Error!void {
    // Format: "condition" "command"
    // Find two quoted strings (escape-aware: \" is not a quote terminator)
    const first_q = findUnescapedQuote(args, 0) orelse return error.MissingQuotes;
    const second_q = findUnescapedQuote(args, first_q + 1) orelse return error.MissingQuotes;
    const condition = try unescapeQuoted(allocator, args[first_q + 1 .. second_q]);
    errdefer allocator.free(condition);

    const rest = std.mem.trim(u8, args[second_q + 1 ..], " \t");
    if (rest.len == 0 or rest[0] != '"') return error.MissingQuotes;
    const third_q = findUnescapedQuote(rest, 1) orelse return error.MissingQuotes;
    const command = try unescapeQuoted(allocator, rest[1..third_q]);
    errdefer allocator.free(command);

    try result.directives.append(allocator, Directive{ .if_shell = IfShell{ .condition = condition, .command = command } });
}

// ── Tests ──

test "parse empty config" {
    var result = try parseConfig(testing.allocator, "");
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), result.directives.items.len);
}

test "parse comments" {
    var result = try parseConfig(testing.allocator, "# this is a comment\n  # indented comment");
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), result.directives.items.len);
}

test "parse set flag option" {
    var result = try parseConfig(testing.allocator, "set -g mouse on");
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), result.directives.items.len);
    const d = result.directives.items[0];
    try testing.expect(d == .set);
    try testing.expect(d.set.flags.global);
    try testing.expectEqualStrings("mouse", d.set.option);
    try testing.expect(d.set.value == .flag);
    try testing.expect(d.set.value.flag);
}

test "parse set with tab separator" {
    var result = try parseConfig(testing.allocator, "set -g\thistory-limit\t5000");
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), result.directives.items.len);
    const d = result.directives.items[0];
    try testing.expect(d == .set);
    try testing.expect(d.set.flags.global);
    try testing.expectEqualStrings("history-limit", d.set.option);
    try testing.expect(d.set.value == .number);
    try testing.expectEqual(@as(i64, 5000), d.set.value.number);
}

test "parse set with combined short flags — bug #415" {
    var result = try parseConfig(testing.allocator, "set -gu history-limit");
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), result.directives.items.len);
    const d = result.directives.items[0];
    try testing.expect(d == .set);
    try testing.expect(d.set.flags.global);
    try testing.expect(d.set.flags.unset);
    try testing.expectEqualStrings("history-limit", d.set.option);
}

test "parse set string option" {
    var result = try parseConfig(testing.allocator, "set -g default-shell \"/bin/zsh\"");
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), result.directives.items.len);
    const d = result.directives.items[0];
    try testing.expect(d == .set);
    try testing.expect(d.set.value == .string);
    try testing.expectEqualStrings("/bin/zsh", d.set.value.string);
}

test "parse set number option" {
    var result = try parseConfig(testing.allocator, "set -g status-interval 30");
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), result.directives.items.len);
    const d = result.directives.items[0];
    try testing.expect(d.set.value == .number);
    try testing.expectEqual(@as(i64, 30), d.set.value.number);
}

test "parse set flag off" {
    var result = try parseConfig(testing.allocator, "set -g mouse off");
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), result.directives.items.len);
    const d = result.directives.items[0];
    try testing.expect(d.set.value == .flag);
    try testing.expect(!d.set.value.flag);
}

test "inline comment stripped" {
    var result = try parseConfig(testing.allocator, "set -g mouse on # enable mouse");
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), result.directives.items.len);
    const d = result.directives.items[0];
    try testing.expect(d.set.value == .flag);
    try testing.expect(d.set.value.flag);
}

test "stripInlineComment complex" {
    try testing.expectEqualStrings("set -g option \"val # here\"", stripInlineComment("set -g option \"val # here\" # comment"));
    try testing.expectEqualStrings("set -g option \"val \\\"with\\\" hash # here\"", stripInlineComment("set -g option \"val \\\"with\\\" hash # here\" # comment"));
    try testing.expectEqualStrings("", stripInlineComment("# empty comment"));
}

test "stripInlineComment keeps mid-token # literal — bug #613" {
    // Format brackets and colour values contain # mid-token; only a #
    // at a token boundary starts a comment (tmux lexer parity).
    try testing.expectEqualStrings("set -g status-left [#S]", stripInlineComment("set -g status-left [#S]"));
    try testing.expectEqualStrings("set -g status-style fg=#ff0000", stripInlineComment("set -g status-style fg=#ff0000 # comment"));
    try testing.expectEqualStrings("set -g x a#b", stripInlineComment("set -g x a#b"));
    // Token-boundary # still comments, including after tabs/indentation.
    try testing.expectEqualStrings("set -g x y", stripInlineComment("set -g x y # comment"));
    try testing.expectEqualStrings("set -g x y", stripInlineComment("set -g x y\t# comment"));
    try testing.expectEqualStrings("", stripInlineComment("   # indented comment"));
}

test "multiple directives" {
    var result = try parseConfig(testing.allocator, "set -g mouse on\nset -g status off");
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 2), result.directives.items.len);
}

test "set-environment directive" {
    var result = try parseConfig(testing.allocator, "set-environment -g FOO bar");
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), result.directives.items.len);
    const d = result.directives.items[0];
    try testing.expect(d == .set_environment);
    try testing.expect(d.set_environment.flags.global);
    try testing.expectEqualStrings("FOO", d.set_environment.name);
    try testing.expectEqualStrings("bar", d.set_environment.value.?);
}

test "set-environment without value unsets" {
    var result = try parseConfig(testing.allocator, "set-environment -g FOO");
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), result.directives.items.len);
    const d = result.directives.items[0];
    try testing.expect(d == .set_environment);
    try testing.expect(d.set_environment.value == null);
}

test "set-environment -g followed by tab — bug #118" {
    var result = try parseConfig(testing.allocator, "set-environment -g\tFOO\tbar");
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), result.directives.items.len);
    const d = result.directives.items[0];
    try testing.expect(d == .set_environment);
    try testing.expect(d.set_environment.flags.global);
    try testing.expectEqualStrings("FOO", d.set_environment.name);
    try testing.expectEqualStrings("bar", d.set_environment.value.?);
}

test "source-file directive" {
    var result = try parseConfig(testing.allocator, "source-file ~/.tmux/local.conf");
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), result.directives.items.len);
    const d = result.directives.items[0];
    try testing.expect(d == .source_file);
    try testing.expectEqualStrings("~/.tmux/local.conf", d.source_file);
}

test "parse unknown directive" {
    var result = try parseConfig(testing.allocator, "foobar 42");
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), result.errors.items.len);
}

test "if-shell directive" {
    var result = try parseConfig(testing.allocator, "if-shell \"test -f /tmp/x\" \"set -g mouse on\"");
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), result.directives.items.len);
    const d = result.directives.items[0];
    try testing.expect(d == .if_shell);
    try testing.expectEqualStrings("test -f /tmp/x", d.if_shell.condition);
    try testing.expectEqualStrings("set -g mouse on", d.if_shell.command);
}

test "if-shell with escaped quotes — bug #119" {
    // Input: if-shell "test \"foo\"" "command"
    const input = "if-shell \"test \\\"foo\\\"\" \"command\"";
    var result = try parseConfig(testing.allocator, input);
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), result.directives.items.len);
    const d = result.directives.items[0];
    try testing.expect(d == .if_shell);
    try testing.expectEqualStrings("test \"foo\"", d.if_shell.condition);
    try testing.expectEqualStrings("command", d.if_shell.command);
}

test "bind-key directive" {
    var result = try parseConfig(testing.allocator, "bind-key -n C-b split-window -h");
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 0), result.errors.items.len);
    try testing.expectEqual(@as(usize, 1), result.directives.items.len);
    const d = result.directives.items[0];
    try testing.expect(d == .bind_key);
    try testing.expectEqualStrings("root", d.bind_key.flags.key_table.?);
    try testing.expectEqual(@as(u21, 'b'), d.bind_key.key.char.code);
    try testing.expect(d.bind_key.key.char.mod.ctrl);
    try testing.expectEqualStrings("split-window -h", d.bind_key.command);
}

test "unbind-key directive" {
    var result = try parseConfig(testing.allocator, "unbind-key -n C-b");
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 0), result.errors.items.len);
    try testing.expectEqual(@as(usize, 1), result.directives.items.len);
    const d = result.directives.items[0];
    try testing.expect(d == .unbind_key);
    try testing.expectEqualStrings("root", d.unbind_key.flags.key_table.?);
    try testing.expectEqual(@as(u21, 'b'), d.unbind_key.key.char.code);
    try testing.expect(d.unbind_key.key.char.mod.ctrl);
}

test "parseValue key" {
    const v1 = try parseValue(testing.allocator, "C-b");
    defer if (v1 == .string) testing.allocator.free(v1.string);
    try testing.expect(v1 == .key);
    try testing.expectEqual(@as(u21, 'b'), v1.key.char.code);
    try testing.expect(v1.key.char.mod.ctrl);

    const v2 = try parseValue(testing.allocator, "M-v");
    defer if (v2 == .string) testing.allocator.free(v2.string);
    try testing.expect(v2 == .key);
    try testing.expectEqual(@as(u21, 'v'), v2.key.char.code);
    try testing.expect(v2.key.char.mod.alt);

    const v3 = try parseValue(testing.allocator, "hello");
    defer if (v3 == .string) testing.allocator.free(v3.string);
    try testing.expect(v3 == .string);
    try testing.expectEqualStrings("hello", v3.string);
}

test "parseValue quoted string rejects missing closing quote — bug #117" {
    const allocator = testing.allocator;

    // Valid quoted string produces inner content
    const v1 = try parseValue(allocator, "\"hello\"");
    defer if (v1 == .string) allocator.free(v1.string);
    try testing.expect(v1 == .string);
    try testing.expectEqualStrings("hello", v1.string);

    // Missing closing quote — should NOT strip the quote and last char.
    // Old code would produce "hell" (stripped opening quote, last char dropped).
    const v2 = try parseValue(allocator, "\"hello");
    defer if (v2 == .string) allocator.free(v2.string);
    try testing.expect(v2 == .string);
    try testing.expectEqualStrings("\"hello", v2.string);

    // Empty quoted string (valid)
    const v3 = try parseValue(allocator, "\"\"");
    defer if (v3 == .string) allocator.free(v3.string);
    try testing.expect(v3 == .string);
    try testing.expectEqualStrings("", v3.string);
}

test "parseConfig duplicate flags and error handling does not leak allocations — bug #238" {
    const allocator = testing.allocator;

    // Test duplicate -T flags in bind-key (last one wins). Unknown table
    // names are rejected outright now (bug #608) — also leak-free.
    var res1 = try parseConfig(allocator, "bind-key -T prefix -T root x display-message");
    res1.deinit(allocator);
    // Unknown -T tables are rejected as directive errors (bug #608), not
    // silently bound in the prefix table; the error is recorded, not fatal.
    var res_bad = try parseConfig(allocator, "bind-key -T copy-mode-vi q copy-mode");
    defer res_bad.deinit(allocator);
    try testing.expectEqual(@as(usize, 0), res_bad.directives.items.len);
    try testing.expectEqual(@as(usize, 1), res_bad.errors.items.len);

    var res_bad2 = try parseConfig(allocator, "unbind-key -T bogus x");
    defer res_bad2.deinit(allocator);
    try testing.expectEqual(@as(usize, 1), res_bad2.errors.items.len);

    // Error messages carry the offending directive text (bug #629), so a
    // user with a large config can find the failing line.
    try testing.expect(std.mem.indexOf(u8, res_bad.errors.items[0], "bind-key -T copy-mode-vi q copy-mode") != null);
    try testing.expect(std.mem.indexOf(u8, res_bad2.errors.items[0], "unbind-key -T bogus x") != null);

    // Test parseIfShell error handling via parseConfig
    var res3 = try parseConfig(allocator, "if-shell \"test\" bad_unquoted_cmd");
    res3.deinit(allocator);
}

test "unescapeQuoted handles escaped backslashes correctly — bug #259" {
    const allocator = testing.allocator;

    const s1 = try unescapeQuoted(allocator, "hello \\\"world\\\"");
    defer allocator.free(s1);
    try testing.expectEqualStrings("hello \"world\"", s1);

    const s2 = try unescapeQuoted(allocator, "path\\\\to\\\\file");
    defer allocator.free(s2);
    try testing.expectEqualStrings("path\\to\\file", s2);
}

test "parseConfig handles setw, set-window-option, and single-quoted format strings — bug #440" {
    const allocator = testing.allocator;

    var res1 = try parseConfig(allocator, "setw -g window-status-format '#I:#W'");
    defer res1.deinit(allocator);
    try testing.expectEqual(@as(usize, 1), res1.directives.items.len);
    const d1 = res1.directives.items[0];
    try testing.expect(d1 == .set);
    try testing.expect(d1.set.flags.global);
    try testing.expect(d1.set.flags.window);
    try testing.expectEqualStrings("window-status-format", d1.set.option);
    try testing.expectEqualStrings("#I:#W", d1.set.value.string);

    var res2 = try parseConfig(allocator, "set-window-option -g window-status-current-format \"#I:#W#F\"");
    defer res2.deinit(allocator);
    try testing.expectEqual(@as(usize, 1), res2.directives.items.len);
    const d2 = res2.directives.items[0];
    try testing.expect(d2 == .set);
    try testing.expect(d2.set.flags.global);
    try testing.expect(d2.set.flags.window);
    try testing.expectEqualStrings("window-status-current-format", d2.set.option);
    try testing.expectEqualStrings("#I:#W#F", d2.set.value.string);
}

test "parseConfig handles set -u directive — bug #325 #336" {
    const allocator = testing.allocator;
    var res = try parseConfig(allocator, "set -u status-interval");
    defer res.deinit(allocator);

    try testing.expectEqual(@as(usize, 1), res.directives.items.len);
    const d = res.directives.items[0];
    try testing.expect(d == .set);
    try testing.expect(d.set.flags.unset);
    try testing.expectEqualStrings("status-interval", d.set.option);
}

test "quoting and escaping edge cases in parseValue, findUnescapedQuote, and stripInlineComment — bug #557" {
    const allocator = testing.allocator;

    // 1. Even number of backslashes before closing quote: "hello\\" -> hello\
    const v1 = try parseValue(allocator, "\"hello\\\\\"");
    defer if (v1 == .string) allocator.free(v1.string);
    try testing.expect(v1 == .string);
    try testing.expectEqualStrings("hello\\", v1.string);

    // 2. Escaped trailing quote without real closing quote: "hello\" -> kept as raw token
    const v2 = try parseValue(allocator, "\"hello\\\"");
    defer if (v2 == .string) allocator.free(v2.string);
    try testing.expect(v2 == .string);
    try testing.expectEqualStrings("\"hello\\\"", v2.string);

    // 3. Single quotes do not treat backslash as an escape in stripInlineComment
    try testing.expectEqualStrings(
        "set -g status-left 'foo\\'",
        stripInlineComment("set -g status-left 'foo\\' # trailing comment"),
    );

    // 4. Combined -gq flag in parseConfig
    var res = try parseConfig(allocator, "set -gq unknown-option 123");
    defer res.deinit(allocator);
    try testing.expectEqual(@as(usize, 1), res.directives.items.len);
    try testing.expect(res.directives.items[0].set.flags.global);
    try testing.expect(res.directives.items[0].set.flags.quiet);
}
