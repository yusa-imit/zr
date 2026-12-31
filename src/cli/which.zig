//! The `zr which <task>` command: prints the config file that defines a task and its details.
//!
//! Only the main config file is tracked, so imported files are not reported yet. Returns exit
//! code 1 when the config fails to load or the task is unknown, 0 otherwise. Output goes to the
//! caller-supplied writers; the config and the resolved path are freed before returning.

const std = @import("std");
const fs_util = @import("../util/fs_util.zig");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const options = @import("options.zig");

pub const SYNTAX: options.Syntax = .{
    .command = "which",
    .help =
    \\Usage: zr which <task>
    \\
    \\Shows which file defines a task, and what is in it.
    \\
    \\Options:
    \\  --config <path>    The file with the settings (default: zr.toml)
    \\  -h, --help         Show this help
    \\
    ,
    .words = &.{"task name"},
};

pub fn cmdWhich(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    config_path: []const u8,
    w: *std.Io.Writer,
    err_writer: *std.Io.Writer,
    use_color: bool,
) !u8 {
    var given: options.Args(SYNTAX) = .init(allocator);
    defer given.deinit();
    if (try given.read(args, w, err_writer, use_color)) |code| return code;
    const task_name = given.word(0).?;

    var config = (try common.loadConfig(io, allocator, config_path, null, err_writer, use_color)) orelse return 1;
    defer config.deinit();

    // Check if task exists
    const task = config.tasks.get(task_name) orelse {
        try color.printError(
            err_writer,
            use_color,
            "✗ [Which]: Task '{s}' not found\n\n  Hint: Run 'zr list' to see available tasks\n",
            .{task_name},
        );
        return 1;
    };

    // Find which file defined this task
    // For now, we only track the main config file
    // Future: track imports and show imported file + line number
    const abs_config_path = try fs_util.realpathAlloc(io, std.Io.Dir.cwd(), allocator, config_path);
    defer allocator.free(abs_config_path);

    try color.printInfo(w, use_color, "{s}", .{task_name});
    try w.print(" is defined in:\n", .{});
    try color.printDim(w, use_color, "  {s}\n\n", .{abs_config_path});

    // Show task details
    try color.printBold(w, use_color, "Command:\n", .{});
    try w.print("  {s}\n\n", .{task.cmd});

    if (task.description) |desc| {
        try color.printBold(w, use_color, "Description:\n", .{});
        try w.print("  {s}\n", .{desc.getShort()});
        if (desc.getLong()) |long| {
            try w.print("\n  {s}\n", .{long});
        }
        try w.print("\n", .{});
    }

    if (task.deps.len > 0) {
        try color.printBold(w, use_color, "Dependencies:\n", .{});
        for (task.deps) |dep| {
            try w.print("  - {s}\n", .{dep});
        }
        try w.print("\n", .{});
    }

    if (task.tags.len > 0) {
        try color.printBold(w, use_color, "Tags:\n", .{});
        for (task.tags) |tag| {
            try w.print("  - {s}\n", .{tag});
        }
        try w.print("\n", .{});
    }

    return 0;
}

// --- Tests ---

test "cmdWhich: shows task location and details" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const toml =
        \\[tasks.build]
        \\cmd = "make"
        \\description = "Build the project"
        \\tags = ["build", "dev"]
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = toml });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_path = try std.fmt.allocPrint(allocator, "{s}/zr.toml", .{tmp_path});
    defer allocator.free(config_path);

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w = std.Io.Writer.fixed(&err_buf);

    const code = try cmdWhich(io, allocator, &.{"build"}, config_path, &out_w, &err_w, false);
    try std.testing.expectEqual(@as(u8, 0), code);

    const written = out_buf[0..out_w.end];
    try std.testing.expect(std.mem.indexOf(u8, written, "build") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "make") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Build the project") != null);
}

test "cmdWhich: nonexistent task returns error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const toml =
        \\[tasks.build]
        \\cmd = "make"
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = toml });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_path = try std.fmt.allocPrint(allocator, "{s}/zr.toml", .{tmp_path});
    defer allocator.free(config_path);

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w = std.Io.Writer.fixed(&err_buf);

    const code = try cmdWhich(io, allocator, &.{"nonexistent"}, config_path, &out_w, &err_w, false);
    try std.testing.expectEqual(@as(u8, 1), code);

    const err_written = err_buf[0..err_w.end];
    try std.testing.expect(std.mem.indexOf(u8, err_written, "not found") != null);
}
