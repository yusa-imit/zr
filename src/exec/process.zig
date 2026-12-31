const std = @import("std");
const subprocess = @import("../util/subprocess.zig");
const environ = @import("../util/environ.zig");
const fs_util = @import("../util/fs_util.zig");
const builtin = @import("builtin");
const process_tree = @import("../util/process_tree.zig");
const stdx = @import("../stdx.zig");

const assert = stdx.assert;

pub const ProcessError = error{
    SpawnFailed,
    WaitFailed,
    InvalidCommand,
    EnvSetupFailed,
} || std.mem.Allocator.Error;

pub const ProcessResult = struct {
    exit_code: u8,
    duration_ms: u64,
    success: bool,
    has_timed_out: bool = false,
};

/// The one of timeout(1).
const exit_code_of_timeout = 124;

/// Callback for streaming output lines.
pub const OutputCallback = *const fn (line: []const u8, is_stderr: bool, ctx: ?*anyopaque) void;

/// Most bytes buffered for one streamed output line. A child that prints without ever writing a
/// newline would otherwise grow the line buffer until the process runs out of memory.
const line_bytes_max: u32 = 1 << 20;

const EmitOptions = struct {
    /// Longest line held in memory; a longer one is delivered in pieces of this size.
    line_bytes_max: u32,
    is_stderr: bool,
    callback: OutputCallback,
    callback_ctx: ?*anyopaque,
};

/// Splits `chunk` into lines and delivers each complete line to the callback. `line_buf` carries
/// the unterminated tail between calls and never holds more than `options.line_bytes_max` bytes:
/// a line reaching that size is delivered early, as is the pending tail when an append cannot
/// allocate (the byte is lost, but the reader keeps draining the pipe so the child cannot block).
/// Precondition: `options.line_bytes_max > 0`.
fn emitLines(
    gpa: std.mem.Allocator,
    line_buf: *std.ArrayListUnmanaged(u8),
    chunk: []const u8,
    options: EmitOptions,
) void {
    assert(options.line_bytes_max > 0);
    assert(line_buf.items.len < options.line_bytes_max);
    defer assert(line_buf.items.len < options.line_bytes_max);

    for (chunk) |byte| {
        if (byte == '\n') {
            options.callback(line_buf.items, options.is_stderr, options.callback_ctx);
            line_buf.clearRetainingCapacity();
            continue;
        }
        line_buf.append(gpa, byte) catch {
            // Out of memory: deliver what is pending so memory is not needed to make progress.
            options.callback(line_buf.items, options.is_stderr, options.callback_ctx);
            line_buf.clearRetainingCapacity();
            continue;
        };
        if (line_buf.items.len == options.line_bytes_max) {
            options.callback(line_buf.items, options.is_stderr, options.callback_ctx);
            line_buf.clearRetainingCapacity();
        }
    }
}

pub const ProcessConfig = struct {
    cmd: []const u8,
    cwd: ?[]const u8,
    /// Optional env var overrides. Each entry is [key, value].
    /// These are merged with the current process environment.
    env: ?[]const [2][]const u8,
    /// Whether the command has the terminal for itself. Otherwise it has nothing to read, and what
    /// it prints goes to `output_callback` or nowhere.
    inherit_stdio: bool = true,
    /// Whether what it writes to stdout goes to the stderr of zr.
    keeps_stdout_clean: bool = false,
    /// Optional timeout in milliseconds. If the child does not exit within this time, it is killed
    /// (SIGKILL) with all that it has started.
    timeout_ms: ?u64 = null,
    /// Optional callback for streaming output lines (when inherit_stdio = false).
    output_callback: ?OutputCallback = null,
    /// Optional context passed to output_callback.
    output_ctx: ?*anyopaque = null,
};

/// Ends a command that takes too long.
const Watcher = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    pid: std.process.Child.Id,
    limit: std.Io.Clock.Duration,
    /// The command has ended.
    ended: std.Io.Event = .unset,
    has_timed_out: std.atomic.Value(bool) = .init(false),

    fn watch(self: *Watcher) void {
        self.ended.waitTimeout(self.io, .{ .duration = self.limit }) catch |err| switch (err) {
            error.Canceled => {},
            error.Timeout => {
                self.has_timed_out.store(true, .release);
                process_tree.kill(self.io, self.gpa, self.pid);
            },
        };
    }
};

/// Hands on what the child prints until it has closed both streams. Kills it and says false if
/// there is no thread for the second one.
fn readBoth(
    io: std.Io,
    gpa: std.mem.Allocator,
    config: *const ProcessConfig,
    child: *std.process.Child,
) bool {
    const stderr: Reader = .{
        .io = io,
        .gpa = gpa,
        .file = child.stderr orelse return true,
        .emit = .{
            .line_bytes_max = line_bytes_max,
            .is_stderr = true,
            .callback = config.output_callback.?,
            .callback_ctx = config.output_ctx,
        },
    };
    var stdout = stderr;
    stdout.file = child.stdout.?;
    stdout.emit.is_stderr = false;
    const thread = std.Thread.spawn(.{}, Reader.read, .{&stderr}) catch {
        process_tree.kill(io, gpa, child.id.?);
        return false;
    };
    stdout.read();
    thread.join();
    return true;
}

/// Hands on what comes through a pipe.
const Reader = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    file: std.Io.File,
    emit: EmitOptions,

    fn read(self: *const Reader) void {
        var buffer: [1024]u8 = undefined;
        var line: std.ArrayListUnmanaged(u8) = .empty;
        defer line.deinit(self.gpa);
        // top-level loop: ends when all that have the other end of the pipe have closed it.
        while (true) {
            const count = fs_util.read(self.io, self.file, &buffer) catch break;
            if (count == 0) break;
            emitLines(self.gpa, &line, buffer[0..count], self.emit);
        }
        if (line.items.len == 0) return;
        self.emit.callback(line.items, self.emit.is_stderr, self.emit.callback_ctx);
    }
};

/// Run a shell command and wait for it to complete.
/// Inherits stdin/stdout/stderr from parent (user sees output in real-time).
/// Uses `sh -c <cmd>` to support pipes, redirects, and shell builtins.
pub fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    config: ProcessConfig,
) ProcessError!ProcessResult {
    if (config.cmd.len == 0) return error.InvalidCommand;

    const start_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();

    const argv = [_][]const u8{ "sh", "-c", config.cmd };

    var env_map = environ.createMap(allocator) catch return error.EnvSetupFailed;
    defer env_map.deinit();
    for (config.env orelse &.{}) |pair| {
        // The matrix of a workflow can have a name that no variable can have.
        if (!std.process.Environ.Map.validateKeyForPut(pair[0])) continue;
        try env_map.put(pair[0], pair[1]);
    }

    // A pipe that nobody reads would hold up the command once it is full.
    const output: std.process.SpawnOptions.StdIo = if (config.inherit_stdio)
        .inherit
    else if (config.output_callback != null) .pipe else .ignore;
    const has_other_stdout = config.inherit_stdio and config.keeps_stdout_clean;
    var child = subprocess.spawn(io, allocator, .{
        .argv = &argv,
        .stdin = if (config.inherit_stdio) .inherit else .ignore,
        .stdout = if (has_other_stdout) .{ .file = .stderr() } else output,
        .stderr = output,
        .cwd = config.cwd,
        .env_map = &env_map,
    }) catch return error.SpawnFailed;
    const pid = child.id.?;

    const limit_ms = std.math.lossyCast(i64, config.timeout_ms orelse 0);
    var watcher: Watcher = .{
        .io = io,
        .gpa = allocator,
        .pid = pid,
        .limit = .{ .raw = .fromMilliseconds(limit_ms), .clock = .awake },
    };
    const watching: ?std.Thread = if (config.timeout_ms != null)
        std.Thread.spawn(.{}, Watcher.watch, .{&watcher}) catch null
    else
        null;

    // Read to the end before `wait`, which closes the pipes.
    const is_read = config.output_callback == null or readBoth(io, allocator, &config, &child);

    const end = child.wait(io);
    watcher.ended.set(io);
    if (watching) |thread| thread.join();
    if (!is_read) return error.OutOfMemory;
    const term = end catch return error.WaitFailed;

    const end_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
    const duration_ms: u64 = @intCast(@max(0, end_ms - start_ms));

    const has_timed_out = watcher.has_timed_out.load(.acquire);
    const exit_code: u8 = if (has_timed_out) exit_code_of_timeout else switch (term) {
        .exited => |code| code,
        .signal, .stopped, .unknown => 1,
    };
    return .{
        .exit_code = exit_code,
        .duration_ms = duration_ms,
        .success = exit_code == 0,
        .has_timed_out = has_timed_out,
    };
}

test "run: echo command exits successfully" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const result = try run(io, allocator, .{
        .cmd = "echo hello",
        .cwd = null,
        .env = null,
        .inherit_stdio = false,
    });

    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "run: failing command returns non-zero exit code" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const result = try run(io, allocator, .{
        .cmd = "exit 42",
        .cwd = null,
        .env = null,
        .inherit_stdio = false,
    });

    try std.testing.expect(!result.success);
    try std.testing.expect(result.exit_code != 0);
}

test "run: empty command returns InvalidCommand error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const result = run(io, allocator, .{
        .cmd = "",
        .cwd = null,
        .env = null,
        .inherit_stdio = false,
    });

    try std.testing.expectError(error.InvalidCommand, result);
}

test "run: timeout kills slow process" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Sleep for 5 seconds, but timeout after 200ms
    const result = try run(io, allocator, .{
        .cmd = "sleep 5",
        .cwd = null,
        .env = null,
        .inherit_stdio = false,
        .timeout_ms = 200,
    });

    try std.testing.expect(!result.success);
    // Should complete well within the 5s sleep (killed by timeout)
    try std.testing.expect(result.duration_ms < 2000);
}

test "run: timeout reliably fires under repeated back-to-back invocations" {
    const io = std.testing.io;
    // Regression test for a wall-clock drift bug in timeoutWatcher: a naive
    // `elapsed_ms += slice_ms` counter (instead of checking real time) let
    // scheduling delays push the effective timeout arbitrarily late, and
    // under contention the watcher could lose the race to the process
    // exiting naturally. A single iteration rarely caught this — it needs
    // concurrent thread pressure from repeated runs to surface reliably.
    const allocator = std.testing.allocator;
    var i: u32 = 0;
    while (i < 5) : (i += 1) {
        const result = try run(io, allocator, .{
            .cmd = "sleep 5",
            .cwd = null,
            .env = null,
            .inherit_stdio = false,
            .timeout_ms = 200,
        });
        try std.testing.expect(!result.success);
        try std.testing.expect(result.duration_ms < 3000);
    }
}

test "run: no timeout for fast process" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const result = try run(io, allocator, .{
        .cmd = "true",
        .cwd = null,
        .env = null,
        .inherit_stdio = false,
        .timeout_ms = 5000,
    });

    try std.testing.expect(result.success);
}

test "run: timing is non-negative" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const result = try run(io, allocator, .{
        .cmd = "true",
        .cwd = null,
        .env = null,
        .inherit_stdio = false,
    });

    try std.testing.expect(result.success);
    try std.testing.expect(result.duration_ms < 60_000);
}

test "run: env vars are passed to child process" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const env_pairs = [_][2][]const u8{
        .{ "ZR_TEST_VAR", "hello_zr" },
    };

    const result = try run(io, allocator, .{
        .cmd = "test \"$ZR_TEST_VAR\" = \"hello_zr\"",
        .cwd = null,
        .env = &env_pairs,
        .inherit_stdio = false,
    });

    try std.testing.expect(result.success);
}

// Test helper types for output callback race condition regression test
const TestOutputCtx = struct {
    lines: std.ArrayListUnmanaged([]const u8) = .empty,
    allocator: std.mem.Allocator,

    fn callback(line: []const u8, _: bool, ctx: ?*anyopaque) void {
        var self = @as(*TestOutputCtx, @ptrCast(@alignCast(ctx.?)));
        const duped = self.allocator.dupe(u8, line) catch return;
        self.lines.append(self.allocator, duped) catch {};
    }
};

test "run: output callback receives all lines without dropping trailing output" {
    const io = std.testing.io;
    // Regression test for race condition where child.wait() closes stdout/stderr
    // pipes before the reader threads finish draining output, causing dropped
    // lines (typically the last few lines on Linux under heavy scheduling contention).
    // Run multiple times with a fast, multi-line process to increase odds of hitting
    // the race window.
    const allocator = std.testing.allocator;

    var iteration: u32 = 0;
    while (iteration < 5) : (iteration += 1) {
        var ctx = TestOutputCtx{ .allocator = allocator };
        defer {
            for (ctx.lines.items) |line| {
                allocator.free(line);
            }
            ctx.lines.deinit(allocator);
        }

        const result = try run(io, allocator, .{
            .cmd = "echo line1; echo line2; echo line3; echo line4; echo line5",
            .cwd = null,
            .env = null,
            .inherit_stdio = false,
            .output_callback = TestOutputCtx.callback,
            .output_ctx = @ptrCast(&ctx),
        });

        try std.testing.expect(result.success);

        // All 5 lines must be captured, no drops due to wait() race
        try std.testing.expectEqual(@as(usize, 5), ctx.lines.items.len);
        try std.testing.expectEqualStrings("line1", ctx.lines.items[0]);
        try std.testing.expectEqualStrings("line2", ctx.lines.items[1]);
        try std.testing.expectEqualStrings("line3", ctx.lines.items[2]);
        try std.testing.expectEqualStrings("line4", ctx.lines.items[3]);
        try std.testing.expectEqualStrings("line5", ctx.lines.items[4]);
    }
}

const EmitTestSink = struct {
    gpa: std.mem.Allocator,
    lines: std.ArrayListUnmanaged([]u8) = .empty,

    fn deinit(sink: *EmitTestSink) void {
        for (sink.lines.items) |line| sink.gpa.free(line);
        sink.lines.deinit(sink.gpa);
    }

    fn callback(line: []const u8, is_stderr: bool, ctx: ?*anyopaque) void {
        _ = is_stderr;
        const sink: *EmitTestSink = @ptrCast(@alignCast(ctx.?));
        const copy = sink.gpa.dupe(u8, line) catch return;
        sink.lines.append(sink.gpa, copy) catch sink.gpa.free(copy);
    }

    fn options(sink: *EmitTestSink, line_bytes: u32) EmitOptions {
        return .{
            .line_bytes_max = line_bytes,
            .is_stderr = false,
            .callback = callback,
            .callback_ctx = sink,
        };
    }
};

test "emitLines: splits complete lines and carries the unterminated tail" {
    const gpa = std.testing.allocator;
    var sink: EmitTestSink = .{ .gpa = gpa };
    defer sink.deinit();
    var line_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer line_buf.deinit(gpa);

    emitLines(gpa, &line_buf, "ab\ncd", sink.options(16));
    try std.testing.expectEqual(@as(usize, 1), sink.lines.items.len);
    try std.testing.expectEqualStrings("ab", sink.lines.items[0]);
    try std.testing.expectEqualStrings("cd", line_buf.items);

    emitLines(gpa, &line_buf, "ef\n\n", sink.options(16));
    try std.testing.expectEqual(@as(usize, 3), sink.lines.items.len);
    try std.testing.expectEqualStrings("cdef", sink.lines.items[1]);
    try std.testing.expectEqualStrings("", sink.lines.items[2]);
    try std.testing.expectEqual(@as(usize, 0), line_buf.items.len);
}

test "emitLines: a line of exactly line_bytes_max bytes is not delivered twice" {
    const gpa = std.testing.allocator;
    var sink: EmitTestSink = .{ .gpa = gpa };
    defer sink.deinit();
    var line_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer line_buf.deinit(gpa);

    emitLines(gpa, &line_buf, "abcd\n", sink.options(4));
    try std.testing.expectEqual(@as(usize, 2), sink.lines.items.len);
    try std.testing.expectEqualStrings("abcd", sink.lines.items[0]);
    try std.testing.expectEqualStrings("", sink.lines.items[1]);
}

test "emitLines: an endless line is delivered in pieces and the buffer stays bounded" {
    const gpa = std.testing.allocator;
    var sink: EmitTestSink = .{ .gpa = gpa };
    defer sink.deinit();
    var line_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer line_buf.deinit(gpa);

    // 10 bytes, no newline, 4-byte cap: pieces of 4, 4, then a 2-byte tail.
    emitLines(gpa, &line_buf, "0123456789", sink.options(4));
    try std.testing.expectEqual(@as(usize, 2), sink.lines.items.len);
    try std.testing.expectEqualStrings("0123", sink.lines.items[0]);
    try std.testing.expectEqualStrings("4567", sink.lines.items[1]);
    try std.testing.expectEqualStrings("89", line_buf.items);
    try std.testing.expect(line_buf.items.len < 4);
}

test "emitLines: allocation failure delivers the pending tail instead of dropping silently" {
    // A 200-byte arena cannot hold a 250-byte line, so growth fails partway through it.
    var arena_storage: [200]u8 align(8) = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&arena_storage);
    const gpa = arena.allocator();
    var sink: EmitTestSink = .{ .gpa = std.testing.allocator };
    defer sink.deinit();
    var line_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer line_buf.deinit(gpa);

    const long_line = &@as([250]u8, @splat('x'));
    emitLines(gpa, &line_buf, long_line ++ "\nz\n", sink.options(1 << 10));
    try std.testing.expect(sink.lines.items.len >= 3);
    try std.testing.expect(sink.lines.items[0].len > 0);
    try std.testing.expect(sink.lines.items[0].len < long_line.len);
    try std.testing.expectEqualStrings("z", sink.lines.items[sink.lines.items.len - 1]);
    try std.testing.expectEqual(@as(usize, 0), line_buf.items.len);
}
