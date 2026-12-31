//! Whether a task would only make again what is there already, by the times of its files.

const std = @import("std");
const glob = @import("../util/glob.zig");
const Allocator = std.mem.Allocator;

/// Whether each of `generates` is there and newer than all of `sources`. Both are patterns, in the
/// folder `cwd`. Without `generates` there is nothing to look at, so the task has to run.
pub fn isUpToDate(
    io: std.Io,
    gpa: Allocator,
    sources: []const []const u8,
    generates: []const []const u8,
    cwd: ?[]const u8,
) !bool {
    if (generates.len == 0) return false;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var folder = std.Io.Dir.cwd().openDir(io, cwd orelse ".", .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer folder.close(io);

    var oldest: i96 = std.math.maxInt(i96);
    for (generates) |pattern| {
        const files = try glob.find(io, arena.allocator(), folder, pattern);
        if (files.len == 0) return false;
        for (files) |path| oldest = @min(oldest, try timeOf(io, folder, path));
    }
    for (sources) |pattern| {
        const files = try glob.find(io, arena.allocator(), folder, pattern);
        // The command can say what is wrong with a file that is not there.
        if (files.len == 0 and !glob.hasWildcards(pattern)) return false;
        for (files) |path| if (try timeOf(io, folder, path) >= oldest) return false;
    }
    return true;
}

fn timeOf(io: std.Io, folder: std.Io.Dir, path: []const u8) !i96 {
    const stat = try folder.statFile(io, path, .{});
    return stat.mtime.nanoseconds;
}

test "isUpToDate" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    // From the oldest to the newest.
    for ([_][]const u8{ "old.c", "made.o", "new.c", "new.o" }) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "" });
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    const Case = struct { bool, []const []const u8, []const []const u8 };
    const cases = [_]Case{
        .{ true, &.{"old.c"}, &.{"made.o"} },
        .{ true, &.{ "old.c", "*.h" }, &.{"made.o"} },
        .{ true, &.{}, &.{"made.o"} },
        .{ true, &.{"*.c"}, &.{"new.o"} },
        .{ false, &.{"*.c"}, &.{"*.o"} },
        .{ false, &.{"new.c"}, &.{"made.o"} },
        .{ false, &.{"old.c"}, &.{ "made.o", "other.o" } },
        .{ false, &.{"old.c"}, &.{ "made.o", "none/*.o" } },
        .{ false, &.{ "old.c", "none.c" }, &.{"made.o"} },
        .{ false, &.{"old.c"}, &.{} },
    };
    for (cases, 0..) |case, index| {
        const does_fit, const sources, const generates = case;
        const does = try isUpToDate(io, gpa, sources, generates, cwd);
        // The number says which one is wrong.
        try std.testing.expectEqual(.{ index, does_fit }, .{ index, does });
    }
}
