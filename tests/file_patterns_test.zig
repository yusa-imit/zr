//! `sources` and `generates`: which files a pattern names, and when a task has to run again.

const std = @import("std");
const io = std.testing.io;
const gpa = std.testing.allocator;
const helpers = @import("helpers.zig");

const Project = struct {
    tmp: std.testing.TmpDir,
    path: [:0]u8,

    fn init(settings: []const u8) !Project {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "src/a/b");
        for ([_][]const u8{ "src/top.txt", "src/a/one.txt", "src/a/b/two.txt" }) |path| {
            try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "1" });
        }
        try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = settings });
        return .{ .tmp = tmp, .path = try tmp.dir.realPathFileAlloc(io, ".", gpa) };
    }

    fn deinit(self: *Project) void {
        gpa.free(self.path);
        self.tmp.cleanup();
    }

    /// Writes a file, later than all that was written before.
    fn change(self: *Project, path: []const u8) !void {
        try io.sleep(.fromMilliseconds(20), .awake);
        try self.tmp.dir.writeFile(io, .{ .sub_path = path, .data = "2" });
        try io.sleep(.fromMilliseconds(20), .awake);
    }

    fn expectRun(self: *Project, does_run: bool) !void {
        var result = try helpers.runZr(gpa, &.{ "run", "build" }, self.path);
        defer result.deinit();
        errdefer std.debug.print("{s}{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expectEqual(0, result.exit_code);
        const ran = std.mem.find(u8, result.stdout, "ran-build") != null;
        try std.testing.expectEqual(does_run, ran);
    }

    fn expectStatus(self: *Project, mark: []const u8) !void {
        var result = try helpers.runZr(gpa, &.{ "list", "--status" }, self.path);
        defer result.deinit();
        errdefer std.debug.print("{s}{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expectEqual(0, result.exit_code);
        try std.testing.expect(std.mem.find(u8, result.stdout, mark) != null);
    }
};

test "sources: ** finds the files at every depth" {
    var project: Project = try .init(
        \\[tasks.build]
        \\cmd = "echo ran-build; touch out.txt"
        \\sources = ["src/**/*.txt"]
        \\generates = ["out.txt"]
        \\
    );
    defer project.deinit();
    try project.expectRun(true);
    try project.expectRun(false);
    const changed = [_][]const u8{
        "src/top.txt", "src/a/one.txt", "src/a/b/two.txt", "src/a/b/new.txt",
    };
    for (changed) |path| {
        errdefer std.debug.print("after a change of {s}\n", .{path});
        try project.change(path);
        try project.expectRun(true);
        try project.expectRun(false);
    }
}

test "sources: a folder means all files in it" {
    var project: Project = try .init(
        \\[tasks.build]
        \\cmd = "echo ran-build; touch out.txt"
        \\sources = ["src"]
        \\generates = ["out.txt"]
        \\
    );
    defer project.deinit();
    try project.expectRun(true);
    try project.expectRun(false);
    try project.change("src/a/b/two.txt");
    try project.expectRun(true);
    try project.expectRun(false);
}

test "generates: a pattern that no file fits is not up to date" {
    var project: Project = try .init(
        \\[tasks.build]
        \\cmd = "echo ran-build; mkdir -p dist/js; touch dist/js/a.js"
        \\sources = ["src/top.txt"]
        \\generates = ["dist/js/*.js"]
        \\
    );
    defer project.deinit();
    try project.expectStatus("✗");
    try project.expectRun(true);
    try project.expectRun(false);
    try project.expectStatus("✓");
    try project.tmp.dir.deleteTree(io, "dist");
    try project.expectRun(true);
}

test "sources: one that is not there does not end the list" {
    var project: Project = try .init(
        \\[tasks.build]
        \\cmd = "echo ran-build; touch out.txt"
        \\sources = ["src/none.txt"]
        \\generates = ["out.txt"]
        \\
    );
    defer project.deinit();
    try project.expectRun(true);
    try project.expectRun(true);
    try project.expectStatus("✗");
}
