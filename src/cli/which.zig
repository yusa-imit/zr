//! `zr which`: the file that a task is in, and its settings.

const std = @import("std");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const options = @import("options.zig");
const run_command = @import("run_command.zig");
const show = @import("show.zig");
const RunOptions = @import("run_options.zig").RunOptions;

const Io = std.Io;

pub const SYNTAX: options.Syntax = .{
    .command = "which",
    .help =
    \\Usage: zr which <task>
    \\
    \\Shows which file a task is in, and its settings.
    \\
    \\Options:
    \\  --config <path>    The file with the settings (default: zr.toml)
    \\  -h, --help         Show this help
    \\
    ,
    .words = &.{"task name"},
};

pub fn run(
    io: Io,
    gpa: std.mem.Allocator,
    args: []const []const u8,
    settings: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    const use_color = settings.use_color;
    var given: options.Args(SYNTAX) = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const path = settings.config_path;
    var config = try common.loadConfig(io, gpa, path, settings.profile, ew, use_color) orelse
        return 1;
    defer config.deinit();
    const word = given.word(0).?;
    const name = try run_command.findOne(arena, &config, word, "which", use_color, ew) orelse
        return 1;
    const task = config.tasks.getPtr(name).?;
    // An included file has its path from the folder of the first one.
    const file = task.source_file orelse std.fs.path.basename(path);
    const place = try std.fs.path.resolve(arena, &.{ common.folderOf(path), file });
    const whole = try std.Io.Dir.cwd().realPathFileAlloc(io, place, arena);
    try w.print("{s}\n\n", .{whole});
    try show.showTask(arena, task, w, use_color);
    return 0;
}
