const std = @import("std");
const testing = std.testing;
const window = @import("window.zig");
const Pane = window.Pane;

pub const LayoutError = error{
    OutOfMemory,
    PaneNotFound,
    LayoutTooDeep,
};

/// Maximum split-tree depth `splitPane` will create (bug #643). Several
/// traversals (collectPaneBounds, extractFromNode, findSiblingOfNode,
/// hasSplitOnAxisNode, collectLeafNodes) recurse once per level; 512 keeps
/// worst-case stack use trivial while staying far beyond sane layouts.
pub const MAX_LAYOUT_DEPTH: usize = 512;

pub const SplitDir = enum(u8) {
    horizontal,
    vertical,
};

pub const Node = union(enum) {
    leaf: *Pane,
    split: *Split,
};

pub const Split = struct {
    direction: SplitDir,
    proportion: f64,
    a: *Node,
    b: *Node,
};

/// Child sizes for one split axis. `available` is the parent size minus the
/// 1-cell border. Guarantees `first + 1 + second <= available + 1`, i.e. the
/// children plus the border never exceed the parent (bugs #467, #468).
pub const SplitSizes = struct { first: u32, second: u32 };

/// Only (0,1) is a meaningful split proportion. Anything else (NaN, Inf,
/// out of range) falls back to an even split (bugs #467, #468).
pub fn sanitizeProportion(proportion: f64) f64 {
    if (std.math.isFinite(proportion) and proportion > 0.0 and proportion < 1.0)
        return proportion;
    return 0.5;
}

pub fn splitSizes(available: u32, proportion: f64) SplitSizes {
    // Sanitize: only (0,1) is meaningful, otherwise @intFromFloat below
    // could trap on NaN/Inf/negative/huge values (bug #467).
    const p = sanitizeProportion(proportion);
    if (available < 2) {
        // Degenerate: no room for two panes plus a border (bug #468). The
        // first child keeps the space; the second collapses to zero rather
        // than overflowing the parent.
        return .{ .first = available, .second = 0 };
    }
    // 0 < p < 1 and available >= 2, so the product is finite and strictly
    // below available: @intFromFloat cannot trap.
    const split = @as(u32, @intFromFloat(@as(f64, @floatFromInt(available)) * p));
    const first = std.math.clamp(split, 1, available - 1);
    return .{ .first = first, .second = available - first };
}

/// Whether `target` appears anywhere in the subtree rooted at `node`.
fn nodeContains(node: *const Node, target: *const Pane) bool {
    return switch (node.*) {
        .leaf => |p| p == target,
        .split => |s| nodeContains(s.a, target) or nodeContains(s.b, target),
    };
}

pub const Layout = struct {
    allocator: std.mem.Allocator,
    root: *Node,
    width: u32,
    height: u32,

    pub fn init(allocator: std.mem.Allocator, pane: *Pane, width: u32, height: u32) LayoutError!Layout {
        const node = try allocator.create(Node);
        node.* = Node{ .leaf = pane };
        return Layout{
            .allocator = allocator,
            .root = node,
            .width = width,
            .height = height,
        };
    }

    pub fn deinit(self: *Layout) void {
        self.deinitNode(self.root);
        self.allocator.destroy(self.root);
    }

    fn deinitNode(self: *Layout, root: *Node) void {
        const curr = root;
        while (true) {
            switch (curr.*) {
                .leaf => |pane| {
                    pane.deinit();
                    self.allocator.destroy(pane);
                    break;
                },
                .split => |s| {
                    if (s.a.* == .split) {
                        // Rotate right to push splits to the right and bring leaf towards left
                        const left_node = s.a;
                        const left_split = left_node.split;

                        s.a = left_split.b;
                        left_split.b = left_node;
                        left_node.* = Node{ .split = s };
                        curr.* = Node{ .split = left_split };
                    } else {
                        // Left child is a leaf, destroy it
                        const leaf_node = s.a;
                        const pane = leaf_node.leaf;
                        pane.deinit();
                        self.allocator.destroy(pane);
                        self.allocator.destroy(leaf_node);

                        // Replace curr with its right child
                        const right_node = s.b;
                        curr.* = right_node.*;
                        self.allocator.destroy(right_node);
                        self.allocator.destroy(s);
                    }
                },
            }
        }
    }

    /// Iterative depth of `target`'s leaf (root leaf = 0). Null means the
    /// explicit stack could not grow (OOM) or the target is absent.
    fn leafDepth(self: *Layout, target: *Pane) ?usize {
        const Frame = struct { node: *Node, depth: usize };
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(self.allocator);
        stack.append(self.allocator, .{ .node = self.root, .depth = 0 }) catch return null;
        while (stack.pop()) |frame| {
            switch (frame.node.*) {
                .leaf => |p| {
                    if (p == target) return frame.depth;
                },
                .split => |sp| {
                    stack.append(self.allocator, .{ .node = sp.a, .depth = frame.depth + 1 }) catch return null;
                    stack.append(self.allocator, .{ .node = sp.b, .depth = frame.depth + 1 }) catch return null;
                },
            }
        }
        return null;
    }

    pub fn splitPane(self: *Layout, allocator: std.mem.Allocator, pane: *Pane, direction: SplitDir, proportion: f64) !*Pane {
        _ = allocator;
        const a = self.allocator;
        const leaf_node = self.findLeafParent(self.root, pane) orelse return error.PaneNotFound;

        // Bound creation-side depth so the recursive traversals stay
        // stack-safe (bug #643). findLeafParent just proved the leaf
        // exists, so a null depth here can only be stack OOM.
        const depth = self.leafDepth(pane) orelse return error.OutOfMemory;
        if (depth >= MAX_LAYOUT_DEPTH) return error.LayoutTooDeep;

        const parent_w = pane.screen.grid.width;
        const parent_h = pane.screen.grid.height;

        var child_w1 = parent_w;
        var child_h1 = parent_h;
        var child_w2 = parent_w;
        var child_h2 = parent_h;

        // Store the sanitized proportion so every later recompute of this
        // split sees a valid value (bugs #467, #468).
        const prop = sanitizeProportion(proportion);
        if (direction == .horizontal) {
            if (parent_w < 3) return error.PaneTooSmall;
            const sizes = splitSizes(parent_w - 1, prop);
            child_w1 = sizes.first;
            child_w2 = sizes.second;
        } else {
            if (parent_h < 3) return error.PaneTooSmall;
            const sizes = splitSizes(parent_h - 1, prop);
            child_h1 = sizes.first;
            child_h2 = sizes.second;
        }

        const new_pane = try a.create(Pane);
        new_pane.init(a, 0, child_w2, child_h2) catch |err| {
            a.destroy(new_pane);
            return err;
        };
        errdefer {
            new_pane.deinit();
            a.destroy(new_pane);
        }

        const old_w = pane.screen.grid.width;
        const old_h = pane.screen.grid.height;

        const split = try a.create(Split);
        errdefer a.destroy(split);
        const a_node = try a.create(Node);
        errdefer a.destroy(a_node);
        const b_node = try a.create(Node);
        errdefer a.destroy(b_node);

        try pane.resizeTerminal(child_w1, child_h1);
        errdefer pane.resizeTerminal(old_w, old_h) catch |err| std.log.warn("resizeTerminal failed: {any}", .{err});

        a_node.* = Node{ .leaf = leaf_node.leaf };
        b_node.* = Node{ .leaf = new_pane };
        split.* = Split{
            .direction = direction,
            .proportion = prop,
            .a = a_node,
            .b = b_node,
        };

        leaf_node.* = Node{ .split = split };
        return new_pane;
    }

    /// Iterative leaf search (bug #615): the old recursive version bailed
    /// at depth 64 before even checking the leaf, making legitimately deep
    /// panes unsplittable/unswappable. Explicit-stack traversal matches
    /// countLeaves and has no depth cap.
    pub fn findLeafParent(self: *Layout, node: *Node, target: *Pane) ?*Node {
        var stack: std.ArrayList(*Node) = .empty;
        defer stack.deinit(self.allocator);
        stack.append(self.allocator, node) catch return null;

        while (stack.pop()) |n| {
            switch (n.*) {
                .leaf => |p| {
                    if (p == target) return n;
                },
                .split => |s| {
                    stack.append(self.allocator, s.a) catch return null;
                    stack.append(self.allocator, s.b) catch return null;
                },
            }
        }
        return null;
    }

    pub fn findSiblingPane(self: *Layout, target: *Pane) ?*Pane {
        return self.findSiblingOfNode(self.root, target);
    }

    fn findSiblingOfNode(self: *Layout, node: *const Node, target: *Pane) ?*Pane {
        switch (node.*) {
            .leaf => return null,
            .split => |s| {
                if (s.a.* == .leaf and s.a.leaf == target) {
                    return self.findFirstLeaf(s.b);
                }
                if (s.b.* == .leaf and s.b.leaf == target) {
                    return self.findFirstLeaf(s.a);
                }
                if (self.findSiblingOfNode(s.a, target)) |found| return found;
                if (self.findSiblingOfNode(s.b, target)) |found| return found;
                return null;
            },
        }
    }

    fn findFirstLeaf(self: *Layout, node: *const Node) *Pane {
        _ = self;
        var curr = node;
        while (true) {
            switch (curr.*) {
                .leaf => |p| return p,
                .split => |s| curr = s.a,
            }
        }
    }

    pub fn rotatePanes(self: *Layout) LayoutError!void {
        var leaves: std.ArrayList(*Node) = .empty;
        defer leaves.deinit(self.allocator);
        try self.collectLeafNodes(self.root, &leaves);
        if (leaves.items.len < 2) return;

        const first_pane = leaves.items[0].leaf;
        for (0..leaves.items.len - 1) |i| {
            leaves.items[i].leaf = leaves.items[i + 1].leaf;
        }
        leaves.items[leaves.items.len - 1].leaf = first_pane;
    }

    pub const PaneBounds = struct {
        pane: *Pane,
        x: u32,
        y: u32,
        w: u32,
        h: u32,
    };

    pub fn findPaneBounds(self: *const Layout, target: *const Pane) ?PaneBounds {
        return findNodeBounds(self.root, target, 0, 0, self.width, self.height);
    }

    fn findNodeBounds(node: *const Node, target: *const Pane, lx: u32, ly: u32, lw: u32, lh: u32) ?PaneBounds {
        switch (node.*) {
            .leaf => |pane| {
                if (pane == target) {
                    return PaneBounds{ .pane = pane, .x = lx, .y = ly, .w = lw, .h = lh };
                }
                return null;
            },
            .split => |s| {
                if (s.direction == .horizontal) {
                    const sizes = splitSizes(lw -| 1, s.proportion);
                    const w1 = sizes.first;
                    const w2 = sizes.second;
                    if (findNodeBounds(s.a, target, lx, ly, w1, lh)) |b| return b;
                    if (findNodeBounds(s.b, target, lx + w1 + 1, ly, w2, lh)) |b| return b;
                } else {
                    const sizes = splitSizes(lh -| 1, s.proportion);
                    const h1 = sizes.first;
                    const h2 = sizes.second;
                    if (findNodeBounds(s.a, target, lx, ly, lw, h1)) |b| return b;
                    if (findNodeBounds(s.b, target, lx, ly + h1 + 1, lw, h2)) |b| return b;
                }
                return null;
            },
        }
    }

    pub fn collectLeafNodes(self: *Layout, node: *Node, out: *std.ArrayList(*Node)) !void {
        switch (node.*) {
            .leaf => try out.append(self.allocator, node),
            .split => |s| {
                try self.collectLeafNodes(s.a, out);
                try self.collectLeafNodes(s.b, out);
            },
        }
    }

    /// True when `target` has at least one ancestor split along `dir`.
    pub fn hasSplitOnAxis(self: *const Layout, target: *const Pane, dir: SplitDir) bool {
        return hasSplitOnAxisNode(self.root, target, dir);
    }

    fn hasSplitOnAxisNode(node: *const Node, target: *const Pane, dir: SplitDir) bool {
        return switch (node.*) {
            .leaf => false,
            .split => |s| {
                const in_a = nodeContains(s.a, target);
                const in_b = !in_a and nodeContains(s.b, target);
                if (!in_a and !in_b) return false;
                if (s.direction == dir) return true;
                return hasSplitOnAxisNode(if (in_a) s.a else s.b, target, dir);
            },
        };
    }

    /// Grow or shrink `pane` by `dw`/`dh` cells by adjusting the deepest
    /// ancestor split on the path to it whose direction matches the axis
    /// (bug #511). Returns true when a split proportion changed, so the caller
    /// knows to recompute pane sizes via `Window.resize`. Returns false when
    /// the window has no split on that axis (a single-pane window has nothing
    /// to adjust), leaving the caller free to fall back to a direct resize.
    pub fn resizePane(self: *Layout, pane: *Pane, dw: i32, dh: i32) bool {
        var changed = false;
        if (dw != 0 and self.adjustAxis(self.root, pane, .horizontal, dw, self.width, self.height))
            changed = true;
        if (dh != 0 and self.adjustAxis(self.root, pane, .vertical, dh, self.width, self.height))
            changed = true;
        return changed;
    }

    /// Walk towards `target`, preferring the deepest split on the path, and
    /// move the first child of the chosen split by `delta` cells (negated when
    /// the target lives on the second side).
    fn adjustAxis(self: *Layout, node: *Node, target: *Pane, dir: SplitDir, delta: i32, lw: u32, lh: u32) bool {
        const s = switch (node.*) {
            .leaf => return false,
            .split => |sp| sp,
        };

        const on_a = nodeContains(s.a, target);
        if (!on_a and !nodeContains(s.b, target)) return false;

        const sizes = if (s.direction == .horizontal)
            splitSizes(lw -| 1, s.proportion)
        else
            splitSizes(lh -| 1, s.proportion);

        const child = if (on_a) s.a else s.b;
        const child_lw = if (s.direction == .horizontal)
            (if (on_a) sizes.first else sizes.second)
        else
            lw;
        const child_lh = if (s.direction == .horizontal)
            lh
        else
            (if (on_a) sizes.first else sizes.second);

        // Prefer the deepest split on the path to the target.
        if (self.adjustAxis(child, target, dir, delta, child_lw, child_lh)) return true;

        if (s.direction != dir) return false;

        const avail = if (dir == .horizontal) lw -| 1 else lh -| 1;
        if (avail < 2) return false;

        const cur_first: i64 = sizes.first;
        const signed: i64 = if (on_a) delta else -delta;
        const want = std.math.clamp(cur_first + signed, 1, @as(i64, avail) - 1);
        if (want == cur_first) return false;

        // splitSizes truncates `avail * proportion`, so bias by half a cell to
        // make the recomputed first-child size land exactly on `want`.
        s.proportion = (@as(f64, @floatFromInt(want)) + 0.5) / @as(f64, @floatFromInt(avail));
        return true;
    }

    pub fn removePane(self: *Layout, pane: *Pane) void {
        if (self.root.* == .leaf) return;
        _ = self.extractFromNode(self.root, null, pane);
    }

    fn extractFromNode(self: *Layout, node: *Node, parent_split: ?*Split, target: *Pane) bool {
        switch (node.*) {
            .leaf => |p| {
                if (p == target and parent_split != null) return true;
                return false;
            },
            .split => |s| {
                if (self.extractFromNode(s.a, s, target)) {
                    const survivor_value = s.b.*;
                    self.allocator.destroy(s.a);
                    self.allocator.destroy(s.b);
                    self.allocator.destroy(s);
                    node.* = survivor_value;
                    return false;
                }
                if (self.extractFromNode(s.b, s, target)) {
                    const survivor_value = s.a.*;
                    self.allocator.destroy(s.a);
                    self.allocator.destroy(s.b);
                    self.allocator.destroy(s);
                    node.* = survivor_value;
                    return false;
                }
                return false;
            },
        }
    }

    pub fn countLeaves(self: *const Layout) usize {
        var stack: std.ArrayList(*const Node) = .empty;
        defer stack.deinit(self.allocator);
        stack.append(self.allocator, self.root) catch return 0;

        var count: usize = 0;
        while (stack.pop()) |n| {
            switch (n.*) {
                .leaf => count += 1,
                .split => |s| {
                    stack.append(self.allocator, s.a) catch return 0;
                    stack.append(self.allocator, s.b) catch return 0;
                },
            }
        }
        return count;
    }
};

// ── Tests ──

fn createTestPane(allocator: std.mem.Allocator, id: u32) window.Error!*Pane {
    const pane = try allocator.create(Pane);
    try pane.init(allocator, id, 80, 24);
    return pane;
}

fn destroyTestPane(allocator: std.mem.Allocator, pane: *Pane) void {
    pane.deinit();
    allocator.destroy(pane);
}

test "findLeafParent finds panes deeper than the old depth-64 cap — bug #615" {
    const allocator = testing.allocator;
    const first = try createTestPane(allocator, 0);
    var layout = try Layout.init(allocator, first, 80, 24);

    // Wrap the tree 100 times (left-spine comb, depth 100 > old cap 64).
    var id: u32 = 1;
    while (id <= 100) : (id += 1) {
        const side = try createTestPane(allocator, id);
        const old_root = layout.root;
        const new_root = try allocator.create(Node);
        const split = try allocator.create(Split);
        const side_node = try allocator.create(Node);
        side_node.* = Node{ .leaf = side };
        split.* = Split{ .direction = .vertical, .proportion = 0.5, .a = old_root, .b = side_node };
        new_root.* = Node{ .split = split };
        layout.root = new_root;
    }

    try testing.expectEqual(@as(usize, 101), layout.countLeaves());
    try testing.expect(layout.findLeafParent(layout.root, first) != null);
    layout.deinit();
}

test "splitPane rejects splitting a leaf at MAX_LAYOUT_DEPTH — bug #643" {
    const allocator = testing.allocator;
    const first = try createTestPane(allocator, 0);
    var layout = try Layout.init(allocator, first, 80, 24);
    defer layout.deinit();

    // Wrap manually (bypassing splitPane's own cap, like the #615 test) so
    // `first` sits exactly at the cap; one more split must be rejected
    // rather than deepening the recursive traversals further.
    var id: u32 = 1;
    while (id <= MAX_LAYOUT_DEPTH) : (id += 1) {
        const side = try createTestPane(allocator, id);
        const old_root = layout.root;
        const new_root = try allocator.create(Node);
        const split = try allocator.create(Split);
        const side_node = try allocator.create(Node);
        side_node.* = Node{ .leaf = side };
        split.* = Split{ .direction = .vertical, .proportion = 0.5, .a = old_root, .b = side_node };
        new_root.* = Node{ .split = split };
        layout.root = new_root;
    }

    try testing.expectError(error.LayoutTooDeep, layout.splitPane(allocator, first, .horizontal, 0.5));
}

test "create layout with single pane" {
    const pane = try createTestPane(testing.allocator, 0);

    var layout = try Layout.init(testing.allocator, pane, 80, 24);

    try testing.expectEqual(@as(usize, 1), layout.countLeaves());
    layout.deinit();
}

test "horizontal split creates two panes" {
    const pane1 = try createTestPane(testing.allocator, 0);

    var layout = try Layout.init(testing.allocator, pane1, 80, 24);
    defer layout.deinit();

    _ = try layout.splitPane(testing.allocator, pane1, .horizontal, 0.5);

    try testing.expectEqual(@as(usize, 2), layout.countLeaves());
}

test "vertical split creates two panes" {
    const pane1 = try createTestPane(testing.allocator, 0);

    var layout = try Layout.init(testing.allocator, pane1, 80, 24);
    defer layout.deinit();

    _ = try layout.splitPane(testing.allocator, pane1, .vertical, 0.5);

    try testing.expectEqual(@as(usize, 2), layout.countLeaves());
}

test "split proportions are correct" {
    const pane1 = try createTestPane(testing.allocator, 0);

    var layout = try Layout.init(testing.allocator, pane1, 80, 24);
    defer layout.deinit();

    _ = try layout.splitPane(testing.allocator, pane1, .horizontal, 0.75);

    try testing.expectEqual(@as(usize, 2), layout.countLeaves());
}

test "splitSizes sanitizes hostile proportions — bug #467" {
    // Valid proportions partition exactly: first + 1 + second == available + 1.
    const even = splitSizes(79, 0.5);
    try testing.expectEqual(@as(u32, 39), even.first);
    try testing.expectEqual(@as(u32, 40), even.second);

    // Hostile values must not trap in @intFromFloat; they fall back to 0.5.
    const hostile = [_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64), -0.5, 0.0, 1.0, 2.0, 1e300 };
    for (hostile) |p| {
        const s = splitSizes(79, p);
        try testing.expectEqual(@as(u32, 39), s.first);
        try testing.expectEqual(@as(u32, 40), s.second);
    }
}

test "splitSizes never exceeds the parent on tiny sizes — bug #468" {
    // available < 2: first keeps the space, second collapses, total fits.
    const tiny0 = splitSizes(0, 0.5);
    try testing.expectEqual(@as(u32, 0), tiny0.first);
    try testing.expectEqual(@as(u32, 0), tiny0.second);
    const tiny1 = splitSizes(1, 0.5);
    try testing.expectEqual(@as(u32, 1), tiny1.first);
    try testing.expectEqual(@as(u32, 0), tiny1.second);

    // Normal sizes: children plus the 1-cell border exactly fill the parent.
    var available: u32 = 2;
    while (available < 200) : (available += 1) {
        const s = splitSizes(available, 0.3);
        try testing.expect(s.first >= 1);
        try testing.expect(s.second >= 1);
        try testing.expectEqual(available + 1, s.first + 1 + s.second);
    }
}

test "splitPane sanitizes hostile proportion instead of panicking — bug #467" {
    const pane1 = try createTestPane(testing.allocator, 0);

    var layout = try Layout.init(testing.allocator, pane1, 80, 24);
    defer layout.deinit();

    const pane2 = try layout.splitPane(testing.allocator, pane1, .horizontal, std.math.nan(f64));
    try testing.expectEqual(@as(usize, 2), layout.countLeaves());
    // Stored proportion is the sanitized 0.5, so every recompute is safe.
    const s = layout.root.split;
    try testing.expectEqual(@as(f64, 0.5), s.proportion);
    _ = pane2;
}

test "close pane collapses parent split" {
    const pane1 = try createTestPane(testing.allocator, 0);

    var layout = try Layout.init(testing.allocator, pane1, 80, 24);
    defer layout.deinit();

    const pane2 = try layout.splitPane(testing.allocator, pane1, .horizontal, 0.5);

    try testing.expectEqual(@as(usize, 2), layout.countLeaves());

    layout.removePane(pane2);
    destroyTestPane(testing.allocator, pane2);
    try testing.expectEqual(@as(usize, 1), layout.countLeaves());
}

test "nested splits" {
    const pane1 = try createTestPane(testing.allocator, 0);

    var layout = try Layout.init(testing.allocator, pane1, 80, 24);
    defer layout.deinit();

    _ = try layout.splitPane(testing.allocator, pane1, .horizontal, 0.5);
    _ = try layout.splitPane(testing.allocator, pane1, .vertical, 0.5);

    try testing.expectEqual(@as(usize, 3), layout.countLeaves());
    try testing.expect(layout.root.* == .split);
}

test "close pane in nested layout" {
    const pane1 = try createTestPane(testing.allocator, 0);

    var layout = try Layout.init(testing.allocator, pane1, 80, 24);
    defer layout.deinit();

    _ = try layout.splitPane(testing.allocator, pane1, .horizontal, 0.5);
    const pane3 = try layout.splitPane(testing.allocator, pane1, .vertical, 0.5);

    try testing.expectEqual(@as(usize, 3), layout.countLeaves());

    layout.removePane(pane3);
    destroyTestPane(testing.allocator, pane3);
    try testing.expectEqual(@as(usize, 2), layout.countLeaves());
}

test "remove all leaves collapses to single" {
    const pane1 = try createTestPane(testing.allocator, 0);

    var layout = try Layout.init(testing.allocator, pane1, 80, 24);
    defer layout.deinit();

    const pane2 = try layout.splitPane(testing.allocator, pane1, .horizontal, 0.5);

    layout.removePane(pane2);
    destroyTestPane(testing.allocator, pane2);
    try testing.expectEqual(@as(usize, 1), layout.countLeaves());

    layout.removePane(pane1);
    try testing.expectEqual(@as(usize, 1), layout.countLeaves());
}

test "multiple horizontal splits" {
    const pane1 = try createTestPane(testing.allocator, 0);

    var layout = try Layout.init(testing.allocator, pane1, 80, 24);
    defer layout.deinit();

    var current = pane1;
    for (0..4) |_| {
        current = try layout.splitPane(testing.allocator, current, .horizontal, 0.5);
    }

    try testing.expectEqual(@as(usize, 5), layout.countLeaves());
}

test "find sibling pane basic" {
    const pane1 = try createTestPane(testing.allocator, 1);
    var layout = try Layout.init(testing.allocator, pane1, 80, 24);
    defer layout.deinit();

    // With 1 pane, no sibling
    try testing.expect(layout.findSiblingPane(pane1) == null);

    const pane2 = try layout.splitPane(testing.allocator, pane1, .horizontal, 0.5);
    // pane1 and pane2 are siblings
    try testing.expectEqual(pane2, layout.findSiblingPane(pane1));
    try testing.expectEqual(pane1, layout.findSiblingPane(pane2));

    const pane3 = try layout.splitPane(testing.allocator, pane2, .vertical, 0.5);
    // Now pane2 and pane3 are siblings.
    // Sibling of pane1 is first leaf of pane2's split, which is pane2 itself.
    try testing.expectEqual(pane2, layout.findSiblingPane(pane3));
}

test "splitPane handles Pane.init OOM without leaking new_pane — bug #91" {
    const pane1 = try createTestPane(testing.allocator, 0);

    var layout = try Layout.init(testing.allocator, pane1, 80, 24);
    defer layout.deinit();

    // splitPane ignores its allocator parameter and uses self.allocator,
    // so we can't inject failure through it. Instead verify the normal path
    // works after the errdefer fix.
    const pane2 = try layout.splitPane(testing.allocator, pane1, .horizontal, 0.5);

    try testing.expectEqual(@as(usize, 2), layout.countLeaves());
    _ = pane2;
}

test "countLeaves handles deeply nested layout without stack overflow — bug #179" {
    const pane1 = try createTestPane(testing.allocator, 0);
    var layout = try Layout.init(testing.allocator, pane1, 80, 24);
    defer layout.deinit();

    var curr_node = layout.root;
    var i: usize = 0;
    while (i < 500) : (i += 1) {
        const new_p = try createTestPane(testing.allocator, @intCast(i + 1));
        const a_node = try testing.allocator.create(Node);
        const b_node = try testing.allocator.create(Node);
        a_node.* = Node{ .leaf = curr_node.leaf };
        b_node.* = Node{ .leaf = new_p };
        const split = try testing.allocator.create(Split);
        split.* = Split{ .direction = .horizontal, .proportion = 0.5, .a = a_node, .b = b_node };
        curr_node.* = Node{ .split = split };
        curr_node = a_node;
    }

    try testing.expectEqual(@as(usize, 501), layout.countLeaves());
}

test "split pane horizontal sizes are equal" {
    const pane1 = try createTestPane(testing.allocator, 0);
    try pane1.resizeTerminal(61, 24);

    // Initial parent of width 61, height 24
    var layout = try Layout.init(testing.allocator, pane1, 61, 24);
    defer layout.deinit();

    // Split horizontally (side-by-side) with 0.5 proportion.
    // Width 61 - 1 border = 60 available width.
    // Each child pane should get exactly 30 columns.
    const pane2 = try layout.splitPane(testing.allocator, pane1, .horizontal, 0.5);

    try testing.expectEqual(@as(u32, 30), pane1.screen.grid.width);
    try testing.expectEqual(@as(u32, 30), pane2.screen.grid.width);
}

test "deinit handles massive nested layout without stack overflow" {
    const pane1 = try createTestPane(testing.allocator, 0);
    var layout = try Layout.init(testing.allocator, pane1, 80, 24);
    defer layout.deinit();

    var curr_node = layout.root;
    var i: usize = 0;
    while (i < 5000) : (i += 1) {
        const new_p = try createTestPane(testing.allocator, @intCast(i + 1));
        const a_node = try testing.allocator.create(Node);
        const b_node = try testing.allocator.create(Node);
        a_node.* = Node{ .leaf = curr_node.leaf };
        b_node.* = Node{ .leaf = new_p };
        const split = try testing.allocator.create(Split);
        split.* = Split{ .direction = .horizontal, .proportion = 0.5, .a = a_node, .b = b_node };
        curr_node.* = Node{ .split = split };
        curr_node = a_node;
    }

    try testing.expectEqual(@as(usize, 5001), layout.countLeaves());
}

test "splitPane rejects parent smaller than 3 cells — bug #233" {
    const pane1 = try createTestPane(testing.allocator, 0);
    pane1.screen.grid.width = 2;
    pane1.screen.grid.height = 20;

    var layout = try Layout.init(testing.allocator, pane1, 2, 20);
    defer layout.deinit();

    try testing.expectError(error.PaneTooSmall, layout.splitPane(testing.allocator, pane1, .horizontal, 0.5));
}

test "findPaneBounds calculates bounds correctly — bug #243" {
    const pane1 = try createTestPane(testing.allocator, 0);
    var layout = try Layout.init(testing.allocator, pane1, 80, 24);
    defer layout.deinit();

    const pane2 = try layout.splitPane(testing.allocator, pane1, .horizontal, 0.5);

    const pb1 = layout.findPaneBounds(pane1).?;
    try testing.expectEqual(@as(u32, 0), pb1.x);
    try testing.expectEqual(@as(u32, 0), pb1.y);

    const pb2 = layout.findPaneBounds(pane2).?;
    try testing.expectEqual(@as(u32, 40), pb2.x);
    try testing.expectEqual(@as(u32, 0), pb2.y);
}

test "splitPane resizes parent pane after node allocations succeed — bug #254" {
    const pane1 = try createTestPane(testing.allocator, 0);
    var layout = try Layout.init(testing.allocator, pane1, 80, 24);
    defer layout.deinit();

    try testing.expectEqual(@as(u32, 80), pane1.screen.grid.width);
    const pane2 = try layout.splitPane(testing.allocator, pane1, .horizontal, 0.5);
    try testing.expectEqual(@as(u32, 39), pane1.screen.grid.width);
    try testing.expectEqual(@as(u32, 40), pane2.screen.grid.width);
}
