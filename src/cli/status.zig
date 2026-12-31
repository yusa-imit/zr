//! `zr status`: which project this is, and how its last run went.

const std = @import("std");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const history = @import("history.zig");
const last_failures = @import("last_failures.zig");
const options = @import("options.zig");
const store = @import("../history/store.zig");
const RunOptions = @import("run_options.zig").RunOptions;

pub const SYNTAX: options.Syntax = .{
    .command = "status",
    .help =
    \\Usage: zr status [options]
    \\
    \\Shows the number of tasks, and how the last run went.
    \\
    \\Options:
    \\  --json             Print JSON
    \\  --config <path>    The file with the settings (default: zr.toml)
    \\  -h, --help         Show this help
    \\
    ,
    .flags = &.{.{ .name = "json", .type = .bool }},
};

pub fn run(
    io: std.Io,
    gpa: std.mem.Allocator,
    args: []const []const u8,
    settings: *const RunOptions,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
) !u8 {
    const use_color = settings.use_color;
    var given: options.Args(SYNTAX) = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    var config = try common.loadConfig(io, gpa, settings, ew) orelse return 1;
    defer config.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const path = settings.config_path;
    const count = config.tasks.count();
    const records = try store.readLast(io, arena, 1);
    const last = if (records.len > 0) &records[0] else null;
    const failed = try last_failures.read(io, arena, path);
    if (settings.as_json or given.has("json")) {
        const Last = struct { task: []const u8, success: bool, timestamp: i64 };
        const json = std.json.fmt(.{
            .config = path,
            .task_count = count,
            .has_run_history = last != null,
            .last_run = if (last) |one| @as(?Last, .{
                .task = one.task_name,
                .success = one.success,
                .timestamp = one.timestamp,
            }) else null,
            .last_failures = failed,
        }, .{ .whitespace = .indent_2 });
        try w.print("{f}\n", .{json});
        return 0;
    }

    try w.print("Settings  {s}\nTasks     {d}\nLast run  ", .{ path, count });
    if (last) |one| {
        const now = std.Io.Timestamp.now(io, .real).toSeconds();
        const age: history.Age = .{ .seconds = now - one.timestamp };
        const text = "{s}, {f}\n";
        if (one.success) try color.printSuccess(w, use_color, text, .{ one.task_name, age });
        if (!one.success) try color.printError(w, use_color, text, .{ one.task_name, age });
    } else {
        try w.writeAll("none yet\n");
    }
    if (failed.len == 0) return 0;
    try w.writeAll("\nFailed or left out:\n");
    for (failed) |task| try w.print("  {s}\n", .{task});
    try w.writeAll("\n  Hint: zr run --retry-failed runs them again\n");
    return 0;
}
