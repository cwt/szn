const std = @import("std");
const build_options = @import("build_options");
const c = std.c;
const server_mod = @import("server/server.zig");
const Server = server_mod.Server;
const render = @import("server/render.zig");
const Display = render.Display;
const raw_mod = @import("client/raw.zig");
const cmd_mod = @import("cmd/cmd.zig");
const protocol = @import("server/protocol.zig");
const socket_mod = @import("server/socket.zig");
const connect = @import("client/connect.zig");
const client_mod = @import("client/client.zig");
const socket_path = @import("socket_path.zig");
const log_mod = @import("log.zig");
const io = @import("io.zig");

pub const Error = server_mod.ServerError || client_mod.Error || raw_mod.Error || connect.Error || socket_path.Error || log_mod.Error || error{ OutOfMemory, SocketNotFound, WriteFailed, ReadFailed };

pub const std_options: std.Options = .{
    .logFn = log_mod.logFn,
    .log_level = .debug,
};

extern "c" fn tcflush(fd: c_int, queue_selector: c_int) c_int;
const TCIFLUSH = 1;

const currentMillis = io.currentMillis;

var sigwinchFlag = std.atomic.Value(bool).init(false);
// Set when the controlling terminal hangs up (mosh/ssh transport drop). The
// client must survive it — mosh -a keeps the pty alive and resumes it.
var sighupFlag = std.atomic.Value(bool).init(false);

export fn sigwinch_handler(sig: c.SIG) callconv(.c) void {
    _ = sig;
    sigwinchFlag.store(true, .seq_cst);
}

/// The SIGWINCH action the client actually installs. SA_RESTART so slow
/// syscalls (read/write) resume across resizes instead of EINTR-ing
/// (bug #604 — the #236 fix never landed in production, and its test
/// asserted a local literal rather than this helper).
fn winchSigaction() std.posix.Sigaction {
    return .{
        .handler = .{ .handler = sigwinch_handler },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
}

export fn sighup_handler(sig: c.SIG) callconv(.c) void {
    _ = sig;
    sighupFlag.store(true, .seq_cst);
}

fn writeAll(fd: i32, buf: []const u8) Error!void {
    try io.writeAll(fd, buf);
}

/// Upper bound on queued client→server bytes. Whole packets only: once a
/// packet's prefix has been sent its tail must follow (the server's
/// length-prefixed parser has no resync), so the queue drops NEW packets
/// at the cap rather than ever truncating one (bug #598).
const MAX_SERVER_OUT_BUF = 1 << 20;

/// Non-blocking drain of the queued client→server packets. Mirrors
/// `flushStdout`, except a fatal error leaves the queue intact — the read
/// side notices the hangup and exits the loop (bug #598).
fn drainServerOut(fd: i32, srv_out: *io.ByteQueue) void {
    if (srv_out.isEmpty()) return;
    const unread = srv_out.unreadSlice();
    var off: usize = 0;
    while (off < unread.len) {
        const n = c.write(fd, unread.ptr + off, unread.len - off);
        if (n < 0) {
            const err = std.c.errno(n);
            if (err == .INTR) continue;
            break; // EAGAIN (retry on POLLOUT) or fatal (read side exits)
        }
        if (n == 0) break;
        off += @as(usize, @intCast(n));
    }
    if (off > 0) srv_out.consume(off);
}

/// Queue one whole packet for the server socket and try to drain it now.
/// The socket is O_NONBLOCK, so this never blocks the client (bug #298) —
/// but unlike the old writeServer it never drops a packet tail either:
/// unsent bytes stay queued for the POLLOUT drain, preserving framing
/// (bug #598). At the cap, new packets are dropped whole (framing-safe).
fn queueServerPacket(allocator: std.mem.Allocator, srv_out: *io.ByteQueue, fd: i32, buf: []const u8) void {
    if (buf.len == 0) return;
    if (srv_out.len() + buf.len > MAX_SERVER_OUT_BUF) {
        std.log.warn("client: dropping server packet of {d} bytes at queue cap {d}", .{ buf.len, MAX_SERVER_OUT_BUF });
        return;
    }
    srv_out.appendSlice(allocator, buf) catch {
        std.log.warn("client: out of memory queueing server packet", .{});
        return;
    };
    drainServerOut(fd, srv_out);
}

/// Upper bound on the client's pending stdout bytes. When a downstream pty
/// (e.g. mosh backpressure on a slow link) stops draining, the client queues
/// rendered frames here instead of blocking on write(2). If the queue exceeds
/// this cap the backlog is dropped and a full repaint is requested once the
/// pty drains again (bug #298).
const MAX_CLIENT_OUT_BUF = 16 << 20;

/// Above this pending-stdout level the client stops reading from the server
/// socket. This fills the server's socket, which trips the server's
/// `DisplayClient.behind` flow control and throttles the child to the link's
/// speed — frames get delivered (slowly) instead of piling up and being
/// dropped, which is what a "frozen" screen actually is (bug #298). Kept small
/// (not proportional to MAX_CLIENT_OUT_BUF) so a large single sixel frame is
/// received and drained, while regular frames throttle promptly.
const CLIENT_OUT_HIGH_WATERMARK = 512 * 1024;

const setNonBlocking = io.setNonBlocking;
const setBlocking = io.setBlocking;

/// Queue `data` for stdout. If the pending queue would exceed the cap, the
/// backlog is dropped and `needs_redraw` is set so the client asks the server
/// for a full repaint once the pty drains. A single frame larger than the
/// whole cap is rejected outright. Returns false when nothing was queued.
fn queueStdout(allocator: std.mem.Allocator, out_buf: *io.ByteQueue, data: []const u8, needs_redraw: *bool) bool {
    if (data.len == 0) return true;
    if (data.len > MAX_CLIENT_OUT_BUF) {
        out_buf.clearAndReclaim(allocator);
        needs_redraw.* = true;
        return false;
    }
    if (out_buf.len() + data.len > MAX_CLIENT_OUT_BUF) {
        out_buf.clearAndReclaim(allocator);
        needs_redraw.* = true;
    }
    out_buf.appendSlice(allocator, data) catch {
        out_buf.clearAndReclaim(allocator);
        needs_redraw.* = true;
        return false;
    };
    return true;
}

/// Non-blocking flush of pending stdout bytes. Returns true when the whole
/// buffer was written (or the fd is unwritable for good, in which case the
/// buffer is dropped); false when the pty is applying backpressure and the
/// remainder stays queued for a later POLL.OUT drain.
fn flushStdout(allocator: std.mem.Allocator, fd: i32, out_buf: *io.ByteQueue) bool {
    if (out_buf.isEmpty()) return true;
    const unread = out_buf.unreadSlice();
    var off: usize = 0;
    while (off < unread.len) {
        const n = c.write(fd, unread.ptr + off, unread.len - off);
        if (n < 0) {
            const err = std.c.errno(n);
            if (err == .INTR) continue;
            if (err == .AGAIN) break;
            out_buf.clearAndReclaim(allocator);
            return true;
        }
        if (n == 0) break;
        off += @as(usize, @intCast(n));
    }
    if (off >= unread.len) {
        out_buf.clearAndReclaim(allocator);
        return true;
    }
    if (off > 0) {
        out_buf.consume(off);
    }
    return false;
}

pub fn detectNested(env: *const std.process.Environ.Map) bool {
    return env.get("SZN") != null;
}

pub fn main(init: std.process.Init) !void {
    mainInner(init) catch |err| {
        // Log propagated errors to the file too, so a client/server death is
        // visible in szn.log rather than only on the (possibly dropped) pty.
        std.log.err("szn exiting with error: {any}", .{err});
        switch (err) {
            error.SocketNotFound, error.ConnectionRefused => {
                std.debug.print("No szn server running\n", .{});
            },
            error.GetAttrFailed, error.SetRawFailed => {
                std.debug.print("Failed to set raw mode on terminal\n", .{});
            },
            else => {
                std.debug.print("Error: {any}\n", .{err});
            },
        }
        std.process.exit(1);
    };
}

fn getVersionComptime() []const u8 {
    return build_options.version;
}

fn mainInner(init: std.process.Init) Error!void {
    const allocator = init.gpa;

    // Ignore SIGPIPE: a write to a closed peer (a mosh link that dropped, a
    // detached terminal, a display client that went away) must return EPIPE so
    // the caller can handle it, not kill the process with a signal. Without
    // this the interactive client dies the instant the downstream pty closes
    // mid-redraw, which is exactly the freeze seen when running opencode over
    // mosh (bug #298).
    var ignore_pipe: std.posix.Sigaction = .{
        .handler = .{ .handler = std.c.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    std.posix.sigaction(.PIPE, &ignore_pipe, null);

    // Terminal job-control signals: the client does raw-mode/tcsetattr I/O on
    // the mosh/ssh pty. If it is ever momentarily not the foreground process
    // group of that pty, these ops would otherwise stop the client (SIGTTOU)
    // or block its reads (SIGTTIN). tmux ignores them in the client; so do we.
    var ignore_stop: std.posix.Sigaction = .{
        .handler = .{ .handler = std.c.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    std.posix.sigaction(.TTOU, &ignore_stop, null);
    std.posix.sigaction(.TTIN, &ignore_stop, null);

    // SIGHUP (controlling terminal hangup, i.e. a transport drop) must NOT kill
    // the client: mosh -a keeps the pty and resumes it. Flag it instead so the
    // client can log and keep the session alive.
    var ignore_hup: std.posix.Sigaction = .{
        .handler = .{ .handler = sighup_handler },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    std.posix.sigaction(.HUP, &ignore_hup, null);

    if (detectNested(init.environ_map)) {
        std.debug.print("szn: you are already running szn; nested instances are not supported\n", .{});
        std.process.exit(1);
    }

    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    if (args.len > 1 and std.mem.eql(u8, args[1], "-V")) {
        const version = getVersionComptime();
        std.debug.print("szn {s}\n", .{version});
        std.process.exit(0);
    }

    if (args.len > 1) {
        const is_attach = std.mem.eql(u8, args[1], "attach") or
            std.mem.eql(u8, args[1], "attach-session");
        if (is_attach) {
            if (socket_mod.socketExists()) {
                try runInteractiveClient(allocator);
                std.process.exit(0);
            } else {
                std.debug.print("No szn server running\n", .{});
                std.process.exit(1);
            }
        }

        const is_help = std.mem.eql(u8, args[1], "help") or
            std.mem.eql(u8, args[1], "?");
        if (is_help and !socket_mod.socketExists()) {
            const target = if (args.len > 2) args[2] else null;
            const text = cmd_mod.formatHelp(allocator, target) catch {
                std.debug.print("Failed to format help\n", .{});
                std.process.exit(1);
            };
            defer allocator.free(text);
            std.debug.print("{s}", .{text});
            std.process.exit(0);
        }

        const is_new_cmd = std.mem.eql(u8, args[1], "new-session") or
            std.mem.eql(u8, args[1], "new");

        var is_detached = false;
        for (args[2..]) |arg| {
            if (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--detached")) {
                is_detached = true;
            }
        }

        var client = blk: {
            if (is_new_cmd and !socket_mod.socketExists()) {
                const pid = c.fork();
                if (pid < 0) {
                    std.debug.print("Failed to fork\n", .{});
                    std.process.exit(1);
                }
                if (pid == 0) {
                    log_mod.disable();
                    try runServerDaemon(allocator, false);
                    std.process.exit(0);
                } else {
                    waitForSocket() catch {
                        std.debug.print("Server failed to start\n", .{});
                        std.process.exit(1);
                    };
                }
            }
            break :blk @import("client/client.zig").Client.init(allocator) catch |err| {
                if (err == error.SocketNotFound or err == error.ConnectionRefused) {
                    if (is_new_cmd and err == error.ConnectionRefused) {
                        socket_mod.shutdown();
                        const pid = c.fork();
                        if (pid < 0) {
                            std.debug.print("Failed to fork\n", .{});
                            std.process.exit(1);
                        }
                        if (pid == 0) {
                            log_mod.disable();
                            try runServerDaemon(allocator, false);
                            std.process.exit(0);
                        } else {
                            waitForSocket() catch {
                                std.debug.print("Server failed to start\n", .{});
                                std.process.exit(1);
                            };
                            break :blk @import("client/client.zig").Client.init(allocator) catch |e| {
                                std.debug.print("Could not connect to szn server: {any}\n", .{e});
                                std.process.exit(1);
                            };
                        }
                    }
                    std.debug.print("No szn server running\n", .{});
                } else {
                    std.debug.print("Could not connect to szn server: {any}\n", .{err});
                }
                std.process.exit(1);
            };
        };
        defer client.deinit();

        var cmd_buf: std.ArrayList(u8) = .empty;
        defer cmd_buf.deinit(allocator);

        var first = true;
        for (args[1..]) |arg| {
            // Only strip -d/--detached for new-session/new commands (bug #553).
            if (is_new_cmd and (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--detached"))) continue;
            if (!first) try cmd_buf.append(allocator, ' ');
            first = false;

            // Quote arguments that contain whitespace or special characters so
            // cmd.parse reconstructs the exact argv token (bug #553).
            var needs_quote = arg.len == 0;
            for (arg) |ch| {
                if (ch == ' ' or ch == '\t' or ch == '"' or ch == '\\' or ch == '\'') {
                    needs_quote = true;
                    break;
                }
            }
            if (needs_quote) {
                try cmd_buf.append(allocator, '"');
                for (arg) |ch| {
                    if (ch == '"' or ch == '\\') {
                        try cmd_buf.append(allocator, '\\');
                    }
                    try cmd_buf.append(allocator, ch);
                }
                try cmd_buf.append(allocator, '"');
            } else {
                try cmd_buf.appendSlice(allocator, arg);
            }
        }
        const cmd = cmd_buf.items;

        try client.sendCommand(cmd);
        var reply = try client.recvPacket();
        defer reply.deinit(allocator);
        const msg_type = protocol.MessageType.fromByte(reply.header.msg_type) orelse {
            std.debug.print("Invalid message type from server: {}\n", .{reply.header.msg_type});
            std.process.exit(1);
        };
        switch (msg_type) {
            .ready => {
                if (is_new_cmd and !is_detached) {
                    try runInteractiveClient(allocator);
                    std.process.exit(0);
                }
                std.debug.print("{s}\n", .{reply.data});
                std.process.exit(0);
            },
            .err => {
                std.debug.print("Error: {s}\n", .{reply.data});
                std.process.exit(1);
            },
            .exit => {
                const code = if (reply.data.len > 0) reply.data[0] else 0;
                std.process.exit(code);
            },
            else => {
                std.debug.print("Unexpected response: {any}\n", .{msg_type});
                std.process.exit(1);
            },
        }
    }

    var interactive_err: ?Error = null;
    if (socket_mod.socketExists()) {
        runInteractiveClient(allocator) catch |err| {
            if (err == error.ConnectionRefused) {
                socket_mod.shutdown();
                try spawnDaemonAndAttach(allocator);
            } else {
                interactive_err = err;
            }
        };
    } else {
        try spawnDaemonAndAttach(allocator);
    }
    if (interactive_err) |err| return err;
}

fn spawnDaemonAndAttach(allocator: std.mem.Allocator) Error!void {
    const pid = c.fork();
    if (pid < 0) {
        std.debug.print("Failed to fork\n", .{});
        std.process.exit(1);
    }
    if (pid == 0) {
        log_mod.disable();
        try runServerDaemon(allocator, true);
    } else {
        waitForSocket() catch {
            std.debug.print("Server failed to start\n", .{});
            std.process.exit(1);
        };
        try runInteractiveClient(allocator);
    }
}

fn waitForSocket() Error!void {
    const c_usleep = struct {
        extern "c" fn usleep(usec: c_uint) c_int;
    }.usleep;
    var attempts: u32 = 0;
    while (attempts < 1000) : (attempts += 1) {
        if (socket_mod.socketExists()) return;
        _ = c_usleep(5000);
    }
    return error.SocketNotFound;
}

fn redirectStdioToDevNull() void {
    const dev_null = c.open("/dev/null", c.O{ .ACCMODE = .RDWR }, @as(c_uint, 0));
    if (dev_null >= 0) {
        _ = c.dup2(dev_null, 0);
        _ = c.dup2(dev_null, 1);
        _ = c.dup2(dev_null, 2);
        if (dev_null > 2) _ = c.close(dev_null);
    }
}

/// Wait for the parent `new-session` client to connect and create the initial
/// session when the daemon is forked without a pre-created "default" session
/// (bug #543, bug #566). Exits the server loop immediately if the initial
/// command leaves zero sessions (e.g. invalid args or an immediate
/// `kill-session`), if the client disconnects without creating a session, or
/// if `timeout_ms` elapses with no session created.
fn waitForInitialSession(server: *Server, timeout_ms: i64) Error!void {
    const deadline = io.currentMillis() + timeout_ms;
    var saw_client = false;
    while (server.loop.running and server.sessions.items.len == 0) {
        if (server.client_fds.items.len > 0) saw_client = true;
        if (saw_client and server.client_fds.items.len == 0) {
            server.loop.running = false;
            break;
        }
        const remaining = deadline - io.currentMillis();
        if (remaining <= 0) {
            server.loop.running = false;
            break;
        }
        try server.run(@intCast(@min(remaining, 100)));
    }
}

fn runServerDaemon(allocator: std.mem.Allocator, create_default_session: bool) Error!void {
    // Re-open stdin/stdout/stderr to /dev/null to avoid accidental terminal I/O.
    redirectStdioToDevNull();

    _ = c.setsid();

    const sx: u32 = 80;
    const sy: u32 = 24;

    var server = try Server.init(allocator);
    defer server.deinit();

    server.loadDefaultConfig() catch |err| {
        std.log.warn("Failed to load default config: {any}", .{err});
    };

    var chld_act: std.posix.Sigaction = .{
        .handler = .{ .handler = server_mod.sigchld_handler },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    std.posix.sigaction(.CHLD, &chld_act, null);

    server.display_sx = sx;
    server.display_sy = sy;
    try server.listen();
    errdefer server.shutdownServer();

    if (create_default_session) {
        const session = try server.newSession("default", sx, sy - 1);
        const default_pane = if (session.active_window) |win|
            win.active_pane orelse {
                std.log.err("newSession returned window with no active pane", .{});
                return error.OutOfMemory;
            }
        else {
            std.log.err("newSession returned session with no active window", .{});
            return error.OutOfMemory;
        };

        const shell = try server.resolveShell(allocator, session);
        defer allocator.free(shell);
        std.log.info("spawning shell: {s}", .{shell});

        const raw_nofile = server.global_options.asNumber("nofile-limit") orelse 1024;
        const min_nofile: u64 = if (raw_nofile > 0) @intCast(raw_nofile) else 0;
        try default_pane.spawn(allocator, &[_][]const u8{shell}, null, min_nofile);
        errdefer if (default_pane.pty) |*pty| {
            pty.deinit();
            default_pane.pty = null;
        };
        try server.watchPanePty(default_pane);
        default_pane.initPty();
    } else {
        // Forked for `new-session` / `new`: wait for the parent client to
        // send its command instead of pre-creating a phantom "default"
        // session that races an immediate `kill-session` or collides with
        // bare `szn new-session -d` (bug #543, bug #566).
        try waitForInitialSession(&server, 5000);
    }

    while (server.loop.running) {
        try server.run(100);
        server.renderToDisplayClient();
    }

    server.shutdownServer();
}

const CellSize = struct { h: u32, w: u32 };

fn sendCellSize(allocator: std.mem.Allocator, srv_out: *io.ByteQueue, server_fd: i32, cell: CellSize) void {
    var cell_data: [8]u8 = undefined;
    std.mem.writeInt(u32, cell_data[0..4], cell.h, .little);
    std.mem.writeInt(u32, cell_data[4..8], cell.w, .little);
    const cs_pkt = protocol.Packet.make(.cell_size, &cell_data);
    var cs_buf: [128]u8 = undefined;
    const cs_ser = cs_pkt.serialize(&cs_buf);
    queueServerPacket(allocator, srv_out, server_fd, cs_ser);
}

/// Length of a complete CSI 14 t response starting at data[0], or null if it
/// isn't one or is incomplete. Format: ESC [ 4 ; <h> ; <w> t
fn cellSizeResponseLen(data: []const u8) ?usize {
    if (data.len < 6) return null;
    if (data[0] != 0x1b or data[1] != '[' or data[2] != '4' or data[3] != ';') return null;
    var i: usize = 4;
    while (i < data.len and data[i] >= '0' and data[i] <= '9') : (i += 1) {}
    if (i >= data.len or data[i] != ';') return null;
    i += 1;
    while (i < data.len and data[i] >= '0' and data[i] <= '9') : (i += 1) {}
    if (i >= data.len or data[i] != 't') return null;
    return i + 1;
}

/// True if `data` cannot possibly be the prefix of a CSI 14 t response
/// (`\x1b[4;<h>;<w>t`). A single character (like '/') or non-matching escape
/// sequence must be forwarded immediately so keystrokes are never delayed.
fn isNotCellSizeReply(data: []const u8) bool {
    if (data.len >= 32) return true;
    if (data.len >= 1 and data[0] != 0x1b) return true;
    if (data.len >= 2 and data[1] != '[') return true;
    if (data.len >= 3 and data[2] != '4') return true;
    if (data.len >= 4 and data[3] != ';') return true;
    return false;
}

/// Parse a CSI 14 t response into pixel-per-cell dimensions.
fn parseCellSizeResponse(data: []const u8, sx: u32, sy: u32) ?CellSize {
    const rl = cellSizeResponseLen(data) orelse return null;
    if (sx == 0 or sy == 0) return null;
    var i: usize = 4;
    var px_h: u32 = 0;
    while (i < rl and data[i] >= '0' and data[i] <= '9') : (i += 1) {
        const digit: u32 = data[i] - '0';
        if (px_h > (std.math.maxInt(u32) - digit) / 10) {
            px_h = std.math.maxInt(u32);
        } else {
            px_h = px_h * 10 + digit;
        }
    }
    i += 1; // skip ';'
    var px_w: u32 = 0;
    while (i < rl and data[i] >= '0' and data[i] <= '9') : (i += 1) {
        const digit: u32 = data[i] - '0';
        if (px_w > (std.math.maxInt(u32) - digit) / 10) {
            px_w = std.math.maxInt(u32);
        } else {
            px_w = px_w * 10 + digit;
        }
    }
    return .{ .h = @max(px_h / sy, 1), .w = @max(px_w / sx, 1) };
}

fn sendTermColours(allocator: std.mem.Allocator, srv_out: *io.ByteQueue, server_fd: i32, colours: protocol.TermColours) void {
    var payload: [protocol.TermColours.PAYLOAD_LEN]u8 = undefined;
    colours.encode(&payload);
    const pkt = protocol.Packet.make(.term_colours, &payload);
    var buf: [32]u8 = undefined;
    const ser = pkt.serialize(&buf);
    queueServerPacket(allocator, srv_out, server_fd, ser);
}

/// Parse 1..4 X11 hex digits and scale proportionally to 0..255.
fn parseX11HexChannel(digits: []const u8) ?u8 {
    if (digits.len == 0 or digits.len > 4) return null;
    var val: u32 = 0;
    for (digits) |ch| {
        const nibble: u32 = switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            else => return null,
        };
        val = (val << 4) | nibble;
    }
    const max_val: u32 = (@as(u32, 1) << @intCast(4 * digits.len)) - 1;
    return @intCast((val * 255 + max_val / 2) / max_val);
}

/// Parse an X11 colour string returned by an OSC 10 / OSC 11 terminal reply:
/// `rgb:r/g/b`, `rgba:r/g/b/a`, or `#rgb` / `#rrggbb` / `#rrrgggbbb` / `#rrrrggggbbbb`.
fn parseOscColourValue(raw: []const u8) ?[3]u8 {
    if (raw.len >= 4 and std.ascii.eqlIgnoreCase(raw[0..4], "rgb:")) {
        var it = std.mem.splitScalar(u8, raw[4..], '/');
        const r_str = it.next() orelse return null;
        const g_str = it.next() orelse return null;
        const b_str = it.next() orelse return null;
        if (it.next() != null) return null;
        return .{
            parseX11HexChannel(r_str) orelse return null,
            parseX11HexChannel(g_str) orelse return null,
            parseX11HexChannel(b_str) orelse return null,
        };
    }
    if (raw.len >= 5 and std.ascii.eqlIgnoreCase(raw[0..5], "rgba:")) {
        var it = std.mem.splitScalar(u8, raw[5..], '/');
        const r_str = it.next() orelse return null;
        const g_str = it.next() orelse return null;
        const b_str = it.next() orelse return null;
        const a_str = it.next() orelse return null;
        if (it.next() != null) return null;
        _ = parseX11HexChannel(a_str) orelse return null;
        return .{
            parseX11HexChannel(r_str) orelse return null,
            parseX11HexChannel(g_str) orelse return null,
            parseX11HexChannel(b_str) orelse return null,
        };
    }
    if (raw.len >= 4 and raw[0] == '#') {
        const hex = raw[1..];
        if (hex.len != 3 and hex.len != 6 and hex.len != 9 and hex.len != 12) return null;
        const step = hex.len / 3;
        return .{
            parseX11HexChannel(hex[0..step]) orelse return null,
            parseX11HexChannel(hex[step .. 2 * step]) orelse return null,
            parseX11HexChannel(hex[2 * step .. 3 * step]) orelse return null,
        };
    }
    return null;
}

/// Streaming client-side stdin filter that consumes outer-terminal OSC 10/11
/// replies (`ESC ] 10|11 ; <colour> (BEL|ST)`) after attach while forwarding
/// all user input, CSI sequences, and mouse events untouched (bug #580).
const OscColourFilter = struct {
    const PROBE_TIMEOUT_MS: i64 = 500;
    const ESC_STALL_MS: i64 = 50;

    want_fg: bool = false,
    want_bg: bool = false,
    started_ms: i64 = 0,
    last_byte_ms: i64 = 0,
    buf: [128]u8 = undefined,
    len: usize = 0,
    fg: ?[3]u8 = null,
    bg: ?[3]u8 = null,
    dirty: bool = false,

    fn start(self: *OscColourFilter, now_ms: i64) void {
        self.want_fg = true;
        self.want_bg = true;
        self.started_ms = now_ms;
        self.last_byte_ms = now_ms;
        self.len = 0;
        self.dirty = false;
    }

    fn active(self: *const OscColourFilter) bool {
        return self.want_fg or self.want_bg or self.len > 0;
    }

    fn appendByte(out: []u8, pos: *usize, b: u8) void {
        if (pos.* < out.len) {
            out[pos.*] = b;
            pos.* += 1;
        }
    }

    fn flushBuf(self: *OscColourFilter, out: []u8, pos: *usize) void {
        const copy_len = @min(self.len, out.len - pos.*);
        if (copy_len > 0) {
            @memcpy(out[pos.*..][0..copy_len], self.buf[0..copy_len]);
            pos.* += copy_len;
        }
        self.len = 0;
    }

    fn finishOsc(self: *OscColourFilter, payload: []const u8) void {
        const is_fg = self.buf[3] == '0';
        if (parseOscColourValue(payload)) |rgb| {
            if (is_fg) {
                self.fg = rgb;
            } else {
                self.bg = rgb;
            }
            self.dirty = true;
        }
        if (is_fg) {
            self.want_fg = false;
        } else {
            self.want_bg = false;
        }
        self.len = 0;
    }

    fn filter(self: *OscColourFilter, input: []const u8, out: []u8, now_ms: i64) []const u8 {
        if (!self.active()) {
            const copy_len = @min(input.len, out.len);
            if (copy_len > 0) @memcpy(out[0..copy_len], input[0..copy_len]);
            return out[0..copy_len];
        }

        var pos: usize = 0;
        for (input) |b| {
            if (self.len == 0) {
                if ((self.want_fg or self.want_bg) and b == 0x1b) {
                    self.buf[0] = 0x1b;
                    self.len = 1;
                    self.last_byte_ms = now_ms;
                } else {
                    appendByte(out, &pos, b);
                }
                continue;
            }

            if (self.len < 5) {
                const matched = switch (self.len) {
                    1 => b == ']',
                    2 => b == '1',
                    3 => b == '0' or b == '1',
                    4 => b == ';',
                    else => false,
                };
                if (matched) {
                    self.buf[self.len] = b;
                    self.len += 1;
                    self.last_byte_ms = now_ms;
                } else {
                    self.flushBuf(out, &pos);
                    if ((self.want_fg or self.want_bg) and b == 0x1b) {
                        self.buf[0] = 0x1b;
                        self.len = 1;
                        self.last_byte_ms = now_ms;
                    } else {
                        appendByte(out, &pos, b);
                    }
                }
                continue;
            }

            // Inside OSC 10/11 body: self.buf[0..5] == "\x1b]10;" or "\x1b]11;"
            if (self.len >= 6 and self.buf[self.len - 1] == 0x1b) {
                if (b == '\\') {
                    self.finishOsc(self.buf[5 .. self.len - 1]);
                } else {
                    self.flushBuf(out, &pos);
                    if ((self.want_fg or self.want_bg) and b == 0x1b) {
                        self.buf[0] = 0x1b;
                        self.len = 1;
                        self.last_byte_ms = now_ms;
                    } else {
                        appendByte(out, &pos, b);
                    }
                }
                continue;
            }

            if (b == 0x07 or b == 0x9C) {
                self.finishOsc(self.buf[5..self.len]);
            } else if (b == 0x1b) {
                if (self.len < self.buf.len) {
                    self.buf[self.len] = 0x1b;
                    self.len += 1;
                    self.last_byte_ms = now_ms;
                } else {
                    self.flushBuf(out, &pos);
                    if (self.want_fg or self.want_bg) {
                        self.buf[0] = 0x1b;
                        self.len = 1;
                        self.last_byte_ms = now_ms;
                    } else {
                        appendByte(out, &pos, b);
                    }
                }
            } else if (b >= 0x20 and b <= 0x7E and self.len < self.buf.len) {
                self.buf[self.len] = b;
                self.len += 1;
                self.last_byte_ms = now_ms;
            } else {
                self.flushBuf(out, &pos);
                appendByte(out, &pos, b);
            }
        }
        return out[0..pos];
    }

    fn flushExpired(self: *OscColourFilter, now_ms: i64, out: []u8) []const u8 {
        if (!self.active()) return out[0..0];
        var pos: usize = 0;
        // Probe expiry (bug #601): stop WAITING for replies, but do not
        // flush a reply already in flight — the stall timer (anchored at
        // the last byte, below) or its terminator will resolve it, and
        // flushing mid-sequence loses the colour and leaks raw bytes.
        if ((self.want_fg or self.want_bg) and now_ms - self.started_ms > PROBE_TIMEOUT_MS) {
            self.want_fg = false;
            self.want_bg = false;
            if (self.len >= 5) return out[0..0];
            self.flushBuf(out, &pos);
            return out[0..pos];
        }
        // Stall: measured from the LAST byte received (bug #601), not from
        // sequence start, so slow/dribbling replies over ssh/mosh survive.
        if (self.len > 0 and now_ms - self.last_byte_ms > ESC_STALL_MS) {
            self.flushBuf(out, &pos);
            return out[0..pos];
        }
        return out[0..0];
    }

    fn takePendingUpdate(self: *OscColourFilter) ?protocol.TermColours {
        if (!self.dirty) return null;
        self.dirty = false;
        return .{ .fg = self.fg, .bg = self.bg };
    }
};

/// Concatenate `buffered` (bytes already read while awaiting a cell-size reply)
/// and `incoming` (the rest of the current stdin read) into `scratch`, returning
/// the slice that should be forwarded to the pane as keystrokes. The scratch must
/// be large enough for the worst case (the 32-byte response buffer + a full
/// 4096-byte read); callers must pass a correctly-sized buffer so no bytes are
/// truncated and the returned slice never overruns `scratch` (bug #299).
fn assembleCellSizeForward(buffered: []const u8, incoming: []const u8, scratch: []u8) []const u8 {
    var n: usize = 0;
    for (buffered) |b| {
        if (n >= scratch.len) break;
        scratch[n] = b;
        n += 1;
    }
    for (incoming) |b| {
        if (n >= scratch.len) break;
        scratch[n] = b;
        n += 1;
    }
    return scratch[0..n];
}

fn runInteractiveClient(allocator: std.mem.Allocator) Error!void {
    const stdin_fd = c.STDIN_FILENO;
    const stdout_fd = c.STDOUT_FILENO;
    const server_fd = try connect.connectToServer();
    defer _ = c.close(server_fd);

    var ws: c.winsize = undefined;
    var sx: u32 = 80;
    var sy: u32 = 24;
    if (c.ioctl(stdout_fd, c.T.IOCGWINSZ, &ws) == 0 or
        c.ioctl(stdin_fd, c.T.IOCGWINSZ, &ws) == 0 or
        c.ioctl(std.posix.STDERR_FILENO, c.T.IOCGWINSZ, &ws) == 0)
    {
        sx = @max(ws.col, 2);
        sy = @max(ws.row, 2);
    }

    const identify = protocol.Packet.make(.identify_term, "xterm-256color");
    var id_buf: [128]u8 = undefined;
    const id_ser = identify.serialize(&id_buf);
    try writeAll(server_fd, id_ser);

    var resize_buf: [16]u8 = undefined;
    std.mem.writeInt(u32, resize_buf[0..4], sx, .little);
    std.mem.writeInt(u32, resize_buf[4..8], sy, .little);
    const resize_pkt = protocol.Packet.make(.resize, resize_buf[0..8]);
    var r_buf: [128]u8 = undefined;
    const r_ser = resize_pkt.serialize(&r_buf);
    try writeAll(server_fd, r_ser);

    // bug #298: The server socket is made non-blocking: a wedged server
    // (busy rendering or logging) that stops reading its backlog must not block
    // the client's small writes (keystrokes / redraws) — queueServerPacket()
    // queues packet tails for POLLOUT instead of freezing the client in
    // write(2) or desyncing the stream (bug #598).
    setNonBlocking(server_fd);

    var act = winchSigaction();
    std.posix.sigaction(.WINCH, &act, null);

    var raw = raw_mod.RawTerminal.init(stdin_fd) catch |err| {
        std.log.err("failed to initialize raw terminal: {any}", .{err});
        return err;
    };
    raw.setRaw() catch |err| {
        std.log.err("failed to set raw mode: {any}", .{err});
        return err;
    };
    _ = tcflush(stdin_fd, TCIFLUSH);
    defer raw.deinit();

    var read_buf: io.ByteQueue = .{};
    defer read_buf.deinit(allocator);

    // Pending stdout bytes that couldn't be written while the downstream pty
    // applied backpressure. Drained whenever POLL.OUT fires on stdout.
    var out_buf: io.ByteQueue = .{};
    defer out_buf.deinit(allocator);

    // Pending client→server packets that couldn't be written while the
    // server socket was full. Queued whole; drained on POLLOUT (bug #598).
    var srv_out: io.ByteQueue = .{};
    defer srv_out.deinit(allocator);

    var display = Display{
        .fd = stdout_fd,
        .sx = sx,
        .sy = sy,
    };
    // Enter alternate screen while stdout is still blocking so the sequence
    // is reliably delivered without transient EAGAIN drops (bug #540).
    display.enterAltScreen() catch |err| std.log.warn("enterAltScreen failed: {any}", .{err});
    defer {
        setBlocking(stdout_fd);
        while (out_buf.len() > 0) {
            if (!flushStdout(allocator, stdout_fd, &out_buf)) break;
        }
        display.exitAltScreen() catch |err| std.log.warn("exitAltScreen failed: {any}", .{err});
    }

    // bug #298: a downstream pty that applies backpressure (e.g. mosh on a slow
    // link) must not stall the whole client. stdout is made non-blocking and
    // rendered frames are queued + drained on POLL.OUT instead of blocking in
    // write(2).
    setNonBlocking(stdout_fd);

    // Probe the outer terminal's default foreground/background colours via
    // OSC 10/11 (same query tmux sends on attach, bug #580). Sent after
    // tcflush/enterAltScreen so the reply isn't discarded, and filtered out of
    // stdin so it never leaks to the pane as keystrokes.
    var osc_filter = OscColourFilter{};
    out_buf.appendSlice(allocator, "\x1b]10;?\x1b\\\x1b]11;?\x1b\\") catch |err| std.log.warn("OSC 10/11 query queue failed: {any}", .{err});
    _ = flushStdout(allocator, stdout_fd, &out_buf);
    osc_filter.start(currentMillis());

    // Set when the out_buf cap was hit and a backlog was dropped: the client's
    // terminal is behind the server's diff state. Cleared once a full repaint
    // is requested after the pty drains.
    var needs_redraw = false;
    var running = true;
    // The display's stdin (the mosh/ssh pty) can vanish transiently when the
    // transport drops. For mosh -a the remote process — and thus the session —
    // must survive such drops, so a lost stdin is NOT a detach; we stop reading
    // it and probe for revival instead of exiting (bug #298).
    var stdin_alive = true;
    var stdin_check_counter: usize = 0;
    // Frame-flow diagnostics (bug #298): count what the server sends us so a
    // frozen screen can be attributed to server→client, client→pty, or mosh.
    var recv_frames: u64 = 0;
    var recv_bytes: u64 = 0;
    var pkt_total: u64 = 0;
    var pkt_output: u64 = 0;
    var pkt_cellsize: u64 = 0;
    var pkt_detach: u64 = 0;
    var pkt_other: u64 = 0;
    // Set while a CSI 14 t cell-size query is outstanding. The terminal's reply
    // (ESC [ 4 ; h ; w t) arrives on stdin, possibly after the old 5 ms poll
    // would have given up (mosh latency); it must be consumed here rather than
    // forwarded to the pane as a keystroke, which leaked it to the screen.
    var awaiting_cell_size = false;
    var awaiting_cell_size_since_ms: i64 = 0;
    var cell_resp_buf: [32]u8 = undefined;
    var cell_resp_len: usize = 0;
    var last_diag_ms: i64 = 0;

    // Client logging is opt-in: the server sends the `client_log` message with
    // the `client-log-file` path when a client connects (empty = disabled). The
    // client never loads the server config itself, so it waits for that message
    // before enabling its log.
    var client_log_enabled = false;

    var backpressure = false;
    while (running) {
        if (sighupFlag.load(.seq_cst)) {
            sighupFlag.store(false, .seq_cst);
            // Controlling terminal hung up (transport drop). mosh -a keeps the
            // pty alive and will resume it, so do NOT exit — just log and keep
            // the session running.
            std.log.warn("client SIGHUP, staying attached", .{});
        }

        // If the terminal never replies to OSC 10/11 or a bare ESC stalled
        // inside the probe filter, release buffered bytes promptly (#580).
        if (osc_filter.active()) {
            var osc_flush_buf: [128]u8 = undefined;
            const flushed = osc_filter.flushExpired(currentMillis(), &osc_flush_buf);
            if (flushed.len > 0) {
                const sd_pkt = protocol.Packet.make(.stdin_data, flushed);
                var sd_buf: [256]u8 = undefined;
                const sd_ser = sd_pkt.serialize(&sd_buf);
                queueServerPacket(allocator, &srv_out, server_fd, sd_ser);
            }
        }

        // If the terminal never replies to CSI 14 t, time out the cell-size
        // wait so subsequent typed characters aren't delayed.
        if (awaiting_cell_size and currentMillis() - awaiting_cell_size_since_ms > 200) {
            awaiting_cell_size = false;
            if (cell_resp_len > 0) {
                var fwd_scratch: [64]u8 = undefined;
                const buffered = cell_resp_buf[0..cell_resp_len];
                const forward = assembleCellSizeForward(buffered, "", &fwd_scratch);
                if (forward.len > 0) {
                    const sd_pkt = protocol.Packet.make(.stdin_data, forward);
                    var sd_buf: [128]u8 = undefined;
                    const sd_ser = sd_pkt.serialize(&sd_buf);
                    queueServerPacket(allocator, &srv_out, server_fd, sd_ser);
                }
                cell_resp_len = 0;
            }
        }

        var pollfds: [4]std.posix.pollfd = undefined;
        // Backpressure: while our own stdout queue is congested (the downstream
        // pty, e.g. mosh, can't keep up), do NOT read from the server. That
        // fills the server socket so its flow control throttles the child to
        // our speed; otherwise we'd keep consuming frames and dropping them,
        // which reads as a frozen screen. Resume when the queue drains.
        const congested = out_buf.len() >= CLIENT_OUT_HIGH_WATERMARK;
        if (congested != backpressure) {
            backpressure = congested;
            std.log.warn("client backpressure {s} (out_buf={d})", .{ if (congested) "on" else "off", out_buf.len() });
        }
        // CPU-spike diagnostic (bug #298): every ~2 s report how much is queued
        // for the downstream pty, so a 90% CPU report can be attributed to the
        // client relaying a large frame vs the server spinning.
        const diag_now = currentMillis();
        if (diag_now - last_diag_ms > 2000) {
            last_diag_ms = diag_now;
            std.log.debug("client: out_buf={d} backpressure={any} awaiting_cell_size={any}", .{ out_buf.len(), congested, awaiting_cell_size });
        }
        if (congested) {
            pollfds[0] = .{ .fd = -1, .events = 0, .revents = 0 };
        } else {
            pollfds[0] = .{ .fd = server_fd, .events = @as(i16, @intCast(std.posix.POLL.IN)), .revents = 0 };
        }
        // While stdin is dead we stop polling it (polling a HUP fd busy-loops)
        // and instead probe it again every ~50 iterations for revival.
        if (stdin_alive) {
            pollfds[1] = .{ .fd = stdin_fd, .events = @as(i16, @intCast(std.posix.POLL.IN)), .revents = 0 };
        } else {
            pollfds[1] = .{ .fd = -1, .events = 0, .revents = 0 };
            stdin_check_counter += 1;
            if (stdin_check_counter >= 50) {
                stdin_check_counter = 0;
                pollfds[1] = .{ .fd = stdin_fd, .events = @as(i16, @intCast(std.posix.POLL.IN)), .revents = 0 };
            }
        }
        // Slots for stdout POLLOUT (index 2) and server-socket POLLOUT
        // (index 3) stay disabled (fd -1) unless their queues are non-empty.
        if (out_buf.len() > 0) {
            pollfds[2] = .{ .fd = stdout_fd, .events = @as(i16, @intCast(std.posix.POLL.OUT)), .revents = 0 };
        } else {
            pollfds[2] = .{ .fd = -1, .events = 0, .revents = 0 };
        }
        if (srv_out.len() > 0) {
            pollfds[3] = .{ .fd = server_fd, .events = @as(i16, @intCast(std.posix.POLL.OUT)), .revents = 0 };
        } else {
            pollfds[3] = .{ .fd = -1, .events = 0, .revents = 0 };
        }

        _ = std.posix.poll(&pollfds, 10) catch continue;

        // Drain queued client→server packets whenever the socket accepts
        // more (bug #598). Also retry opportunistically each iteration so a
        // missed edge cannot strand the queue until the next SIGWINCH.
        if (pollfds[3].revents & @as(i16, @intCast(std.posix.POLL.OUT)) != 0 or srv_out.len() > 0) {
            drainServerOut(server_fd, &srv_out);
        }

        if (sigwinchFlag.load(.seq_cst)) {
            sigwinchFlag.store(false, .seq_cst);
            var new_ws: c.winsize = undefined;
            if (c.ioctl(stdout_fd, c.T.IOCGWINSZ, &new_ws) == 0) {
                if (new_ws.col != ws.col or new_ws.row != ws.row) {
                    ws = new_ws;
                    sx = @max(ws.col, 2);
                    sy = @max(ws.row, 2);
                    std.mem.writeInt(u32, resize_buf[0..4], sx, .little);
                    std.mem.writeInt(u32, resize_buf[4..8], sy, .little);
                    const rs_pkt = protocol.Packet.make(.resize, resize_buf[0..8]);
                    var rs_buf: [128]u8 = undefined;
                    const rs_ser = rs_pkt.serialize(&rs_buf);
                    queueServerPacket(allocator, &srv_out, server_fd, rs_ser);
                }
            }
        }

        if (pollfds[1].revents != 0) {
            var stdin_buf: [4096]u8 = undefined;
            const n = c.read(stdin_fd, &stdin_buf, stdin_buf.len);
            if (n > 0) {
                const len: usize = @intCast(n);
                const was_dead = !stdin_alive;
                stdin_alive = true;

                // Consume any outer-terminal OSC 10/11 replies before cell-size
                // handling or pane forwarding (bug #580).
                var osc_scratch: [4096 + 128]u8 = undefined;
                const after_osc: []const u8 = if (osc_filter.active()) blk: {
                    const out = osc_filter.filter(stdin_buf[0..len], &osc_scratch, currentMillis());
                    if (osc_filter.takePendingUpdate()) |colours| {
                        sendTermColours(allocator, &srv_out, server_fd, colours);
                    }
                    break :blk out;
                } else stdin_buf[0..len];

                // Scratch buffer for forwarding bytes that arrived while a
                // cell-size reply was awaited. Sized for the worst case: a full
                // 4096-byte read + 128-byte OSC flush + 32-byte cell-size buffer (bug #299).
                var fwd_scratch: [4096 + 128 + 64]u8 = undefined;
                // While a cell-size query is outstanding, consume the terminal's
                // reply (which can arrive late over mosh) instead of leaking it
                // to the pane as a keystroke.
                var forward: []const u8 = after_osc;
                if (awaiting_cell_size and after_osc.len > 0) {
                    const copy = @min(after_osc.len, cell_resp_buf.len - cell_resp_len);
                    @memcpy(cell_resp_buf[cell_resp_len..][0..copy], after_osc[0..copy]);
                    cell_resp_len += copy;
                    // A complete reply? `rl` is its length; bytes after it (and
                    // the rest of this read) must still be forwarded.
                    const rl = cellSizeResponseLen(cell_resp_buf[0..cell_resp_len]);
                    const is_reply = rl != null;
                    // Definitely NOT a reply (e.g. any single key like '/', an arrow
                    // key, or other non-CSI-14t sequence) — forward everything
                    // immediately so keyboard input isn't swallowed (bug #298).
                    const is_not_reply = isNotCellSizeReply(cell_resp_buf[0..cell_resp_len]);
                    if (is_reply) {
                        if (parseCellSizeResponse(cell_resp_buf[0..rl.?], sx, sy)) |cell| {
                            sendCellSize(allocator, &srv_out, server_fd, cell);
                        }
                        awaiting_cell_size = false;
                        // Forward the bytes that trailed the reply plus the rest
                        // of this read. The scratch must hold the worst case
                        // (32-byte response buffer + full 4096-byte read); a tiny
                        // fixed buffer would truncate input or panic on an OOB
                        // slice in safe builds (bug #299).
                        const trailing = cell_resp_buf[rl.?..cell_resp_len];
                        forward = assembleCellSizeForward(trailing, after_osc[copy..], &fwd_scratch);
                        cell_resp_len = 0;
                    } else if (is_not_reply) {
                        awaiting_cell_size = false;
                        const buffered = cell_resp_buf[0..cell_resp_len];
                        forward = assembleCellSizeForward(buffered, after_osc[copy..], &fwd_scratch);
                        cell_resp_len = 0;
                    } else {
                        // Partial reply — keep buffering; don't forward yet.
                        forward = after_osc[0..0];
                    }
                }

                if (forward.len > 0) {
                    const sd_pkt = protocol.Packet.make(.stdin_data, forward);
                    var sd_buf: [4096 + 128 + 64 + 5]u8 = undefined;
                    const sd_ser = sd_pkt.serialize(&sd_buf);
                    queueServerPacket(allocator, &srv_out, server_fd, sd_ser);
                }
                if (was_dead) {
                    // The display link is back; ask for a full repaint so any
                    // frames dropped while it was down are replaced coherently.
                    const rd_pkt = protocol.Packet.make(.redraw, "");
                    var rd_buf: [128]u8 = undefined;
                    const rd_ser = rd_pkt.serialize(&rd_buf);
                    queueServerPacket(allocator, &srv_out, server_fd, rd_ser);
                }
            } else if (n == -1) {
                const err = std.c.errno(n);
                if (err != .AGAIN and err != .INTR) {
                    // Display stdin gone (mosh/ssh transport drop). Stay
                    // attached — the session keeps running and the link resumes.
                    if (stdin_alive) {
                        std.log.warn("client stdin unavailable, staying attached", .{});
                    }
                    stdin_alive = false;
                    stdin_check_counter = 0;
                }
            } else {
                // EOF on stdin: a transport drop, not a detach. Keep the
                // session alive and wait for the pty to come back.
                if (stdin_alive) {
                    std.log.warn("client stdin EOF, staying attached", .{});
                }
                stdin_alive = false;
                stdin_check_counter = 0;
            }
        }

        if (pollfds[0].revents != 0) {
            try read_buf.ensureUnusedCapacity(allocator, 4096);
            const write_slice = read_buf.unusedCapacitySlice();
            const n = c.read(server_fd, write_slice.ptr, write_slice.len);
            if (n > 0) {
                read_buf.advanceTail(@as(usize, @intCast(n)));
            } else if (n == -1) {
                const err = std.c.errno(n);
                if (err != .AGAIN and err != .INTR) {
                    std.log.err("client server_fd read error {s}, exiting", .{@errorName(error.ReadFailed)});
                    running = false;
                }
            } else {
                std.log.warn("client server_fd EOF (server closed), exiting", .{});
                running = false;
                continue;
            }

            const unread = read_buf.unreadSlice();
            var read_pos: usize = 0;
            while (unread.len - read_pos >= 5) {
                const pkt_len = std.mem.readInt(u32, unread[read_pos..][0..4], .little);
                if (pkt_len < 5) {
                    std.log.err("client malformed packet length {d}, exiting", .{pkt_len});
                    running = false;
                    break;
                }
                // Same cap the server-side parsers enforce; a corrupted or
                // hostile length must not pin the client buffering forever
                // (bug #375).
                if (!protocol.validPacketLength(pkt_len)) {
                    std.log.err("client oversized packet length {d}, exiting", .{pkt_len});
                    running = false;
                    break;
                }
                if (unread.len - read_pos < pkt_len) break;

                const msg_type = protocol.MessageType.fromByte(unread[read_pos + 4]) orelse {
                    std.log.warn("client received unknown message type byte: {}", .{unread[read_pos + 4]});
                    read_pos += pkt_len;
                    continue;
                };
                const data = unread[read_pos + 5 .. read_pos + pkt_len];

                pkt_total += 1;
                switch (msg_type) {
                    .ready => {
                        pkt_other += 1;
                    },
                    .output => {
                        pkt_output += 1;
                        recv_frames += 1;
                        recv_bytes += @as(u64, @intCast(data.len));
                        if (recv_frames % 200 == 0) {
                            std.log.debug("client received {d} frames / {d} bytes from server", .{ recv_frames, recv_bytes });
                        }
                        // Never block on a full downstream pty. Queue the frame
                        // and flush; the poll loop drains on POLL.OUT. If the
                        // cap was hit and a backlog dropped, request a full
                        // repaint once the pty demonstrably drains again.
                        if (queueStdout(allocator, &out_buf, data, &needs_redraw)) {
                            if (flushStdout(allocator, stdout_fd, &out_buf) and needs_redraw) {
                                needs_redraw = false;
                                const rd_pkt = protocol.Packet.make(.redraw, "");
                                var rd_buf: [128]u8 = undefined;
                                const rd_ser = rd_pkt.serialize(&rd_buf);
                                queueServerPacket(allocator, &srv_out, server_fd, rd_ser);
                            }
                        }
                    },
                    .detach => {
                        pkt_detach += 1;
                        std.log.info("client received detach, exiting", .{});
                        running = false;
                    },
                    .request_cell_size => {
                        pkt_cellsize += 1;
                        // Ask the terminal for its pixel size; consume the
                        // (possibly late) reply in the stdin handler so it can't
                        // leak to the pane as a keystroke (bug #298).
                        out_buf.appendSlice(allocator, "\x1b[14t") catch |err| std.log.warn("cell-size request queue failed: {any}", .{err});
                        _ = flushStdout(allocator, stdout_fd, &out_buf);
                        awaiting_cell_size = true;
                        awaiting_cell_size_since_ms = currentMillis();
                        cell_resp_len = 0;
                    },
                    .client_log => {
                        // The server tells us where to log (from its
                        // `client-log-file` option). Empty = stay disabled.
                        if (data.len > 0 and !client_log_enabled) {
                            log_mod.enableClientLog(data);
                            client_log_enabled = true;
                            std.log.info("interactive client connected (server_fd={d})", .{server_fd});
                        }
                    },
                    else => {
                        pkt_other += 1;
                        std.log.warn("client ignored unhandled message type: {any}", .{msg_type});
                    },
                }
                if (pkt_total % 200 == 0) {
                    std.log.debug("client processed {d} pkts (output={d} cell_size={d} detach={d} other={d})", .{ pkt_total, pkt_output, pkt_cellsize, pkt_detach, pkt_other });
                }

                read_pos += pkt_len;
            }

            if (read_pos > 0) {
                read_buf.consumeReclaiming(allocator, read_pos);
            }
        }

        if (pollfds[2].revents & @as(i16, @intCast(std.posix.POLL.OUT)) != 0) {
            if (flushStdout(allocator, stdout_fd, &out_buf) and needs_redraw) {
                needs_redraw = false;
                const rd_pkt = protocol.Packet.make(.redraw, "");
                var rd_buf: [128]u8 = undefined;
                const rd_ser = rd_pkt.serialize(&rd_buf);
                queueServerPacket(allocator, &srv_out, server_fd, rd_ser);
            }
        }
    }
}

const testing = std.testing;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "detectNested returns true when SZN env is set" {
    const prev = std.c.getenv("SZN");
    if (prev) |_| {
        try testing.expect(std.c.getenv("SZN") != null);
    } else {
        _ = setenv("SZN", "1-test", 1);
        defer _ = unsetenv("SZN");
        try testing.expect(std.c.getenv("SZN") != null);
    }
}

test "detectNested returns false when SZN env is not set" {
    const prev = std.c.getenv("SZN");
    if (prev) |_| {
        // Running inside szn — can't test false case, just mark as skipped
        return error.SkipZigTest;
    }
    try testing.expect(std.c.getenv("SZN") == null);
}

test "sigaction configured with SA_RESTART — bug #236/#604" {
    // Assert on the helper production actually installs (the old test
    // constructed its own correct literal and proved nothing).
    const act = winchSigaction();
    try testing.expect((act.flags & std.posix.SA.RESTART) != 0);
}

test "queueServerPacket preserves framing across partial writes — bug #598" {
    var srv_out: io.ByteQueue = .{};
    defer srv_out.deinit(testing.allocator);

    var fds: [2]c_int = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.Unexpected;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    setNonBlocking(fds[1]);
    setNonBlocking(fds[0]);

    // Fill the kernel socket buffer with junk until writes EAGAIN.
    var junk_accepted: usize = 0;
    var junk_chunk: [65536]u8 = undefined;
    @memset(&junk_chunk, 'x');
    while (true) {
        const n = std.c.write(fds[1], &junk_chunk, junk_chunk.len);
        if (n <= 0) break;
        junk_accepted += @intCast(n);
    }

    // Two packets queued against the full socket: nothing may be dropped
    // mid-packet (the old writeServer dropped the tail here).
    var pkt_a: [100]u8 = undefined;
    @memset(&pkt_a, 'A');
    var pkt_b: [100]u8 = undefined;
    @memset(&pkt_b, 'B');
    queueServerPacket(testing.allocator, &srv_out, fds[1], &pkt_a);
    queueServerPacket(testing.allocator, &srv_out, fds[1], &pkt_b);
    try testing.expectEqual(@as(usize, 200), srv_out.len());

    // Drain until the queue is empty AND a read comes back empty — the
    // kernel buffer may hold far more junk than one read (Linux accepts
    // ~233 KiB here; the old loop broke on queue-empty and lost the tail).
    // The byte stream must be exactly junk || A*100 || B*100.
    var collected: std.ArrayList(u8) = .empty;
    defer collected.deinit(testing.allocator);
    var buf: [65536]u8 = undefined;
    var guard: usize = 0;
    while (guard < 100000) : (guard += 1) {
        drainServerOut(fds[1], &srv_out);
        const n = std.c.read(fds[0], &buf, buf.len);
        if (n > 0) {
            try collected.appendSlice(testing.allocator, buf[0..@intCast(n)]);
            continue;
        }
        if (srv_out.len() == 0) break;
    }
    try testing.expectEqual(@as(usize, 0), srv_out.len());
    try testing.expectEqual(junk_accepted + 200, collected.items.len);
    try testing.expectEqualSlices(u8, &pkt_a, collected.items[collected.items.len - 200 ..][0..100]);
    try testing.expectEqualSlices(u8, &pkt_b, collected.items[collected.items.len - 100 ..]);
}

test "queueStdout drops the backlog on overflow and sets needs_redraw — bug #298" {
    var out_buf: io.ByteQueue = .{};
    defer out_buf.deinit(testing.allocator);
    var needs_redraw = false;

    const chunk = try testing.allocator.alloc(u8, 1024);
    defer testing.allocator.free(chunk);
    @memset(chunk, 'A');

    // Fill the queue to exactly the cap without tripping it.
    var total: usize = 0;
    while (total + chunk.len <= MAX_CLIENT_OUT_BUF) : (total += chunk.len) {
        try testing.expect(queueStdout(testing.allocator, &out_buf, chunk, &needs_redraw));
    }
    try testing.expectEqual(@as(usize, MAX_CLIENT_OUT_BUF), out_buf.len());
    try testing.expect(!needs_redraw);

    // One more chunk overflows: the backlog is dropped and redraw is requested.
    try testing.expect(queueStdout(testing.allocator, &out_buf, chunk, &needs_redraw));
    try testing.expectEqual(@as(usize, 1024), out_buf.len());
    try testing.expect(needs_redraw);

    // A single frame larger than the whole cap is dropped outright.
    const huge = try testing.allocator.alloc(u8, MAX_CLIENT_OUT_BUF + 1);
    defer testing.allocator.free(huge);
    @memset(huge, 'B');
    needs_redraw = false;
    try testing.expect(!queueStdout(testing.allocator, &out_buf, huge, &needs_redraw));
    try testing.expectEqual(@as(usize, 0), out_buf.len());
    try testing.expect(needs_redraw);
}

test "flushStdout keeps the remainder on a full pipe and drains later — bug #298" {
    var fds: [2]i32 = undefined;
    if (std.c.pipe(&fds) != 0) return error.Unexpected;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    setNonBlocking(fds[1]);

    var out_buf: io.ByteQueue = .{};
    defer out_buf.deinit(testing.allocator);

    // Larger than the OS pipe buffer so the first flush cannot finish.
    const big = try testing.allocator.alloc(u8, 1 << 19); // 512 KiB
    defer testing.allocator.free(big);
    @memset(big, 'X');
    try out_buf.appendSlice(testing.allocator, big);

    // The pipe fills up and the flush returns false, keeping the remainder.
    try testing.expect(!flushStdout(testing.allocator, fds[1], &out_buf));
    try testing.expect(out_buf.len() > 0);

    // Drain the read end until the whole buffer is written out.
    var drain_buf: [16384]u8 = undefined;
    while (out_buf.len() > 0) {
        _ = std.c.read(fds[0], &drain_buf, drain_buf.len);
        if (flushStdout(testing.allocator, fds[1], &out_buf)) break;
    }
    try testing.expectEqual(@as(usize, 0), out_buf.len());
    try testing.expectEqual(@as(usize, 0), out_buf.capacity());
}

test "ignoring SIGPIPE turns a write to a closed peer into EPIPE, not a crash — bug #298" {
    // The interactive client over mosh must survive a closed downstream pty.
    // Mirror main.zig's disposition so the test process is not killed by the
    // signal, then confirm write() to a closed fd returns EPIPE.
    var act: std.posix.Sigaction = .{
        .handler = .{ .handler = std.c.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    var old: std.posix.Sigaction = undefined;
    std.posix.sigaction(.PIPE, &act, &old);
    defer std.posix.sigaction(.PIPE, &old, null);

    var fds: [2]i32 = undefined;
    if (std.c.pipe(&fds) != 0) return error.Unexpected;
    defer _ = std.c.close(fds[1]);
    _ = std.c.close(fds[0]); // close read end so writes get EPIPE

    const n = std.c.write(fds[1], "x", 1);
    const err = std.c.errno(n);
    try testing.expect(err == .PIPE);
}

test "parseCellSizeResponse parses a CSI 14 t reply and computes cell px — bug #298" {
    const resp = "\x1b[4;1920;3260t";
    const cell = parseCellSizeResponse(resp, 80, 24).?;
    try testing.expectEqual(@as(u32, 80), cell.h); // 1920 / 24
    try testing.expectEqual(@as(u32, 40), cell.w); // 3260 / 80
}

test "cellSizeResponseLen rejects non-responses and incomplete replies — bug #298" {
    // Not a response at all.
    try testing.expect(cellSizeResponseLen("hello world") == null);
    // Incomplete: missing the trailing 't'.
    try testing.expect(cellSizeResponseLen("\x1b[4;1920;3260") == null);
    // Valid.
    try testing.expect(cellSizeResponseLen("\x1b[4;1920;3260t").? == "\x1b[4;1920;3260t".len);
}

test "assembleCellSizeForward forwards all interleaved input — bug #299" {
    // A 32-byte response buffer plus a 4096-byte read is the worst case the
    // stdin handler must forward without truncation or an OOB slice.
    var scratch: [4096 + 64]u8 = undefined;

    // 1) A complete cell-size reply immediately followed by a long keystroke
    //    burst (> 40 bytes) must all be forwarded, not truncated.
    const reply = "\x1b[4;1920;3260t";
    const after = "hello world this is a long paste that exceeds the old 40-byte leftover buffer limit by a lot ";
    const fwd = assembleCellSizeForward(reply, after, &scratch);
    var expect: [1024]u8 = undefined;
    const total = reply.len + after.len;
    @memcpy(expect[0..reply.len], reply);
    @memcpy(expect[reply.len..total], after);
    try testing.expectEqualSlices(u8, expect[0..total], fwd);

    // 2) A non-reply escape sequence (arrow key) buffered in the 32-byte
    //    response buffer plus a large following read must forward everything.
    const esc = "\x1b[OA";
    var big: [4000]u8 = undefined;
    @memset(&big, 'x');
    const fwd2 = assembleCellSizeForward(esc, &big, &scratch);
    var expect2: [4096]u8 = undefined;
    @memcpy(expect2[0..esc.len], esc);
    @memcpy(expect2[esc.len..][0..big.len], &big);
    try testing.expectEqualSlices(u8, expect2[0 .. esc.len + big.len], fwd2);
    try testing.expectEqual(@as(usize, esc.len + big.len), fwd2.len);
}

test "isNotCellSizeReply distinguishes valid prefix from non-matching keys" {
    // Single normal keys like '/' or 'a' must immediately be flagged as non-replies.
    try testing.expect(isNotCellSizeReply("/"));
    try testing.expect(isNotCellSizeReply("a"));
    try testing.expect(isNotCellSizeReply("1"));

    // Lone ESC or valid CSI 14 t prefixes are not yet rejected.
    try testing.expect(!isNotCellSizeReply("\x1b"));
    try testing.expect(!isNotCellSizeReply("\x1b["));
    try testing.expect(!isNotCellSizeReply("\x1b[4"));
    try testing.expect(!isNotCellSizeReply("\x1b[4;"));
    try testing.expect(!isNotCellSizeReply("\x1b[4;100;200t"));

    // Other escape sequences are immediately rejected on mismatch.
    try testing.expect(isNotCellSizeReply("\x1ba")); // Alt+a
    try testing.expect(isNotCellSizeReply("\x1b[A")); // Up arrow
    try testing.expect(isNotCellSizeReply("\x1b[H")); // Home
    try testing.expect(isNotCellSizeReply("\x1b[49m")); // Non-matching CSI
}

test "redirectStdioToDevNull leaves fds 0, 1, 2 open and valid — bug #487" {
    const c_fcntl = struct {
        extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
    }.fcntl;
    const F_GETFL: c_int = 3;

    const pid = c.fork();
    try testing.expect(pid >= 0);
    if (pid == 0) {
        redirectStdioToDevNull();
        const f0 = c_fcntl(0, F_GETFL, @as(c_int, 0));
        const f1 = c_fcntl(1, F_GETFL, @as(c_int, 0));
        const f2 = c_fcntl(2, F_GETFL, @as(c_int, 0));
        if (f0 >= 0 and f1 >= 0 and f2 >= 0) {
            c._exit(0);
        } else {
            c._exit(1);
        }
    }
    var status: c_int = 0;
    _ = c.waitpid(pid, &status, 0);
    try testing.expectEqual(@as(c_int, 0), status);
}

test "RawTerminal.init returns GetAttrFailed on non-tty fd — bug #498" {
    var fds: [2]i32 = undefined;
    if (std.c.pipe(&fds) != 0) return error.Unexpected;
    defer {
        _ = std.c.close(fds[0]);
        _ = std.c.close(fds[1]);
    }
    try testing.expectError(error.GetAttrFailed, raw_mod.RawTerminal.init(fds[0]));
}

fn attachTestSocketClient(allocator: std.mem.Allocator, server: *Server) ![2]i32 {
    const MessageReader = @import("server/message_reader.zig").MessageReader;
    var fds: [2]i32 = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.Unexpected;
    errdefer {
        _ = std.c.close(fds[0]);
        _ = std.c.close(fds[1]);
    }
    try server.client_fds.append(allocator, fds[0]);
    const reader = try allocator.create(MessageReader);
    errdefer allocator.destroy(reader);
    reader.* = .{};
    try server.client_readers.put(server.allocator, fds[0], reader);
    try server.loop.addFd(allocator, fds[0], @as(i16, @intCast(std.posix.POLL.IN)), null);
    return fds;
}

test "waitForInitialSession stops loop when new-session is immediately killed — bug #566" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const fds = try attachTestSocketClient(testing.allocator, &server);
    defer _ = std.c.close(fds[1]);

    var buf1: [64]u8 = undefined;
    const pkt1 = protocol.Packet.make(.command, "new-session b").serialize(&buf1);
    var buf2: [64]u8 = undefined;
    const pkt2 = protocol.Packet.make(.command, "kill-session").serialize(&buf2);
    try io.writeAll(fds[1], pkt1);
    try io.writeAll(fds[1], pkt2);

    try waitForInitialSession(&server, 500);
    try testing.expectEqual(@as(usize, 0), server.sessions.items.len);
    try testing.expect(!server.loop.running);
}

test "waitForInitialSession accepts cold bare new-session (default) — bug #566" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const fds = try attachTestSocketClient(testing.allocator, &server);
    defer _ = std.c.close(fds[1]);

    var buf: [64]u8 = undefined;
    const pkt = protocol.Packet.make(.command, "new-session").serialize(&buf);
    try io.writeAll(fds[1], pkt);

    try waitForInitialSession(&server, 500);
    try testing.expect(server.loop.running);
    try testing.expectEqual(@as(usize, 1), server.sessions.items.len);
    try testing.expectEqualStrings("default", server.sessions.items[0].name);
}

test "waitForInitialSession stops loop on invalid command, empty disconnect, or timeout — bug #566" {
    // 1) Invalid initial command leaves 0 sessions and stops the loop immediately.
    {
        var server = try Server.init(testing.allocator);
        defer server.deinit();
        const fds = try attachTestSocketClient(testing.allocator, &server);
        defer _ = std.c.close(fds[1]);

        var buf: [64]u8 = undefined;
        const pkt = protocol.Packet.make(.command, "new-session a b c").serialize(&buf);
        try io.writeAll(fds[1], pkt);

        try waitForInitialSession(&server, 500);
        try testing.expectEqual(@as(usize, 0), server.sessions.items.len);
        try testing.expect(!server.loop.running);
    }

    // 2) Client disconnects without sending any command.
    {
        var server = try Server.init(testing.allocator);
        defer server.deinit();
        const fds = try attachTestSocketClient(testing.allocator, &server);
        _ = std.c.close(fds[1]);

        try waitForInitialSession(&server, 500);
        try testing.expectEqual(@as(usize, 0), server.sessions.items.len);
        try testing.expect(!server.loop.running);
    }

    // 3) No client connects before timeout expires.
    {
        var server = try Server.init(testing.allocator);
        defer server.deinit();

        try waitForInitialSession(&server, 5);
        try testing.expectEqual(@as(usize, 0), server.sessions.items.len);
        try testing.expect(!server.loop.running);
    }
}

test "parseOscColourValue parses rgb, rgba, and hex formats — bug #580" {
    try testing.expectEqualDeep([3]u8{ 0x1e, 0x1e, 0x2e }, parseOscColourValue("rgb:1e1e/1e1e/2e2e").?);
    try testing.expectEqualDeep([3]u8{ 0x00, 0x00, 0x00 }, parseOscColourValue("rgb:0/0/0").?);
    try testing.expectEqualDeep([3]u8{ 0xff, 0x88, 0x00 }, parseOscColourValue("RGB:f/8/0").?);
    try testing.expectEqualDeep([3]u8{ 0x28, 0x2a, 0x36 }, parseOscColourValue("rgb:28/2a/36").?);
    try testing.expectEqualDeep([3]u8{ 0xff, 0x00, 0x80 }, parseOscColourValue("rgb:fff/000/800").?);
    try testing.expectEqualDeep([3]u8{ 0x28, 0x2a, 0x36 }, parseOscColourValue("rgba:2828/2a2a/3636/ffff").?);
    try testing.expectEqualDeep([3]u8{ 0xfd, 0xf6, 0xe3 }, parseOscColourValue("#fdf6e3").?);
    try testing.expectEqualDeep([3]u8{ 0xff, 0xff, 0xff }, parseOscColourValue("#fff").?);
    try testing.expectEqualDeep([3]u8{ 0x00, 0xff, 0x88 }, parseOscColourValue("#0000ffff8888").?);

    try testing.expect(parseOscColourValue("") == null);
    try testing.expect(parseOscColourValue("rgb:12/34") == null);
    try testing.expect(parseOscColourValue("rgb:12/34/56/78") == null);
    try testing.expect(parseOscColourValue("rgb:zzzz/0000/0000") == null);
    try testing.expect(parseOscColourValue("rgba:12/34/56") == null);
    try testing.expect(parseOscColourValue("#12345") == null);
    try testing.expect(parseOscColourValue("black") == null);
}

test "OscColourFilter consumes split and interleaved OSC 10/11 replies without corrupting input — bug #580" {
    var out: [512]u8 = undefined;

    // 1) Interleaved user keys + ST-terminated OSC 10 + BEL-terminated OSC 11
    {
        var f = OscColourFilter{};
        f.start(1000);
        const fwd = f.filter("a\x1b]10;rgb:e5e5/e5e5/e5e5\x1b\\b\x1b]11;rgb:1e1e/1e1e/2e2e\x07c", &out, 1005);
        try testing.expectEqualStrings("abc", fwd);
        try testing.expect(!f.active());
        const upd = f.takePendingUpdate().?;
        try testing.expectEqualDeep([3]u8{ 0xe5, 0xe5, 0xe5 }, upd.fg.?);
        try testing.expectEqualDeep([3]u8{ 0x1e, 0x1e, 0x2e }, upd.bg.?);
        try testing.expect(f.takePendingUpdate() == null);
    }

    // 2) Reply split across multiple reads
    {
        var f = OscColourFilter{};
        f.start(1000);
        try testing.expectEqualStrings("", f.filter("\x1b]11;rgb:ff", &out, 1001));
        try testing.expectEqualStrings("", f.filter("ff/0000/aa", &out, 1002));
        try testing.expectEqualStrings("Z", f.filter("aa\x1b\\Z", &out, 1003));
        const upd = f.takePendingUpdate().?;
        try testing.expect(upd.fg == null);
        try testing.expectEqualDeep([3]u8{ 0xff, 0x00, 0xaa }, upd.bg.?);
    }

    // 3) CSI arrow keys, CSI 14t cell-size reply, and double-ESC + OSC 11
    {
        var f = OscColourFilter{};
        f.start(1000);
        try testing.expectEqualStrings("\x1b[A\x1b[4;480;640t", f.filter("\x1b[A\x1b[4;480;640t", &out, 1001));
        try testing.expectEqualStrings("\x1b", f.filter("\x1b\x1b]11;rgb:0000/0000/0000\x07", &out, 1002));
        const upd = f.takePendingUpdate().?;
        try testing.expectEqualDeep([3]u8{ 0x00, 0x00, 0x00 }, upd.bg.?);
    }

    // 4) Bare ESC stalls and flushes after ESC_STALL_MS, and probe expires after PROBE_TIMEOUT_MS
    {
        var f = OscColourFilter{};
        f.start(1000);
        try testing.expectEqualStrings("", f.filter("\x1b", &out, 1010));
        try testing.expectEqualStrings("", f.flushExpired(1050, &out));
        try testing.expectEqualStrings("\x1b", f.flushExpired(1065, &out));
        try testing.expect(f.active()); // still awaiting probe until PROBE_TIMEOUT_MS
        try testing.expectEqualStrings("", f.flushExpired(1501, &out));
        try testing.expect(!f.active());
    }

    // 5) Dribbling reply: total duration > ESC_STALL_MS but each gap is
    // shorter — the stall timer tracks the last byte, not sequence start
    // (bug #601). A reply in flight at probe expiry is held, not flushed.
    {
        var f = OscColourFilter{};
        f.start(2000);
        try testing.expectEqualStrings("", f.filter("\x1b]10;rgb:12", &out, 2010));
        try testing.expectEqualStrings("", f.flushExpired(2045, &out));
        try testing.expectEqualStrings("", f.filter("34/56", &out, 2055));
        try testing.expectEqualStrings("", f.flushExpired(2090, &out));
        // Probe expiry at 2500 while mid-body: held, not forwarded.
        try testing.expectEqualStrings("", f.flushExpired(2600, &out));
        try testing.expect(f.active());
        try testing.expectEqualStrings("", f.filter("78/9abc\x07", &out, 2650));
        const upd = f.takePendingUpdate().?;
        try testing.expectEqualDeep([3]u8{ 0x12, 0x56, 0x9a }, upd.fg.?);
    }
}
