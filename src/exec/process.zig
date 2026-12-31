const std = @import("std");
const subprocess = @import("../util/subprocess.zig");
const environ = @import("../util/environ.zig");
const fs_util = @import("../util/fs_util.zig");
const builtin = @import("builtin");
const platform = @import("../util/platform.zig");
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
};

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
    /// Whether to inherit parent stdio (default true for interactive use).
    /// Set to false in tests or when output capture is needed.
    inherit_stdio: bool = true,
    /// Optional timeout in milliseconds. If the child does not exit within
    /// this time, it is killed (SIGKILL) and the run returns exit_code=1.
    timeout_ms: ?u64 = null,
    /// Optional callback for streaming output lines (when inherit_stdio = false).
    output_callback: ?OutputCallback = null,
    /// Optional context passed to output_callback.
    output_ctx: ?*anyopaque = null,
};

/// Context shared between the main thread and the timeout watcher thread.
const TimeoutCtx = struct {
    pid: std.process.Child.Id,
    timeout_ms: u64,
    /// Written to true by the watcher if it kills the process.
    timed_out: *std.atomic.Value(bool),
    /// Written to true by the main thread when the child exits normally.
    done: *std.atomic.Value(bool),
};

fn timeoutWatcher(io: std.Io, ctx: TimeoutCtx) void {
    // Poll against a wall-clock deadline rather than an accumulated counter
    // of assumed sleep durations. Under thread contention, std.Thread.sleep()
    // calls can run well past their requested duration; a naive
    // `elapsed_ms += slice_ms` counter doesn't see that drift and can push
    // the effective timeout far later than configured (observed: nominal
    // 1000ms timeouts firing 2-3s late under heavy concurrent test load,
    // sometimes losing the race entirely to a process that was about to
    // exit naturally). Checking real elapsed time each iteration keeps the
    // watcher accurate regardless of scheduling jitter.
    const slice_ms: u64 = 50;
    const deadline_ms = std.Io.Timestamp.now(
        io,
        .real,
    ).toMilliseconds() + @as(i64, @intCast(ctx.timeout_ms));
    while (std.Io.Timestamp.now(io, .real).toMilliseconds() < deadline_ms) {
        if (ctx.done.load(.acquire)) return; // child already exited normally
        io.sleep(.fromNanoseconds(slice_ms * std.time.ns_per_ms), .awake) catch return;
    }
    if (ctx.done.load(.acquire)) return; // child exited just before we fired
    // Kill the child process
    platform.killProcess(ctx.pid);
    ctx.timed_out.store(true, .release);
}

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

    // When env overrides are provided, build a merged EnvMap.
    // We use an ArenaAllocator so all temporary strings are freed together.
    var maybe_arena: ?std.heap.ArenaAllocator = null;
    var maybe_env_map: ?std.process.Environ.Map = null;
    defer {
        if (maybe_env_map) |*m| m.deinit();
        if (maybe_arena) |*a| a.deinit();
    }

    if (config.env) |env_pairs| {
        // Build merged env: current environment + overrides
        maybe_env_map = environ.createMap(allocator) catch return error.EnvSetupFailed;

        for (env_pairs) |pair| {
            maybe_env_map.?.put(pair[0], pair[1]) catch return error.EnvSetupFailed;
        }
    }

    var child = subprocess.spawn(io, allocator, .{
        .argv = &argv,
        .stdin = if (config.inherit_stdio) .inherit else .close,
        .stdout = if (config.inherit_stdio) .inherit else .pipe,
        .stderr = if (config.inherit_stdio) .inherit else .pipe,
        .cwd = config.cwd,
        .env_map = if (maybe_env_map) |*map| map else null,
    }) catch return error.SpawnFailed;
    const pid = child.id.?;

    // Optionally start a timeout watcher thread
    var timed_out = std.atomic.Value(bool).init(false);
    var child_done = std.atomic.Value(bool).init(false);
    var maybe_timeout_thread: ?std.Thread = null;

    if (config.timeout_ms) |timeout_ms| {
        const ctx = TimeoutCtx{
            .pid = pid,
            .timeout_ms = timeout_ms,
            .timed_out = &timed_out,
            .done = &child_done,
        };
        maybe_timeout_thread = std.Thread.spawn(.{}, timeoutWatcher, .{ io, ctx }) catch null;
    }

    // If output callback is provided and stdio is piped, spawn reader threads
    const StreamReaderCtx = struct {
        io: std.Io,
        file: std.Io.File,
        is_stderr: bool,
        callback: OutputCallback,
        callback_ctx: ?*anyopaque,
        allocator: std.mem.Allocator,
    };

    const streamReader = struct {
        fn run(ctx: StreamReaderCtx) void {
            var buf: [1024]u8 = undefined;
            var line_buf: std.ArrayListUnmanaged(u8) = .empty;
            defer line_buf.deinit(ctx.allocator);

            while (true) {
                const n = fs_util.read(ctx.io, ctx.file, &buf) catch break;
                if (n == 0) break; // EOF

                emitLines(ctx.allocator, &line_buf, buf[0..n], .{
                    .line_bytes_max = line_bytes_max,
                    .is_stderr = ctx.is_stderr,
                    .callback = ctx.callback,
                    .callback_ctx = ctx.callback_ctx,
                });
            }

            // Emit remaining partial line
            if (line_buf.items.len > 0) {
                ctx.callback(line_buf.items, ctx.is_stderr, ctx.callback_ctx);
            }
        }
    }.run;

    var maybe_stdout_thread: ?std.Thread = null;
    var maybe_stderr_thread: ?std.Thread = null;

    if (config.output_callback) |callback| {
        if (!config.inherit_stdio) {
            if (child.stdout) |stdout| {
                const ctx = StreamReaderCtx{
                    .io = io,
                    .file = stdout,
                    .is_stderr = false,
                    .callback = callback,
                    .callback_ctx = config.output_ctx,
                    .allocator = allocator,
                };
                maybe_stdout_thread = std.Thread.spawn(.{}, streamReader, .{ctx}) catch null;
            }
            if (child.stderr) |stderr| {
                const ctx = StreamReaderCtx{
                    .io = io,
                    .file = stderr,
                    .is_stderr = true,
                    .callback = callback,
                    .callback_ctx = config.output_ctx,
                    .allocator = allocator,
                };
                maybe_stderr_thread = std.Thread.spawn(.{}, streamReader, .{ctx}) catch null;
            }
        }
    }

    // Drain reader threads to EOF before reaping the child. Child.wait()
    // closes the stdout/stderr pipe fds internally; joining after wait()
    // races those closes against the reader threads' in-flight read(),
    // which can return EBADF and silently truncate trailing output.
    if (maybe_stdout_thread) |t| t.join();
    if (maybe_stderr_thread) |t| t.join();

    const term = child.wait(io) catch return error.WaitFailed;

    // Signal watchers that child is done
    child_done.store(true, .release);
    if (maybe_timeout_thread) |t| t.join();

    const end_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
    const duration_ms: u64 = @intCast(@max(0, end_ms - start_ms));

    if (timed_out.load(.acquire)) {
        return ProcessResult{
            .exit_code = 1,
            .duration_ms = duration_ms,
            .success = false,
        };
    }

    const exit_code: u8 = switch (term) {
        .exited => |code| code,
        .signal => 1,
        .stopped => 1,
        .unknown => 1,
    };

    return ProcessResult{
        .exit_code = exit_code,
        .duration_ms = duration_ms,
        .success = exit_code == 0,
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
