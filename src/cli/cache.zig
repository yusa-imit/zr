//! `zr cache`: what is kept of the tasks with `cache = true`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const color = @import("../output/color.zig");
const cache = @import("../exec/cache.zig");
const columns = @import("../output/columns.zig");
const common = @import("common.zig");
const options = @import("options.zig");
const project = @import("project.zig");
const members = @import("members.zig");
const RunOptions = @import("run_options.zig").RunOptions;

pub const HELP =
    \\Usage: zr cache clear [task]... [options]
    \\       zr cache status
    \\
    \\What is kept of the tasks with `cache = true`.
    \\
    \\  clear     Delete the results of these tasks, or of all
    \\  status    Show how many results there are
    \\
    \\Options of clear:
    \\  --workspace          The results of all workspace members
    \\  --member <path>      The results of one workspace member
    \\
    \\  -h, --help           Show this help
    \\
;

pub const CLEAR: options.Syntax = .{
    .command = "cache clear",
    .help = HELP,
    .flags = &.{ .{ .name = "workspace", .type = .bool }, .{ .name = "member", .type = .string } },
    .takes_more = true,
};

pub const STATUS: options.Syntax = .{ .command = "cache status", .help = HELP };

/// `args` begins with the subcommand.
pub fn run(
    io: Io,
    gpa: Allocator,
    args: []const []const u8,
    settings: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    const as_json = settings.as_json;
    const use_color = settings.use_color;
    const sub = if (args.len == 0) "" else args[0];
    if (std.mem.eql(u8, sub, "clear")) {
        return clear(io, gpa, args[1..], settings, w, ew);
    }
    if (std.mem.eql(u8, sub, "status")) {
        var given: options.Args(STATUS) = .init(gpa);
        defer given.deinit();
        if (try given.read(args[1..], w, ew, use_color)) |code| return code;
        return status(io, gpa, as_json, w, use_color);
    }
    if (options.isHelp(sub) or std.mem.eql(u8, sub, "help")) {
        try w.writeAll(HELP);
        return 0;
    }
    const what = if (sub.len == 0) "missing subcommand" else "unknown subcommand";
    const text = "cache: {s} '{s}'\n\n  Hint: clear or status\n";
    try color.printError(ew, use_color, text, .{ what, sub });
    return 1;
}

fn clear(
    io: Io,
    gpa: Allocator,
    args: []const []const u8,
    globals: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    const use_color = globals.use_color;
    const config_path = globals.config_path;
    var given: options.Args(CLEAR) = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var folders: []const []const u8 = &.{"."};
    if (given.text("member")) |path| {
        const folder = try project.pathOfArgument(a, path);
        const settings = try std.fs.path.join(a, &.{ folder, common.CONFIG_FILE });
        Io.Dir.cwd().access(io, settings, .{}) catch {
            try color.printError(ew, use_color, "cache: there is no zr.toml in {s}\n", .{folder});
            return 1;
        };
        folders = try a.dupe([]const u8, &.{folder});
    } else if (given.has("workspace")) {
        var config = try common.loadConfig(io, gpa, globals, ew) orelse return 1;
        defer config.deinit();
        const settings = config.workspace orelse {
            try color.printError(ew, use_color, "cache: no workspace in {s}\n", .{config_path});
            return 1;
        };
        folders = try members.foldersOf(io, a, settings);
    }

    const tasks = given.parser.positional.items;
    var count: usize = 0;
    for (tasks) |task| {
        const before = count;
        for (folders) |folder| count += try cache.clear(io, gpa, folder, task);
        if (count > before) continue;
        try color.printError(ew, use_color, "cache: there is no result of '{s}'\n", .{task});
        return 1;
    }
    if (tasks.len == 0) {
        for (folders) |folder| count += try cache.clear(io, gpa, folder, null);
    }
    if (count == 0) {
        try color.printDim(w, use_color, "No cached entries found.\n", .{});
    } else {
        const results = columns.counted(count, "cached result");
        try color.printSuccess(w, use_color, "Cleared {f}\n", .{results});
    }
    return 0;
}

fn status(io: Io, gpa: Allocator, as_json: bool, w: *Io.Writer, use_color: bool) !u8 {
    const size = try cache.sizeOf(io, gpa, ".");
    const folder = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(folder);
    const location = try std.fs.path.join(gpa, &.{ folder, cache.FOLDER });
    defer gpa.free(location);
    if (as_json) {
        const json = std.json.fmt(.{
            .location = location,
            .entries = size.entries,
            .size_bytes = size.size_bytes,
        }, .{});
        try w.print("{f}\n", .{json});
        return 0;
    }
    try color.printBold(w, use_color, "Cache Statistics\n\n", .{});
    try color.printDim(w, use_color, "  Location:     ", .{});
    try w.print("{s}\n", .{location});
    try color.printDim(w, use_color, "  Entries:      ", .{});
    try w.print("{d}\n", .{size.entries});
    try color.printDim(w, use_color, "  Total Size:   ", .{});
    try w.print("{Bi:.1}\n", .{size.size_bytes});
    return 0;
}
