const std = @import("std");
const replay = @import("../exec/replay.zig");
const timeline = @import("../exec/timeline.zig");
const sailor_color = @import("../output/color.zig");

pub const FailuresOptions = struct {
    /// Show only failures for specific task (optional filter).
    task: ?[]const u8 = null,
    /// Storage directory for failure contexts (default: .zr/failures).
    storage_dir: []const u8 = ".zr/failures",
    /// Whether to use colored output.
    use_color: bool = true,
};

pub fn printHelp(w: *std.Io.Writer) !void {
    try w.print(
        \\Usage: zr failures [list|clear] [options]
        \\
        \\View or clear captured task failure reports.
        \\
        \\Subcommands:
        \\  list             Show all captured failure reports (default)
        \\  clear            Delete all failure reports
        \\
        \\Options:
        \\  --task=<name>          Show failures for a specific task only
        \\  --storage-dir=<path>   Storage directory (default: .zr/failures)
        \\  --help, -h             Show this help message
        \\
        \\Examples:
        \\  zr failures               List all failure reports
        \\  zr failures list          Same as above
        \\  zr failures --task=build  Show failures for the 'build' task
        \\  zr failures clear         Delete all failure reports
        \\
    , .{});
}

/// Execute the failures command to view captured failure reports.
pub fn cmdFailures(
    io: std.Io,
    allocator: std.mem.Allocator,
    options: FailuresOptions,
    _: *std.Io.Writer,
    ew: *std.Io.Writer,
) !u8 {
    var mgr = try replay.ReplayManager.init(allocator, options.storage_dir);
    defer mgr.deinit();

    // Load failures from disk
    try mgr.loadFromDisk(io);

    // Get all failures (or filtered by task)
    var failures_list = std.ArrayList(replay.FailureContext).empty;
    defer failures_list.deinit(allocator);

    var it = mgr.failures.iterator();
    while (it.next()) |entry| {
        const failure = entry.value_ptr.*;

        // Apply task filter if specified
        if (options.task) |filter_task| {
            if (!std.mem.eql(u8, failure.task_name, filter_task)) {
                continue;
            }
        }

        try failures_list.append(allocator, failure);
    }

    if (failures_list.items.len == 0) {
        if (options.task) |t| {
            try ew.print("No failure reports found for task: {s}\n", .{t});
        } else {
            try ew.print("No failure reports found.\n", .{});
        }
        return 0;
    }

    // Display each failure report
    for (failures_list.items, 0..) |*failure, i| {
        if (i > 0) {
            try ew.print("\n", .{});
            if (options.use_color) {
                try ew.print("\x1b[2m", .{}); // dim
            }
            try ew.print("{s}\n\n", .{@as(*const [80 * "─".len]u8, @ptrCast(&@as([80]["─".len]u8, @splat("─".*))))});
            if (options.use_color) {
                try ew.print("\x1b[0m", .{}); // reset
            }
        }

        var buf: std.Io.Writer.Allocating = .init(allocator);
        defer buf.deinit();
        const buf_writer = &buf.writer;
        try failure.formatReport(buf_writer);
        try ew.print("{s}", .{buf.written()});
    }

    return 0;
}

/// Clear all captured failure reports.
pub fn cmdFailuresClear(io: std.Io, allocator: std.mem.Allocator, options: FailuresOptions, _: *std.Io.Writer, ew: *std.Io.Writer) !u8 {
    var mgr = try replay.ReplayManager.init(allocator, options.storage_dir);
    defer mgr.deinit();

    // Load failures from disk first
    try mgr.loadFromDisk(io);

    const count = mgr.failures.count();

    // Delete all JSON files from disk
    const dir = std.Io.Dir.cwd().openDir(
        io,
        options.storage_dir,
        .{ .iterate = true },
    ) catch |err| {
        if (err == error.FileNotFound) {
            try ew.print("No failure reports to clear.\n", .{});
            return 0;
        }
        return err;
    };
    var dir_copy = dir;
    defer dir_copy.close(io);

    var it = dir_copy.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".json")) continue;

        // Delete the file
        try dir_copy.deleteFile(io, entry.name);
    }

    // Clear in-memory failures
    var failures_it = mgr.failures.iterator();
    while (failures_it.next()) |entry| {
        var ctx = entry.value_ptr.*;
        ctx.deinit(allocator);
    }
    mgr.failures.clearRetainingCapacity();

    try ew.print("Cleared {d} failure report(s).\n", .{count});
    return 0;
}

// Unit tests
const testing = std.testing;

test "FailuresOptions: default values" {
    const opts = FailuresOptions{};
    try testing.expect(opts.task == null);
    try testing.expectEqualStrings(".zr/failures", opts.storage_dir);
    try testing.expect(opts.use_color == true);
}

test "FailuresOptions: custom task filter" {
    const opts = FailuresOptions{ .task = "build" };
    try testing.expect(opts.task != null);
    try testing.expectEqualStrings("build", opts.task.?);
}

test "FailuresOptions: custom storage dir" {
    const opts = FailuresOptions{ .storage_dir = "/tmp/failures" };
    try testing.expectEqualStrings("/tmp/failures", opts.storage_dir);
}

test "FailuresOptions: disable color" {
    const opts = FailuresOptions{ .use_color = false };
    try testing.expect(opts.use_color == false);
}

test "FailuresOptions: all custom values" {
    const opts = FailuresOptions{
        .task = "test",
        .storage_dir = "/custom/path",
        .use_color = false,
    };
    try testing.expectEqualStrings("test", opts.task.?);
    try testing.expectEqualStrings("/custom/path", opts.storage_dir);
    try testing.expect(opts.use_color == false);
}

test "cmdFailures writes to writer when no failures found" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    const stdout = std.Io.File.stdout();
    var out_w = stdout.writer(io, &out_buf);
    const stderr_f = std.Io.File.stderr();
    var err_w = stderr_f.writer(io, &err_buf);

    const opts = FailuresOptions{
        .storage_dir = "/nonexistent/failures",
    };

    // This should FAIL until cmdFailures is refactored to accept writers
    const code = try cmdFailures(io, allocator, opts, &out_w.interface, &err_w.interface);
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "cmdFailuresClear writes to writer when clearing" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    const stdout = std.Io.File.stdout();
    var out_w = stdout.writer(io, &out_buf);
    const stderr_f = std.Io.File.stderr();
    var err_w = stderr_f.writer(io, &err_buf);

    const opts = FailuresOptions{
        .storage_dir = "/nonexistent/failures",
    };

    // This should FAIL until cmdFailuresClear is refactored to accept writers
    const code = try cmdFailuresClear(io, allocator, opts, &out_w.interface, &err_w.interface);
    try std.testing.expectEqual(@as(u8, 0), code);
}
