//! What git ignores: what a build makes, logs, files that are only for this computer.

const std = @import("std");
const glob = @import("../util/glob.zig");
const subprocess = @import("../util/subprocess.zig");
const Allocator = std.mem.Allocator;
const Names = []const []const u8;

const Ignored = @This();

/// Files, and folders with all that is in them.
paths: glob.Found = .empty,
/// For the names of `paths`.
arena: std.heap.ArenaAllocator,

/// `git ls-files` would name a folder too that is not ignored but has only files that are, and a
/// new file in it counts. This one does not disturb a git that runs at the same time.
const status = [_][]const u8{
    "git",          "--no-optional-locks", "status",                "--porcelain=v1",
    "-z",           "--ignored=matching",  "--untracked-files=all", "--ignore-submodules=all",
    "--no-renames", "--",                  ".",
};
const output_size_max = 64 * 1024 * 1024;

pub fn init(gpa: Allocator) Ignored {
    return .{ .arena = .init(gpa) };
}

pub fn deinit(self: *Ignored) void {
    self.arena.deinit();
}

pub fn clear(self: *Ignored) void {
    self.paths = .empty;
    _ = self.arena.reset(.retain_capacity);
}

/// Adds what git ignores in `dir` now. What it has ignored before can be gone, and still does not
/// count. What a pattern of `wanted` points to is not ignored. Nothing is if there is no git, no
/// repository, or if it ignores `dir` itself. `scratch` is an arena.
pub fn add(
    self: *Ignored,
    io: std.Io,
    scratch: Allocator,
    dir: std.Io.Dir,
    wanted: []const Names,
) !void {
    const here = try dir.realPathFileAlloc(io, ".", scratch);
    // git counts all paths from the top of the repository.
    const above_line = try outputOf(io, scratch, here, &.{ "git", "rev-parse", "--show-prefix" });
    const above = std.mem.trimEnd(u8, above_line orelse return, "\r\n");
    const output = try outputOf(io, scratch, here, &status) orelse return;
    var entries = std.mem.tokenizeScalar(u8, output, 0);
    while (entries.next()) |entry| {
        const name = std.mem.cutPrefix(u8, entry, "!! ") orelse continue;
        if (std.mem.startsWith(u8, above, name)) return;
        const own_name = std.mem.cutPrefix(u8, name, above) orelse continue;
        const path = try self.arena.allocator().dupe(u8, std.mem.trimEnd(u8, own_name, "/"));
        // git writes `/` on every system.
        std.mem.replaceScalar(u8, path, '/', std.fs.path.sep);
        const is_wanted = for (wanted) |patterns| {
            if (glob.anyPointsTo(patterns, path)) break true;
        } else false;
        if (!is_wanted) try self.paths.put(self.arena.allocator(), path, {});
    }
}

/// Null if it fails.
fn outputOf(io: std.Io, arena: Allocator, folder: []const u8, argv: Names) !?[]const u8 {
    const options: subprocess.RunOptions =
        .{ .argv = argv, .cwd = folder, .max_output_bytes = output_size_max };
    const result = subprocess.run(io, arena, options) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return null,
    };
    const has_passed = result.term == .exited and result.term.exited == 0;
    return if (has_passed) result.stdout else null;
}

/// Whether git ignores the file at `path`, or a folder that it is in.
pub fn has(self: *const Ignored, path: []const u8) bool {
    var next: ?[]const u8 = path;
    while (next) |part| : (next = std.fs.path.dirname(part)) {
        if (self.paths.contains(part)) return true;
    }
    return false;
}

test "add" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const files = [_][]const u8{
        "src/main.c", "src/main.o", "out/a", "out/b/c", "in/out/d",
        "in/한 글.o",
        "logs/new.c",
    };
    // The last one comes later, where everything else is ignored.
    for (files[0..6] ++ .{"logs/a.o"}) |path| {
        try tmp.dir.createDirPath(io, std.fs.path.dirnamePosix(path).?);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "" });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "*.o\nout/\n" });
    var ignored: Ignored = .init(gpa);
    defer ignored.deinit();
    const all: Names = &.{"**"};
    // No repository, or one that ignores this folder.
    try ignored.add(io, arena.allocator(), tmp.dir, &.{all});
    try std.testing.expectEqual(0, ignored.paths.count());

    const here = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    const git = try outputOf(io, arena.allocator(), here, &.{ "git", "init", "-q" });
    try std.testing.expect(git != null);
    const cases = [_]struct { Names, [files.len]bool }{
        .{ all, .{ false, true, true, true, true, true, false } },
        .{ &.{"out/**/*.js"}, .{ false, true, false, false, true, true, false } },
        .{ &.{ "src", "**/out/d" }, .{ false, true, false, false, false, true, false } },
    };
    for (cases) |case| {
        ignored.clear();
        try ignored.add(io, arena.allocator(), tmp.dir, &.{ &.{"zr.toml"}, case[0] });
        for (files, case[1]) |file, is_ignored| {
            const path = try arena.allocator().dupe(u8, file);
            std.mem.replaceScalar(u8, path, '/', std.fs.path.sep);
            const found = .{ case[0], file, ignored.has(path) };
            try std.testing.expectEqualDeep(.{ case[0], file, is_ignored }, found);
        }
    }
    ignored.clear();
    var src = try tmp.dir.openDir(io, "src", .{});
    defer src.close(io);
    try ignored.add(io, arena.allocator(), src, &.{all});
    try std.testing.expectEqual(1, ignored.paths.count());
    try std.testing.expect(ignored.has("main.o"));
    var out = try tmp.dir.openDir(io, "out/b", .{});
    defer out.close(io);
    ignored.clear();
    try ignored.add(io, arena.allocator(), out, &.{all});
    try std.testing.expectEqual(0, ignored.paths.count());
}
