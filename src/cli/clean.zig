//! `zr clean`: deletes what zr has written down in the project and in the home of the user.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Io = std.Io;
const Parser = @import("sailor").arg.Parser;
const cache = @import("../exec/cache.zig");
const color = @import("../output/color.zig");
const environ = @import("../util/environ.zig");
const history = @import("../history/store.zig");
const options = @import("options.zig");
const synthetic = @import("../multirepo/synthetic.zig");

/// Each is an option too.
const Kind = enum { cache, history, toolchains, plugins, synthetic };

const Place = struct { kind: Kind, base: enum { project, home }, path: []const u8 };

const PLACES = [_]Place{
    .{ .kind = .cache, .base = .project, .path = cache.FOLDER },
    .{ .kind = .history, .base = .project, .path = history.PATH },
    .{ .kind = .history, .base = .project, .path = ".zr/last-failures.txt" },
    .{ .kind = .synthetic, .base = .home, .path = synthetic.FOLDER },
    // Only versions up to 1.114.0 have written these.
    .{ .kind = .cache, .base = .home, .path = ".zr/cache" },
    .{ .kind = .history, .base = .project, .path = ".zr/failures" },
    .{ .kind = .toolchains, .base = .home, .path = ".zr/toolchains" },
    .{ .kind = .plugins, .base = .home, .path = ".zr/plugins" },
};

const HELP =
    \\Usage: zr clean [options]
    \\
    \\Deletes what zr has written down.
    \\
    \\Options:
    \\  --cache          The results of tasks with `cache = true`
    \\  --history        What has run in this project, and what failed last
    \\  --synthetic      The workspace that `zr workspace sync` has made
    \\  --toolchains     The toolchains that a version up to 1.114.0 has installed
    \\  --plugins        The plugins that a version up to 1.114.0 has installed
    \\  -a, --all        All of these
    \\  -n, --dry-run    Show what would be deleted, and delete nothing
    \\  -h, --help       Show this help
    \\
    \\Examples:
    \\  zr clean --all --dry-run
    \\  zr clean --cache --history
    \\
;

pub fn cmdClean(
    io: Io,
    gpa: Allocator,
    args: []const []const u8,
    w: *Io.Writer,
    ew: *Io.Writer,
    use_color: bool,
) !u8 {
    var parser: Parser(&.{
        .{ .name = "cache", .type = .bool },
        .{ .name = "history", .type = .bool },
        .{ .name = "toolchains", .type = .bool },
        .{ .name = "plugins", .type = .bool },
        .{ .name = "synthetic", .type = .bool },
        .{ .name = "all", .short = 'a', .type = .bool },
        .{ .name = "dry-run", .short = 'n', .type = .bool },
        .{ .name = "help", .short = 'h', .type = .bool },
    }) = .init(gpa);
    defer parser.deinit();
    if (!try options.read(&parser, args, "clean", ew, use_color)) return 1;
    if (parser.positional.items.len > 0) {
        const text = "clean: '{s}'?\n\n  Hint: zr clean --help\n";
        try color.printError(ew, use_color, text, .{parser.positional.items[0]});
        return 1;
    }

    var kinds: std.EnumSet(Kind) = .empty;
    inline for (comptime std.enums.values(Kind)) |kind| {
        if (parser.getBool(@tagName(kind), parser.getBool("all", false))) kinds.insert(kind);
    }
    if (parser.getBool("help", false) or kinds.count() == 0) {
        try w.writeAll(HELP);
        return 0;
    }

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home = environ.getOwned(arena, "HOME") catch try environ.getOwned(arena, "USERPROFILE");
    const is_dry = parser.getBool("dry-run", false);
    var count: usize = 0;
    for (PLACES) |place| if (kinds.contains(place.kind)) {
        const base = if (place.base == .home) home else "";
        const path = try std.fs.path.join(arena, &.{ base, place.path });
        const size = try sizeOf(io, gpa, path) orelse continue;
        count += 1;
        if (!is_dry) Dir.cwd().deleteTree(io, path) catch |err| {
            const text = "clean: can't delete {s}: {t}\n";
            try color.printError(ew, use_color, text, .{ path, err });
            return 1;
        };
        const verb = if (is_dry) "Would delete" else "Deleted";
        try w.print("{s} {s} ({Bi:.1})\n", .{ verb, path, size });
    };
    if (count == 0) try w.writeAll("Nothing to delete\n");
    return 0;
}

/// The bytes in a file, or in all files of a folder. Null if there is nothing at `path`.
fn sizeOf(io: Io, gpa: Allocator, path: []const u8) !?u64 {
    const stat = Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    if (stat.kind != .directory) return stat.size;
    var folder = try Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer folder.close(io);
    var walker = try folder.walk(gpa);
    defer walker.deinit();
    var size: u64 = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        size += (try entry.dir.statFile(io, entry.basename, .{})).size;
    }
    return size;
}
