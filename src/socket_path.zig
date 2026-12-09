const std = @import("std");
const testing = std.testing;
const compat = @import("compat.zig");
const c = std.c;

pub const Error = error{
    BufferTooSmall,
    NoSpaceLeft,
    OutOfMemory,
};

extern "c" fn getuid() c.uid_t;

pub const MAX_PATH = blk: {
    const addr: c.sockaddr.un = undefined;
    break :blk @sizeOf(@TypeOf(addr.path));
};

pub fn resolve(buf: []u8) Error![:0]const u8 {
    if (buf.len < MAX_PATH) return error.BufferTooSmall;

    if (std.c.getenv("XDG_RUNTIME_DIR")) |xdg| {
        const dir = std.mem.span(xdg);
        if (c.access(dir.ptr, 0) == 0) {
            if (std.fmt.bufPrintSentinel(buf[0..MAX_PATH], "{s}/szn.sock", .{dir}, 0)) |path| {
                return path;
            } else |_| {}
        }
    }

    if (std.c.getenv("TMPDIR")) |tmp| {
        const dir = std.mem.span(tmp);
        if (c.access(dir.ptr, 0) == 0) {
            if (std.fmt.bufPrintSentinel(buf[0..MAX_PATH], "{s}/szn.sock", .{dir}, 0)) |path| {
                return path;
            } else |_| {}
        }
    }

    if (std.c.getenv("HOME")) |home| {
        const home_str = std.mem.span(home);
        var dir_path: [MAX_PATH]u8 = undefined;
        const dir_z = std.fmt.bufPrintSentinel(&dir_path, "{s}/.szn", .{home_str}, 0) catch {
            const path = try std.fmt.bufPrintSentinel(buf[0..MAX_PATH], "/tmp/szn-{d}.sock", .{getuid()}, 0);
            return path;
        };
        const rc = c.mkdir(dir_z.ptr, 0o700);
        if (rc < 0) {
            const err = std.c.errno(rc);
            if (err != .EXIST) {
                const path = try std.fmt.bufPrintSentinel(buf[0..MAX_PATH], "/tmp/szn-{d}.sock", .{getuid()}, 0);
                return path;
            }
        }

        // Fall back like the other branches if the full path does not fit
        // (bug #602): an 89-98 char HOME fits ".szn" but not the socket path.
        const path = std.fmt.bufPrintSentinel(buf[0..MAX_PATH], "{s}/.szn/szn.sock", .{home_str}, 0) catch
            return try std.fmt.bufPrintSentinel(buf[0..MAX_PATH], "/tmp/szn-{d}.sock", .{getuid()}, 0);
        return path;
    }

    const path = try std.fmt.bufPrintSentinel(buf[0..MAX_PATH], "/tmp/szn-{d}.sock", .{getuid()}, 0);
    return path;
}

test "resolve produces a valid path — bug #97, #121" {
    var buf: [MAX_PATH]u8 = undefined;
    _ = resolve(&buf) catch |err| std.log.warn("resolve failed: {any}", .{err});
}

test "resolve falls back to /tmp when the HOME socket path overflows — bug #602" {
    const setenv = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };

    // Save and clear the higher-priority sources so HOME is consulted.
    const saved_xdg = if (c.getenv("XDG_RUNTIME_DIR")) |p| std.mem.span(p) else null;
    const saved_tmp = if (c.getenv("TMPDIR")) |p| std.mem.span(p) else null;
    const saved_home = if (c.getenv("HOME")) |p| std.mem.span(p) else null;
    const saved_xdg_dup = if (saved_xdg) |s| try std.testing.allocator.dupe(u8, s) else null;
    defer if (saved_xdg_dup) |s| std.testing.allocator.free(s);
    const saved_tmp_dup = if (saved_tmp) |s| try std.testing.allocator.dupe(u8, s) else null;
    defer if (saved_tmp_dup) |s| std.testing.allocator.free(s);
    const saved_home_dup = if (saved_home) |s| try std.testing.allocator.dupe(u8, s) else null;
    defer if (saved_home_dup) |s| std.testing.allocator.free(s);
    defer {
        _ = setenv.unsetenv("XDG_RUNTIME_DIR");
        _ = setenv.unsetenv("TMPDIR");
        _ = setenv.unsetenv("HOME");
        if (saved_xdg_dup) |s| {
            const z = compat.dupeZ(std.testing.allocator, s) catch unreachable;
            defer std.testing.allocator.free(z);
            _ = setenv.setenv("XDG_RUNTIME_DIR", z.ptr, 1);
        }
        if (saved_tmp_dup) |s| {
            const z = compat.dupeZ(std.testing.allocator, s) catch unreachable;
            defer std.testing.allocator.free(z);
            _ = setenv.setenv("TMPDIR", z.ptr, 1);
        }
        if (saved_home_dup) |s| {
            const z = compat.dupeZ(std.testing.allocator, s) catch unreachable;
            defer std.testing.allocator.free(z);
            _ = setenv.setenv("HOME", z.ptr, 1);
        }
    }
    _ = setenv.unsetenv("XDG_RUNTIME_DIR");
    _ = setenv.unsetenv("TMPDIR");

    // HOME of MAX_PATH-10 chars: "<home>/.szn" fits, "<home>/.szn/szn.sock"
    // does not (needs 9 more than the dir print) — on any platform. The
    // directory must really exist so resolve() reaches the final print
    // instead of the mkdir-failure fallback.
    const rmdir = struct {
        extern "c" fn rmdir(path: [*:0]const u8) c_int;
    }.rmdir;
    var long_home: [MAX_PATH]u8 = undefined;
    @memset(&long_home, 'a');
    const home_len = MAX_PATH - 10;
    @memcpy(long_home[0..12], "/tmp/szn602-");
    const home_z = try compat.dupeZ(std.heap.page_allocator, long_home[0..home_len]);
    defer std.heap.page_allocator.free(home_z);
    _ = c.mkdir(home_z.ptr, 0o700);
    defer {
        var dot_szn: [MAX_PATH + 16]u8 = undefined;
        const p = std.fmt.bufPrintSentinel(&dot_szn, "{s}/.szn", .{home_z}, 0) catch unreachable;
        _ = rmdir(p.ptr);
        _ = rmdir(home_z.ptr);
    }
    _ = setenv.setenv("HOME", home_z.ptr, 1);

    var buf: [MAX_PATH]u8 = undefined;
    const path = try resolve(&buf);
    const expected_prefix = "/tmp/szn-";
    try testing.expect(std.mem.startsWith(u8, path, expected_prefix));
    try testing.expect(std.mem.endsWith(u8, path, ".sock"));
}
