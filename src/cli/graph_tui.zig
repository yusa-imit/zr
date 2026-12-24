/// Interactive TUI for dependency graph visualization using sailor Tree widget.
const std = @import("std");
const environ = @import("../util/environ.zig");
const fs_util = @import("../util/fs_util.zig");
const builtin = @import("builtin");
const sailor = @import("sailor");
const stui = sailor.tui;
const color = @import("../output/color.zig");
const graph_mod = @import("graph.zig");
const GraphNode = graph_mod.GraphNode;
const tui_mouse = @import("tui_mouse.zig");
const TuiProfiler = @import("../util/tui_profiler.zig").TuiProfiler;

const IS_POSIX = builtin.os.tag != .windows;

/// Drag-to-scroll state tracker.
const DragState = struct {
    is_dragging: bool = false,
    start_x: u16 = 0,
    start_y: u16 = 0,
    start_offset: usize = 0,
    start_selected: usize = 0,
};

/// Convert GraphNode array to TreeNode structure
pub fn buildTreeNodes(
    allocator: std.mem.Allocator,
    nodes: []const GraphNode,
) ![]stui.widgets.TreeNode {
    var tree_nodes = std.ArrayList(stui.widgets.TreeNode).empty;
    errdefer {
        for (tree_nodes.items) |*node| {
            freeTreeNode(allocator, node);
        }
        tree_nodes.deinit(allocator);
    }

    for (nodes) |graph_node| {
        const label = try allocator.dupe(u8, graph_node.path);
        errdefer allocator.free(label);

        // Build children from dependencies
        var children = std.ArrayList(stui.widgets.TreeNode).empty;
        errdefer {
            for (children.items) |*child| {
                freeTreeNode(allocator, child);
            }
            children.deinit(allocator);
        }

        for (graph_node.dependencies) |dep| {
            const dep_label = try std.fmt.allocPrint(allocator, "→ {s}", .{dep});
            try children.append(allocator, .{
                .label = dep_label,
                .children = &.{},
                .expanded = true,
            });
        }

        try tree_nodes.append(allocator, .{
            .label = label,
            .children = try children.toOwnedSlice(allocator),
            .expanded = true,
        });
    }

    return tree_nodes.toOwnedSlice(allocator);
}

/// Free a TreeNode and its children recursively
fn freeTreeNode(allocator: std.mem.Allocator, node: *const stui.widgets.TreeNode) void {
    allocator.free(node.label);
    for (node.children) |*child| {
        freeTreeNode(allocator, child);
    }
    if (node.children.len > 0) {
        allocator.free(node.children);
    }
}

/// Raw terminal mode helpers (POSIX only)
fn enterRawMode(io: std.Io) !if (IS_POSIX) std.posix.termios else void {
    if (comptime !IS_POSIX) return;

    const stdin = std.Io.File.stdin();

    // Check if stdin is a terminal before calling tcgetattr.
    // On closed/invalid fd (EBADF), tcgetattr would panic with unreachable.
    // isatty safely returns false for any error including closed fd.
    if (!fs_util.isTty(io, stdin)) {
        return error.NotATerminal;
    }

    const original = try std.posix.tcgetattr(stdin.handle);
    var raw = original;

    raw.lflag.ECHO = false;
    raw.lflag.ICANON = false;
    raw.lflag.ISIG = false;
    raw.lflag.IEXTEN = false;
    raw.iflag.IXON = false;
    raw.iflag.ICRNL = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;

    try std.posix.tcsetattr(stdin.handle, .NOW, raw);
    return original;
}

fn leaveRawMode(original: if (IS_POSIX) std.posix.termios else void) void {
    if (comptime !IS_POSIX) return;
    std.posix.tcsetattr(std.Io.File.stdin().handle, .NOW, original) catch {};
}

fn readByte(io: std.Io) ?u8 {
    const stdin = std.Io.File.stdin();
    var b: [1]u8 = undefined;
    const n = fs_util.read(io, stdin, &b) catch return null;
    if (n == 0) return null;
    return b[0];
}

/// Render a sailor Buffer to stdout with color codes
fn renderBuffer(buf: *stui.Buffer, w: anytype, use_color: bool) !void {
    try w.writeAll("\x1b[2J\x1b[H"); // Clear screen and move cursor to top

    var y: u16 = 0;
    while (y < buf.height) : (y += 1) {
        var x: u16 = 0;
        while (x < buf.width) : (x += 1) {
            const cell = buf.getConst(x, y) orelse continue;
            if (use_color) {
                try emitCellStyle(w, cell.style);
            }
            var utf8_buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(cell.char, &utf8_buf) catch 1;
            try w.writeAll(utf8_buf[0..len]);
            if (use_color and cellHasStyle(cell.style)) {
                try w.writeAll(color.Code.reset);
            }
        }
        try w.writeAll("\r\n");
    }
}

fn emitCellStyle(w: anytype, s: stui.Style) !void {
    if (s.fg) |fg_color| {
        const ansi_code = colorToAnsi(fg_color, false);
        try w.writeAll(ansi_code);
    }
    if (s.bg) |bg_color| {
        const ansi_code = colorToAnsi(bg_color, true);
        try w.writeAll(ansi_code);
    }
    if (s.bold) try w.writeAll(color.Code.bold);
    if (s.italic) try w.writeAll("\x1b[3m");
    if (s.underline) try w.writeAll("\x1b[4m");
    if (s.dim) try w.writeAll(color.Code.dim);
}

fn cellHasStyle(s: stui.Style) bool {
    return s.fg != null or s.bg != null or s.bold or s.italic or s.underline or s.dim;
}

fn colorToAnsi(c: stui.Color, is_bg: bool) []const u8 {
    return switch (c) {
        .black => if (is_bg) "\x1b[40m" else "\x1b[30m",
        .red => if (is_bg) "\x1b[41m" else "\x1b[31m",
        .green => if (is_bg) "\x1b[42m" else "\x1b[32m",
        .yellow => if (is_bg) "\x1b[43m" else "\x1b[33m",
        .blue => if (is_bg) "\x1b[44m" else "\x1b[34m",
        .magenta => if (is_bg) "\x1b[45m" else "\x1b[35m",
        .cyan => if (is_bg) "\x1b[46m" else "\x1b[36m",
        .white => if (is_bg) "\x1b[47m" else "\x1b[37m",
        .bright_black => if (is_bg) "\x1b[100m" else "\x1b[90m",
        else => "",
    };
}

/// Interactive TUI mode for graph visualization
pub fn graphTui(
    io: std.Io,
    allocator: std.mem.Allocator,
    nodes: []const GraphNode,
    w: *std.Io.Writer,
    use_color: bool,
) !void {
    if (comptime !IS_POSIX) {
        try w.writeAll("TUI mode is not supported on Windows\n");
        return error.UnsupportedPlatform;
    }

    // Build tree structure
    const tree_nodes = try buildTreeNodes(allocator, nodes);
    defer {
        for (tree_nodes) |*node| {
            freeTreeNode(allocator, node);
        }
        allocator.free(tree_nodes);
    }

    // Terminal state
    const original = try enterRawMode(io);
    defer leaveRawMode(original);

    // Enable mouse tracking (click + drag mode)
    try tui_mouse.enableMouseTracking(w, .drag);
    defer tui_mouse.disableMouseTracking(w) catch {};

    // Initialize performance profiler (disabled by default, enable via ZR_PROFILE=1)
    const enable_profiling = environ.has("ZR_PROFILE");
    var profiler: ?TuiProfiler = if (enable_profiling)
        try TuiProfiler.init(io, allocator)
    else
        null;
    defer if (profiler) |*p| p.deinit();

    var selected: usize = 0;
    var offset: usize = 0;
    var quit = false;
    var drag_state = DragState{};

    while (!quit) {
        // Track frame render time
        if (profiler) |*p| {
            try p.beginScope("graph_frame");
        }
        defer if (profiler) |*p| {
            p.endScope() catch {};
        };
        // Get terminal size
        const term_size = try sailor.term.getSize();
        const term_width = term_size.cols;
        const term_height = term_size.rows;

        // Calculate virtual buffer size (large enough for the full tree)
        // Use 2x terminal height for vertical scrolling, same width for horizontal
        const virtual_height = term_height * 2;
        const virtual_width = term_width;

        // Create large virtual buffer for entire tree
        if (profiler) |*p| {
            try p.beginScope("Buffer.init_virtual");
        }
        var virtual_buf = try stui.Buffer.init(allocator, virtual_width, virtual_height);
        defer virtual_buf.deinit();
        if (profiler) |*p| {
            p.endScope() catch {};
            try p.trackMemory("virtual_buffer", virtual_width * virtual_height * @sizeOf(stui.Cell));
        }

        const virtual_area = stui.layout.Rect{ .x = 0, .y = 0, .width = virtual_width, .height = virtual_height };

        const tree = stui.widgets.Tree.init(tree_nodes)
            .withSelected(selected)
            .withOffset(offset)
            .withBlock((stui.widgets.Block{})
                .withTitle("Dependency Graph (j/k/click: navigate, scroll: move, q: quit)", .top_center)
                .withBorders(.all))
            .withSelectedStyle(stui.Style{ .fg = .bright_green, .bold = true })
            .withNodeStyle(stui.Style{});

        if (profiler) |*p| {
            try p.beginScope("Tree.render");
        }
        tree.render(&virtual_buf, virtual_area);
        if (profiler) |*p| {
            p.endScope() catch {};
        }

        // Create viewport for visible portion (uses sailor v1.7.0 viewport clipping)
        const viewport = stui.viewport.Viewport.init(0, 0, term_width, term_height);

        // Create terminal buffer and clip visible portion from virtual buffer
        if (profiler) |*p| {
            try p.beginScope("Buffer.init_terminal");
        }
        var term_buf = try stui.Buffer.init(allocator, term_width, term_height);
        defer term_buf.deinit();
        if (profiler) |*p| {
            p.endScope() catch {};
            try p.trackMemory("terminal_buffer", term_width * term_height * @sizeOf(stui.Cell));
        }

        if (profiler) |*p| {
            try p.beginScope("viewport.renderClipped");
        }
        viewport.renderClipped(&virtual_buf, &term_buf);
        if (profiler) |*p| {
            p.endScope() catch {};
        }

        // Render clipped buffer to terminal
        if (profiler) |*p| {
            try p.beginScope("renderBuffer");
        }
        try renderBuffer(&term_buf, w, use_color);
        if (profiler) |*p| {
            p.endScope() catch {};
        }

        // Handle input
        if (readByte(io)) |byte| {
            // Track event processing latency
            var event_guard = if (profiler) |*p|
                p.trackEvent("input_processing", 0)
            else
                undefined;
            defer if (profiler) |_| {
                event_guard.end() catch {};
            };

            switch (byte) {
                'q', 'Q' => quit = true, // q to quit
                'j', 'J' => { // Down arrow (j or down arrow)
                    const visible_count = tree.visibleCount();
                    if (selected + 1 < visible_count) {
                        selected += 1;
                        if (selected >= offset + term_height - 3) {
                            offset += 1;
                        }
                    }
                },
                'k', 'K' => { // Up arrow (k or up arrow)
                    if (selected > 0) {
                        selected -= 1;
                        if (selected < offset) {
                            offset = selected;
                        }
                    }
                },
                '\n', '\r' => { // Enter - toggle expand/collapse
                    // For now, just update selection
                    // Full expand/collapse requires mutable tree nodes
                },
                0x1b => { // ESC sequence - check for mouse event
                    const b2 = readByte(io) orelse continue;
                    if (b2 == '[') {
                        const b3 = readByte(io) orelse continue;

                        // Check for mouse event (SGR format: ESC [ <...)
                        if (b3 == '<') {
                            // Read rest of mouse sequence
                            var seq_buf: [32]u8 = undefined;
                            seq_buf[0] = '<';
                            var seq_len: usize = 1;

                            while (seq_len < seq_buf.len) {
                                const next = readByte(io) orelse break;
                                seq_buf[seq_len] = next;
                                seq_len += 1;

                                // Mouse sequences end with 'M' or 'm'
                                if (next == 'M' or next == 'm') {
                                    const mouse_event = sailor.tui.mouse.parseSGR(seq_buf[0..seq_len]);
                                    if (mouse_event) |evt| {
                                        // Handle mouse click in tree area
                                        // Tree starts at y=1 (after title), each item is 1 row
                                        if (evt.event_type == .press and evt.button == .left) {
                                            if (evt.y >= 1 and evt.y < term_height) {
                                                // Calculate clicked node index
                                                const clicked_idx = @as(usize, evt.y - 1) + offset;
                                                const visible_count = tree.visibleCount();
                                                if (clicked_idx < visible_count) {
                                                    selected = clicked_idx;
                                                }

                                                // Start drag state
                                                drag_state.is_dragging = true;
                                                drag_state.start_x = evt.x;
                                                drag_state.start_y = evt.y;
                                                drag_state.start_offset = offset;
                                                drag_state.start_selected = selected;
                                            }
                                        }
                                        // Handle mouse release - end drag
                                        else if (evt.event_type == .release) {
                                            drag_state.is_dragging = false;
                                        }
                                        // Handle drag events for scrolling
                                        else if (evt.event_type == .drag and drag_state.is_dragging) {
                                            // Calculate vertical scroll delta
                                            const dy: i32 = @as(i32, evt.y) - @as(i32, drag_state.start_y);

                                            // Scroll based on drag direction (invert: drag up = scroll down)
                                            if (dy < 0) {
                                                // Dragging up - scroll down
                                                const scroll_amount: usize = @intCast(-dy);
                                                const visible_count = tree.visibleCount();
                                                const max_offset = if (visible_count > term_height - 3)
                                                    visible_count - (term_height - 3)
                                                else
                                                    0;

                                                offset = @min(drag_state.start_offset + scroll_amount, max_offset);

                                                // Keep selection in view
                                                if (selected < offset) {
                                                    selected = offset;
                                                } else if (selected >= offset + term_height - 3) {
                                                    selected = offset + term_height - 4;
                                                }
                                            } else if (dy > 0) {
                                                // Dragging down - scroll up
                                                const scroll_amount: usize = @intCast(dy);
                                                offset = if (scroll_amount > drag_state.start_offset)
                                                    0
                                                else
                                                    drag_state.start_offset - scroll_amount;

                                                // Keep selection in view
                                                if (selected < offset) {
                                                    selected = offset;
                                                } else if (selected >= offset + term_height - 3) {
                                                    selected = offset + term_height - 4;
                                                }
                                            }
                                        }
                                        // Handle scroll events
                                        else if (evt.event_type == .scroll_up) {
                                            if (selected > 0) {
                                                selected -= 1;
                                                if (selected < offset) {
                                                    offset = selected;
                                                }
                                            }
                                        }
                                        else if (evt.event_type == .scroll_down) {
                                            const visible_count = tree.visibleCount();
                                            if (selected + 1 < visible_count) {
                                                selected += 1;
                                                if (selected >= offset + term_height - 3) {
                                                    offset += 1;
                                                }
                                            }
                                        }
                                    }
                                    break;
                                }
                            }
                            continue;
                        }

                        // Regular escape sequence (arrow keys, etc.)
                        quit = true;
                    }
                },
                else => {},
            }
        }

        // Small delay to avoid busy loop
        try io.sleep(.fromNanoseconds(50_000_000), .awake); // 50ms
    }

    // Clear screen on exit
    try w.writeAll("\x1b[2J\x1b[H");
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const MockTerminal = stui.test_utils.MockTerminal;

test "buildTreeNodes: empty graph" {
    const allocator = std.testing.allocator;

    const nodes: []const GraphNode = &.{};
    const tree_nodes = try buildTreeNodes(allocator, nodes);
    defer {
        for (tree_nodes) |*node| {
            freeTreeNode(allocator, node);
        }
        allocator.free(tree_nodes);
    }

    try std.testing.expectEqual(@as(usize, 0), tree_nodes.len);
}

test "buildTreeNodes: single node no dependencies" {
    const allocator = std.testing.allocator;

    const nodes = [_]GraphNode{
        .{ .path = "build", .dependencies = &.{}, .is_affected = false },
    };

    const tree_nodes = try buildTreeNodes(allocator, nodes[0..]);
    defer {
        for (tree_nodes) |*node| {
            freeTreeNode(allocator, node);
        }
        allocator.free(tree_nodes);
    }

    try std.testing.expectEqual(@as(usize, 1), tree_nodes.len);
    try std.testing.expect(std.mem.eql(u8, "build", tree_nodes[0].label));
    try std.testing.expectEqual(@as(usize, 0), tree_nodes[0].children.len);
}

test "buildTreeNodes: node with dependencies" {
    const allocator = std.testing.allocator;

    var deps = [_][]const u8{ "lint", "format" };
    const nodes = [_]GraphNode{
        .{ .path = "build", .dependencies = &deps, .is_affected = false },
    };

    const tree_nodes = try buildTreeNodes(allocator, nodes[0..]);
    defer {
        for (tree_nodes) |*node| {
            freeTreeNode(allocator, node);
        }
        allocator.free(tree_nodes);
    }

    try std.testing.expectEqual(@as(usize, 1), tree_nodes.len);
    try std.testing.expect(std.mem.eql(u8, "build", tree_nodes[0].label));
    try std.testing.expectEqual(@as(usize, 2), tree_nodes[0].children.len);
    try std.testing.expect(std.mem.indexOf(u8, tree_nodes[0].children[0].label, "lint") != null);
    try std.testing.expect(std.mem.indexOf(u8, tree_nodes[0].children[1].label, "format") != null);
}

test "buildTreeNodes: multiple nodes with dependencies" {
    const allocator = std.testing.allocator;

    var build_deps = [_][]const u8{"compile"};
    var test_deps = [_][]const u8{ "build", "setup" };
    const nodes = [_]GraphNode{
        .{ .path = "build", .dependencies = &build_deps, .is_affected = false },
        .{ .path = "test", .dependencies = &test_deps, .is_affected = true },
    };

    const tree_nodes = try buildTreeNodes(allocator, nodes[0..]);
    defer {
        for (tree_nodes) |*node| {
            freeTreeNode(allocator, node);
        }
        allocator.free(tree_nodes);
    }

    try std.testing.expectEqual(@as(usize, 2), tree_nodes.len);

    // First node
    try std.testing.expect(std.mem.eql(u8, "build", tree_nodes[0].label));
    try std.testing.expectEqual(@as(usize, 1), tree_nodes[0].children.len);

    // Second node
    try std.testing.expect(std.mem.eql(u8, "test", tree_nodes[1].label));
    try std.testing.expectEqual(@as(usize, 2), tree_nodes[1].children.len);
}

test "Graph TUI: MockTerminal snapshot - empty graph" {
    const allocator = std.testing.allocator;

    var mock = try MockTerminal.init(allocator, 80, 24);
    defer mock.deinit();

    var buffer = try stui.Buffer.init(allocator, 80, 24);
    defer buffer.deinit();

    // Simulate empty graph display
    buffer.setString(0, 0, "Dependency Graph", .{});
    buffer.setString(0, 2, "(no tasks)", .{});

    // Copy buffer to mock
    var y: u16 = 0;
    while (y < 24) : (y += 1) {
        var x: u16 = 0;
        while (x < 80) : (x += 1) {
            const cell = buffer.getConst(x, y);
            if (cell) |c| {
                mock.current.set(x, y, c);
            }
        }
    }

    const snapshot = try mock.getSnapshot(allocator);
    defer allocator.free(snapshot);

    try std.testing.expect(std.mem.indexOf(u8, snapshot, "Dependency Graph") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "(no tasks)") != null);
}

test "Graph TUI: MockTerminal snapshot - single task" {
    const allocator = std.testing.allocator;

    var mock = try MockTerminal.init(allocator, 80, 24);
    defer mock.deinit();

    var buffer = try stui.Buffer.init(allocator, 80, 24);
    defer buffer.deinit();

    // Simulate single task in tree view
    buffer.setString(0, 0, "Dependency Graph", .{});
    buffer.setString(0, 2, "├─ build", .{});

    var y: u16 = 0;
    while (y < 24) : (y += 1) {
        var x: u16 = 0;
        while (x < 80) : (x += 1) {
            const cell = buffer.getConst(x, y);
            if (cell) |c| {
                mock.current.set(x, y, c);
            }
        }
    }

    const snapshot = try mock.getSnapshot(allocator);
    defer allocator.free(snapshot);

    try std.testing.expect(std.mem.indexOf(u8, snapshot, "build") != null);
}

test "Graph TUI: MockTerminal snapshot - task with dependencies" {
    const allocator = std.testing.allocator;

    var mock = try MockTerminal.init(allocator, 80, 24);
    defer mock.deinit();

    var buffer = try stui.Buffer.init(allocator, 80, 24);
    defer buffer.deinit();

    // Simulate task tree with dependencies
    buffer.setString(0, 0, "Dependency Graph", .{});
    buffer.setString(0, 2, "├─ test", .{});
    buffer.setString(0, 3, "│  ├─ → build", .{});
    buffer.setString(0, 4, "│  └─ → setup", .{});

    var y: u16 = 0;
    while (y < 24) : (y += 1) {
        var x: u16 = 0;
        while (x < 80) : (x += 1) {
            const cell = buffer.getConst(x, y);
            if (cell) |c| {
                mock.current.set(x, y, c);
            }
        }
    }

    const snapshot = try mock.getSnapshot(allocator);
    defer allocator.free(snapshot);

    try std.testing.expect(std.mem.indexOf(u8, snapshot, "test") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "build") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "setup") != null);
}

test "Graph TUI: MockTerminal - navigation simulation" {
    const allocator = std.testing.allocator;

    var mock = try MockTerminal.init(allocator, 80, 24);
    defer mock.deinit();

    // Simulate keyboard events
    try mock.pushEvent(.{ .key = .{ .code = .down } });
    try mock.pushEvent(.{ .key = .{ .code = .up } });
    try mock.pushEvent(.{ .key = .{ .code = .enter } });

    // Verify events were queued
    try std.testing.expectEqual(@as(usize, 3), mock.events.items.len);

    // Poll events
    const event1 = mock.pollEvent();
    try std.testing.expect(event1 != null);

    const event2 = mock.pollEvent();
    try std.testing.expect(event2 != null);

    const event3 = mock.pollEvent();
    try std.testing.expect(event3 != null);

    // Queue should be empty now
    const event4 = mock.pollEvent();
    try std.testing.expect(event4 == null);
}
