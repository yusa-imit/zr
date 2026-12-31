//! `zr cache`: what is kept of the tasks with `cache = true`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Parser = @import("sailor").arg.Parser;
const color = @import("../output/color.zig");
const cache = @import("../exec/cache.zig");
const common = @import("common.zig");
const options = @import("options.zig");
const project = @import("project.zig");
const workspace = @import("workspace.zig");

const HINT = "\n\n  Hint: zr cache clear | zr cache status\n";

/// `args` begins with the subcommand.
pub fn cmdCache(
    io: Io,
    gpa: Allocator,
    args: []const []const u8,
    config_path: []const u8,
    as_json: bool,
    w: *Io.Writer,
    ew: *Io.Writer,
    use_color: bool,
) !u8 {
    const sub = if (args.len == 0) "" else args[0];
    for ([_][]const u8{ "--help", "-h", "help" }) |name| {
        const last = if (args.len == 0) "" else args[args.len - 1];
        if (!std.mem.eql(u8, last, name)) continue;
        try printHelp(w, use_color);
        return 0;
    }
    if (std.mem.eql(u8, sub, "clear")) {
        return clear(io, gpa, args[1..], config_path, w, ew, use_color);
    }
    if (std.mem.eql(u8, sub, "status")) {
        if (args.len == 1) return status(io, gpa, as_json, w, use_color);
        try color.printError(ew, use_color, "cache status: '{s}'?" ++ HINT, .{args[1]});
    } else if (sub.len == 0) {
        try color.printError(ew, use_color, "cache: missing subcommand" ++ HINT, .{});
    } else {
        try color.printError(ew, use_color, "cache: unknown subcommand '{s}'" ++ HINT, .{sub});
    }
    return 1;
}

fn printHelp(w: *Io.Writer, use_color: bool) !void {
    const title = "zr cache - What is kept of tasks with `cache = true`\n\n";
    try color.printBold(w, use_color, title, .{});
    try w.writeAll(
        \\Usage:
        \\  zr cache clear [task]...    Delete the results of these tasks, or of all
        \\  zr cache status             Show how many results there are
        \\
        \\Options of clear:
        \\  --workspace        The results of all workspace members
        \\  --member <path>    The results of one workspace member
        \\
    );
}

fn clear(
    io: Io,
    gpa: Allocator,
    args: []const []const u8,
    config_path: []const u8,
    w: *Io.Writer,
    ew: *Io.Writer,
    use_color: bool,
) !u8 {
    var parser: Parser(&.{
        .{ .name = "workspace", .type = .bool },
        .{ .name = "member", .type = .string },
    }) = .init(gpa);
    defer parser.deinit();
    if (!try options.read(&parser, args, "cache clear", ew, use_color)) return 1;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var folders: []const []const u8 = &.{"."};
    if (parser.get("member")) |value| {
        const folder = try project.pathOfArgument(a, try value.asString());
        const settings = try std.fs.path.join(a, &.{ folder, common.CONFIG_FILE });
        Io.Dir.cwd().access(io, settings, .{}) catch {
            try color.printError(ew, use_color, "cache: there is no zr.toml in {s}\n", .{folder});
            return 1;
        };
        folders = try a.dupe([]const u8, &.{folder});
    } else if (parser.getBool("workspace", false)) {
        var config = try common.loadConfig(io, gpa, config_path, null, ew, use_color) orelse
            return 1;
        defer config.deinit();
        const settings = config.workspace orelse {
            try color.printError(ew, use_color, "cache: no workspace in {s}\n", .{config_path});
            return 1;
        };
        folders = try workspace.resolveWorkspaceMembers(io, a, settings, common.CONFIG_FILE);
    }

    var count: usize = 0;
    for (parser.positional.items) |task| {
        const before = count;
        for (folders) |folder| count += try cache.clear(io, gpa, folder, task);
        if (count > before) continue;
        try color.printError(ew, use_color, "cache: there is no result of '{s}'\n", .{task});
        return 1;
    }
    if (parser.positional.items.len == 0) {
        for (folders) |folder| count += try cache.clear(io, gpa, folder, null);
    }
    if (count == 0) {
        try color.printDim(w, use_color, "No cached entries found.\n", .{});
    } else {
        try color.printSuccess(w, use_color, "Cleared {d} cached task result(s)\n", .{count});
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
