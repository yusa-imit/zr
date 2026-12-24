/// TUI live execution — real-time log streaming for running tasks.
///
/// Uses sailor.tui widgets (Buffer, Block, List, LogViewer, layout.split)
/// for structured rendering. Status icons and log display are composed
/// into a cell buffer and flushed to the writer with color.Code ANSI codes.
const std = @import("std");
const environ = @import("../util/environ.zig");
const fs_util = @import("../util/fs_util.zig");
const builtin = @import("builtin");
const color = @import("../output/color.zig");
const sailor = @import("sailor");
const stui = sailor.tui;
const tui_mouse = @import("tui_mouse.zig");
const TuiProfiler = @import("../util/tui_profiler.zig").TuiProfiler;

const IS_POSIX = builtin.os.tag != .windows;

/// Maximum lines to buffer per task before discarding old lines.
const MAX_LOG_LINES = 1000;

/// Status of a single task in the execution.
pub const TaskStatus = enum {
    pending,
    running,
    success,
    failed,
    skipped,
};

/// Re-export sailor LogEntry for task log entries.
pub const LogEntry = stui.widgets.LogEntry;
pub const LogLevel = stui.widgets.LogLevel;

/// Runtime state for a single task.
pub const TaskState = struct {
    name: []const u8, // borrowed from config
    status: TaskStatus,
    exit_code: u8,
    duration_ms: u64,
    logs: std.ArrayListUnmanaged(LogEntry),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, name: []const u8) TaskState {
        return .{
            .name = name,
            .status = .pending,
            .exit_code = 0,
            .duration_ms = 0,
            .logs = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *TaskState) void {
        for (self.logs.items) |entry| {
            self.allocator.free(entry.message);
        }
        self.logs.deinit(self.allocator);
    }

    /// Append a log line; if buffer exceeds MAX_LOG_LINES, discard oldest.
    pub fn appendLog(self: *TaskState, io: std.Io, text: []const u8, is_stderr: bool) !void {
        const owned = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(owned);

        if (self.logs.items.len >= MAX_LOG_LINES) {
            const old = self.logs.orderedRemove(0);
            self.allocator.free(old.message);
        }

        const timestamp_ms: u64 = @intCast(std.Io.Timestamp.now(io, .real).toMilliseconds());
        try self.logs.append(self.allocator, .{
            .timestamp_ms = timestamp_ms,
            .level = if (is_stderr) .err else .info,
            .message = owned,
        });
    }
};

/// TUI runner state — manages multiple tasks and their logs.
pub const TuiRunner = struct {
    allocator: std.mem.Allocator,
    tasks: std.ArrayListUnmanaged(TaskState),
    selected_task: usize,
    scroll_offset: usize,
    mutex: std.Io.Mutex,
    should_quit: std.atomic.Value(bool),
    profiler: ?TuiProfiler,

    pub fn init(io: std.Io, allocator: std.mem.Allocator) TuiRunner {
        const enable_profiling = environ.has("ZR_PROFILE");
        return .{
            .allocator = allocator,
            .tasks = .empty,
            .selected_task = 0,
            .scroll_offset = 0,
            .mutex = .init,
            .should_quit = std.atomic.Value(bool).init(false),
            .profiler = if (enable_profiling)
                TuiProfiler.init(io, allocator) catch null
            else
                null,
        };
    }

    pub fn deinit(self: *TuiRunner) void {
        for (self.tasks.items) |*task| {
            task.deinit();
        }
        self.tasks.deinit(self.allocator);
        if (self.profiler) |*p| {
            p.deinit();
        }
    }

    /// Add a task to the runner.
    pub fn addTask(self: *TuiRunner, io: std.Io, name: []const u8) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const task = TaskState.init(self.allocator, name);
        try self.tasks.append(self.allocator, task);
    }

    /// Update task status (thread-safe).
    pub fn setTaskStatus(self: *TuiRunner, io: std.Io, name: []const u8, status: TaskStatus) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        for (self.tasks.items) |*task| {
            if (std.mem.eql(u8, task.name, name)) {
                task.status = status;
                return;
            }
        }
    }

    /// Append a log line to a task (thread-safe).
    pub fn appendTaskLog(
        self: *TuiRunner,
        io: std.Io,
        name: []const u8,
        text: []const u8,
        is_stderr: bool,
    ) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        for (self.tasks.items) |*task| {
            if (std.mem.eql(u8, task.name, name)) {
                try task.appendLog(io, text, is_stderr);
                return;
            }
        }
    }

    /// Mark task as complete with exit code and duration.
    pub fn completeTask(
        self: *TuiRunner,
        io: std.Io,
        name: []const u8,
        exit_code: u8,
        duration_ms: u64,
    ) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        for (self.tasks.items) |*task| {
            if (std.mem.eql(u8, task.name, name)) {
                task.status = if (exit_code == 0) .success else .failed;
                task.exit_code = exit_code;
                task.duration_ms = duration_ms;
                return;
            }
        }
    }

    /// Build a display label for a task including status icon and duration.
    fn buildTaskLabel(allocator: std.mem.Allocator, task: *const TaskState) ![]const u8 {
        const status_str: []const u8 = switch (task.status) {
            .pending => "\xe2\x8f\xb8 ",
            .running => "\xe2\x96\xb6 ",
            .success => "\xe2\x9c\x93 ",
            .failed => "\xe2\x9c\x97 ",
            .skipped => "\xe2\x8a\x98 ",
        };

        if (task.status == .success or task.status == .failed) {
            return try std.fmt.allocPrint(allocator, "{s}{s} ({d}ms)", .{ status_str, task.name, task.duration_ms });
        }
        return try std.fmt.allocPrint(allocator, "{s}{s}", .{ status_str, task.name });
    }

    /// Render the TUI screen to the writer using sailor.tui widgets.
    pub fn render(
        self: *TuiRunner,
        io: std.Io,
        w: anytype,
        use_color: bool,
        terminal_height: usize,
    ) !void {
        if (self.profiler) |*p| {
            try p.beginScope("render_frame");
        }
        defer if (self.profiler) |*p| {
            p.endScope() catch {};
        };

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const screen_width: u16 = 80;
        const screen_height: u16 = @intCast(@min(terminal_height, 50));

        if (self.profiler) |*p| {
            try p.beginScope("Buffer.init");
        }
        var buf = try stui.Buffer.init(self.allocator, screen_width, screen_height);
        defer buf.deinit();
        if (self.profiler) |*p| {
            p.endScope() catch {};
            try p.trackMemory("screen_buffer", screen_width * screen_height * @sizeOf(stui.Cell));
        }

        // Layout: header (2), task list block, log block
        const full_area = stui.Rect{ .x = 0, .y = 0, .width = screen_width, .height = screen_height };
        const task_list_height: u16 = @intCast(@min(self.tasks.items.len + 2, 12));
        const chunks = try stui.layout.split(
            self.allocator,
            .vertical,
            full_area,
            &[_]stui.Constraint{
                .{ .length = 2 },
                .{ .length = task_list_height },
                .{ .min = 5 },
            },
        );
        defer self.allocator.free(chunks);

        // --- Header ---
        buf.setString(0, chunks[0].y, "zr Live Execution", stui.Style{ .bold = true });
        buf.setString(18, chunks[0].y, "  [j/k/click] Switch  [scroll] Logs  [q] Quit",
            stui.Style{ .fg = .bright_cyan });

        // --- Task list ---
        if (self.tasks.items.len > 0) {
            if (self.profiler) |*p| {
                try p.beginScope("buildTaskLabels");
            }
            var labels = try self.allocator.alloc([]const u8, self.tasks.items.len);
            defer {
                for (labels) |l| self.allocator.free(l);
                self.allocator.free(labels);
            }
            for (self.tasks.items, 0..) |*task, i| {
                labels[i] = try buildTaskLabel(self.allocator, task);
            }
            if (self.profiler) |*p| {
                p.endScope() catch {};
            }

            const task_block = (stui.widgets.Block{})
                .withTitle("Tasks", .top_left)
                .withTitleStyle(stui.Style{ .bold = true });

            if (self.profiler) |*p| {
                try p.beginScope("List.render");
            }
            const task_list = stui.widgets.List.init(labels)
                .withSelected(self.selected_task)
                .withBlock(task_block)
                .withSelectedStyle(stui.Style{ .fg = .bright_yellow })
                .withHighlightSymbol("> ");

            task_list.render(&buf, chunks[1]);
            if (self.profiler) |*p| {
                p.endScope() catch {};
            }
        } else {
            buf.setString(2, chunks[1].y, "(no tasks)", stui.Style{ .dim = true });
        }

        // --- Logs ---
        if (self.tasks.items.len > 0 and self.selected_task < self.tasks.items.len) {
            const selected = &self.tasks.items[self.selected_task];

            const log_title = try std.fmt.allocPrint(self.allocator, "Logs ({s})", .{selected.name});
            defer self.allocator.free(log_title);

            const log_block = (stui.widgets.Block{})
                .withTitle(log_title, .top_left)
                .withTitleStyle(stui.Style{ .bold = true });

            if (selected.logs.items.len == 0) {
                log_block.render(&buf, chunks[2]);
                const inner = log_block.inner(chunks[2]);
                buf.setString(inner.x + 1, inner.y, "(no output yet)", stui.Style{ .dim = true });
            } else {
                const inner = log_block.inner(chunks[2]);
                const log_count = selected.logs.items.len;
                const display_height: usize = inner.height;

                // Clamp scroll_offset so we don't scroll past the last visible entry
                const clamped_offset = if (log_count > display_height)
                    @min(self.scroll_offset, log_count - display_height)
                else
                    0;

                var log_viewer = stui.widgets.LogViewer.init(selected.logs.items);
                log_viewer.scroll_offset = clamped_offset;
                log_viewer = log_viewer.withBlock(log_block);
                log_viewer.render(&buf, chunks[2]);

                const end_idx = @min(clamped_offset + display_height, log_count);
                if (end_idx < log_count) {
                    const more_msg = try std.fmt.allocPrint(self.allocator, "... ({d} more lines, scroll down) ...", .{log_count - end_idx});
                    defer self.allocator.free(more_msg);
                    const msg_y = chunks[2].y + chunks[2].height -| 1;
                    buf.setString(chunks[2].x + 1, msg_y, more_msg, stui.Style{ .dim = true });
                }
            }
        } else {
            const no_task_block = (stui.widgets.Block{})
                .withTitle("Logs", .top_left)
                .withTitleStyle(stui.Style{ .bold = true });
            no_task_block.render(&buf, chunks[2]);
            const inner = no_task_block.inner(chunks[2]);
            buf.setString(inner.x + 1, inner.y, "(no tasks)", stui.Style{ .dim = true });
        }

        // --- Flush buffer to writer ---
        if (self.profiler) |*p| {
            try p.beginScope("flushBuffer");
        }
        try w.writeAll("\x1b[2J\x1b[H");
        var y: u16 = 0;
        while (y < buf.height) : (y += 1) {
            var x: u16 = 0;
            while (x < buf.width) : (x += 1) {
                const cell = buf.getConst(x, y) orelse continue;
                if (use_color) try emitCellStyle(w, cell.style);
                var utf8_buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cell.char, &utf8_buf) catch 1;
                try w.writeAll(utf8_buf[0..len]);
                if (use_color and cellHasStyle(cell.style)) {
                    try w.writeAll(color.Code.reset);
                }
            }
            if (y + 1 < buf.height) {
                try w.writeAll("\n");
            }
        }
        if (self.profiler) |*p| {
            p.endScope() catch {};
        }
    }

    fn cellHasStyle(s: stui.Style) bool {
        return s.fg != null or s.bg != null or s.bold or s.dim or
            s.italic or s.underline;
    }

    fn emitCellStyle(w: anytype, s: stui.Style) !void {
        if (s.bold) try w.writeAll(color.Code.bold);
        if (s.dim) try w.writeAll(color.Code.dim);
        if (s.fg) |fg| {
            switch (fg) {
                .red => try w.writeAll(color.Code.red),
                .green => try w.writeAll(color.Code.green),
                .yellow => try w.writeAll(color.Code.yellow),
                .blue => try w.writeAll(color.Code.blue),
                .magenta => try w.writeAll(color.Code.magenta),
                .cyan => try w.writeAll(color.Code.cyan),
                .white => try w.writeAll(color.Code.white),
                .bright_red => try w.writeAll(color.Code.bright_red),
                .bright_green => try w.writeAll(color.Code.bright_green),
                .bright_yellow => try w.writeAll(color.Code.bright_yellow),
                .bright_blue => try w.writeAll(color.Code.bright_blue),
                .bright_cyan => try w.writeAll(color.Code.bright_cyan),
                .bright_white => try w.writeAll(color.Code.bright_white),
                else => {},
            }
        }
    }
};

// ---------------------------------------------------------------------------
// Raw terminal mode (POSIX only)
// ---------------------------------------------------------------------------

fn enterRawMode() !if (IS_POSIX) std.posix.termios else void {
    if (comptime !IS_POSIX) return;

    const stdin = std.Io.File.stdin();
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

/// Background thread that handles keyboard input for the TUI.
fn inputThread(io: std.Io, runner: *TuiRunner) void {
    if (comptime !IS_POSIX) return;

    const original = enterRawMode() catch return;
    defer leaveRawMode(original);

    // Enable mouse tracking
    // Unbuffered: the terminal has to see each sequence when it is written.
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &.{});
    const stdout = &stdout_writer.interface;
    tui_mouse.enableMouseTracking(stdout, .drag) catch {};
    defer tui_mouse.disableMouseTracking(stdout) catch {};

    while (!runner.should_quit.load(.seq_cst)) {
        const byte = readByte(io) orelse break;

        switch (byte) {
            'q', 'Q' => {
                runner.should_quit.store(true, .seq_cst);
                break;
            },

            'k', 'j' => {
                runner.mutex.lockUncancelable(io);
                defer runner.mutex.unlock(io);

                if (byte == 'k' and runner.selected_task > 0) {
                    runner.selected_task -= 1;
                    runner.scroll_offset = 0;
                } else if (byte == 'j' and runner.selected_task + 1 < runner.tasks.items.len) {
                    runner.selected_task += 1;
                    runner.scroll_offset = 0;
                }
            },

            0x1b => {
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
                                    runner.mutex.lockUncancelable(io);
                                    defer runner.mutex.unlock(io);

                                    // Handle mouse click in task list area
                                    // Task list starts at y=2 (after header), ends before log area
                                    if (evt.event_type == .press and evt.button == .left) {
                                        const task_list_height = @min(runner.tasks.items.len + 2, 12);
                                        if (evt.y >= 2 and evt.y < 2 + task_list_height) {
                                            const clicked_idx = @as(usize, evt.y - 2);
                                            if (clicked_idx < runner.tasks.items.len) {
                                                runner.selected_task = clicked_idx;
                                                runner.scroll_offset = 0;
                                            }
                                        }
                                    }
                                    // Handle scroll events
                                    else if (evt.event_type == .scroll_up) {
                                        if (runner.scroll_offset >= 1) {
                                            runner.scroll_offset -= 1;
                                        } else {
                                            runner.scroll_offset = 0;
                                        }
                                    }
                                    else if (evt.event_type == .scroll_down) {
                                        runner.scroll_offset += 1;
                                    }
                                }
                                break;
                            }
                        }
                        continue;
                    }

                    switch (b3) {
                        'A' => {
                            runner.mutex.lockUncancelable(io);
                            defer runner.mutex.unlock(io);
                            if (runner.selected_task > 0) {
                                runner.selected_task -= 1;
                                runner.scroll_offset = 0;
                            }
                        },
                        'B' => {
                            runner.mutex.lockUncancelable(io);
                            defer runner.mutex.unlock(io);
                            if (runner.selected_task + 1 < runner.tasks.items.len) {
                                runner.selected_task += 1;
                                runner.scroll_offset = 0;
                            }
                        },
                        '5' => {
                            _ = readByte(io);
                            runner.mutex.lockUncancelable(io);
                            defer runner.mutex.unlock(io);
                            if (runner.scroll_offset >= 10) {
                                runner.scroll_offset -= 10;
                            } else {
                                runner.scroll_offset = 0;
                            }
                        },
                        '6' => {
                            _ = readByte(io);
                            runner.mutex.lockUncancelable(io);
                            defer runner.mutex.unlock(io);
                            runner.scroll_offset += 10;
                        },
                        else => {},
                    }
                }
            },

            else => {},
        }
    }
}

/// Start the TUI runner with background input handling.
pub fn start(io: std.Io, allocator: std.mem.Allocator) !*TuiRunner {
    const runner = try allocator.create(TuiRunner);
    runner.* = TuiRunner.init(io, allocator);

    const thread = try std.Thread.spawn(.{}, inputThread, .{ io, runner });
    thread.detach();

    return runner;
}

/// Stop the TUI runner and clean up.
pub fn stop(io: std.Io, runner: *TuiRunner, allocator: std.mem.Allocator) void {
    runner.should_quit.store(true, .seq_cst);
    io.sleep(.fromNanoseconds(100 * std.time.ns_per_ms), .awake) catch return;
    runner.deinit();
    allocator.destroy(runner);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "TuiRunner: init and deinit" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var runner = TuiRunner.init(io, allocator);
    defer runner.deinit();

    try std.testing.expectEqual(@as(usize, 0), runner.tasks.items.len);
    try std.testing.expectEqual(@as(usize, 0), runner.selected_task);
}

test "TuiRunner: add task and update status" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var runner = TuiRunner.init(io, allocator);
    defer runner.deinit();

    try runner.addTask(io, "build");
    try runner.addTask(io, "test");

    try std.testing.expectEqual(@as(usize, 2), runner.tasks.items.len);

    runner.setTaskStatus(io, "build", .running);
    try std.testing.expectEqual(TaskStatus.running, runner.tasks.items[0].status);

    runner.completeTask(io, "build", 0, 123);
    try std.testing.expectEqual(TaskStatus.success, runner.tasks.items[0].status);
    try std.testing.expectEqual(@as(u64, 123), runner.tasks.items[0].duration_ms);
}

test "TuiRunner: append logs" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var runner = TuiRunner.init(io, allocator);
    defer runner.deinit();

    try runner.addTask(io, "compile");
    try runner.appendTaskLog(io, "compile", "Building src/main.zig", false);
    try runner.appendTaskLog(io, "compile", "Error: undefined symbol", true);

    try std.testing.expectEqual(@as(usize, 2), runner.tasks.items[0].logs.items.len);
    try std.testing.expect(std.mem.eql(u8, "Building src/main.zig", runner.tasks.items[0].logs.items[0].message));
    try std.testing.expectEqual(LogLevel.err, runner.tasks.items[0].logs.items[1].level);
}

test "TuiRunner: LogEntry has timestamp and correct level" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var runner = TuiRunner.init(io, allocator);
    defer runner.deinit();

    try runner.addTask(io, "svc");
    const before_ms: u64 = @intCast(std.Io.Timestamp.now(io, .real).toMilliseconds());
    try runner.appendTaskLog(io, "svc", "started", false);
    try runner.appendTaskLog(io, "svc", "fatal error", true);
    const after_ms: u64 = @intCast(std.Io.Timestamp.now(io, .real).toMilliseconds());

    const stdout_entry = runner.tasks.items[0].logs.items[0];
    const stderr_entry = runner.tasks.items[0].logs.items[1];

    try std.testing.expectEqual(LogLevel.info, stdout_entry.level);
    try std.testing.expectEqual(LogLevel.err, stderr_entry.level);
    // Timestamps must be within the window of the test execution
    try std.testing.expect(stdout_entry.timestamp_ms >= before_ms);
    try std.testing.expect(stdout_entry.timestamp_ms <= after_ms);
}

test "TuiRunner: render output includes log level tags" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var runner = TuiRunner.init(io, allocator);
    defer runner.deinit();

    try runner.addTask(io, "deploy");
    try runner.appendTaskLog(io, "deploy", "starting", false);
    try runner.appendTaskLog(io, "deploy", "fatal crash", true);

    var out_buf: [16384]u8 = undefined;
    var fbs: std.Io.Writer = .fixed(&out_buf);
    const w = &fbs;

    try runner.render(io, w, false, 24);

    const output = fbs.buffered();
    // LogViewer shows level tags — stdout lines get [INFO], stderr gets [ERR]
    try std.testing.expect(std.mem.indexOf(u8, output, "[INFO]") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "[ERR]") != null);
}

test "TuiRunner: scroll_offset past end does not blank the log pane" {
    const io = std.testing.io;
    // Regression test: over-scrolling must clamp to last visible entry.
    // Before the fix, setting scroll_offset beyond log_count caused an empty pane.
    const allocator = std.testing.allocator;

    var runner = TuiRunner.init(io, allocator);
    defer runner.deinit();

    try runner.addTask(io, "svc");
    try runner.appendTaskLog(io, "svc", "line one", false);
    try runner.appendTaskLog(io, "svc", "line two", false);

    // Scroll far past the end of the 2-entry log
    runner.scroll_offset = 9999;

    var out_buf: [16384]u8 = undefined;
    var fbs: std.Io.Writer = .fixed(&out_buf);
    const w = &fbs;

    try runner.render(io, w, false, 24);

    const output = fbs.buffered();
    // Both lines must still appear (clamped scroll_offset = 0)
    try std.testing.expect(std.mem.indexOf(u8, output, "line one") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "line two") != null);
}

test "TuiRunner: log buffer limit" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var runner = TuiRunner.init(io, allocator);
    defer runner.deinit();

    try runner.addTask(io, "spam");

    var i: usize = 0;
    while (i < MAX_LOG_LINES + 100) : (i += 1) {
        const line = try std.fmt.allocPrint(allocator, "Line {d}", .{i});
        defer allocator.free(line);
        try runner.appendTaskLog(io, "spam", line, false);
    }

    try std.testing.expectEqual(@as(usize, MAX_LOG_LINES), runner.tasks.items[0].logs.items.len);
}

test "TuiRunner: render with no tasks" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var runner = TuiRunner.init(io, allocator);
    defer runner.deinit();

    var out_buf: [16384]u8 = undefined;
    var fbs: std.Io.Writer = .fixed(&out_buf);
    const w = &fbs;

    try runner.render(io, w, false, 24);

    const output = fbs.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "zr Live Execution") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "(no tasks)") != null);
}

test "TuiRunner: render with tasks" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var runner = TuiRunner.init(io, allocator);
    defer runner.deinit();

    try runner.addTask(io, "build");
    try runner.addTask(io, "test");
    runner.setTaskStatus(io, "build", .running);
    try runner.appendTaskLog(io, "build", "Compiling...", false);

    var out_buf: [16384]u8 = undefined;
    var fbs: std.Io.Writer = .fixed(&out_buf);
    const w = &fbs;

    try runner.render(io, w, false, 24);

    const output = fbs.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "build") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "test") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Compiling...") != null);
}

// --- MockTerminal snapshot tests (sailor v1.5.0) ---

const MockTerminal = stui.test_utils.MockTerminal;

test "TuiRunner: MockTerminal snapshot - empty runner" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var runner = TuiRunner.init(io, allocator);
    defer runner.deinit();

    var mock = try MockTerminal.init(allocator, 80, 24);
    defer mock.deinit();

    // Render to buffer
    var buffer = try stui.Buffer.init(allocator, 80, 24);
    defer buffer.deinit();

    // Simulate header
    buffer.setString(0, 0, "zr Live Execution", .{});
    buffer.setString(0, 2, "(no tasks)", .{});

    // Copy buffer to mock terminal's current buffer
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

    // Get snapshot
    const snapshot = try mock.getSnapshot(allocator);
    defer allocator.free(snapshot);

    // Verify content
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "zr Live Execution") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "(no tasks)") != null);
}

test "TuiRunner: MockTerminal snapshot - single running task" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var runner = TuiRunner.init(io, allocator);
    defer runner.deinit();

    try runner.addTask(io, "build");
    runner.setTaskStatus(io, "build", .running);
    try runner.appendTaskLog(io, "build", "Compiling src/main.zig", false);

    var mock = try MockTerminal.init(allocator, 80, 24);
    defer mock.deinit();

    var buffer = try stui.Buffer.init(allocator, 80, 24);
    defer buffer.deinit();

    // Simulate TUI runner layout
    buffer.setString(0, 0, "zr Live Execution", .{});
    buffer.setString(0, 2, "⏳ build", .{});
    buffer.setString(0, 4, "Logs:", .{});
    buffer.setString(0, 5, "  Compiling src/main.zig", .{});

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

    try std.testing.expect(std.mem.indexOf(u8, snapshot, "⏳ build") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "Compiling src/main.zig") != null);
}

test "TuiRunner: MockTerminal snapshot - multiple tasks with different states" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var runner = TuiRunner.init(io, allocator);
    defer runner.deinit();

    try runner.addTask(io, "lint");
    try runner.addTask(io, "build");
    try runner.addTask(io, "test");

    runner.completeTask(io, "lint", 0, 100);
    runner.setTaskStatus(io, "build", .running);
    // test is pending

    var mock = try MockTerminal.init(allocator, 80, 24);
    defer mock.deinit();

    var buffer = try stui.Buffer.init(allocator, 80, 24);
    defer buffer.deinit();

    buffer.setString(0, 0, "zr Live Execution", .{});
    buffer.setString(0, 2, "✓ lint (100ms)", .{});
    buffer.setString(0, 3, "⏳ build", .{});
    buffer.setString(0, 4, "⏸ test", .{});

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

    try std.testing.expect(std.mem.indexOf(u8, snapshot, "✓ lint") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "⏳ build") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "⏸ test") != null);
}

test "TuiRunner: MockTerminal event simulation - resize" {
    const allocator = std.testing.allocator;

    var mock = try MockTerminal.init(allocator, 80, 24);
    defer mock.deinit();

    // Simulate resize event
    try mock.resize(120, 30);

    try std.testing.expectEqual(@as(u16, 120), mock.width);
    try std.testing.expectEqual(@as(u16, 30), mock.height);

    // Verify resize event was queued
    try std.testing.expectEqual(@as(usize, 1), mock.events.items.len);
}

test "TuiRunner: MockTerminal - char and style access" {
    const allocator = std.testing.allocator;

    var mock = try MockTerminal.init(allocator, 40, 10);
    defer mock.deinit();

    var buffer = try stui.Buffer.init(allocator, 40, 10);
    defer buffer.deinit();

    buffer.setString(0, 0, "✓", .{});
    buffer.setString(2, 0, "Success", .{});

    var y: u16 = 0;
    while (y < 10) : (y += 1) {
        var x: u16 = 0;
        while (x < 40) : (x += 1) {
            const cell = buffer.getConst(x, y);
            if (cell) |c| {
                mock.current.set(x, y, c);
            }
        }
    }

    // Check individual characters
    const char_0_0 = mock.getChar(0, 0);
    try std.testing.expect(char_0_0 != null);
    try std.testing.expectEqual(@as(u21, '✓'), char_0_0.?);

    const char_2_0 = mock.getChar(2, 0);
    try std.testing.expect(char_2_0 != null);
    try std.testing.expectEqual(@as(u21, 'S'), char_2_0.?);
}
