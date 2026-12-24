//! Starts child processes with the environment zr has now (see `environ.zig`), and collects
//! their output with the size limit and error names zr reports to users.

const std = @import("std");
const environ = @import("environ.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const StdIo = std.process.SpawnOptions.StdIo;

pub const SpawnOptions = struct {
    argv: []const []const u8,
    /// Null means the directory of this process.
    cwd: ?[]const u8 = null,
    /// Null means the current environment of this process.
    env_map: ?*const std.process.Environ.Map = null,
    stdin: StdIo = .inherit,
    stdout: StdIo = .inherit,
    stderr: StdIo = .inherit,
};

/// `gpa` is only used for a temporary copy of the environment.
pub fn spawn(io: Io, gpa: Allocator, options: SpawnOptions) !std.process.Child {
    var current: ?std.process.Environ.Map = null;
    defer if (current) |*map| map.deinit();
    if (options.env_map == null) current = try environ.createMap(gpa);

    return std.process.spawn(io, .{
        .argv = options.argv,
        .cwd = if (options.cwd) |path| .{ .path = path } else .inherit,
        .environ_map = options.env_map orelse &current.?,
        .stdin = options.stdin,
        .stdout = options.stdout,
        .stderr = options.stderr,
    });
}

pub fn spawnAndWait(io: Io, gpa: Allocator, options: SpawnOptions) !std.process.Child.Term {
    var child = try spawn(io, gpa, options);
    return child.wait(io);
}

pub const RunOptions = struct {
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    env_map: ?*const std.process.Environ.Map = null,
    /// Applies to stdout and stderr separately. Exactly this many bytes are accepted.
    max_output_bytes: usize = 50 * 1024,
};

/// Runs the child to completion with stdin closed off and returns what it printed.
/// Caller owns `stdout` and `stderr` of the result.
pub fn run(io: Io, gpa: Allocator, options: RunOptions) !std.process.RunResult {
    var child = try spawn(io, gpa, .{
        .argv = options.argv,
        .cwd = options.cwd,
        .env_map = options.env_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    var buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var output: Io.File.MultiReader = undefined;
    output.init(gpa, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer output.deinit();

    while (output.fill(64, .none)) |_| {
        try check_limits(&output, options.max_output_bytes);
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try output.checkAnyError();
    try check_limits(&output, options.max_output_bytes);

    const term = try child.wait(io);
    const stdout = try output.toOwnedSlice(0);
    errdefer gpa.free(stdout);
    return .{ .term = term, .stdout = stdout, .stderr = try output.toOwnedSlice(1) };
}

fn check_limits(output: *Io.File.MultiReader, max_bytes: usize) !void {
    if (output.reader(0).buffered().len > max_bytes) return error.StdoutStreamTooLong;
    if (output.reader(1).buffered().len > max_bytes) return error.StderrStreamTooLong;
}

const is_windows = @import("builtin").os.tag == .windows;

test "run: returns both streams and the exit code" {
    if (is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const result = try run(std.testing.io, gpa, .{
        .argv = &.{ "sh", "-c", "echo out; echo err >&2; exit 3" },
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqualStrings("out\n", result.stdout);
    try std.testing.expectEqualStrings("err\n", result.stderr);
    try std.testing.expectEqual(@as(u8, 3), result.term.exited);
}

test "run: output of exactly the limit is accepted, one byte more is not" {
    if (is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const argv = [_][]const u8{ "printf", "abcd" };
    const result = try run(std.testing.io, gpa, .{ .argv = &argv, .max_output_bytes = 4 });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqualStrings("abcd", result.stdout);
    try std.testing.expectError(
        error.StdoutStreamTooLong,
        run(std.testing.io, gpa, .{ .argv = &argv, .max_output_bytes = 3 }),
    );
}

test "spawnAndWait: the child sees a variable set after the process started" {
    if (is_windows) return error.SkipZigTest;
    const Setenv = *const fn ([*:0]const u8, [*:0]const u8, c_int) callconv(.c) c_int;
    const setenv = @extern(Setenv, .{ .name = "setenv" });
    try std.testing.expectEqual(@as(c_int, 0), setenv("ZR_TEST_LIVE_CHILD", "yes", 1));
    const term = try spawnAndWait(std.testing.io, std.testing.allocator, .{
        .argv = &.{ "sh", "-c", "test \"$ZR_TEST_LIVE_CHILD\" = yes" },
    });
    try std.testing.expectEqual(@as(u8, 0), term.exited);
}
