const std = @import("std");
const testing = std.testing;

const c = std.c;
const socket_path = @import("../socket_path.zig");
const pty_mod = @import("pty.zig");

pub const Error = error{
    OutOfMemory,
    NoSpaceLeft,
    BufferTooSmall,
    WouldBlock,
    AddressInUse,
    ConnectionReset,
    Interrupted,
    InvalidArgument,
    SystemResources,
    NotConnected,
    BrokenPipe,
    ConnectionTimedOut,
    Unexpected,
};

fn mapErr(rc: c_int) Error!i32 {
    if (rc >= 0) return rc;
    return switch (std.c.errno(rc)) {
        .AGAIN => error.WouldBlock,
        .ADDRINUSE => error.AddressInUse,
        .CONNRESET => error.ConnectionReset,
        .INTR => error.Interrupted,
        .INVAL => error.InvalidArgument,
        .NOBUFS => error.SystemResources,
        .NOMEM => error.SystemResources,
        .NOTCONN => error.NotConnected,
        .PIPE => error.BrokenPipe,
        .TIMEDOUT => error.ConnectionTimedOut,
        else => error.Unexpected,
    };
}

pub const ProbeResult = enum {
    live,
    stale,
};

/// Try to connect to a (possibly live) unix socket at `path`. Success means
/// another szn server is serving it; ECONNREFUSED/ENOENT means the path is free or the
/// socket is stale (bug #378). Any other error (e.g. EMFILE on socket()) is propagated
/// rather than treated as a stale socket (bug #488).
pub fn connectProbeUnix(path: [*:0]const u8) Error!ProbeResult {
    const fd = mapErr(c.socket(c.AF.UNIX, c.SOCK.STREAM, 0)) catch |err| return err;
    defer _ = c.close(fd);
    var addr = std.mem.zeroes(c.sockaddr.un);
    addr.family = c.AF.UNIX;
    const plen = std.mem.len(path);
    if (plen >= addr.path.len) return .stale;
    if (@hasField(c.sockaddr.un, "len")) {
        addr.len = @intCast(@offsetOf(c.sockaddr.un, "path") + plen);
    }
    @memcpy(addr.path[0..plen], path[0..plen]);
    const rc = c.connect(fd, @ptrCast(&addr), @as(c.socklen_t, @intCast(@offsetOf(c.sockaddr.un, "path") + plen + 1)));
    if (rc == 0) return .live;
    const err = std.c.errno(rc);
    if (err == .CONNREFUSED or err == .NOENT) {
        return .stale;
    }
    _ = try mapErr(rc);
    return .stale;
}

pub fn createListener() Error!i32 {
    var path_buf: [socket_path.MAX_PATH]u8 = undefined;
    const path = try socket_path.resolve(&path_buf);
    return createListenerAt(path);
}

/// Bind a listener at an explicit path (bug #581): tests must not collide
/// with a live daemon on the default socket path.
pub fn createListenerAt(path: [:0]const u8) Error!i32 {

    // Probe before unlinking: an existing live endpoint means another server
    // already owns this socket path. Blindly unlinking stole the endpoint and
    // orphaned the first server's clients (bug #378).
    const probe = try connectProbeUnix(path);
    if (probe == .live) {
        std.log.err("socket {s} is served by an existing szn; refusing to steal it", .{path});
        return error.AddressInUse;
    }
    _ = c.unlink(path.ptr);

    const fd = try mapErr(c.socket(c.AF.UNIX, c.SOCK.STREAM, 0));
    errdefer _ = c.close(fd);

    var addr = std.mem.zeroes(c.sockaddr.un);
    addr.family = c.AF.UNIX;
    if (@hasField(c.sockaddr.un, "len")) {
        addr.len = @intCast(@offsetOf(c.sockaddr.un, "path") + path.len);
    }
    @memcpy(addr.path[0..path.len], path);

    _ = try mapErr(c.bind(fd, @ptrCast(&addr), @as(c.socklen_t, @intCast(@offsetOf(c.sockaddr.un, "path") + path.len + 1))));
    // Owner-only access regardless of umask: the /tmp fallback in particular
    // would otherwise be world-connectable under umask 000 (bug #378).
    _ = c.chmod(path.ptr, 0o700);
    _ = try mapErr(c.listen(fd, 128));

    // Child processes must not inherit the listener socket
    pty_mod.setCloexec(fd);
    return fd;
}

pub fn acceptClient(listener_fd: i32) Error!i32 {
    var addr: c.sockaddr = undefined;
    var addr_len: c.socklen_t = @sizeOf(c.sockaddr);
    const fd = try mapErr(c.accept(listener_fd, &addr, &addr_len));
    pty_mod.setCloexec(fd);
    return fd;
}

pub fn closeSocket(fd: i32) void {
    _ = c.close(fd);
}

pub fn shutdown() void {
    var path_buf: [socket_path.MAX_PATH]u8 = undefined;
    const path = socket_path.resolve(&path_buf) catch return;
    _ = c.unlink(path.ptr);
}

pub fn socketExists() bool {
    var path_buf: [socket_path.MAX_PATH]u8 = undefined;
    const path = socket_path.resolve(&path_buf) catch return false;
    return c.access(path.ptr, @as(c_int, 0)) == 0;
}

test "listener creates and closes" {
    // Unique per-process path (bug #581): the default path may be served
    // by a live daemon, and shutdown() would unlink ITS socket.
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/szn-test-{d}.sock", .{std.c.getpid()}, 0);
    _ = std.c.unlink(path.ptr);
    const fd = try createListenerAt(path);
    defer closeSocket(fd);
    defer _ = std.c.unlink(path.ptr);
    try testing.expect(fd >= 0);
}

test "connectProbeUnix returns stale for nonexistent path — bug #488" {
    const probe = try connectProbeUnix("/tmp/szn-nonexistent-test-488.sock");
    try testing.expectEqual(ProbeResult.stale, probe);
}
