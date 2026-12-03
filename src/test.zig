const std = @import("std");

// Silence warn/info noise from regression tests that deliberately exercise
// error paths (POLLNVAL drop-registration, pty feed failures, ...). Declared
// FIRST so it runs before any other test: the default test-runner logger
// gates on std.testing.log_level (default .warn). Errors still print.
// Test-binary only; executables are unaffected.
fn quietLogs() void {
    std.testing.log_level = .err;
}

test "quiet logs" {
    quietLogs();
}

comptime {
    // Run the status-click hit-test tests early: they allocate a Server and
    // therefore need a fresh DebugAllocator budget (the full suite otherwise
    // exhausts the allocator's retained metadata before they run).
    _ = @import("status_click_test.zig");
    _ = @import("compat.zig");
    _ = @import("colour.zig");
    _ = @import("io.zig");
    _ = @import("grid.zig");
    _ = @import("hyperlink.zig");
    _ = @import("screen.zig");
    _ = @import("key.zig");
    _ = @import("window.zig");
    _ = @import("session.zig");
    _ = @import("layout.zig");
    _ = @import("options.zig");
    _ = @import("cfg.zig");
    _ = @import("format.zig");
    _ = @import("status.zig");
    _ = @import("thai.zig");
    _ = @import("key_binding.zig");
    _ = @import("mode_copy.zig");
    _ = @import("tty/tty.zig");
    _ = @import("tty/tty_key.zig");
    _ = @import("input.zig");
    _ = @import("server/protocol.zig");
    _ = @import("server/message_reader.zig");
    _ = @import("server/dispatch.zig");
    _ = @import("server/server.zig");
    _ = @import("server/socket.zig");
    _ = @import("server/loop.zig");
    _ = @import("cmd/cmd.zig");
    _ = @import("client/connect.zig");
    _ = @import("client/raw.zig");
    _ = @import("client/client.zig");
    _ = @import("server/pty.zig");
    _ = @import("server/render.zig");
    _ = @import("tty/fd_writer.zig");
    _ = @import("integration.zig");
    _ = @import("main.zig");
    _ = @import("buffer.zig");
    _ = @import("clock.zig");
    _ = @import("choose.zig");
}
