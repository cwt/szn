//! Cross-version compatibility shims for Zig 0.16.0 / 0.17.0.
//!
//! Every helper here has an implementation that compiles on BOTH toolchains,
//! so no `@hasField` gating is needed at the call sites.
const std = @import("std");
const builtin = @import("builtin");

/// Zig 0.17 removed `Allocator.dupeZ`. Allocate a NUL-terminated copy.
/// `Allocator.allocSentinel` exists in both 0.16 and 0.17.
pub fn dupeZ(allocator: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error![:0]u8 {
    const out = try allocator.allocSentinel(u8, s.len, 0);
    @memcpy(out, s);
    return out;
}

/// Zig 0.17 removed `std.ascii.indexOfIgnoreCase`.
/// `std.ascii.eqlIgnoreCase` exists in both versions.
pub fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    const last = haystack.len - needle.len;
    var i: usize = 0;
    while (i <= last) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// Debug is tag 0 of the optimize enum in every Zig release, but the tag is
/// spelled `.Debug` in 0.16 (`std.builtin.OptimizeMode`) and `.debug` in 0.17
/// (`std.lang.Optimize`). Comparing the ordinal is version-agnostic.
pub const is_debug_build = @intFromEnum(@import("builtin").mode) == 0;

/// Canonical optimize-mode label normalized across Zig 0.16 (`.ReleaseFast`)
/// and Zig 0.17 (`.fast`) by enum ordinal.
pub const optimize_mode_name: []const u8 = switch (@intFromEnum(@import("builtin").mode)) {
    0 => "Debug",
    1 => "ReleaseSafe",
    2 => "ReleaseFast",
    3 => "ReleaseSmall",
};

/// Monotonic timestamp in nanoseconds using POSIX `clock_gettime(.MONOTONIC)`.
/// Identical signature and behavior across Zig 0.16.0 and Zig 0.17.x.
pub fn monotonicNs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

/// Error sets mirroring std.posix's termios errors so call sites can swap
/// std.posix.tcgetattr/tcsetattr for these without touching catch clauses.
pub const TcGetError = error{ NotATerminal, Unexpected };
pub const TcSetError = error{ NotATerminal, Unexpected, ProcessOrphaned };

/// tcgetattr that is safe to call when linking libc (signatures and error
/// sets match std.posix.tcgetattr).
///
/// With link_libc, std.posix.tcgetattr resolves to the REAL glibc function
/// (posix.system = std.c), but Zig's linux.termios is 44 bytes (NCCS=19)
/// while glibc's struct termios is 60 (NCCS=32): glibc writes 16 bytes past
/// the buffer and smashes the caller's stack. On riscv64 Release builds the
/// overflow corrupted live slots in Pty.spawn's child, dying in setenv
/// (SIGSEGV, ReleaseFast) or tripping unreachable (SIGILL, ReleaseSafe);
/// x86-64/aarch64 and Debug builds only survived by stack-layout luck.
/// On Linux this issues the raw TCGETS ioctl instead (the kernel moves only
/// its 36-byte struct termios, which always fits); elsewhere it delegates to
/// std.posix, whose bindings match their libc there.
pub fn tcgetattr(fd: std.posix.fd_t) TcGetError!std.posix.termios {
    if (builtin.os.tag == .linux) {
        var lt: std.os.linux.termios = std.mem.zeroes(std.os.linux.termios);
        while (true) {
            switch (std.os.linux.errno(std.os.linux.tcgetattr(fd, &lt))) {
                .SUCCESS => return lt,
                .INTR => continue,
                .NOTTY => return error.NotATerminal,
                else => return error.Unexpected,
            }
        }
    } else {
        return std.posix.tcgetattr(fd);
    }
}

/// tcsetattr that is safe to call when linking libc (see tcgetattr for why).
/// The raw TCSETS ioctl only reads the kernel's 36-byte struct termios, so
/// glibc's 60-byte layout never comes into play; speeds included.
pub fn tcsetattr(fd: std.posix.fd_t, action: std.posix.TCSA, term: std.posix.termios) TcSetError!void {
    switch (action) {
        .NOW, .DRAIN, .FLUSH => {},
        else => return error.Unexpected,
    }
    if (builtin.os.tag == .linux) {
        const lt: std.os.linux.termios = term;
        while (true) {
            switch (std.os.linux.errno(std.os.linux.tcsetattr(fd, action, &lt))) {
                .SUCCESS => return,
                .INTR => continue,
                .NOTTY => return error.NotATerminal,
                .IO => return error.ProcessOrphaned,
                else => return error.Unexpected,
            }
        }
    } else {
        return std.posix.tcsetattr(fd, action, term);
    }
}

const testing = std.testing;

const test_pty_c = struct {
    extern "c" fn openpty(amaster: *c_int, aslave: *c_int, name: ?[*:0]u8, termp: ?*anyopaque, winp: ?*anyopaque) c_int;
};

test "tcgetattr and tcsetattr round-trip on PTY with initialized speed fields" {
    var master: c_int = -1;
    var slave: c_int = -1;
    try testing.expectEqual(@as(c_int, 0), test_pty_c.openpty(&master, &slave, null, null, null));
    defer _ = std.c.close(master);
    defer _ = std.c.close(slave);

    const orig = try tcgetattr(slave);
    const orig2 = try tcgetattr(slave);
    try testing.expect(std.meta.eql(orig, orig2));

    if (builtin.os.tag == .linux and @hasField(std.os.linux.termios, "ispeed")) {
        if (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .riscv64) {
            try testing.expectEqual(std.os.linux.speed_t.B0, orig.ispeed);
            try testing.expectEqual(std.os.linux.speed_t.B0, orig.ospeed);
        }
    }

    var modified = orig;
    modified.lflag.ECHO = !orig.lflag.ECHO;
    modified.lflag.ICANON = !orig.lflag.ICANON;
    try tcsetattr(slave, .NOW, modified);

    const after_set = try tcgetattr(slave);
    try testing.expectEqual(modified.lflag.ECHO, after_set.lflag.ECHO);
    try testing.expectEqual(modified.lflag.ICANON, after_set.lflag.ICANON);

    try tcsetattr(slave, .FLUSH, orig);
    const restored = try tcgetattr(slave);
    try testing.expect(std.meta.eql(orig, restored));
}

test "tcgetattr and tcsetattr return NotATerminal on non-TTY fd" {
    var fds: [2]std.posix.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    try testing.expectError(error.NotATerminal, tcgetattr(fds[0]));
    const zero_term = std.mem.zeroes(std.posix.termios);
    try testing.expectError(error.NotATerminal, tcsetattr(fds[0], .NOW, zero_term));
}

test "tcsetattr rejects out-of-range non-exhaustive TCSA action" {
    var master: c_int = -1;
    var slave: c_int = -1;
    try testing.expectEqual(@as(c_int, 0), test_pty_c.openpty(&master, &slave, null, null, null));
    defer _ = std.c.close(master);
    defer _ = std.c.close(slave);

    const orig = try tcgetattr(slave);
    const bogus = std.enums.fromInt(std.posix.TCSA, 99).?;
    try testing.expectError(error.Unexpected, tcsetattr(slave, bogus, orig));
}
