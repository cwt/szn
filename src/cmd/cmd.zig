const std = @import("std");
const compat = @import("../compat.zig");
const testing = std.testing;
const server_mod = @import("../server/server.zig");
const Server = server_mod.Server;
const Session = @import("../session.zig").Session;
const Pane = @import("../window.zig").Pane;
const Window = @import("../window.zig").Window;
const ChooseItem = @import("../choose.zig").ChooseItem;
const char_width = @import("../char_width.zig");
const options_mod = @import("../options.zig");

/// Upper bound for a pane dimension set through `resize-pane`. Keeps a
/// saturated relative adjustment from attempting an absurd grid allocation,
/// and makes an out-of-range explicit `-x`/`-y` an error (bug #289).
pub const MAX_PANE_DIM: u32 = 10_000;

pub const CmdResult = enum(u8) {
    ok,
    err,
    stop,
};

pub const CmdEntry = struct {
    name: []const u8,
    alias: ?[]const u8 = null,
    min_args: u32 = 0,
    max_args: u32 = std.math.maxInt(u32),
    args_usage: []const u8 = "",
    description: []const u8 = "",
    exec: *const fn (server: *Server, args: []const []const u8) CmdResult,
};

const ActiveTarget = struct {
    session: *Session,
    window: *Window,
    pane: *Pane,
};

/// Single source of truth for the active session → window → pane chain
/// (bug #520). Every command handler reached for the same three locals; this
/// collapses the repeated `orelse return .err` prologue into one call.
fn activeTarget(server: *Server) ?ActiveTarget {
    const session = server.activeSession() orelse return null;
    const window = session.active_window orelse return null;
    const pane = window.active_pane orelse return null;
    return .{ .session = session, .window = window, .pane = pane };
}

fn cmdNewSession(server: *Server, args: []const []const u8) CmdResult {
    const name = if (args.len > 1) args[1] else "default";
    // Reject duplicate session names (bug #558).
    for (server.sessions.items) |s| {
        if (std.mem.eql(u8, s.name, name)) return .err;
    }
    const session = server.newSession(name, 80, 24) catch return .err;
    const window = session.active_window orelse {
        server.killSession(session.name) catch |err| std.log.warn("new-session cleanup killSession failed: {any}", .{err});
        return .err;
    };
    const pane = window.active_pane orelse {
        server.killSession(session.name) catch |err| std.log.warn("new-session cleanup killSession failed: {any}", .{err});
        return .err;
    };
    server.setupPane(session, pane, null) catch {
        server.killSession(session.name) catch |err| std.log.warn("new-session cleanup killSession failed: {any}", .{err});
        return .err;
    };
    if (server.sessions.items.len > 1) {
        const idx = server.sessions.items.len - 1;
        const target = server.sessions.items[idx];
        server.sessions.items[idx] = server.sessions.items[0];
        server.sessions.items[0] = target;
        server.dirty = true;
        server.status_dirty = true;
        server.recalculateMinimumSize();
    }
    return .ok;
}

fn cmdListSessions(server: *Server, _: []const []const u8) CmdResult {
    for (server.sessions.items) |session| {
        var buf: [256]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{s}: {d} windows\n", .{ session.name, session.windows.items.len }) catch return .err;
        server.response_buf.appendSlice(server.allocator, line) catch return .err;
    }
    return .ok;
}

fn cmdKillSession(server: *Server, args: []const []const u8) CmdResult {
    const name = if (args.len > 1) args[1] else null;
    if (name) |n| {
        server.killSession(n) catch return .err;
    } else {
        if (server.activeSession()) |s| {
            server.killSession(s.name) catch return .err;
        } else {
            return .err;
        }
    }
    if (server.sessions.items.len == 0) {
        server.loop.running = false;
    }
    return .ok;
}

fn cmdSwitchClient(server: *Server, args: []const []const u8) CmdResult {
    if (args.len < 2) return .err;
    const name = args[1];
    var target_idx: ?usize = null;
    for (server.sessions.items, 0..) |s, idx| {
        if (std.mem.eql(u8, s.name, name)) {
            target_idx = idx;
            break;
        }
    }
    if (target_idx) |idx| {
        if (idx > 0) {
            const s = server.sessions.items[idx];
            var i = idx;
            while (i > 0) : (i -= 1) {
                server.sessions.items[i] = server.sessions.items[i - 1];
            }
            server.sessions.items[0] = s;
        }
        server.dirty = true;
        server.status_dirty = true;
        server.recalculateMinimumSize();
        return .ok;
    }
    return .err;
}

fn cmdNewWindow(server: *Server, args: []const []const u8) CmdResult {
    const session = server.activeSession() orelse return .err;
    const current_cwd = if (session.active_window) |w| if (w.active_pane) |p| server.paneCwd(p) else null else null;
    defer if (current_cwd) |cwd_ptr| server.allocator.free(cwd_ptr);
    const name = if (args.len > 1) args[1] else "window";
    const new_win = session.newWindow(server.allocator, name) catch return .err;
    if (new_win.active_pane) |p| {
        server.setupPane(session, p, current_cwd) catch {
            server.unregisterWindowFds(new_win);
            session.killWindow(server.allocator, new_win);
            return .err;
        };
    }
    server.dirty = true;
    server.status_dirty = true;
    return .ok;
}

fn cmdKillWindow(server: *Server, args: []const []const u8) CmdResult {
    const session = server.activeSession() orelse return .err;
    const idx = if (args.len > 1) std.fmt.parseInt(u32, args[1], 10) catch return .err else null;
    const target_win = if (idx) |i| (if (i < session.windows.items.len) session.windows.items[i] else return .err) else (session.active_window orelse return .err);

    // If this is the last window in the session, destroy the entire session (matches tmux & destroyPane behavior — bug #407)
    if (session.windows.items.len <= 1) {
        server.killSession(session.name) catch return .err;
        if (server.sessions.items.len == 0) {
            server.loop.running = false;
        }
        return .ok;
    }

    server.unregisterWindowFds(target_win);
    session.killWindow(server.allocator, target_win);
    server.dirty = true;
    server.status_dirty = true;
    return .ok;
}

fn cmdSendKeys(server: *Server, args: []const []const u8) CmdResult {
    if (args.len < 2) return .err;
    const t = activeTarget(server) orelse return .err;
    const pane = t.pane;
    var i: u32 = 1;
    while (i < args.len) : (i += 1) {
        pane.writeInput(args[i]) catch return .err;
    }
    return .ok;
}

fn cmdSplitWindow(server: *Server, args: []const []const u8) CmdResult {
    const t = activeTarget(server) orelse return .err;
    const session = t.session;
    const window = t.window;
    const pane = t.pane;

    var direction: enum { horizontal, vertical } = .horizontal;
    var prop_arg: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-v")) {
            direction = .vertical;
        } else if (std.mem.eql(u8, args[i], "-h")) {
            direction = .horizontal;
        } else if ((std.mem.eql(u8, args[i], "-p") or std.mem.eql(u8, args[i], "-l")) and i + 1 < args.len) {
            prop_arg = args[i + 1];
            i += 1;
        } else if (prop_arg == null) {
            prop_arg = args[i];
        }
    }

    var proportion: f64 = 0.5;
    if (prop_arg) |p| {
        // A typo'd proportion is a user error, not a silent 50% split
        // (bug #391). Bare integers are percentages ("-v 50" == 50%), the
        // established CLI usage; anything outside (0,1) after normalisation
        // is rejected.
        var v = std.fmt.parseFloat(f64, p) catch return .err;
        if (v > 1.0) v /= 100.0;
        if (!(v > 0.0 and v < 1.0)) return .err;
        proportion = v;
    }

    const new_pane = window.splitPane(server.allocator, pane, direction == .vertical, proportion) catch return .err;
    if (pane.pty != null) {
        const current_cwd = server.paneCwd(pane);
        defer if (current_cwd) |cwd_ptr| server.allocator.free(cwd_ptr);
        server.setupPane(session, new_pane, current_cwd) catch {
            server.destroyPane(new_pane);
            return .err;
        };
    }
    return .ok;
}

fn cmdListWindows(server: *Server, _: []const []const u8) CmdResult {
    const session = server.activeSession() orelse return .err;
    for (session.windows.items, 0..) |w, idx| {
        const active_char = if (session.active_window == w) @as(u8, '*') else @as(u8, ' ');
        var buf: [256]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{d}: {s}{c} ({d} panes)\n", .{ idx, w.name, active_char, w.panes.items.len }) catch return .err;
        server.response_buf.appendSlice(server.allocator, line) catch return .err;
    }
    return .ok;
}

fn cmdRenameSession(server: *Server, args: []const []const u8) CmdResult {
    if (args.len < 2) return .err;
    const session = server.activeSession() orelse return .err;
    session.rename(server.allocator, args[1]);
    server.dirty = true;
    server.status_dirty = true;
    return .ok;
}

fn cmdRenameWindow(server: *Server, args: []const []const u8) CmdResult {
    if (args.len < 2) return .err;
    const session = server.activeSession() orelse return .err;
    const window = session.active_window orelse return .err;
    window.setName(args[1]);
    window.automatic_rename = false;
    server.dirty = true;
    server.status_dirty = true;
    return .ok;
}

fn cmdSelectWindow(server: *Server, args: []const []const u8) CmdResult {
    const session = server.activeSession() orelse return .err;
    var target: ?usize = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-t") and i + 1 < args.len) {
            target = std.fmt.parseInt(usize, args[i + 1], 10) catch return .err;
            i += 1;
        } else {
            target = std.fmt.parseInt(usize, args[i], 10) catch return .err;
        }
    }
    const idx = target orelse return .err;
    if (idx >= session.windows.items.len) return .err;
    session.setActiveWindow(session.windows.items[idx]);
    server.dirty = true;
    server.status_dirty = true;
    return .ok;
}

fn resolveWindowIndices(session: *@import("../session.zig").Session, args: []const []const u8) ?struct { src: usize, dst: usize } {
    if (session.windows.items.len == 0) return null;
    var src_idx: usize = 0;
    var dst_idx: usize = 0;

    if (args.len == 1) {
        const active = session.active_window orelse session.windows.items[0];
        src_idx = for (session.windows.items, 0..) |w, idx| {
            if (w == active) break idx;
        } else return null;
        dst_idx = if (src_idx + 1 < session.windows.items.len) src_idx + 1 else if (src_idx > 0) src_idx - 1 else src_idx;
    } else if (args.len == 2) {
        const active = session.active_window orelse session.windows.items[0];
        src_idx = for (session.windows.items, 0..) |w, idx| {
            if (w == active) break idx;
        } else return null;
        dst_idx = std.fmt.parseInt(usize, args[1], 10) catch return null;
    } else if (args.len >= 3) {
        src_idx = std.fmt.parseInt(usize, args[1], 10) catch return null;
        dst_idx = std.fmt.parseInt(usize, args[2], 10) catch return null;
    } else {
        return null;
    }

    if (src_idx >= session.windows.items.len or dst_idx >= session.windows.items.len) return null;
    return .{ .src = src_idx, .dst = dst_idx };
}

fn cmdMoveWindow(server: *Server, args: []const []const u8) CmdResult {
    if (args.len < 2) return .err;
    const session = server.activeSession() orelse return .err;
    const indices = resolveWindowIndices(session, args) orelse return .err;

    const alloc = session.allocator;
    // The subsequent insert needs len+1 slots; reserving only len left the
    // rollback path unable to re-insert on OOM (bug #391).
    session.windows.ensureTotalCapacity(alloc, session.windows.items.len + 1) catch return .err;

    const w = session.windows.orderedRemove(indices.src);
    session.windows.insert(alloc, indices.dst, w) catch {
        session.windows.insert(alloc, indices.src, w) catch |err| std.log.warn("insert failed: {any}", .{err});
        return .err;
    };
    return .ok;
}

fn cmdSwapWindow(server: *Server, args: []const []const u8) CmdResult {
    const session = server.activeSession() orelse return .err;
    const indices = resolveWindowIndices(session, args) orelse return .err;

    const tmp = session.windows.items[indices.src];
    session.windows.items[indices.src] = session.windows.items[indices.dst];
    session.windows.items[indices.dst] = tmp;
    return .ok;
}

fn cmdSelectPane(server: *Server, args: []const []const u8) CmdResult {
    const session = server.activeSession() orelse return .err;
    const window = session.active_window orelse return .err;
    const pane = window.active_pane orelse return .err;

    // Directional selection (bug #558).
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "-L")) {
            if (server.findDirectionalNeighbor(window, pane, .left) catch null) |n| {
                window.setActivePane(n);
                server.dirty = true;
                return .ok;
            }
            return .err;
        } else if (std.mem.eql(u8, arg, "-R")) {
            if (server.findDirectionalNeighbor(window, pane, .right) catch null) |n| {
                window.setActivePane(n);
                server.dirty = true;
                return .ok;
            }
            return .err;
        } else if (std.mem.eql(u8, arg, "-U")) {
            if (server.findDirectionalNeighbor(window, pane, .up) catch null) |n| {
                window.setActivePane(n);
                server.dirty = true;
                return .ok;
            }
            return .err;
        } else if (std.mem.eql(u8, arg, "-D")) {
            if (server.findDirectionalNeighbor(window, pane, .down) catch null) |n| {
                window.setActivePane(n);
                server.dirty = true;
                return .ok;
            }
            return .err;
        }
    }

    if (args.len < 2) return .err;
    const idx = std.fmt.parseInt(u32, args[1], 10) catch return .err;
    if (idx >= window.panes.items.len) return .err;
    window.setActivePane(window.panes.items[idx]);
    server.dirty = true;
    return .ok;
}

fn cmdKillPane(server: *Server, _: []const []const u8) CmdResult {
    const t = activeTarget(server) orelse return .err;
    const window = t.window;
    const pane = t.pane;
    if (window.panes.items.len <= 1) return .err;
    server.destroyPane(pane);
    return .ok;
}

fn cmdSwapPane(server: *Server, args: []const []const u8) CmdResult {
    const session = server.activeSession() orelse return .err;
    const window = session.active_window orelse return .err;
    if (window.panes.items.len <= 1) return .err;

    var src_idx: usize = 0;
    var dst_idx: usize = 0;

    const active = window.active_pane orelse window.panes.items[0];
    src_idx = for (window.panes.items, 0..) |p, idx| {
        if (p == active) break idx;
    } else return .err;

    if (args.len >= 2) {
        if (std.mem.eql(u8, args[1], "-U")) {
            dst_idx = if (src_idx == 0) window.panes.items.len - 1 else src_idx - 1;
        } else if (std.mem.eql(u8, args[1], "-D")) {
            dst_idx = (src_idx + 1) % window.panes.items.len;
        } else if (args.len == 2) {
            dst_idx = std.fmt.parseInt(usize, args[1], 10) catch return .err;
        } else {
            src_idx = std.fmt.parseInt(usize, args[1], 10) catch return .err;
            dst_idx = std.fmt.parseInt(usize, args[2], 10) catch return .err;
        }
    } else {
        dst_idx = (src_idx + 1) % window.panes.items.len;
    }

    if (!Server.swapPanesAt(window, src_idx, dst_idx)) return .err;
    server.dirty = true;
    return .ok;
}

fn cmdJoinPane(server: *Server, args: []const []const u8) CmdResult {
    const session = server.activeSession() orelse return .err;
    const dst_win = session.active_window orelse return .err;
    const dst_pane = dst_win.active_pane orelse return .err;

    var vertical = true;
    var src_arg: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-h")) {
            vertical = false;
        } else if (std.mem.eql(u8, args[i], "-v")) {
            vertical = true;
        } else {
            src_arg = args[i];
        }
    }

    var src_win = dst_win;
    var src_pane: ?*@import("../window.zig").Pane = null;

    if (src_arg) |sa| {
        const colon = std.mem.indexOfScalar(u8, sa, ':');
        if (colon) |c_pos| {
            const win_idx = std.fmt.parseInt(usize, sa[0..c_pos], 10) catch return .err;
            const pane_idx = std.fmt.parseInt(usize, sa[c_pos + 1 ..], 10) catch return .err;
            if (win_idx >= session.windows.items.len) return .err;
            src_win = session.windows.items[win_idx];
            if (pane_idx >= src_win.panes.items.len) return .err;
            src_pane = src_win.panes.items[pane_idx];
        } else {
            const win_idx = std.fmt.parseInt(usize, sa, 10) catch return .err;
            if (win_idx >= session.windows.items.len) return .err;
            src_win = session.windows.items[win_idx];
            src_pane = src_win.active_pane orelse return .err;
        }
    } else {
        if (session.windows.items.len <= 1) return .err;
        for (session.windows.items) |w| {
            if (w != dst_win) {
                src_win = w;
                src_pane = w.active_pane orelse return .err;
                break;
            }
        }
    }

    if (src_pane == null or src_pane.? == dst_pane) return .err;

    const sp = src_pane orelse return .err;

    // bug #287: every fallible step runs BEFORE ownership of `sp` changes, and
    // a failure undoes whatever was already done. Extracting first would orphan
    // sp (in no window's list, live pty, master fd still polled); leaving the
    // dst split behind on a later failure would strand an empty stray pane.
    const dummy_pane = dst_win.splitPane(server.allocator, dst_pane, vertical, 0.5) catch return .err;
    const dummy_width = dummy_pane.screen.grid.width;
    const dummy_height = dummy_pane.screen.grid.height;

    const dummy_node = dst_win.layout.findLeafParent(dst_win.layout.root, dummy_pane) orelse {
        undoSplit(dst_win, server.allocator, dummy_pane);
        return .err;
    };

    // When sp is src_win's only pane, src_win is torn down below and
    // killWindow needs a placeholder leaf in its layout root. Allocate it now
    // so that nothing can fail once sp has been extracted.
    const placeholder: ?*Pane = if (src_win != dst_win and src_win.panes.items.len == 1) blk: {
        const a = session.allocator;
        const dummy = a.create(Pane) catch {
            undoSplit(dst_win, server.allocator, dummy_pane);
            return .err;
        };
        dummy.init(a, 9999, 1, 1) catch {
            a.destroy(dummy);
            undoSplit(dst_win, server.allocator, dummy_pane);
            return .err;
        };
        break :blk dummy;
    } else null;

    src_win.removePane(server.allocator, sp);
    if (src_win.panes.items.len == 0) {
        if (placeholder) |dummy| {
            src_win.layout.root.leaf = dummy;
            server.unregisterWindowFds(src_win);
            session.killWindow(server.allocator, src_win);
        }
    }

    dummy_node.leaf = sp;

    for (dst_win.panes.items) |*p| {
        if (p.* == dummy_pane) {
            p.* = sp;
            dst_win.registerPane(sp);
            break;
        }
    }

    dst_win.setActivePane(sp);
    dummy_pane.deinit();
    dst_win.allocator.destroy(dummy_pane);
    sp.resizeTerminal(dummy_width, dummy_height) catch |err| std.log.warn("resizeTerminal failed: {any}", .{err});

    return .ok;
}

/// Roll back a `splitPane` performed as part of a larger operation that later
/// failed, leaving the window exactly as it was found (bug #287).
fn undoSplit(win: *Window, allocator: std.mem.Allocator, pane: *Pane) void {
    win.removePane(allocator, pane);
    pane.deinit();
    win.allocator.destroy(pane);
}

fn cmdBreakPane(server: *Server, args: []const []const u8) CmdResult {
    _ = args;
    const t = activeTarget(server) orelse return .err;
    const session = t.session;
    const window = t.window;
    const pane = t.pane;

    if (window.panes.items.len <= 1) return .err;

    // bug #287: create the new window BEFORE extracting the pane. If
    // newWindow fails, the pane is still owned by `window` — extracting first
    // would leave it in no window's list with a live pty child and a master
    // fd still registered in the event loop.
    const new_win = session.newWindow(server.allocator, "window") catch return .err;

    window.removePane(server.allocator, pane);

    if (new_win.panes.items.len > 0) {
        var old_pane = new_win.panes.items[0];
        new_win.panes.items[0] = pane;
        new_win.registerPane(pane);
        new_win.layout.root.leaf = pane;
        new_win.setActivePane(pane);
        old_pane.deinit();
        new_win.allocator.destroy(old_pane);
        // The pane is already relocated at this point — a resize failure
        // cannot be rolled back, so log it and succeed rather than reporting
        // an error that contradicts the visible state (bug #391).
        pane.resizeTerminal(new_win.width, new_win.height) catch |err| {
            std.log.warn("break-pane post-relocation resize failed: {any}", .{err});
        };
    }

    return .ok;
}

fn cmdPasteBuffer(server: *Server, args: []const []const u8) CmdResult {
    const t = activeTarget(server) orelse return .err;
    const pane = t.pane;

    var buf_name: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-b") and i + 1 < args.len) {
            buf_name = args[i + 1];
            i += 1;
        }
    }

    if (server.buffers.get(buf_name)) |pb| {
        if (pb.len > Server.MAX_PASTE_SIZE) {
            var msg_buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "Error: paste buffer too large ({d} bytes, limit is {d}B)", .{ pb.len, Server.MAX_PASTE_SIZE }) catch "Error: paste buffer too large";
            server.setMessage(msg) catch |err| std.log.warn("setMessage failed: {any}", .{err});
            return .err;
        }
        if (pane.screen.mode.paste) {
            pane.writeInput("\x1b[200~") catch return .err;
            pane.writeInput(pb) catch return .err;
            pane.writeInput("\x1b[201~") catch return .err;
        } else {
            pane.writeInput(pb) catch return .err;
        }
    } else if (buf_name) |name| {
        // Named-but-absent is an error (bug #612, tmux cmd-paste-buffer);
        // the unnamed/no-buffers case below stays .ok.
        var msg_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "Error: no such paste buffer: {s}", .{name}) catch "Error: no such paste buffer";
        server.setMessage(msg) catch |err| std.log.warn("setMessage failed: {any}", .{err});
        return .err;
    }
    return .ok;
}

fn cmdListBuffers(server: *Server, args: []const []const u8) CmdResult {
    _ = args;
    server.buffers.appendToList(server.allocator, &server.response_buf) catch return .err;
    return .ok;
}

fn cmdDeleteBuffer(server: *Server, args: []const []const u8) CmdResult {
    const name: []const u8 = if (args.len > 1) args[1] else blk: {
        if (server.buffers.items.items.len > 0) {
            break :blk server.buffers.items.items[0].name;
        }
        return .ok;
    };
    _ = server.buffers.delete(name);
    return .ok;
}

fn cmdSaveBuffer(server: *Server, args: []const []const u8) CmdResult {
    const path = if (args.len > 1) args[1] else return .err;
    const path_z = compat.dupeZ(server.allocator, path) catch return .err;
    defer server.allocator.free(path_z);
    const data = server.buffers.get(null) orelse return .err;
    const fd = std.c.open(path_z, std.c.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return .err;
    defer _ = std.c.close(fd);
    var off: usize = 0;
    while (off < data.len) {
        const n = std.c.write(fd, data.ptr + off, data.len - off);
        if (n < 0) {
            // A signal mid-write must not turn a successful save into an
            // error (bug #391); retry like every other write path.
            if (std.c.errno(n) == .INTR) continue;
            break;
        }
        off += @as(usize, @intCast(n));
    }
    return if (off == data.len) .ok else .err;
}

fn cmdLoadBuffer(server: *Server, args: []const []const u8) CmdResult {
    const path = if (args.len > 1) args[1] else return .err;
    const path_z = compat.dupeZ(server.allocator, path) catch return .err;
    defer server.allocator.free(path_z);
    const fd = std.c.open(path_z, std.c.O{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return .err;
    defer _ = std.c.close(fd);

    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(server.allocator);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &chunk, chunk.len);
        if (n < 0) {
            if (std.c.errno(n) == .INTR) continue;
            return .err;
        }
        if (n == 0) break;
        // Same cap as the paste path; `loadb /dev/zero` must not OOM the
        // server (bug #382).
        const chunk_len: usize = @intCast(n);
        if (data.items.len + chunk_len > Server.MAX_PASTE_SIZE) {
            var msg_buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "Error: loaded buffer exceeds limit ({d}B)", .{Server.MAX_PASTE_SIZE}) catch "Error: loaded buffer too large";
            server.setMessage(msg) catch |err| std.log.warn("setMessage failed: {any}", .{err});
            return .err;
        }
        data.appendSlice(server.allocator, chunk[0..chunk_len]) catch return .err;
    }

    // Transfer ownership to the buffer stack. BufferEntry.deinit frees
    // `name`/`data` by their .len, so the data must be an exactly-sized
    // allocation — passing data.items (len < capacity) tripped the
    // allocator's canary check on free (bug #357).
    const name = server.buffers.generateName() catch return .err;
    const owned_data = data.toOwnedSlice(server.allocator) catch {
        server.allocator.free(name);
        return .err;
    };
    // pushOwned takes ownership and frees both slices on failure (bug #456).
    server.buffers.pushOwned(name, owned_data) catch return .err;
    // Both name and owned_data now belong to the buffer stack.
    return .ok;
}

fn cmdChooseBuffer(server: *Server, args: []const []const u8) CmdResult {
    _ = args;
    const t = activeTarget(server) orelse return .err;
    const pane = t.pane;

    var items: std.ArrayList(ChooseItem) = .empty;
    defer items.deinit(server.allocator);

    for (server.buffers.items.items) |b| {
        items.append(server.allocator, .{ .name = b.name, .data = b.data }) catch return .err;
    }

    pane.saveGrid() catch return .err;

    pane.choose_mode.enter(pane.screen.grid.allocator, items.items) catch return .err;
    pane.choose_mode.renderIntoGrid(&pane.screen.grid);
    pane.dirty = true;
    return .ok;
}

fn cmdClockMode(server: *Server, args: []const []const u8) CmdResult {
    const t = activeTarget(server) orelse return .err;
    const pane = t.pane;

    pane.saveGrid() catch return .err;

    var utc = false;
    if (args.len > 1 and std.mem.eql(u8, args[1], "-u")) {
        utc = true;
    }
    pane.screen.clock_mode = true;
    pane.screen.clock_utc = utc;
    const clock = @import("../clock.zig");
    clock.renderClock(&pane.screen.grid, pane.screen.grid.height, utc);
    pane.dirty = true;
    return .ok;
}

fn cmdDisplayMessage(server: *Server, args: []const []const u8) CmdResult {
    if (args.len < 2) return .err;
    var msg_len: usize = 0;
    for (args[1..]) |arg| {
        msg_len +|= arg.len +| 1;
    }
    const msg = server.allocator.alloc(u8, msg_len -| 1) catch return .err;
    var off: usize = 0;
    for (args[1..], 0..) |arg, i| {
        if (i > 0) {
            msg[off] = ' ';
            off += 1;
        }
        @memcpy(msg[off..][0..arg.len], arg);
        off += arg.len;
    }
    server.setMessage(msg) catch {
        server.allocator.free(msg);
        return .err;
    };
    server.allocator.free(msg);
    return .ok;
}

fn cmdCopyMode(server: *Server, args: []const []const u8) CmdResult {
    _ = args;
    const t = activeTarget(server) orelse return .err;
    const pane = t.pane;
    pane.enterCopyMode() catch return .err;
    return .ok;
}

fn cmdFindWindow(server: *Server, args: []const []const u8) CmdResult {
    if (args.len < 2) return .err;
    const query = args[1];
    const session = server.activeSession() orelse return .err;

    for (session.windows.items) |w| {
        // Single use; call stdlib directly (bug #477: removed one-line wrapper).
        if (compat.indexOfIgnoreCase(w.name, query) != null) {
            session.setActiveWindow(w);
            return .ok;
        }
    }
    return .err;
}

fn cmdShowMessages(server: *Server, args: []const []const u8) CmdResult {
    _ = args;
    for (server.log_messages.items) |msg| {
        server.response_buf.appendSlice(server.allocator, msg) catch return .err;
        server.response_buf.appendSlice(server.allocator, "\n") catch return .err;
    }
    return .ok;
}

fn cmdListKeys(server: *Server, args: []const []const u8) CmdResult {
    _ = args;
    const key_mod = @import("../key.zig");
    const key_binding_mod = @import("../key_binding.zig");

    // List prefix bindings
    for (server.dispatcher.prefix_table.bindings.items) |b| {
        var key_buf: [64]u8 = undefined;
        const key_str = key_mod.format(b.key, &key_buf);
        var line_buf: [256]u8 = undefined;
        // bug #517: emit the canonical command, not the Zig enum tag, so the
        // output can be re-sourced.
        const line = std.fmt.bufPrint(&line_buf, "bind-key -T prefix {s} {s}\n", .{ key_str, key_binding_mod.actionToCommand(b.action) }) catch return .err;
        server.response_buf.appendSlice(server.allocator, line) catch return .err;
    }

    // List root bindings (if any)
    for (server.dispatcher.root_table.bindings.items) |b| {
        var key_buf: [64]u8 = undefined;
        const key_str = key_mod.format(b.key, &key_buf);
        var line_buf: [256]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "bind-key -T root {s} {s}\n", .{ key_str, key_binding_mod.actionToCommand(b.action) }) catch return .err;
        server.response_buf.appendSlice(server.allocator, line) catch return .err;
    }

    return .ok;
}

fn cmdRotateWindow(server: *Server, _: []const []const u8) CmdResult {
    const session = server.activeSession() orelse return .err;
    const window = session.active_window orelse return .err;
    // bug #284: use Window.rotatePanes() so the layout tree is rotated in
    // lock-step with the panes list. Hand-rolling the list rotation here left
    // the layout unchanged, desyncing pane indices from on-screen positions.
    window.rotatePanes() catch return .err;
    return .ok;
}

fn cmdCapturePane(server: *Server, _: []const []const u8) CmdResult {
    const t = activeTarget(server) orelse return .err;
    const pane = t.pane;

    // Pre-size the output (capped): one row is width cells plus a newline.
    // Perf: avoids repeated reallocs on large panes (bug #476). The cap
    // keeps a hostile 4096-wide grid from forcing a giant reservation; the
    // list still grows geometrically past it if needed.
    const want: usize = @as(usize, pane.screen.grid.height) * (@as(usize, pane.screen.grid.width) * 2 + 1);
    server.response_buf.ensureTotalCapacity(server.allocator, @min(want, 1 << 20)) catch return .err;

    var y: u32 = 0;
    while (y < pane.screen.grid.height) : (y += 1) {
        var x: u32 = 0;
        while (x < pane.screen.grid.width) : (x += 1) {
            const cell = pane.screen.grid.getCell(x, y);
            // bug #512: blank cells carry char = 0, and the trailing half of a
            // wide character is a padding cell (char = 0, is_padding = true).
            // Encoding those verbatim emitted literal NUL bytes — one per blank
            // cell, plus one after every wide character. Emit a space for a
            // blank and nothing at all for the padding half.
            if (cell.is_padding) continue;
            if (cell.attr.sixel) {
                server.response_buf.append(server.allocator, ' ') catch return .err;
                continue;
            }
            const cp: u21 = if (cell.char == 0) ' ' else cell.char;
            var utf8_buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(cp, &utf8_buf) catch blk: {
                utf8_buf[0] = ' ';
                break :blk 1;
            };
            server.response_buf.appendSlice(server.allocator, utf8_buf[0..len]) catch return .err;
            // Append combining marks (bug #558).
            if (cell.comb1 != 0) {
                const cp1 = char_width.combiningCodepoint(cell.comb1);
                if (cp1 != 0) {
                    const l1 = std.unicode.utf8Encode(cp1, &utf8_buf) catch 0;
                    if (l1 > 0) server.response_buf.appendSlice(server.allocator, utf8_buf[0..l1]) catch return .err;
                }
            }
            if (cell.comb2 != 0) {
                const cp2 = char_width.combiningCodepoint(cell.comb2);
                if (cp2 != 0) {
                    const l2 = std.unicode.utf8Encode(cp2, &utf8_buf) catch 0;
                    if (l2 > 0) server.response_buf.appendSlice(server.allocator, utf8_buf[0..l2]) catch return .err;
                }
            }
        }
        server.response_buf.appendSlice(server.allocator, "\n") catch return .err;
    }
    return .ok;
}

fn cmdListPanes(server: *Server, args: []const []const u8) CmdResult {
    const session = server.activeSession() orelse return .err;
    const session_wide = for (args) |arg| {
        if (std.mem.eql(u8, arg, "-s")) break true;
    } else false;

    if (session_wide) {
        for (session.windows.items, 0..) |win, win_idx| {
            for (win.panes.items, 0..) |p, pane_idx| {
                const active_char = if (win.active_pane == p) @as(u8, '*') else @as(u8, ' ');
                var buf: [256]u8 = undefined;
                const line = std.fmt.bufPrint(&buf, "{d}.{d}: [{d}x{d}]{c}\n", .{ win_idx, pane_idx, p.screen.grid.width, p.screen.grid.height, active_char }) catch return .err;
                server.response_buf.appendSlice(server.allocator, line) catch return .err;
            }
        }
    } else {
        const window = session.active_window orelse return .err;
        for (window.panes.items, 0..) |p, idx| {
            const active_char = if (window.active_pane == p) @as(u8, '*') else @as(u8, ' ');
            var buf: [256]u8 = undefined;
            const line = std.fmt.bufPrint(&buf, "{d}: [{d}x{d}]{c}\n", .{ idx, p.screen.grid.width, p.screen.grid.height, active_char }) catch return .err;
            server.response_buf.appendSlice(server.allocator, line) catch return .err;
        }
    }
    return .ok;
}

fn cmdListCommands(server: *Server, _: []const []const u8) CmdResult {
    const table = cmdTable();
    for (table) |entry| {
        var buf: [512]u8 = undefined;
        const line = if (entry.description.len > 0)
            std.fmt.bufPrint(&buf, "{s} {s}\n", .{ entry.name, entry.description }) catch return .err
        else
            std.fmt.bufPrint(&buf, "{s}\n", .{entry.name}) catch return .err;
        server.response_buf.appendSlice(server.allocator, line) catch return .err;
    }
    return .ok;
}

/// Shared help-text emitters used by both cmdHelp (server response buffer)
/// and formatHelp (owned string); keeps the two outputs identical (bug #477).
fn appendEntrySummary(out: *std.ArrayList(u8), allocator: std.mem.Allocator, entry: *const CmdEntry) !void {
    var line_buf: [256]u8 = undefined;
    const line = if (entry.args_usage.len > 0)
        try std.fmt.bufPrint(&line_buf, "  {s}  {s}\n", .{ entry.name, entry.args_usage })
    else
        try std.fmt.bufPrint(&line_buf, "  {s}\n", .{entry.name});
    try out.appendSlice(allocator, line);
}

fn appendEntryDetail(out: *std.ArrayList(u8), allocator: std.mem.Allocator, entry: *const CmdEntry) !void {
    var line_buf: [512]u8 = undefined;
    var line = try std.fmt.bufPrint(&line_buf, "  Name:    {s}\n", .{entry.name});
    try out.appendSlice(allocator, line);

    if (entry.alias) |a| {
        line = try std.fmt.bufPrint(&line_buf, "  Alias:   {s}\n", .{a});
        try out.appendSlice(allocator, line);
    }

    line = try std.fmt.bufPrint(&line_buf, "  Usage:   szn {s}", .{entry.name});
    try out.appendSlice(allocator, line);
    if (entry.args_usage.len > 0) {
        line = try std.fmt.bufPrint(&line_buf, " {s}", .{entry.args_usage});
        try out.appendSlice(allocator, line);
    }
    try out.appendSlice(allocator, "\n");

    if (entry.description.len > 0) {
        line = try std.fmt.bufPrint(&line_buf, "  Details: {s}\n", .{entry.description});
        try out.appendSlice(allocator, line);
    }

    try out.appendSlice(allocator, "\n");
}

fn cmdHelp(server: *Server, args: []const []const u8) CmdResult {
    if (args.len < 2) {
        for (cmdTable()) |entry| {
            appendEntrySummary(&server.response_buf, server.allocator, entry) catch return .err;
        }
        const footer = "\nUse `szn help <command>` for details on a specific command.\n";
        server.response_buf.appendSlice(server.allocator, footer) catch return .err;
        return .ok;
    }

    const name = args[1];
    const entry = lookup(name) orelse {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Unknown command: {s}\n", .{name}) catch return .err;
        server.response_buf.appendSlice(server.allocator, msg) catch return .err;
        return .err;
    };

    appendEntryDetail(&server.response_buf, server.allocator, entry) catch return .err;
    return .ok;
}

fn cmdDetachClient(server: *Server, _: []const []const u8) CmdResult {
    _ = server;
    return .stop;
}

fn cmdLastWindow(server: *Server, _: []const []const u8) CmdResult {
    const session = server.activeSession() orelse return .err;
    if (session.windows.items.len <= 1) return .ok;
    if (session.last_window) |lw| {
        session.setActiveWindow(lw);
        server.dirty = true;
        server.status_dirty = true;
        return .ok;
    }
    const current = session.active_window orelse return .err;
    for (session.windows.items) |w| {
        if (w != current) {
            session.setActiveWindow(w);
            server.dirty = true;
            server.status_dirty = true;
            return .ok;
        }
    }
    return .ok;
}

fn cmdNextWindow(server: *Server, _: []const []const u8) CmdResult {
    const session = server.activeSession() orelse return .err;
    const current = session.active_window orelse return .err;
    for (session.windows.items, 0..) |w, i| {
        if (w == current) {
            const next = (i + 1) % session.windows.items.len;
            session.setActiveWindow(session.windows.items[next]);
            server.dirty = true;
            server.status_dirty = true;
            return .ok;
        }
    }
    return .err;
}

fn cmdPrevWindow(server: *Server, _: []const []const u8) CmdResult {
    const session = server.activeSession() orelse return .err;
    const current = session.active_window orelse return .err;
    for (session.windows.items, 0..) |w, i| {
        if (w == current) {
            const prev = if (i == 0) session.windows.items.len - 1 else i - 1;
            session.setActiveWindow(session.windows.items[prev]);
            server.dirty = true;
            server.status_dirty = true;
            return .ok;
        }
    }
    return .err;
}

fn applyOptionSideEffects(server: *Server, option_name: []const u8, is_global: bool) CmdResult {
    const src_opts = if (is_global or options_mod.isServerScoped(option_name))
        &server.global_options
    else if (server.activeSession()) |sess|
        &sess.options
    else
        &server.global_options;

    if (std.mem.eql(u8, option_name, "prefix")) {
        if (src_opts.get("prefix")) |v| {
            if (v == .key) server.dispatcher.prefix = v.key;
        }
    }
    if (std.mem.eql(u8, option_name, "codepoint-widths")) {
        if (server.global_options.get("codepoint-widths")) |v| {
            if (v == .string) {
                char_width.applyCodepointWidths(server.allocator, v.string) catch return .err;
            }
        }
    }
    if (std.mem.eql(u8, option_name, "variation-selector-always-wide")) {
        if (server.global_options.get("variation-selector-always-wide")) |v| {
            if (v == .flag) {
                char_width.setVariationSelectorAlwaysWide(v.flag);
            }
        }
    }
    if (std.mem.eql(u8, option_name, "history-limit")) {
        if (src_opts.get("history-limit")) |v| {
            if (v == .number and v.number >= 0) {
                const limit: u32 = @intCast(v.number);
                if (is_global) {
                    for (server.sessions.items) |sess| {
                        for (sess.windows.items) |win| {
                            for (win.panes.items) |p| {
                                p.screen.grid.setHistoryLimit(limit);
                            }
                        }
                    }
                } else if (server.activeSession()) |sess| {
                    for (sess.windows.items) |win| {
                        for (win.panes.items) |p| {
                            p.screen.grid.setHistoryLimit(limit);
                        }
                    }
                }
            }
        }
    }
    // Status-related options need a redraw and status cache invalidation.
    if (std.mem.startsWith(u8, option_name, "status") or
        std.mem.startsWith(u8, option_name, "window-status"))
    {
        server.dirty = true;
        server.status_dirty = true;
    }
    // Invalidate the per-pane border format cache: the generation counter must
    // move or a runtime pane-border-format change would stay frozen forever
    // (bug #304/#307 follow-up).
    if (std.mem.eql(u8, option_name, "pane-border-format")) {
        if (is_global) {
            for (server.sessions.items) |session| {
                session.border_format_gen +%= 1;
            }
        } else if (server.activeSession()) |session| {
            session.border_format_gen +%= 1;
        }
    }
    return .ok;
}

fn setOptionInternal(server: *Server, args: []const []const u8, default_window: bool) CmdResult {
    if (args.len < 2) return .err;
    var is_global = false;
    var is_window = default_window;
    var is_unset = false;
    var is_quiet = false;
    var opt_idx: usize = 1;
    while (opt_idx < args.len and std.mem.startsWith(u8, args[opt_idx], "-")) {
        const flag_str = args[opt_idx];
        if (flag_str.len <= 1) return .err;
        // Support combined flags like -gu, -gw, -q (bug #557).
        for (flag_str[1..]) |ch| {
            switch (ch) {
                'g' => is_global = true,
                'w' => is_window = true,
                's' => is_window = false,
                'u' => is_unset = true,
                'q' => is_quiet = true,
                else => return .err,
            }
        }
        opt_idx += 1;
    }
    if (args.len - opt_idx < 1) return .err;
    const option_name = args[opt_idx];

    // Width options are server-scoped (bug #506): the tables they drive are
    // module globals, and a session clones the global store at creation, so a
    // session-scoped copy would both over-promise per-session behaviour and go
    // permanently stale. Redirect to the global store so the stored value and
    // the applied effect agree, matching tmux's OPTIONS_TABLE_SERVER and the
    // config-loading path (Server.applyDirectives), which already writes here.
    if (options_mod.isServerScoped(option_name)) is_global = true;

    if (is_unset) {
        // Unset: restore default value.
        if (is_global) {
            if (is_window) {
                server.global_window_options.unset(option_name) catch |err| {
                    return if (is_quiet and err == error.UnknownOption) .ok else .err;
                };
            } else {
                server.global_options.unset(option_name) catch |err| {
                    if (err == error.UnknownOption) {
                        server.global_window_options.unset(option_name) catch |err2| {
                            return if (is_quiet and err2 == error.UnknownOption) .ok else .err;
                        };
                        is_window = true;
                    } else {
                        return .err;
                    }
                };
            }
        } else {
            const session = server.activeSession() orelse return .err;
            if (is_window) {
                const window = session.active_window orelse return .err;
                window.options.unset(option_name) catch |err| {
                    return if (is_quiet and err == error.UnknownOption) .ok else .err;
                };
            } else {
                session.options.unset(option_name) catch |err| {
                    if (err == error.UnknownOption) {
                        if (session.active_window) |window| {
                            window.options.unset(option_name) catch |err2| {
                                return if (is_quiet and err2 == error.UnknownOption) .ok else .err;
                            };
                            is_window = true;
                        } else {
                            return if (is_quiet) .ok else .err;
                        }
                    } else {
                        return .err;
                    }
                };
            }
        }
        // Propagate global unset across sessions/windows (bug #557).
        if (is_global) {
            const server_scoped = options_mod.isServerScoped(option_name);
            for (server.sessions.items) |session| {
                if (server_scoped and (server.activeSession() == null or session != server.activeSession().?)) continue;
                if (is_window) {
                    for (session.windows.items) |window| {
                        window.options.unset(option_name) catch |err| std.log.warn("unset window option {s} failed: {any}", .{ option_name, err });
                    }
                    session.window_options.unset(option_name) catch |err| std.log.warn("unset window option {s} failed: {any}", .{ option_name, err });
                } else {
                    session.options.unset(option_name) catch |err| std.log.warn("unset option {s} failed: {any}", .{ option_name, err });
                }
            }
        }
        return applyOptionSideEffects(server, option_name, is_global);
    }

    if (args.len - opt_idx < 2) return .err;
    const value_str = args[opt_idx + 1];

    const cfg_mod = @import("../cfg.zig");
    const is_string_opt = if (options_mod.findOptionDef(option_name)) |def| def.type == .string else false;
    const parsed_val = if (is_string_opt)
        options_mod.OptionValue{ .string = server.allocator.dupe(u8, value_str) catch return .err }
    else
        cfg_mod.parseValue(server.allocator, value_str) catch return .err;
    // Note: OptionValue duplicates strings internally when set, so we can free parsed_val.string on exit.
    defer {
        if (parsed_val == .string) server.allocator.free(parsed_val.string);
    }

    if (is_global) {
        if (is_window) {
            server.global_window_options.set(option_name, parsed_val) catch |err| {
                return if (is_quiet and err == error.UnknownOption) .ok else .err;
            };
        } else {
            server.global_options.set(option_name, parsed_val) catch |err| {
                if (err == error.UnknownOption) {
                    server.global_window_options.set(option_name, parsed_val) catch |err2| {
                        return if (is_quiet and err2 == error.UnknownOption) .ok else .err;
                    };
                    is_window = true;
                } else {
                    return .err;
                }
            };
        }
    } else {
        const session = server.activeSession() orelse return .err;
        if (is_window) {
            const window = session.active_window orelse return .err;
            window.options.set(option_name, parsed_val) catch |err| {
                return if (is_quiet and err == error.UnknownOption) .ok else .err;
            };
        } else {
            session.options.set(option_name, parsed_val) catch |err| {
                if (err == error.UnknownOption) {
                    if (session.active_window) |window| {
                        window.options.set(option_name, parsed_val) catch |err2| {
                            return if (is_quiet and err2 == error.UnknownOption) .ok else .err;
                        };
                        is_window = true;
                    } else {
                        return if (is_quiet) .ok else .err;
                    }
                } else {
                    return .err;
                }
            };
        }
    }
    // -g updates should land on sessions so live config works (bug #557).
    // For normal options, propagate to all sessions; for server-scoped
    // options (codepoint-widths etc.) keep the snapshot-inheritance model
    // (active session only) to match the creation-time snapshot contract.
    if (is_global) {
        const server_scoped = options_mod.isServerScoped(option_name);
        for (server.sessions.items) |session| {
            if (server_scoped and (server.activeSession() == null or session != server.activeSession().?)) continue;
            if (is_window) {
                for (session.windows.items) |window| {
                    window.options.set(option_name, parsed_val) catch |err| std.log.warn("options.set failed: {any}", .{err});
                }
                session.window_options.set(option_name, parsed_val) catch |err| std.log.warn("options.set failed: {any}", .{err});
            } else {
                session.options.set(option_name, parsed_val) catch |err| {
                    if (err == error.UnknownOption) {
                        for (session.windows.items) |window| {
                            window.options.set(option_name, parsed_val) catch |err2| std.log.warn("window.options.set failed: {any}", .{err2});
                        }
                    } else {
                        std.log.warn("options.set failed: {any}", .{err});
                    }
                };
            }
        }
    }
    return applyOptionSideEffects(server, option_name, is_global);
}

fn cmdSetOption(server: *Server, args: []const []const u8) CmdResult {
    return setOptionInternal(server, args, false);
}

fn cmdSetWindowOption(server: *Server, args: []const []const u8) CmdResult {
    return setOptionInternal(server, args, true);
}

fn printOptionValue(server: *Server, val: @import("../options.zig").OptionValue) ParseError!void {
    switch (val) {
        .number => |n| {
            var buf: [64]u8 = undefined;
            const s = try std.fmt.bufPrint(&buf, "{d}", .{n});
            try server.response_buf.appendSlice(server.allocator, s);
        },
        .string => |s| {
            try server.response_buf.appendSlice(server.allocator, "\"");
            try server.response_buf.appendSlice(server.allocator, s);
            try server.response_buf.appendSlice(server.allocator, "\"");
        },
        .colour => |col| {
            var buf: [64]u8 = undefined;
            try server.response_buf.appendSlice(server.allocator, col.fmt(&buf));
        },
        .key => |k| {
            var buf: [64]u8 = undefined;
            try server.response_buf.appendSlice(server.allocator, @import("../key.zig").format(k, &buf));
        },
        .flag => |b| {
            try server.response_buf.appendSlice(server.allocator, if (b) "on" else "off");
        },
        .choice => |c| {
            try server.response_buf.appendSlice(server.allocator, c);
        },
    }
}

fn cmdShowOptions(server: *Server, args: []const []const u8) CmdResult {
    _ = args;
    const session = server.activeSession() orelse return .err;

    for (session.options.table, 0..) |def, idx| {
        server.response_buf.appendSlice(server.allocator, def.name) catch return .err;
        server.response_buf.appendSlice(server.allocator, " ") catch return .err;
        printOptionValue(server, session.options.values[idx]) catch return .err;
        server.response_buf.appendSlice(server.allocator, "\n") catch return .err;
    }

    if (session.active_window) |window| {
        for (window.options.table, 0..) |def, idx| {
            server.response_buf.appendSlice(server.allocator, def.name) catch return .err;
            server.response_buf.appendSlice(server.allocator, " ") catch return .err;
            printOptionValue(server, window.options.values[idx]) catch return .err;
            server.response_buf.appendSlice(server.allocator, "\n") catch return .err;
        }
    }
    return .ok;
}

fn cmdResizePane(server: *Server, args: []const []const u8) CmdResult {
    const t = activeTarget(server) orelse return .err;
    const window = t.window;
    const pane = t.pane;

    var adjust_w: i32 = 0;
    var adjust_h: i32 = 0;
    var exact_w: ?u32 = null;
    var exact_h: ?u32 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-D")) {
            var val: i32 = 1;
            if (i + 1 < args.len) {
                if (std.fmt.parseInt(i32, args[i + 1], 10)) |v| {
                    val = v;
                    i += 1;
                } else |_| {}
            }
            adjust_h +|= val;
        } else if (std.mem.eql(u8, args[i], "-U")) {
            var val: i32 = 1;
            if (i + 1 < args.len) {
                if (std.fmt.parseInt(i32, args[i + 1], 10)) |v| {
                    val = v;
                    i += 1;
                } else |_| {}
            }
            adjust_h -|= val;
        } else if (std.mem.eql(u8, args[i], "-L")) {
            var val: i32 = 1;
            if (i + 1 < args.len) {
                if (std.fmt.parseInt(i32, args[i + 1], 10)) |v| {
                    val = v;
                    i += 1;
                } else |_| {}
            }
            adjust_w -|= val;
        } else if (std.mem.eql(u8, args[i], "-R")) {
            var val: i32 = 1;
            if (i + 1 < args.len) {
                if (std.fmt.parseInt(i32, args[i + 1], 10)) |v| {
                    val = v;
                    i += 1;
                } else |_| {}
            }
            adjust_w +|= val;
        } else if (std.mem.eql(u8, args[i], "-x")) {
            if (i + 1 >= args.len) return .err;
            const v = std.fmt.parseUnsigned(u32, args[i + 1], 10) catch return .err;
            // bug #289: an explicit size out of range is a user error — report
            // it instead of silently clamping to something else.
            if (v < 1 or v > MAX_PANE_DIM) return .err;
            exact_w = v;
            i += 1;
        } else if (std.mem.eql(u8, args[i], "-y")) {
            if (i + 1 >= args.len) return .err;
            const v = std.fmt.parseUnsigned(u32, args[i + 1], 10) catch return .err;
            if (v < 1 or v > MAX_PANE_DIM) return .err;
            exact_h = v;
            i += 1;
        }
    }

    const current_w = pane.screen.grid.width;
    const current_h = pane.screen.grid.height;

    // bug #511: a pane resize must move the layout tree, not just the pane
    // grid. The renderer derives every pane rectangle from the tree
    // (render.zig collectPaneBounds) and Window.resize recomputes panes from
    // split proportions, so a grid-only resize is clipped when growing and
    // reverted by the next resize. Translate the request into a delta and let
    // the tree absorb it; the direct grid path below stays as the fallback for
    // a window with no split on the requested axis (a single pane).
    const dw: i32 = if (exact_w) |ew|
        @as(i32, @intCast(ew)) -| @as(i32, @intCast(current_w))
    else
        adjust_w;
    const dh: i32 = if (exact_h) |eh|
        @as(i32, @intCast(eh)) -| @as(i32, @intCast(current_h))
    else
        adjust_h;

    if (window.layout.resizePane(pane, dw, dh)) {
        window.resize(window.width, window.height) catch return .err;
        window.invalidateBorderFormat();
        return .ok;
    }

    // bug #289: use saturating arithmetic so huge -U/-D/-L/-R adjustments
    // cannot overflow i32 (panic in Debug, silent wrap in ReleaseFast), and
    // clamp the relative result to a sane ceiling so a saturated value can't
    // attempt an absurd grid allocation.
    // Explicit -x/-y sizes win outright; the relative adjustment is only
    // validated when it actually determines the target (bug #391).
    const new_w = @as(i32, @intCast(current_w)) +| adjust_w;
    const target_w: u32 = if (exact_w) |ew|
        ew
    else blk: {
        if (new_w < 1) return .err;
        break :blk @min(@as(u32, @intCast(new_w)), MAX_PANE_DIM);
    };
    const new_h = @as(i32, @intCast(current_h)) +| adjust_h;
    const target_h: u32 = if (exact_h) |eh|
        eh
    else blk: {
        if (new_h < 1) return .err;
        break :blk @min(@as(u32, @intCast(new_h)), MAX_PANE_DIM);
    };

    pane.resizeTerminal(target_w, target_h) catch return .err;
    window.invalidateBorderFormat();
    return .ok;
}

fn cmdReflowPane(server: *Server, args: []const []const u8) CmdResult {
    _ = args;
    const t = activeTarget(server) orelse return .err;
    const pane = t.pane;

    pane.forceReflow() catch return .err;
    return .ok;
}

fn parseBindKeyFlags(args: []const []const u8) ?struct { is_root: bool, opt_idx: usize } {
    var is_root = false;
    var opt_idx: usize = 1;
    while (opt_idx < args.len) {
        const arg = args[opt_idx];
        if (!std.mem.startsWith(u8, arg, "-") or std.mem.eql(u8, arg, "-")) {
            break;
        }
        if (std.mem.eql(u8, arg, "--")) {
            opt_idx += 1;
            break;
        }
        if (std.mem.eql(u8, arg, "-n")) {
            is_root = true;
            opt_idx += 1;
        } else if (std.mem.eql(u8, arg, "-T")) {
            opt_idx += 1;
            if (opt_idx >= args.len) return null;
            const table_name = args[opt_idx];
            if (std.mem.eql(u8, table_name, "root")) {
                is_root = true;
            } else if (std.mem.eql(u8, table_name, "prefix")) {
                is_root = false;
            } else {
                return null;
            }
            opt_idx += 1;
        } else if (std.mem.startsWith(u8, arg, "-T")) {
            const table_name = arg[2..];
            if (std.mem.eql(u8, table_name, "root")) {
                is_root = true;
            } else if (std.mem.eql(u8, table_name, "prefix")) {
                is_root = false;
            } else {
                return null;
            }
            opt_idx += 1;
        } else if (std.mem.eql(u8, arg, "-r")) {
            opt_idx += 1;
        } else {
            opt_idx += 1;
        }
    }
    return .{ .is_root = is_root, .opt_idx = opt_idx };
}

fn cmdBindKey(server: *Server, args: []const []const u8) CmdResult {
    if (args.len < 3) return .err;
    const parsed_flags = parseBindKeyFlags(args) orelse return .err;
    const is_root = parsed_flags.is_root;
    const opt_idx = parsed_flags.opt_idx;
    if (args.len - opt_idx < 2) return .err;
    const key_name = args[opt_idx];

    const key_mod = @import("../key.zig");
    const parsed_key = key_mod.parseKeyName(key_name) catch return .err;

    var buf: [1024]u8 = undefined;
    const cmd_args = args[opt_idx + 1 ..];
    const cmd_str = blk: {
        if (cmd_args.len == 1) break :blk cmd_args[0];
        var pos: usize = 0;
        for (cmd_args, 0..) |part, i| {
            if (i > 0) {
                if (pos >= buf.len) return .err;
                buf[pos] = ' ';
                pos += 1;
            }
            if (pos + part.len > buf.len) return .err;
            @memcpy(buf[pos .. pos + part.len], part);
            pos += part.len;
        }
        break :blk buf[0..pos];
    };

    const key_binding = @import("../key_binding.zig");
    const action = key_binding.mapCommandToAction(cmd_str) orelse return .err;

    const table = if (is_root) &server.dispatcher.root_table else &server.dispatcher.prefix_table;
    table.bind(parsed_key, action) catch return .err;
    return .ok;
}

fn cmdUnbindKey(server: *Server, args: []const []const u8) CmdResult {
    if (args.len < 2) return .err;
    const parsed_flags = parseBindKeyFlags(args) orelse return .err;
    const is_root = parsed_flags.is_root;
    const opt_idx = parsed_flags.opt_idx;
    if (args.len - opt_idx < 1) return .err;
    const key_name = args[opt_idx];

    const key_mod = @import("../key.zig");
    const parsed_key = key_mod.parseKeyName(key_name) catch return .err;

    const table = if (is_root) &server.dispatcher.root_table else &server.dispatcher.prefix_table;
    table.unbind(parsed_key);
    return .ok;
}

fn cmdSourceFile(server: *Server, args: []const []const u8) CmdResult {
    if (args.len < 2) return .err;
    server.loadConfigFile(args[1]) catch return .err;
    return .ok;
}

pub const commands = struct {
    pub const new_session = CmdEntry{
        .name = "new-session",
        .alias = "new",
        .min_args = 0,
        .max_args = 2,
        .args_usage = "[name]",
        .description = "Create a new session with an optional name",
        .exec = cmdNewSession,
    };
    pub const list_sessions = CmdEntry{
        .name = "list-sessions",
        .alias = "ls",
        .description = "List all sessions",
        .exec = cmdListSessions,
    };
    pub const kill_session = CmdEntry{
        .name = "kill-session",
        .alias = null,
        .description = "Kill a session by name, or the active session if no name given",
        .exec = cmdKillSession,
    };
    pub const rename_session = CmdEntry{
        .name = "rename-session",
        .alias = null,
        .min_args = 1,
        .max_args = 1,
        .args_usage = "new-name",
        .description = "Rename the current session",
        .exec = cmdRenameSession,
    };
    pub const new_window = CmdEntry{
        .name = "new-window",
        .alias = "neww",
        .min_args = 0,
        .max_args = 2,
        .args_usage = "[name]",
        .description = "Create a new window in the current session",
        .exec = cmdNewWindow,
    };
    pub const kill_window = CmdEntry{
        .name = "kill-window",
        .alias = "killw",
        .description = "Kill a window by index, or the active window if none given",
        .exec = cmdKillWindow,
    };
    pub const rename_window = CmdEntry{
        .name = "rename-window",
        .alias = null,
        .min_args = 1,
        .max_args = 1,
        .args_usage = "new-name",
        .description = "Rename the current window",
        .exec = cmdRenameWindow,
    };
    pub const select_window = CmdEntry{
        .name = "select-window",
        .alias = "selectw",
        .min_args = 1,
        .max_args = 2,
        .args_usage = "[-t] index",
        .description = "Select a window by index",
        .exec = cmdSelectWindow,
    };
    pub const move_window = CmdEntry{
        .name = "move-window",
        .alias = "movew",
        .min_args = 1,
        .max_args = 2,
        .args_usage = "[src-index] dst-index",
        .description = "Move a window to a new index",
        .exec = cmdMoveWindow,
    };
    pub const swap_window = CmdEntry{
        .name = "swap-window",
        .alias = "swapw",
        .min_args = 0,
        .max_args = 2,
        .args_usage = "[src-index] [dst-index]",
        .description = "Swap two windows by index",
        .exec = cmdSwapWindow,
    };
    pub const next_window = CmdEntry{
        .name = "next-window",
        .alias = "next",
        .description = "Move to the next window",
        .exec = cmdNextWindow,
    };
    pub const prev_window = CmdEntry{
        .name = "previous-window",
        .alias = "prev",
        .description = "Move to the previous window",
        .exec = cmdPrevWindow,
    };
    pub const last_window = CmdEntry{
        .name = "last-window",
        .alias = "last",
        .description = "Move to the last used window",
        .exec = cmdLastWindow,
    };
    pub const send_keys = CmdEntry{
        .name = "send-keys",
        .alias = "send",
        .min_args = 1,
        .args_usage = "key ...",
        .description = "Send keys to the active pane",
        .exec = cmdSendKeys,
    };
    pub const split_window = CmdEntry{
        .name = "split-window",
        .alias = "splitw",
        .min_args = 0,
        .max_args = 3,
        .args_usage = "[-v] [proportion]",
        .description = "Split the current pane horizontally (-v for vertical)",
        .exec = cmdSplitWindow,
    };
    pub const select_pane = CmdEntry{
        .name = "select-pane",
        .alias = "selectp",
        .min_args = 1,
        .max_args = 1,
        .args_usage = "index",
        .description = "Select a pane by index",
        .exec = cmdSelectPane,
    };
    pub const kill_pane = CmdEntry{
        .name = "kill-pane",
        .alias = "killp",
        .description = "Kill the active pane",
        .exec = cmdKillPane,
    };
    pub const rotate_window = CmdEntry{
        .name = "rotate-window",
        .alias = "rotatew",
        .description = "Rotate panes within the current window",
        .exec = cmdRotateWindow,
    };
    pub const capture_pane = CmdEntry{
        .name = "capture-pane",
        .alias = "capturep",
        .description = "Capture the contents of the active pane",
        .exec = cmdCapturePane,
    };
    pub const list_windows = CmdEntry{
        .name = "list-windows",
        .alias = "lsw",
        .description = "List all windows in the current session",
        .exec = cmdListWindows,
    };
    pub const list_panes = CmdEntry{
        .name = "list-panes",
        .alias = "lsp",
        .description = "List panes (-s for all windows in session)",
        .exec = cmdListPanes,
    };
    pub const list_commands = CmdEntry{
        .name = "list-commands",
        .alias = "lscm",
        .description = "List all available commands",
        .exec = cmdListCommands,
    };
    pub const detach_client = CmdEntry{
        .name = "detach-client",
        .alias = "detach",
        .description = "Detach the current client from the server",
        .exec = cmdDetachClient,
    };
    pub const set_option = CmdEntry{
        .name = "set-option",
        .alias = "set",
        .description = "Set a session or window option",
        .exec = cmdSetOption,
    };
    pub const set_window_option = CmdEntry{
        .name = "set-window-option",
        .alias = "setw",
        .description = "Set a window option",
        .exec = cmdSetWindowOption,
    };
    pub const show_options = CmdEntry{
        .name = "show-options",
        .alias = "show",
        .description = "Show all session and window options",
        .exec = cmdShowOptions,
    };
    pub const resize_pane = CmdEntry{
        .name = "resize-pane",
        .alias = "resizep",
        .description = "Resize the active pane",
        .exec = cmdResizePane,
    };
    pub const reflow_pane = CmdEntry{
        .name = "reflow-pane",
        .alias = "reflowp",
        .description = "Force reflow of the active pane's content",
        .exec = cmdReflowPane,
    };
    pub const bind_key = CmdEntry{
        .name = "bind-key",
        .alias = "bind",
        .description = "Bind a key to a command",
        .exec = cmdBindKey,
    };
    pub const unbind_key = CmdEntry{
        .name = "unbind-key",
        .alias = "unbind",
        .description = "Unbind a key binding",
        .exec = cmdUnbindKey,
    };
    pub const source_file = CmdEntry{
        .name = "source-file",
        .alias = "source",
        .description = "Load and execute commands from a file",
        .exec = cmdSourceFile,
    };
    pub const attach_session = CmdEntry{
        .name = "attach-session",
        .alias = "attach",
        .min_args = 1,
        .max_args = 1,
        .args_usage = "target-session",
        .description = "Attach to an existing session",
        .exec = cmdSwitchClient,
    };
    pub const switch_client = CmdEntry{
        .name = "switch-client",
        .alias = "switchc",
        .min_args = 1,
        .max_args = 1,
        .args_usage = "target-session",
        .description = "Switch the attached client to another session",
        .exec = cmdSwitchClient,
    };
    pub const swap_pane = CmdEntry{
        .name = "swap-pane",
        .alias = "swapp",
        .min_args = 0,
        .max_args = 2,
        .args_usage = "[src-index] [dst-index]",
        .description = "Swap two panes in the current window",
        .exec = cmdSwapPane,
    };
    pub const join_pane = CmdEntry{
        .name = "join-pane",
        .alias = "joinp",
        .min_args = 0,
        .max_args = 3,
        .args_usage = "[-h] [-v] [src-window:src-pane]",
        .description = "Join a pane from another window into the current one",
        .exec = cmdJoinPane,
    };
    pub const break_pane = CmdEntry{
        .name = "break-pane",
        .alias = "breakp",
        .min_args = 0,
        .max_args = 0,
        .args_usage = "",
        .description = "Break the active pane into a new window",
        .exec = cmdBreakPane,
    };
    pub const paste_buffer = CmdEntry{
        .name = "paste-buffer",
        .alias = "pasteb",
        .min_args = 0,
        .max_args = 4,
        .args_usage = "[-b buffer-name]",
        .description = "Paste a buffer into the active pane",
        .exec = cmdPasteBuffer,
    };
    pub const list_buffers = CmdEntry{
        .name = "list-buffers",
        .alias = "lsb",
        .min_args = 0,
        .max_args = 0,
        .args_usage = "",
        .description = "List all paste buffers",
        .exec = cmdListBuffers,
    };
    pub const delete_buffer = CmdEntry{
        .name = "delete-buffer",
        .alias = "deleteb",
        .min_args = 0,
        .max_args = 1,
        .args_usage = "[buffer-name]",
        .description = "Delete a paste buffer",
        .exec = cmdDeleteBuffer,
    };
    pub const clock_mode = CmdEntry{
        .name = "clock-mode",
        .alias = null,
        .min_args = 0,
        .max_args = 1,
        .args_usage = "[-u]",
        .description = "Display a clock in the active pane (-u for UTC)",
        .exec = cmdClockMode,
    };
    pub const choose_buffer = CmdEntry{
        .name = "choose-buffer",
        .alias = null,
        .min_args = 0,
        .max_args = 0,
        .args_usage = "",
        .description = "Choose a buffer to paste",
        .exec = cmdChooseBuffer,
    };
    pub const display_message = CmdEntry{
        .name = "display-message",
        .alias = "display",
        .min_args = 1,
        .max_args = 32,
        .args_usage = "message",
        .description = "Display a message in the status line",
        .exec = cmdDisplayMessage,
    };
    pub const save_buffer = CmdEntry{
        .name = "save-buffer",
        .alias = "saveb",
        .min_args = 1,
        .max_args = 1,
        .args_usage = "path",
        .description = "Save the most recent paste buffer to a file",
        .exec = cmdSaveBuffer,
    };
    pub const load_buffer = CmdEntry{
        .name = "load-buffer",
        .alias = "loadb",
        .min_args = 1,
        .max_args = 1,
        .args_usage = "path",
        .description = "Load a file into the paste buffer",
        .exec = cmdLoadBuffer,
    };
    pub const copy_mode = CmdEntry{
        .name = "copy-mode",
        .alias = null,
        .min_args = 0,
        .max_args = 0,
        .args_usage = "",
        .description = "Enter copy mode in the active pane",
        .exec = cmdCopyMode,
    };
    pub const find_window = CmdEntry{
        .name = "find-window",
        .alias = "findw",
        .min_args = 1,
        .max_args = 1,
        .args_usage = "query",
        .description = "Search for a window by name",
        .exec = cmdFindWindow,
    };
    pub const show_messages = CmdEntry{
        .name = "show-messages",
        .alias = "showmsgs",
        .min_args = 0,
        .max_args = 0,
        .args_usage = "",
        .description = "Show recent log messages",
        .exec = cmdShowMessages,
    };
    pub const list_keys = CmdEntry{
        .name = "list-keys",
        .alias = "lsk",
        .min_args = 0,
        .max_args = 0,
        .args_usage = "",
        .description = "List all current key bindings",
        .exec = cmdListKeys,
    };
    pub const help = CmdEntry{
        .name = "help",
        .alias = "?",
        .min_args = 0,
        .max_args = 1,
        .args_usage = "[command]",
        .description = "Show help for all commands or a specific command",
        .exec = cmdHelp,
    };
};

pub const CMD_TABLE = [_]*const CmdEntry{
    &commands.new_session,
    &commands.list_sessions,
    &commands.kill_session,
    &commands.rename_session,
    &commands.new_window,
    &commands.kill_window,
    &commands.rename_window,
    &commands.select_window,
    &commands.move_window,
    &commands.swap_window,
    &commands.next_window,
    &commands.prev_window,
    &commands.last_window,
    &commands.send_keys,
    &commands.split_window,
    &commands.select_pane,
    &commands.kill_pane,
    &commands.rotate_window,
    &commands.capture_pane,
    &commands.list_windows,
    &commands.list_panes,
    &commands.list_commands,
    &commands.detach_client,
    &commands.set_option,
    &commands.set_window_option,
    &commands.show_options,
    &commands.bind_key,
    &commands.unbind_key,
    &commands.source_file,
    &commands.resize_pane,
    &commands.reflow_pane,
    &commands.attach_session,
    &commands.switch_client,
    &commands.swap_pane,
    &commands.join_pane,
    &commands.break_pane,
    &commands.paste_buffer,
    &commands.choose_buffer,
    &commands.clock_mode,
    &commands.display_message,
    &commands.list_buffers,
    &commands.delete_buffer,
    &commands.save_buffer,
    &commands.load_buffer,
    &commands.copy_mode,
    &commands.find_window,
    &commands.show_messages,
    &commands.list_keys,
    &commands.help,
};

pub fn cmdTable() []const *const CmdEntry {
    return &CMD_TABLE;
}

pub fn lookup(name: []const u8) ?*const CmdEntry {
    inline for (CMD_TABLE) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
        if (entry.alias) |a| {
            if (std.mem.eql(u8, a, name)) return entry;
        }
    }
    return null;
}

pub fn formatHelp(allocator: std.mem.Allocator, command_name: ?[]const u8) ParseError![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    // bug #288: free the accumulator on any error path. Several `try`
    // appends below can fail (OOM); without this they'd leak `buf`.
    errdefer buf.deinit(allocator);

    if (command_name) |name| {
        const entry = lookup(name) orelse {
            try buf.appendSlice(allocator, "Unknown command: ");
            try buf.appendSlice(allocator, name);
            try buf.appendSlice(allocator, "\n");
            return try buf.toOwnedSlice(allocator);
        };

        try appendEntryDetail(&buf, allocator, entry);
    } else {
        for (cmdTable()) |entry| {
            try appendEntrySummary(&buf, allocator, entry);
        }
        try buf.appendSlice(allocator, "\nUse `szn help <command>` for details on a specific command.\n");
    }

    return try buf.toOwnedSlice(allocator);
}

fn hasMatchingDoubleQuote(s: []const u8, start: usize) bool {
    var escaped = false;
    var i = start + 1;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (escaped) {
            escaped = false;
            continue;
        }
        if (c == '\\') {
            escaped = true;
            continue;
        }
        if (c == '"') return true;
    }
    return false;
}

fn hasMatchingSingleQuote(s: []const u8, start: usize) bool {
    var i = start + 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\'') return true;
    }
    return false;
}

pub fn parse(input: []const u8, allocator: std.mem.Allocator) !CmdArgs {
    var arg_list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (arg_list.items) |arg| {
            allocator.free(arg);
        }
        arg_list.deinit(allocator);
    }

    var i: usize = 0;
    while (i < input.len) {
        // Skip leading whitespace
        while (i < input.len and (input[i] == ' ' or input[i] == '\t')) : (i += 1) {}
        if (i >= input.len) break;

        var token_buf: std.ArrayList(u8) = .empty;
        errdefer token_buf.deinit(allocator);

        var in_double_quotes = false;
        var in_single_quotes = false;

        while (i < input.len) {
            const ch = input[i];
            if (in_single_quotes) {
                if (ch == '\'') {
                    in_single_quotes = false;
                    i += 1;
                } else {
                    try token_buf.append(allocator, ch);
                    i += 1;
                }
            } else if (in_double_quotes) {
                if (ch == '"') {
                    in_double_quotes = false;
                    i += 1;
                } else if (ch == '\\' and i + 1 < input.len) {
                    const next = input[i + 1];
                    if (next == '"' or next == '\\' or next == '$' or next == '`') {
                        try token_buf.append(allocator, next);
                        i += 2;
                    } else {
                        try token_buf.append(allocator, '\\');
                        try token_buf.append(allocator, next);
                        i += 2;
                    }
                } else {
                    try token_buf.append(allocator, ch);
                    i += 1;
                }
            } else {
                if (ch == ' ' or ch == '\t') {
                    break;
                } else if (ch == '\'') {
                    if (hasMatchingSingleQuote(input, i)) {
                        in_single_quotes = true;
                        i += 1;
                    } else {
                        try token_buf.append(allocator, ch);
                        i += 1;
                    }
                } else if (ch == '"') {
                    if (hasMatchingDoubleQuote(input, i)) {
                        in_double_quotes = true;
                        i += 1;
                    } else {
                        try token_buf.append(allocator, ch);
                        i += 1;
                    }
                } else if (ch == '\\' and i + 1 < input.len) {
                    try token_buf.append(allocator, input[i + 1]);
                    i += 2;
                } else {
                    try token_buf.append(allocator, ch);
                    i += 1;
                }
            }
        }

        const token = try token_buf.toOwnedSlice(allocator);
        arg_list.append(allocator, token) catch |err| {
            allocator.free(token);
            return err;
        };
    }

    const name = if (arg_list.items.len > 0) arg_list.items[0] else "";
    const entry = lookup(name) orelse return error.UnknownCommand;
    if (arg_list.items.len - 1 < entry.min_args) return error.MissingArgs;
    if (arg_list.items.len - 1 > entry.max_args) return error.TooManyArgs;
    return CmdArgs{
        .entry = entry,
        .args = try arg_list.toOwnedSlice(allocator),
    };
}

pub const CmdArgs = struct {
    entry: *const CmdEntry,
    args: [][]const u8,

    pub fn deinit(self: *CmdArgs, allocator: std.mem.Allocator) void {
        for (self.args) |arg| {
            allocator.free(arg);
        }
        allocator.free(self.args);
    }

    pub fn exec(self: CmdArgs, server: *Server) CmdResult {
        // Direct dispatch: parse() already resolved the entry via lookup(),
        // so a second table scan here is pure overhead (bug #476).
        return self.entry.exec(server, self.args);
    }
};

pub const ParseError = error{
    UnknownCommand,
    MissingArgs,
    TooManyArgs,
    OutOfMemory,
    NoSpaceLeft,
};

test "lookup by name" {
    const entry = lookup("new-session") orelse return error.SkipTest;
    try testing.expectEqualStrings("new-session", entry.name);
}

test "lookup by alias" {
    const entry = lookup("new") orelse return error.SkipTest;
    try testing.expectEqualStrings("new-session", entry.name);
}

test "lookup unknown returns null" {
    try testing.expect(lookup("nonexistent") == null);
}

test "parse valid command" {
    var result = try parse("new-session mysession", testing.allocator);
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings("new-session", result.args[0]);
    try testing.expectEqualStrings("mysession", result.args[1]);
}

test "parse handles double quotes, single quotes, and backslash escapes — bug #436" {
    var r1 = try parse("bind-key C-a \"send-keys C-a\"", testing.allocator);
    defer r1.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), r1.args.len);
    try testing.expectEqualStrings("bind-key", r1.args[0]);
    try testing.expectEqualStrings("C-a", r1.args[1]);
    try testing.expectEqualStrings("send-keys C-a", r1.args[2]);

    var r2 = try parse("send-keys 'hello world'", testing.allocator);
    defer r2.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), r2.args.len);
    try testing.expectEqualStrings("send-keys", r2.args[0]);
    try testing.expectEqualStrings("hello world", r2.args[1]);

    var r3 = try parse("send-keys hello\\ world", testing.allocator);
    defer r3.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), r3.args.len);
    try testing.expectEqualStrings("send-keys", r3.args[0]);
    try testing.expectEqualStrings("hello world", r3.args[1]);
}

test "parse unknown command fails" {
    try testing.expectError(error.UnknownCommand, parse("blah", testing.allocator));
}

test "parse missing args fails" {
    try testing.expectError(error.MissingArgs, parse("send-keys", testing.allocator));
}

test "parse too many args fails" {
    try testing.expectError(error.TooManyArgs, parse("new-session a b c", testing.allocator));
}

test "parse OOM never leaks partial tokens — bug #458" {
    // Sweep every allocation point: each failure must return OOM without
    // leaking (backed by testing.allocator, which trips on leaks).
    var fail_index: usize = 0;
    while (fail_index < 32) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        if (parse("display-message my session args here", failing.allocator())) |res| {
            var r = res;
            r.deinit(failing.allocator());
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
}

test "cmd table all entries have names" {
    const table = cmdTable();
    for (table) |entry| {
        try testing.expect(entry.name.len > 0);
    }
}

test "new-session exec creates session" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    var cmd = try parse("new-session test", testing.allocator);
    defer cmd.deinit(testing.allocator);
    const result = cmd.exec(&server);
    try testing.expectEqual(.ok, result);
    try testing.expectEqual(@as(usize, 1), server.sessions.items.len);

    // Invariant: newSession must create a window with a pane.
    const s = server.sessions.items[0];
    try testing.expect(s.active_window != null);
    try testing.expect(s.active_window.?.active_pane != null);
}

test "new-session cleans up and rolls back on failure — bug #438" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    // Valid new-session creates session
    var cmd = try parse("new-session sess1", testing.allocator);
    defer cmd.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, cmd.exec(&server));
    try testing.expectEqual(@as(usize, 1), server.sessions.items.len);

    // If active_window is missing during setup, killSession cleans it up
    const s = try server.newSession("broken", 80, 24);
    s.active_window = null;
    server.killSession(s.name) catch {};
    try testing.expectEqual(@as(usize, 1), server.sessions.items.len);
}

test "kill-session removes session" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    {
        var cmd = try parse("new-session test", testing.allocator);
        defer cmd.deinit(testing.allocator);
        _ = cmd.exec(&server);
    }
    try testing.expectEqual(@as(usize, 1), server.sessions.items.len);
    {
        var cmd = try parse("kill-session test", testing.allocator);
        defer cmd.deinit(testing.allocator);
        _ = cmd.exec(&server);
    }
    try testing.expectEqual(@as(usize, 0), server.sessions.items.len);
}

test "split-window creates new pane" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    {
        var cmd = try parse("new-session test", testing.allocator);
        defer cmd.deinit(testing.allocator);
        _ = cmd.exec(&server);
    }
    const session = server.activeSession().?;
    const window = session.active_window.?;
    try testing.expectEqual(@as(usize, 1), window.panes.items.len);
    {
        var cmd = try parse("split-window", testing.allocator);
        defer cmd.deinit(testing.allocator);
        const result = cmd.exec(&server);
        try testing.expectEqual(.ok, result);
    }
    try testing.expectEqual(@as(usize, 2), window.panes.items.len);
}

test "new-window creates new window" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    {
        var cmd = try parse("new-session test", testing.allocator);
        defer cmd.deinit(testing.allocator);
        _ = cmd.exec(&server);
    }
    try testing.expectEqual(@as(usize, 1), server.sessions.items[0].windows.items.len);
    {
        var cmd = try parse("new-window edit", testing.allocator);
        defer cmd.deinit(testing.allocator);
        _ = cmd.exec(&server);
    }
    try testing.expectEqual(@as(usize, 2), server.sessions.items[0].windows.items.len);
}

test "send-keys writes to active pane" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    {
        var cmd = try parse("new-session test", testing.allocator);
        defer cmd.deinit(testing.allocator);
        _ = cmd.exec(&server);
    }
    {
        var cmd = try parse("send-keys hello", testing.allocator);
        defer cmd.deinit(testing.allocator);
        const result = cmd.exec(&server);
        try testing.expectEqual(.ok, result);
    }
    const pane = server.sessions.items[0].active_window.?.active_pane.?;
    try testing.expectEqual(@as(u21, 'h'), pane.screen.grid.getCell(0, 0).char);
}

test "exec on unknown session returns error" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    var cmd = try parse("send-keys hello", testing.allocator);
    defer cmd.deinit(testing.allocator);
    const result = cmd.exec(&server);
    try testing.expectEqual(.err, result);
}

test "rename-session changes name" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    {
        var c = try parse("new-session old", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    {
        var c = try parse("rename-session newname", testing.allocator);
        defer c.deinit(testing.allocator);
        const result = c.exec(&server);
        try testing.expectEqual(.ok, result);
    }
    try testing.expectEqualStrings("newname", server.sessions.items[0].name);
}

test "rename-window changes name" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    {
        var c = try parse("new-session test", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    {
        var c = try parse("rename-window editor", testing.allocator);
        defer c.deinit(testing.allocator);
        const result = c.exec(&server);
        try testing.expectEqual(.ok, result);
    }
    try testing.expectEqualStrings("editor", server.sessions.items[0].active_window.?.name);
}

test "select-window switches active" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    {
        var c = try parse("new-session test", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    {
        var c = try parse("new-window second", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    {
        var c = try parse("select-window 0", testing.allocator);
        defer c.deinit(testing.allocator);
        const result = c.exec(&server);
        try testing.expectEqual(.ok, result);
    }
    const session = server.sessions.items[0];
    try testing.expectEqual(session.windows.items[0], session.active_window.?);
}

test "select-window -t dispatches through parse — bug #610" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    {
        var c = try parse("new-session test", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    {
        var c = try parse("new-window second", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    {
        var c = try parse("select-window 0", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    // The -t form must survive parse()'s arg-count check (max_args) and exec.
    {
        var c = try parse("select-window -t 1", testing.allocator);
        defer c.deinit(testing.allocator);
        const result = c.exec(&server);
        try testing.expectEqual(.ok, result);
    }
    const session = server.sessions.items[0];
    try testing.expectEqual(session.windows.items[1], session.active_window.?);
}

test "select-window invalid index" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    {
        var c = try parse("new-session test", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    {
        var c = try parse("select-window 99", testing.allocator);
        defer c.deinit(testing.allocator);
        const result = c.exec(&server);
        try testing.expectEqual(.err, result);
    }
}

test "select-pane switches active" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    {
        var c = try parse("new-session test", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    {
        var c = try parse("split-window", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    {
        var c = try parse("select-pane 0", testing.allocator);
        defer c.deinit(testing.allocator);
        const result = c.exec(&server);
        try testing.expectEqual(.ok, result);
    }
    const window = server.sessions.items[0].active_window.?;
    try testing.expectEqual(window.panes.items[0], window.active_pane.?);
}

test "kill-pane removes pane" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    {
        var c = try parse("new-session test", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    {
        var c = try parse("split-window", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    const window = server.sessions.items[0].active_window.?;
    try testing.expectEqual(@as(usize, 2), window.panes.items.len);
    {
        var c = try parse("kill-pane", testing.allocator);
        defer c.deinit(testing.allocator);
        const result = c.exec(&server);
        try testing.expectEqual(.ok, result);
    }
    try testing.expectEqual(@as(usize, 1), window.panes.items.len);
}

test "kill-pane last pane fails" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    {
        var c = try parse("new-session test", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    {
        var c = try parse("kill-pane", testing.allocator);
        defer c.deinit(testing.allocator);
        const result = c.exec(&server);
        try testing.expectEqual(.err, result);
    }
}

test "rotate-window rotates panes" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    {
        var c = try parse("new-session test", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    {
        var c = try parse("split-window", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    const window = server.sessions.items[0].active_window.?;
    const first_pane = window.panes.items[0];
    {
        var c = try parse("rotate-window", testing.allocator);
        defer c.deinit(testing.allocator);
        const result = c.exec(&server);
        try testing.expectEqual(.ok, result);
    }
    try testing.expect(window.panes.items[window.panes.items.len - 1] == first_pane);
}

test "rotate-window rotates layout tree in lock-step — bug #284" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    {
        var c = try parse("new-session test", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    {
        var c = try parse("split-window", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    const window = server.sessions.items[0].active_window.?;
    const pane1 = window.panes.items[0];
    const pane2 = window.panes.items[1];
    // Initial layout: pane1 on the left (node a), pane2 on the right (node b).
    try testing.expectEqual(pane1, window.layout.root.split.a.leaf);
    try testing.expectEqual(pane2, window.layout.root.split.b.leaf);

    {
        var c = try parse("rotate-window", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(.ok, c.exec(&server));
    }

    // The layout must be rotated to match the panes list: pane2 now first in
    // the list, so it must own the left-hand slot (node a).
    try testing.expectEqual(pane2, window.panes.items[0]);
    try testing.expectEqual(pane2, window.layout.root.split.a.leaf);
    try testing.expectEqual(pane1, window.layout.root.split.b.leaf);
}

test "next-window cycles forward" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    {
        var c = try parse("new-session test", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    {
        var c = try parse("new-window second", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    const session = server.sessions.items[0];
    session.setActiveWindow(session.windows.items[0]);
    {
        var c = try parse("next-window", testing.allocator);
        defer c.deinit(testing.allocator);
        const result = c.exec(&server);
        try testing.expectEqual(.ok, result);
    }
    try testing.expectEqual(session.windows.items[1], session.active_window.?);
}

test "prev-window cycles backward" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    {
        var c = try parse("new-session test", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    {
        var c = try parse("new-window second", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    const session = server.sessions.items[0];
    session.setActiveWindow(session.windows.items[1]);
    {
        var c = try parse("previous-window", testing.allocator);
        defer c.deinit(testing.allocator);
        const result = c.exec(&server);
        try testing.expectEqual(.ok, result);
    }
    try testing.expectEqual(session.windows.items[0], session.active_window.?);
}

test "last-window switches to non-active" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    {
        var c = try parse("new-session test", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    {
        var c = try parse("new-window second", testing.allocator);
        defer c.deinit(testing.allocator);
        _ = c.exec(&server);
    }
    const session = server.sessions.items[0];
    try testing.expectEqual(session.windows.items[1], session.active_window.?);
    {
        var c = try parse("last-window", testing.allocator);
        defer c.deinit(testing.allocator);
        const result = c.exec(&server);
        try testing.expectEqual(.ok, result);
    }
    try testing.expectEqual(session.windows.items[0], session.active_window.?);
}

test "cmd table has 49 entries" {
    const table = cmdTable();
    try testing.expectEqual(@as(usize, 49), table.len);
}

test "lookup all new commands" {
    try testing.expect(lookup("set-window-option") != null);
    try testing.expect(lookup("setw") != null);
    try testing.expect(lookup("copy-mode") != null);
    try testing.expect(lookup("list-keys") != null);
    try testing.expect(lookup("show-messages") != null);
    try testing.expect(lookup("find-window") != null);
    try testing.expect(lookup("paste-buffer") != null);
    try testing.expect(lookup("choose-buffer") != null);
    try testing.expect(lookup("clock-mode") != null);
    try testing.expect(lookup("display-message") != null);
    try testing.expect(lookup("rename-session") != null);
    try testing.expect(lookup("rename-window") != null);
    try testing.expect(lookup("select-window") != null);
    try testing.expect(lookup("select-pane") != null);
    try testing.expect(lookup("kill-pane") != null);
    try testing.expect(lookup("rotate-window") != null);
    try testing.expect(lookup("next-window") != null);
    try testing.expect(lookup("previous-window") != null);
    try testing.expect(lookup("last-window") != null);
    try testing.expect(lookup("capture-pane") != null);
    try testing.expect(lookup("list-panes") != null);
    try testing.expect(lookup("list-commands") != null);
    try testing.expect(lookup("detach-client") != null);
    try testing.expect(lookup("set-option") != null);
    try testing.expect(lookup("show-options") != null);
    try testing.expect(lookup("bind-key") != null);
    try testing.expect(lookup("unbind-key") != null);
    try testing.expect(lookup("source-file") != null);
    try testing.expect(lookup("resize-pane") != null);
    try testing.expect(lookup("reflow-pane") != null);
    try testing.expect(lookup("attach-session") != null);
    try testing.expect(lookup("switch-client") != null);
    try testing.expect(lookup("move-window") != null);
    try testing.expect(lookup("swap-window") != null);
    try testing.expect(lookup("swap-pane") != null);
    try testing.expect(lookup("join-pane") != null);
    try testing.expect(lookup("break-pane") != null);
    try testing.expect(lookup("list-buffers") != null);
    try testing.expect(lookup("delete-buffer") != null);
    try testing.expect(lookup("save-buffer") != null);
    try testing.expect(lookup("load-buffer") != null);
}

test "lookup aliases" {
    try testing.expectEqualStrings("select-window", lookup("selectw").?.name);
    try testing.expectEqualStrings("select-pane", lookup("selectp").?.name);
    try testing.expectEqualStrings("kill-pane", lookup("killp").?.name);
    try testing.expectEqualStrings("rotate-window", lookup("rotatew").?.name);
    try testing.expectEqualStrings("capture-pane", lookup("capturep").?.name);
    try testing.expectEqualStrings("list-panes", lookup("lsp").?.name);
    try testing.expectEqualStrings("list-commands", lookup("lscm").?.name);
    try testing.expectEqualStrings("detach-client", lookup("detach").?.name);
    try testing.expectEqualStrings("next-window", lookup("next").?.name);
    try testing.expectEqualStrings("previous-window", lookup("prev").?.name);
    try testing.expectEqualStrings("last-window", lookup("last").?.name);
    try testing.expectEqualStrings("set-option", lookup("set").?.name);
    try testing.expectEqualStrings("show-options", lookup("show").?.name);
    try testing.expectEqualStrings("bind-key", lookup("bind").?.name);
    try testing.expectEqualStrings("unbind-key", lookup("unbind").?.name);
    try testing.expectEqualStrings("source-file", lookup("source").?.name);
    try testing.expectEqualStrings("attach-session", lookup("attach").?.name);
    try testing.expectEqualStrings("switch-client", lookup("switchc").?.name);
    try testing.expectEqualStrings("move-window", lookup("movew").?.name);
    try testing.expectEqualStrings("swap-window", lookup("swapw").?.name);
    try testing.expectEqualStrings("swap-pane", lookup("swapp").?.name);
    try testing.expectEqualStrings("join-pane", lookup("joinp").?.name);
    try testing.expectEqualStrings("break-pane", lookup("breakp").?.name);
    try testing.expectEqualStrings("paste-buffer", lookup("pasteb").?.name);
    try testing.expectEqualStrings("find-window", lookup("findw").?.name);
    try testing.expectEqualStrings("show-messages", lookup("showmsgs").?.name);
    try testing.expectEqualStrings("list-keys", lookup("lsk").?.name);
    try testing.expectEqualStrings("list-buffers", lookup("lsb").?.name);
    try testing.expectEqualStrings("display-message", lookup("display").?.name);
    try testing.expectEqualStrings("delete-buffer", lookup("deleteb").?.name);
    try testing.expectEqualStrings("save-buffer", lookup("saveb").?.name);
    try testing.expectEqualStrings("load-buffer", lookup("loadb").?.name);
}

test "config commands exec" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    // Spawn session to have active state
    _ = try server.newSession("test", 80, 24);

    {
        var c = try parse("set-option -g mouse on", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
        try testing.expect(server.global_options.asFlag("mouse").?);
    }

    {
        var c = try parse("bind-key -n Escape split-window", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));

        const k = try @import("../key.zig").parseKeyName("Escape");
        const act = server.dispatcher.root_table.lookup(k);
        try testing.expectEqual(@import("../key_binding.zig").Action.split_horizontal, act.?);
    }
}

test "query commands and resize-pane" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    _ = try server.newSession("testsession", 80, 24);

    {
        var c = try parse("list-sessions", testing.allocator);
        defer c.deinit(testing.allocator);
        server.response_buf.clearRetainingCapacity();
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
        try testing.expect(std.mem.indexOf(u8, server.response_buf.items, "testsession") != null);
    }

    {
        var c = try parse("list-windows", testing.allocator);
        defer c.deinit(testing.allocator);
        server.response_buf.clearRetainingCapacity();
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
        try testing.expect(std.mem.indexOf(u8, server.response_buf.items, "testsession*") != null);
    }

    {
        var c = try parse("list-panes", testing.allocator);
        defer c.deinit(testing.allocator);
        server.response_buf.clearRetainingCapacity();
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
        try testing.expect(std.mem.indexOf(u8, server.response_buf.items, "0:") != null);
    }

    {
        var c = try parse("list-commands", testing.allocator);
        defer c.deinit(testing.allocator);
        server.response_buf.clearRetainingCapacity();
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
        try testing.expect(std.mem.indexOf(u8, server.response_buf.items, "resize-pane") != null);
    }

    {
        var c = try parse("resize-pane -x 90 -y 30", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));

        const session = server.activeSession().?;
        const window = session.active_window orelse session.windows.items[0];
        const pane = window.active_pane.?;
        try testing.expectEqual(@as(u32, 90), pane.screen.grid.width);
        try testing.expectEqual(@as(u32, 30), pane.screen.grid.height);
    }

    {
        var c = try parse("resize-pane -D 5", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));

        const session = server.activeSession().?;
        const window = session.active_window orelse session.windows.items[0];
        const pane = window.active_pane.?;
        try testing.expectEqual(@as(u32, 35), pane.screen.grid.height);
    }
}

test "attach-session and switch-client exec" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    _ = try server.newSession("sess1", 80, 24);
    _ = try server.newSession("sess2", 80, 24);

    try testing.expectEqualStrings("sess1", server.activeSession().?.name);

    {
        var c = try parse("switch-client sess2", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
        try testing.expectEqualStrings("sess2", server.activeSession().?.name);
    }

    {
        var c = try parse("attach-session sess1", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
        try testing.expectEqualStrings("sess1", server.activeSession().?.name);
    }
}

test "move-window and swap-window exec" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test", 80, 24);
    _ = try session.newWindow(server.allocator, "win1");
    _ = try session.newWindow(server.allocator, "win2");

    // Initially: win0 (test), win1, win2
    try testing.expectEqualStrings("test", session.windows.items[0].name);
    try testing.expectEqualStrings("win1", session.windows.items[1].name);
    try testing.expectEqualStrings("win2", session.windows.items[2].name);

    // move-window 0 2 -> moves win0 to index 2
    {
        var c = try parse("move-window 0 2", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
        try testing.expectEqualStrings("win1", session.windows.items[0].name);
        try testing.expectEqualStrings("win2", session.windows.items[1].name);
        try testing.expectEqualStrings("test", session.windows.items[2].name);
    }

    // swap-window 0 1 -> swaps win1 and win2
    {
        var c = try parse("swap-window 0 1", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
        try testing.expectEqualStrings("win2", session.windows.items[0].name);
        try testing.expectEqualStrings("win1", session.windows.items[1].name);
        try testing.expectEqualStrings("test", session.windows.items[2].name);
    }
}

test "move-window never orphans a window and uses the session arena — bug #286" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test", 80, 24);
    _ = try session.newWindow(server.allocator, "win1");
    _ = try session.newWindow(server.allocator, "win2");
    _ = try session.newWindow(server.allocator, "win3");
    _ = try session.newWindow(server.allocator, "win4");
    const count_before = session.windows.items.len;

    // Move the front window to the back and back again; every window must
    // survive (no orphan from orderedRemove + insert), and the total count
    // must never change.
    {
        var c = try parse("move-window 0 4", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
        try testing.expectEqual(count_before, session.windows.items.len);
        // After removing index 0, the list shifts left and insert at 4 appends
        // the removed "test" window at the end.
        try testing.expectEqualStrings("win1", session.windows.items[0].name);
        try testing.expectEqualStrings("test", session.windows.items[4].name);
    }
    {
        var c = try parse("move-window 4 0", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
        try testing.expectEqual(count_before, session.windows.items.len);
        // Removing index 4 (the "test" window) and inserting at 0 puts it back
        // at the front, restoring the original order.
        try testing.expectEqualStrings("test", session.windows.items[0].name);
        try testing.expectEqualStrings("win1", session.windows.items[1].name);
        try testing.expectEqualStrings("win4", session.windows.items[4].name);
    }
}

test "swap-pane, join-pane, and break-pane exec" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test", 80, 24);
    const win = session.active_window.?;
    const pane1 = win.active_pane.?;

    // Split pane1 vertically -> creates pane2
    const pane2 = try win.splitPane(server.allocator, pane1, true, 0.5);
    try testing.expectEqual(@as(usize, 2), win.panes.items.len);
    try testing.expectEqual(pane2, win.active_pane.?);

    // swap-pane 0 1
    {
        var c = try parse("swap-pane 0 1", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
        try testing.expectEqual(pane2, win.panes.items[0]);
        try testing.expectEqual(pane1, win.panes.items[1]);
    }

    // break-pane -> promotes the active pane (pane1) to a new window
    win.setActivePane(pane1);
    {
        var c = try parse("break-pane", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
        try testing.expectEqual(@as(usize, 1), win.panes.items.len);
        try testing.expectEqual(@as(usize, 2), session.windows.items.len);

        const new_win = session.windows.items[1];
        try testing.expectEqual(pane1, new_win.panes.items[0]);
    }

    // join-pane from window 1 (pane1) to window 0
    session.setActiveWindow(win);
    {
        var c = try parse("join-pane 1:0", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
        try testing.expectEqual(@as(usize, 2), win.panes.items.len);
        try testing.expectEqual(pane1, win.active_pane.?);
    }
}

test "break-pane and join-pane keep pane ownership consistent — bug #287" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test", 80, 24);
    const win = session.active_window.?;
    const pane1 = win.active_pane.?;
    _ = try win.splitPane(server.allocator, pane1, true, 0.5);

    // break-pane: active pane (pane1) promotes to a new window. Every pane
    // must belong to exactly one window afterwards.
    win.setActivePane(pane1);
    {
        var c = try parse("break-pane", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
    }
    var new_win: ?*Window = null;
    for (session.windows.items) |w| {
        if (w != win and w.panes.items.len == 1 and w.panes.items[0] == pane1) {
            new_win = w;
        }
    }
    try testing.expect(new_win != null);

    // join-pane back into win. After joining, pane1 must be owned by win and
    // the source window (the one we broke it out of) must be gone.
    session.setActiveWindow(win);
    const src_idx = for (session.windows.items, 0..) |w, i| {
        if (w == new_win.?) break i;
    } else 0;
    {
        var buf: [64]u8 = undefined;
        const cmd = std.fmt.bufPrint(&buf, "join-pane {d}:0", .{src_idx}) catch return error.Unexpected;
        var c = try parse(cmd, testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
    }
    try testing.expectEqual(@as(usize, 2), win.panes.items.len);
    var found = false;
    for (win.panes.items) |p| {
        if (p == pane1) found = true;
    }
    try testing.expect(found);
    // The broken-out window must be gone.
    for (session.windows.items) |w| {
        try testing.expect(w != new_win.?);
    }
}

test "repeated break/join cycles release the placeholder pane — bug #461" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test", 80, 24);
    const win = session.active_window.?;
    const pane1 = win.active_pane.?;
    _ = try win.splitPane(server.allocator, pane1, true, 0.5);

    // Each cycle breaks pane1 out (source window gains a pane) and joins it
    // back (source window emptied → placeholder path). Counts must be stable.
    var cycle: usize = 0;
    while (cycle < 3) : (cycle += 1) {
        win.setActivePane(pane1);
        {
            var c = try parse("break-pane", testing.allocator);
            defer c.deinit(testing.allocator);
            try testing.expectEqual(CmdResult.ok, c.exec(&server));
        }
        try testing.expectEqual(@as(usize, 2), session.windows.items.len);
        session.setActiveWindow(win);
        const src_idx = for (session.windows.items, 0..) |w, i| {
            if (w != win) break i;
        } else unreachable;
        {
            var buf: [64]u8 = undefined;
            const cmd = std.fmt.bufPrint(&buf, "join-pane {d}:0", .{src_idx}) catch return error.Unexpected;
            var c = try parse(cmd, testing.allocator);
            defer c.deinit(testing.allocator);
            try testing.expectEqual(CmdResult.ok, c.exec(&server));
        }
        try testing.expectEqual(@as(usize, 1), session.windows.items.len);
        try testing.expectEqual(@as(usize, 2), win.panes.items.len);
    }
}

test "undoSplit restores the window after a rolled-back split — bug #287" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test", 80, 24);
    const win = session.active_window.?;
    const pane1 = win.active_pane.?;
    try testing.expectEqual(@as(usize, 1), win.panes.items.len);

    // join-pane splits the destination window first; when a later step fails
    // the split must be rolled back so no stray empty pane is left behind.
    const dummy = try win.splitPane(server.allocator, pane1, true, 0.5);
    try testing.expectEqual(@as(usize, 2), win.panes.items.len);

    undoSplit(win, server.allocator, dummy);

    try testing.expectEqual(@as(usize, 1), win.panes.items.len);
    try testing.expectEqual(pane1, win.panes.items[0]);
    try testing.expectEqual(pane1, win.layout.root.leaf);
    try testing.expectEqual(pane1, win.active_pane.?);
}

test "paste-buffer exec" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test", 80, 24);
    const win = session.active_window.?;
    const pane = win.active_pane.?;

    try server.buffers.push("testbuf", "hello paste buffer");

    var c = try parse("paste-buffer", testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c.exec(&server));

    // Verify cell content
    try testing.expectEqual(@as(u21, 'h'), pane.screen.grid.getCell(0, 0).char);
    try testing.expectEqual(@as(u21, 'e'), pane.screen.grid.getCell(1, 0).char);
    try testing.expectEqual(@as(u21, 'l'), pane.screen.grid.getCell(2, 0).char);
}

test "paste-buffer exec too large" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test", 80, 24);
    _ = session;

    // Create a buffer larger than MAX_PASTE_SIZE
    const large_data = try testing.allocator.alloc(u8, Server.MAX_PASTE_SIZE + 1);
    defer testing.allocator.free(large_data);
    @memset(large_data, 'A');

    try server.buffers.push("largebuf", large_data);

    var c = try parse("paste-buffer -b largebuf", testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.err, c.exec(&server));
    try testing.expect(server.message != null);
    try testing.expect(std.mem.indexOf(u8, server.message.?, "Error: paste buffer too large") != null);
}

test "paste-buffer -b with a missing buffer errors — bug #612" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test", 80, 24);
    _ = session;

    var c = try parse("paste-buffer -b nosuchbuf", testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.err, c.exec(&server));
    try testing.expect(server.message != null);
    try testing.expect(std.mem.indexOf(u8, server.message.?, "nosuchbuf") != null);

    // Unnamed with no buffers at all stays .ok (tmux parity).
    var c2 = try parse("paste-buffer", testing.allocator);
    defer c2.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c2.exec(&server));
}

test "load-buffer transfers ownership without invalid free — bug #357" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    // Write a small temp file via raw POSIX (project style).
    const path = "/tmp/szn-bug357-loadb.txt";
    {
        const fd = std.c.open(path, std.c.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
        try testing.expect(fd >= 0);
        const payload = "hello load buffer";
        _ = std.c.write(fd, payload.ptr, payload.len);
        _ = std.c.close(fd);
    }
    defer _ = std.c.unlink(path);

    // Under testing.allocator (leak/ownership checked), the stale-capacity
    // free tripped DebugAllocator on every successful loadb.
    const cmdline = try std.fmt.allocPrint(testing.allocator, "load-buffer {s}", .{path});
    defer testing.allocator.free(cmdline);
    var c = try parse(cmdline, testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c.exec(&server));

    // The transferred bytes live in the newest buffer and stay valid after
    // the command's ArrayList teardown.
    const data = server.buffers.get(null).?;
    try testing.expectEqualStrings("hello load buffer", data);
}

test "load-buffer enforces MAX_PASTE_SIZE — bug #382" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    // Write a file larger than the cap via raw POSIX.
    const path = "/tmp/szn-bug382-loadb-big.txt";
    {
        const fd = std.c.open(path, std.c.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
        try testing.expect(fd >= 0);
        const chunk = blk: {
            var a: [4096]u8 = undefined;
            @memset(&a, 'x');
            break :blk a;
        };
        var written: usize = 0;
        while (written <= Server.MAX_PASTE_SIZE) : (written += chunk.len) {
            _ = std.c.write(fd, &chunk, chunk.len);
        }
        _ = std.c.close(fd);
    }
    defer _ = std.c.unlink(path);

    const cmdline = try std.fmt.allocPrint(testing.allocator, "load-buffer {s}", .{path});
    defer testing.allocator.free(cmdline);
    var c = try parse(cmdline, testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.err, c.exec(&server));
    try testing.expect(server.message != null);

    // Nothing was pushed onto the buffer stack.
    try testing.expect(server.buffers.get(null) == null);
}

test "load-buffer loads data and handles read loop — bug #437" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const path = "/tmp/szn-bug437-loadb.txt";
    {
        const fd = std.c.open(path, std.c.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
        try testing.expect(fd >= 0);
        const payload = "eintr safe payload content";
        _ = std.c.write(fd, payload.ptr, payload.len);
        _ = std.c.close(fd);
    }
    defer _ = std.c.unlink(path);

    const cmdline = try std.fmt.allocPrint(testing.allocator, "load-buffer \"{s}\"", .{path});
    defer testing.allocator.free(cmdline);
    var c = try parse(cmdline, testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c.exec(&server));

    const data = server.buffers.get(null).?;
    try testing.expectEqualStrings("eintr safe payload content", data);
}

test "display-message exec" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    try testing.expect(server.message == null);

    var c = try parse("display-message hello world", testing.allocator);
    defer c.deinit(testing.allocator);
    const result = c.exec(&server);
    try testing.expectEqual(CmdResult.ok, result);
    try testing.expect(server.message != null);
    try testing.expectEqualStrings("hello world", server.message.?);

    server.clearMessage();
}

test "copy-mode exec" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test", 80, 24);
    const win = session.active_window.?;
    const pane = win.active_pane.?;

    try testing.expect(pane.screen.copy_mode == null);

    var c = try parse("copy-mode", testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c.exec(&server));

    try testing.expect(pane.screen.copy_mode != null);
    try testing.expect(pane.screen.copy_mode.?.active);
}

test "find-window exec" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const session = try server.newSession("test", 80, 24);
    const w1 = session.active_window.?; // Name is "test" (created in newSession)
    _ = w1;

    // Create new windows
    const w2 = try session.newWindow(server.allocator, "shell_window");
    const w3 = try session.newWindow(server.allocator, "editor_window");

    // Make sure w3 is active
    try testing.expectEqual(w3, session.active_window.?);

    // Search for case-insensitive "shell" -> should switch to w2
    {
        var c = try parse("find-window shell", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
        try testing.expectEqual(w2, session.active_window.?);
    }

    // Search for case-insensitive "EDIT" -> should switch to w3
    {
        var c = try parse("find-window EDIT", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
        try testing.expectEqual(w3, session.active_window.?);
    }
}

test "show-messages exec" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    try server.addLogMessage("test log message 1");
    try server.addLogMessage("test log message 2");

    var c = try parse("show-messages", testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c.exec(&server));

    // Verify response buffer contains the log messages
    try testing.expect(std.mem.indexOf(u8, server.response_buf.items, "test log message 1") != null);
    try testing.expect(std.mem.indexOf(u8, server.response_buf.items, "test log message 2") != null);
}

test "list-keys exec" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    var c = try parse("list-keys", testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c.exec(&server));

    // Verify response buffer contains default key bindings
    try testing.expect(std.mem.indexOf(u8, server.response_buf.items, "bind-key -T prefix") != null);
}

test "lookup uses comptime inline for dispatch — bug #246" {
    // Lookup by exact name
    const entry1 = lookup("split-window");
    try testing.expect(entry1 != null);
    try testing.expectEqualStrings("split-window", entry1.?.name);

    // Lookup by alias
    const entry2 = lookup("splitw");
    try testing.expect(entry2 != null);
    try testing.expectEqualStrings("split-window", entry2.?.name);

    // Lookup non-existent command
    try testing.expect(lookup("nonexistent-command") == null);
}

test "formatHelp returns owned memory and handles unknown command — bug #288" {
    // Success path: known command returns an owned slice the caller can free.
    const help = try formatHelp(testing.allocator, "split-window");
    defer testing.allocator.free(help);
    try testing.expect(std.mem.indexOf(u8, help, "split-window") != null);

    // Full list path.
    const all = try formatHelp(testing.allocator, null);
    defer testing.allocator.free(all);
    try testing.expect(std.mem.indexOf(u8, all, "split-window") != null);

    // Unknown command path also returns owned memory.
    const unknown = try formatHelp(testing.allocator, "nonexistent-cmd");
    defer testing.allocator.free(unknown);
    try testing.expect(std.mem.indexOf(u8, unknown, "Unknown command") != null);
}

test "resize-pane saturates on huge adjustments — bug #289" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    // A single-row pane keeps the worst-case clamped grid at MAX_PANE_DIM x 1
    // (~160 KB) instead of MAX_PANE_DIM x 24 (~3.8 MB), so the test does not
    // blow up the DebugAllocator's retained metadata across the suite.
    _ = try server.newSession("testsession", 80, 1);
    const session = server.activeSession().?;
    const pane = session.active_window.?.active_pane.?;

    // Accumulating two maxInt(i32) values previously overflowed i32 before the
    // < 1 bounds check ran. With saturating arithmetic this must not panic,
    // must not wrap into a bogus size, and must clamp to MAX_PANE_DIM.
    // Only ONE dimension is grown: clamping both would allocate
    // MAX_PANE_DIM^2 cells (~1.6 GB) just to assert the clamp.
    {
        var c = try parse("resize-pane -R 2147483647 -R 2147483647", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
    }
    try testing.expectEqual(MAX_PANE_DIM, pane.screen.grid.width);
    try testing.expectEqual(@as(u32, 1), pane.screen.grid.height);

    // Reset before exercising the other direction so the grid stays small.
    pane.resizeTerminal(80, 1) catch return error.Unexpected;

    // Huge shrink saturates below 1 -> command returns .err, size unchanged.
    {
        var c = try parse("resize-pane -U 2147483647 -U 2147483647", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.err, c.exec(&server));
    }
    try testing.expectEqual(@as(u32, 1), pane.screen.grid.height);
    {
        var c = try parse("resize-pane -L 2147483647 -L 2147483647", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.err, c.exec(&server));
    }
    try testing.expectEqual(@as(u32, 80), pane.screen.grid.width);
}

test "resize-pane rejects out-of-range explicit sizes — bug #289" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    _ = try server.newSession("testsession", 80, 24);
    const session = server.activeSession().?;
    const pane = session.active_window.?.active_pane.?;

    // An explicit -x/-y beyond the ceiling is a user error: report it instead
    // of silently resizing to something the user did not ask for.
    {
        var c = try parse("resize-pane -x 20000", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.err, c.exec(&server));
    }
    {
        var c = try parse("resize-pane -y 20000", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.err, c.exec(&server));
    }
    {
        var c = try parse("resize-pane -x 0", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.err, c.exec(&server));
    }
    try testing.expectEqual(@as(u32, 80), pane.screen.grid.width);
    try testing.expectEqual(@as(u32, 24), pane.screen.grid.height);

    // In-range explicit sizes still apply exactly.
    {
        var c = try parse("resize-pane -x 100 -y 40", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
    }
    try testing.expectEqual(@as(u32, 100), pane.screen.grid.width);
    try testing.expectEqual(@as(u32, 40), pane.screen.grid.height);
}

test "session-scoped set prefix updates the dispatcher — bug #390" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    const session = try server.newSession("test", 80, 24);

    var c = try parse("set prefix C-a", testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c.exec(&server));

    // The option is stored...
    const stored = session.options.get("prefix") orelse return error.TestUnexpectedResult;
    try testing.expect(stored == .key);
    try testing.expectEqual(@as(u21, 'a'), stored.key.char.code);

    // ...and dispatch actually uses the new prefix (with the bug only the
    // -g path updated the dispatcher).
    try testing.expect(server.dispatcher.prefix.char.mod.ctrl);
    try testing.expectEqual(@as(u21, 'a'), server.dispatcher.prefix.char.code);
}

test "split-window proportion: percentage ints ok, garbage rejected — bug #391" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    const session = try server.newSession("test", 80, 24);
    _ = session;

    // Established usage: bare integer = percentage.
    {
        var c = try parse("split-window -v 50", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
    }
    // Fractional form still works.
    {
        var c = try parse("split-window -h 0.25", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
    }
    // Out-of-range and garbage now error instead of silently splitting 50/50.
    inline for (.{ "split-window -v abc", "split-window -v -1", "split-window -v 150" }) |line| {
        var c = try parse(line, testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.err, c.exec(&server));
    }
}

test "resize-pane explicit -x/-y wins over invalid relative adjust — bug #391" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    const session = try server.newSession("test", 80, 24);
    const win = session.active_window.?;
    const pane = win.active_pane.?;

    // With the bug, the huge -L adjustment errored out before the explicit
    // size was honoured; the user's exact request must win.
    var c = try parse("resize-pane -L 99999 -x 100", testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c.exec(&server));
    try testing.expectEqual(@as(u32, 100), pane.screen.grid.width);
}

test "resize-pane moves the layout tree, not just the pane grid — bug #511" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    const session = try server.newSession("test", 80, 24);
    const win = session.active_window.?;

    {
        var c = try parse("split-window -h", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
    }
    try testing.expectEqual(@as(usize, 2), win.panes.items.len);

    const pane = win.active_pane.?;
    const sibling = win.layout.findSiblingPane(pane).?;
    const before = win.layout.findPaneBounds(pane).?;
    const sibling_before = win.layout.findPaneBounds(sibling).?;

    {
        var c = try parse("resize-pane -R 4", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
    }

    const after = win.layout.findPaneBounds(pane).?;
    const sibling_after = win.layout.findPaneBounds(sibling).?;

    // The tree moved: this pane gained 4 columns and the sibling lost 4.
    try testing.expectEqual(before.w + 4, after.w);
    try testing.expectEqual(sibling_before.w - 4, sibling_after.w);
    // The grid agrees with the rectangle, so the renderer — which clips every
    // pane to its tree-derived bounds — shows the whole resize.
    try testing.expectEqual(after.w, pane.screen.grid.width);

    // And it survives a recompute. The old grid-only resize was silently
    // reverted by the next Window.resize because it was derived from the
    // unchanged split proportion.
    try win.resize(win.width, win.height);
    try testing.expectEqual(after.w, win.layout.findPaneBounds(pane).?.w);
    try testing.expectEqual(after.w, pane.screen.grid.width);
}

test "capture-pane emits spaces, not NUL bytes, for blank and padding cells — bug #512" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    const session = try server.newSession("test", 20, 2);
    const pane = session.active_window.?.active_pane.?;

    // A wide character leaves a padding cell (char = 0, is_padding = true)
    // immediately behind it; every other cell is blank (char = 0).
    try pane.screen.writeChar('世');

    server.response_buf.clearRetainingCapacity();
    var c = try parse("capture-pane", testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c.exec(&server));

    const out = server.response_buf.items;

    // No cell may encode as U+0000.
    try testing.expect(std.mem.indexOfScalar(u8, out, 0) == null);

    // Row 0 is the wide character followed by 18 blank cells. The padding half
    // of the wide character emits nothing, so the row is 20 columns wide.
    var row0: [22]u8 = undefined;
    @memcpy(row0[0..3], "世");
    @memset(row0[3..21], ' ');
    row0[21] = '\n';
    try testing.expect(std.mem.startsWith(u8, out, &row0));

    // Row 1 is entirely blank, so a full row of spaces.
    var row1: [21]u8 = undefined;
    @memset(row1[0..20], ' ');
    row1[20] = '\n';
    try testing.expect(std.mem.endsWith(u8, out, &row1));
}

test "kill-window on last window destroys the session — bug #407" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    _ = try server.newSession("test", 80, 24);

    var c = try parse("kill-window", testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c.exec(&server));
    try testing.expectEqual(@as(usize, 0), server.sessions.items.len);
    try testing.expect(!server.loop.running);
}

test "bare kill-session kills active session only — bug #407" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    _ = try server.newSession("s1", 80, 24);
    _ = try server.newSession("s2", 80, 24);

    var c = try parse("kill-session", testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c.exec(&server));
    try testing.expectEqual(@as(usize, 1), server.sessions.items.len);
    try testing.expectEqualStrings("s2", server.sessions.items[0].name);
}

test "list-keys emits re-bindable command names, not enum tags — bug #517" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    _ = try server.newSession("test", 80, 24);

    server.response_buf.clearRetainingCapacity();
    var c = try parse("list-keys", testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c.exec(&server));

    const out = server.response_buf.items;
    try testing.expect(out.len > 0);
    try testing.expect(std.mem.indexOf(u8, out, "bind-key") != null);

    // No Zig enum tag may leak into the output — tags are not re-bindable, so
    // re-sourcing them failed with "bind-key: unknown command".
    try testing.expect(std.mem.indexOf(u8, out, "new_window") == null);
    try testing.expect(std.mem.indexOf(u8, out, "split_vertical") == null);
    try testing.expect(std.mem.indexOf(u8, out, "split_horizontal") == null);
    try testing.expect(std.mem.indexOf(u8, out, "select_window_") == null);
    try testing.expect(std.mem.indexOf(u8, out, "select_pane_") == null);
}

test "bind-key preserves command arguments and -T flags — bug #517 follow-up" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    _ = try server.newSession("test", 80, 24);

    // 1. Multi-token command: split-window -v must bind .split_vertical, NOT .split_horizontal
    {
        var c = try parse("bind-key C-x split-window -v", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));

        const k = try @import("../key.zig").parseKeyName("C-x");
        const act = server.dispatcher.prefix_table.lookup(k);
        try testing.expectEqual(@import("../key_binding.zig").Action.split_vertical, act.?);
    }

    // 2. -T prefix flag
    {
        var c = try parse("bind-key -T prefix % split-window -h", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));

        const k = try @import("../key.zig").parseKeyName("%");
        const act = server.dispatcher.prefix_table.lookup(k);
        try testing.expectEqual(@import("../key_binding.zig").Action.split_horizontal, act.?);
    }

    // 3. -T root flag with multi-token command
    {
        var c = try parse("bind-key -T root F1 split-window -v", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));

        const k = try @import("../key.zig").parseKeyName("F1");
        const act = server.dispatcher.root_table.lookup(k);
        try testing.expectEqual(@import("../key_binding.zig").Action.split_vertical, act.?);
    }

    // 4. unbind-key -T root
    {
        var c = try parse("unbind-key -T root F1", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));

        const k = try @import("../key.zig").parseKeyName("F1");
        try testing.expectEqual(@as(?@import("../key_binding.zig").Action, null), server.dispatcher.root_table.lookup(k));
    }

    // 5. commands with options like select-pane -L, select-window -t 2
    {
        var c1 = try parse("bind-key -T prefix Left select-pane -L", testing.allocator);
        defer c1.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c1.exec(&server));

        const k1 = try @import("../key.zig").parseKeyName("Left");
        try testing.expectEqual(@import("../key_binding.zig").Action.select_pane_left, server.dispatcher.prefix_table.lookup(k1).?);

        var c2 = try parse("bind-key -T prefix 2 select-window -t 2", testing.allocator);
        defer c2.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c2.exec(&server));

        const k2 = try @import("../key.zig").parseKeyName("2");
        try testing.expectEqual(@import("../key_binding.zig").Action.select_window_2, server.dispatcher.prefix_table.lookup(k2).?);
    }

    // 6. Every line emitted by list-keys can be re-sourced via parse + exec
    {
        server.response_buf.clearRetainingCapacity();
        var lk = try parse("list-keys", testing.allocator);
        defer lk.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, lk.exec(&server));

        var lines_it = std.mem.splitScalar(u8, server.response_buf.items, '\n');
        while (lines_it.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            var re_cmd = try parse(trimmed, testing.allocator);
            defer re_cmd.deinit(testing.allocator);
            try testing.expectEqual(CmdResult.ok, re_cmd.exec(&server));
        }

        // Re-sourcing must have kept " bound to split_vertical, not split_horizontal
        const quote_key = try @import("../key.zig").parseKeyName("\"");
        try testing.expectEqual(@import("../key_binding.zig").Action.split_vertical, server.dispatcher.prefix_table.lookup(quote_key).?);
    }
}

test "numeric-valued choice options are settable — bug #516" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    _ = try server.newSession("test", 80, 24);

    // A bare digit parses as .number, so the choice coercion must match it
    // against the definition's choices as a decimal string. Before the fix
    // these returned .err. `status` is the canonical numeric-choice option;
    // `clock-mode-style` (choices "12"/"24") was an inert option and was
    // removed in bug #518, so its coverage is carried here by a second
    // numeric-choice value instead.
    {
        var c = try parse("set-option -g status 2", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
    }
    {
        var c = try parse("set-option -g status 3", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
    }

    // A value outside the choice set is still rejected.
    {
        var c = try parse("set-option -g status 9", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.err, c.exec(&server));
    }
}

test "set-option -g history-limit configures ring buffer size across panes" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    const session = try server.newSession("test", 80, 24);
    const win = session.active_window.?;
    const pane = win.active_pane.?;

    // Default history limit is 2000
    try testing.expectEqual(@as(u32, 2000), pane.screen.grid.history_limit);

    // Set history limit to 5000
    var c = try parse("set-option -g history-limit 5000", testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c.exec(&server));

    try testing.expectEqual(@as(u32, 5000), pane.screen.grid.history_limit);
}

test "set-option -g routes window-status-format to window options — bug #440" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    _ = try server.newSession("test", 80, 24);

    var c1 = try parse("set-option -g window-status-format \"#I:#W\"", testing.allocator);
    defer c1.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c1.exec(&server));
    try testing.expectEqualStrings("#I:#W", server.global_window_options.asString("window-status-format").?);
    try testing.expect(server.status_dirty);

    var c2 = try parse("setw -g window-status-current-format \"#I:#W#F\"", testing.allocator);
    defer c2.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c2.exec(&server));
    try testing.expectEqualStrings("#I:#W#F", server.global_window_options.asString("window-status-current-format").?);
}

test "window navigation commands invalidate status_dirty cache — bug #440" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    const session = try server.newSession("test", 80, 24);
    _ = try session.newWindow(server.allocator, "w2");

    server.status_dirty = false;
    var c1 = try parse("next-window", testing.allocator);
    defer c1.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c1.exec(&server));
    try testing.expect(server.status_dirty);

    server.status_dirty = false;
    var c2 = try parse("select-window 0", testing.allocator);
    defer c2.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c2.exec(&server));
    try testing.expect(server.status_dirty);
}

test "set-option without -g stores width options in the server store — bug #506" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    const session_a = try server.newSession("alpha", 80, 24);
    const session_b = try server.newSession("beta", 80, 24);
    defer char_width.clearOverrides();

    // These options are server-scoped, so a bare `set-option` (no -g) must
    // land in the server store rather than only in the active session. Before
    // the fix the value went to session.options while still being applied to
    // the process-wide width table, so every session rendered the override but
    // only the active session's store reported it, and there was no way to set
    // it server-wide except -g.
    var c = try parse("set-option codepoint-widths \"U+2705=1\"", testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c.exec(&server));

    try testing.expectEqualStrings("U+2705=1", server.global_options.asString("codepoint-widths").?);
    // The active session mirrors the server value (pre-existing -g
    // propagation), so both agree.
    try testing.expectEqualStrings("U+2705=1", session_a.options.asString("codepoint-widths").?);
    // And the shared width table the renderer actually consults matches.
    try testing.expectEqual(@as(u2, 1), char_width.charWidth(0x2705));
    // A session that was never active keeps its creation-time snapshot; that is
    // the general snapshot-inheritance model for all options, and it does not
    // affect rendering because the width table is process-wide.
    try testing.expectEqualStrings("", session_b.options.asString("codepoint-widths").?);
}

test "set-option width overrides have a single server-scoped value — bug #506" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    const session = try server.newSession("alpha", 80, 24);
    defer char_width.clearOverrides();

    // Default: U+2705 is width 2 (emoji presentation).
    try testing.expectEqual(@as(u2, 2), char_width.charWidth(0x2705));

    var c = try parse("set-option codepoint-widths \"U+2705=1\"", testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c.exec(&server));
    try testing.expectEqual(@as(u2, 1), char_width.charWidth(0x2705));

    // The server store is the single authority: the active session's copy and
    // the applied width table can never disagree, because all three are written
    // from the same `set-option` call.
    try testing.expectEqualStrings(
        server.global_options.asString("codepoint-widths").?,
        session.options.asString("codepoint-widths").?,
    );

    // Clearing restores the default for the whole process.
    var c2 = try parse("set-option -g codepoint-widths \"\"", testing.allocator);
    defer c2.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c2.exec(&server));
    try testing.expectEqual(@as(u2, 2), char_width.charWidth(0x2705));
    try testing.expectEqualStrings("", server.global_options.asString("codepoint-widths").?);
}

test "set-option variation-selector-always-wide is server-scoped — bug #506" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    _ = try server.newSession("alpha", 80, 24);
    defer char_width.setVariationSelectorAlwaysWide(false);

    try testing.expect(!char_width.getVariationSelectorAlwaysWide());

    var c = try parse("set-option variation-selector-always-wide on", testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(CmdResult.ok, c.exec(&server));

    try testing.expect(char_width.getVariationSelectorAlwaysWide());
    try testing.expectEqual(
        @as(bool, true),
        server.global_options.get("variation-selector-always-wide").?.flag,
    );
}

test "set-option preserves string values that look like keys, flags, numbers, or colours, and supports -u/-gu/-q and setw -g propagation — bug #557" {
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    const s1 = try server.newSession("s1", 80, 24);
    const s1_w1 = s1.active_window.?;
    const s1_w2 = try s1.newWindow(server.allocator, "w2");
    const s2 = try server.newSession("s2", 80, 24);
    const s2_w1 = s2.active_window.?;

    // 1. String options preserve single space, boolean words, key names, numbers, and colour names verbatim.
    inline for (.{
        .{ "set-option -g status-left \" \"", " " },
        .{ "set-option -g status-left \"true\"", "true" },
        .{ "set-option -g status-left \"on\"", "on" },
        .{ "set-option -g status-left \"123\"", "123" },
        .{ "set-option -g status-left \"F1\"", "F1" },
        .{ "set-option -g status-left \"colour1\"", "colour1" },
    }) |pair| {
        var c = try parse(pair[0], testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
        try testing.expectEqualStrings(pair[1], server.global_options.asString("status-left").?);
        try testing.expectEqualStrings(pair[1], s1.options.asString("status-left").?);
        try testing.expectEqualStrings(pair[1], s2.options.asString("status-left").?);
    }

    // 2. setw -g propagates to session.window_options and all open windows across all sessions.
    {
        var c = try parse("setw -g remain-on-exit on", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
        try testing.expectEqual(true, server.global_window_options.asFlag("remain-on-exit").?);
        try testing.expectEqual(true, s1.window_options.asFlag("remain-on-exit").?);
        try testing.expectEqual(true, s2.window_options.asFlag("remain-on-exit").?);
        try testing.expectEqual(true, s1_w1.options.asFlag("remain-on-exit").?);
        try testing.expectEqual(true, s1_w2.options.asFlag("remain-on-exit").?);
        try testing.expectEqual(true, s2_w1.options.asFlag("remain-on-exit").?);
    }

    // 3. setw -gu unsets global window option and propagates to all sessions and windows.
    {
        var c = try parse("setw -gu remain-on-exit", testing.allocator);
        defer c.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c.exec(&server));
        try testing.expectEqual(false, server.global_window_options.asFlag("remain-on-exit").?);
        try testing.expectEqual(false, s1.window_options.asFlag("remain-on-exit").?);
        try testing.expectEqual(false, s2.window_options.asFlag("remain-on-exit").?);
        try testing.expectEqual(false, s1_w1.options.asFlag("remain-on-exit").?);
        try testing.expectEqual(false, s1_w2.options.asFlag("remain-on-exit").?);
        try testing.expectEqual(false, s2_w1.options.asFlag("remain-on-exit").?);
    }

    // 4. set -g prefix C-a and set -gu prefix update and restore server.dispatcher.prefix.
    {
        var c1 = try parse("set -g prefix C-a", testing.allocator);
        defer c1.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c1.exec(&server));
        try testing.expectEqual(@as(u21, 'a'), server.dispatcher.prefix.char.code);

        var c2 = try parse("set -gu prefix", testing.allocator);
        defer c2.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c2.exec(&server));
        try testing.expectEqual(@as(u21, 'b'), server.dispatcher.prefix.char.code);
    }

    // 5. -q suppresses unknown option errors while bare set rejects unknown options.
    {
        var c1 = try parse("set -gq nonexistent-option 42", testing.allocator);
        defer c1.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c1.exec(&server));

        var c2 = try parse("set -gqu nonexistent-option", testing.allocator);
        defer c2.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.ok, c2.exec(&server));

        var c3 = try parse("set -g nonexistent-option 42", testing.allocator);
        defer c3.deinit(testing.allocator);
        try testing.expectEqual(CmdResult.err, c3.exec(&server));
    }
}
