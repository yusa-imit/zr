const std = @import("std");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const options = @import("options.zig");

pub const SYNTAX: options.Syntax = .{
    .command = "status",
    .help =
    \\Usage: zr status [options]
    \\
    \\Shows the file with the settings, the number of tasks, and what failed in the last run.
    \\
    \\Options:
    \\  --json             Print JSON
    \\  --config <path>    The file with the settings (default: zr.toml)
    \\  -h, --help         Show this help
    \\
    ,
    .flags = &.{.{ .name = "json", .type = .bool }},
};

pub fn cmdStatus(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    config_path: []const u8,
    as_json: bool,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
    use_color: bool,
) !u8 {
    var given: options.Args(SYNTAX) = .init(allocator);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    std.Io.Dir.cwd().access(io, config_path, .{}) catch {
        const text = "No zr.toml found\n\n  Hint: zr init makes one\n";
        try color.printError(ew, use_color, text, .{});
        return 1;
    };
    var config = (try common.loadConfig(io, allocator, config_path, null, ew, use_color)) orelse
        return 1;
    defer config.deinit();
    const count = config.tasks.count();
    const failures = try readFailures(io, arena, std.fs.path.dirname(config_path) orelse ".");

    if (as_json or given.has("json")) {
        const json = std.json.fmt(.{
            .config = config_path,
            .task_count = count,
            .has_run_history = failures != null,
            .last_failures = failures orelse &.{},
        }, .{ .whitespace = .indent_2 });
        try w.print("{f}\n", .{json});
        return 0;
    }
    try w.print("zr.toml  {s}\nTasks    {d}\n\n", .{ config_path, count });
    const failed = failures orelse {
        try w.writeAll("No run history\n");
        return 0;
    };
    if (failed.len == 0) {
        try w.writeAll("All tasks succeeded\n");
        return 0;
    }
    try w.print("Last run failures ({d}):\n", .{failed.len});
    for (failed) |task| try w.print("  ✗ {s}\n", .{task});
    try w.writeAll("\n  Hint: zr run --retry-failed runs them again\n");
    return 0;
}

/// The tasks that failed in the last run. Null if there was none.
fn readFailures(
    io: std.Io,
    arena: std.mem.Allocator,
    folder: []const u8,
) !?[]const []const u8 {
    const path = try std.fs.path.join(arena, &.{ folder, ".zr", "last-failures.txt" });
    const cwd = std.Io.Dir.cwd();
    const text = cwd.readFileAlloc(io, path, arena, .limited(1 << 20)) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return null,
    };
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| try names.append(arena, line);
    return names.items;
}

test "cmdStatus: text output with no run history" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const toml =
        \\[tasks.build]
        \\cmd = "make"
        \\
        \\[tasks.test]
        \\cmd = "test"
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

    const code = try cmdStatus(io, allocator, &.{}, config_path, false, &out_w, &err_w, false);
    try std.testing.expectEqual(@as(u8, 0), code);

    const written = out_buf[0..out_w.end];
    try std.testing.expect(std.mem.indexOf(u8, written, "Tasks    2") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "No run history") != null);
}

test "cmdStatus: text output with run history and failures" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const toml =
        \\[tasks.build]
        \\cmd = "make"
        \\
        \\[tasks.test]
        \\cmd = "test"
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = toml });

    // Create .zr directory and last-failures.txt
    try tmp.dir.createDirPath(io, ".zr");
    const failures_content = "build\ntest\n";
    try tmp.dir.writeFile(io, .{ .sub_path = ".zr/last-failures.txt", .data = failures_content });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_path = try std.fmt.allocPrint(allocator, "{s}/zr.toml", .{tmp_path});
    defer allocator.free(config_path);

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w = std.Io.Writer.fixed(&err_buf);

    const code = try cmdStatus(io, allocator, &.{}, config_path, false, &out_w, &err_w, false);
    try std.testing.expectEqual(@as(u8, 0), code);

    const written = out_buf[0..out_w.end];
    try std.testing.expect(std.mem.indexOf(u8, written, "Last run failures (2)") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "build") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "test") != null);
}

test "cmdStatus: text output with run history but all succeeded" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const toml =
        \\[tasks.build]
        \\cmd = "make"
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = toml });

    // Create .zr directory with empty last-failures.txt (all succeeded)
    try tmp.dir.createDirPath(io, ".zr");
    try tmp.dir.writeFile(io, .{ .sub_path = ".zr/last-failures.txt", .data = "" });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_path = try std.fmt.allocPrint(allocator, "{s}/zr.toml", .{tmp_path});
    defer allocator.free(config_path);

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w = std.Io.Writer.fixed(&err_buf);

    const code = try cmdStatus(io, allocator, &.{}, config_path, false, &out_w, &err_w, false);
    try std.testing.expectEqual(@as(u8, 0), code);

    const written = out_buf[0..out_w.end];
    try std.testing.expect(std.mem.indexOf(u8, written, "All tasks succeeded") != null);
}

test "cmdStatus: json output format" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const toml =
        \\[tasks.build]
        \\cmd = "make"
        \\
        \\[tasks.test]
        \\cmd = "test"
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = toml });

    // Create failures file
    try tmp.dir.createDirPath(io, ".zr");
    try tmp.dir.writeFile(io, .{ .sub_path = ".zr/last-failures.txt", .data = "build\n" });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_path = try std.fmt.allocPrint(allocator, "{s}/zr.toml", .{tmp_path});
    defer allocator.free(config_path);

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w = std.Io.Writer.fixed(&err_buf);

    const code = try cmdStatus(io, allocator, &.{}, config_path, true, &out_w, &err_w, false);
    try std.testing.expectEqual(@as(u8, 0), code);

    const written = out_buf[0..out_w.end];
    try std.testing.expect(std.mem.indexOf(u8, written, "\"config\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "\"task_count\": 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "\"has_run_history\": true") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "\"last_failures\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "\"build\"") != null);
}

test "cmdStatus: missing config file returns error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w = std.Io.Writer.fixed(&err_buf);

    const code = try cmdStatus(io, allocator, &.{}, "/nonexistent/path/zr.toml", false, &out_w, &err_w, false);
    try std.testing.expectEqual(@as(u8, 1), code);

    const written_err = err_buf[0..err_w.end];
    try std.testing.expect(std.mem.indexOf(u8, written_err, "No zr.toml found") != null);
}
