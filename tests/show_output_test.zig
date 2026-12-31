//! `zr show TASK --output`: what a task has written into its `output_file`.

const std = @import("std");
const helpers = @import("helpers.zig");
const Session = @import("session.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

const SETTINGS =
    \\[tasks.a]
    \\cmd = "true"
    \\output_file = "logs/a.log"
    \\
    \\[tasks.b]
    \\cmd = "true"
    \\output_file = "logs/b.log"
    \\
    \\[tasks.none]
    \\cmd = "true"
    \\
;

const Project = struct {
    tmp: std.testing.TmpDir,
    path: [:0]const u8,

    fn init(text: []const u8) !Project {
        const tmp = std.testing.tmpDir(.{});
        try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = SETTINGS });
        try tmp.dir.createDir(io, "logs", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "logs/a.log", .data = text });
        return .{ .tmp = tmp, .path = try tmp.dir.realPathFileAlloc(io, ".", gpa) };
    }

    fn deinit(self: *Project) void {
        gpa.free(self.path);
        self.tmp.cleanup();
    }
};

fn expectShown(path: []const u8, args: []const []const u8, shown: []const u8) !void {
    const all = try std.mem.concat(gpa, []const u8, &.{ &.{ "show", "a", "--output" }, args });
    defer gpa.free(all);
    errdefer for (args) |arg| std.debug.print("with {s}\n", .{arg});
    var result = try helpers.runZr(gpa, all, path);
    defer result.deinit();
    try std.testing.expectEqualStrings(shown, result.stdout);
    try std.testing.expectEqual(0, result.exit_code);
}

test "show output: the lines that are asked for" {
    var project: Project = try .init("one\nbad 1\nbad 2 bad\n\nbad 3\nlast");
    defer project.deinit();
    const Case = struct { []const []const u8, []const u8 };
    const cases = [_]Case{
        .{ &.{}, "one\nbad 1\nbad 2 bad\n\nbad 3\nlast\n" },
        .{ &.{ "--head", "2" }, "one\nbad 1\n" },
        .{ &.{ "--head", "0" }, "" },
        .{ &.{ "--head", "99" }, "one\nbad 1\nbad 2 bad\n\nbad 3\nlast\n" },
        .{ &.{ "--tail", "2" }, "bad 3\nlast\n" },
        .{ &.{ "--tail", "0" }, "" },
        .{ &.{ "--tail", "99" }, "one\nbad 1\nbad 2 bad\n\nbad 3\nlast\n" },
        .{ &.{ "--filter", "bad" }, "bad 1\nbad 2 bad\nbad 3\n" },
        .{ &.{ "--filter", "bad", "--tail", "1" }, "bad 3\n" },
        .{ &.{ "--search", "bad", "--filter", "2" }, "bad 2 bad\n" },
        .{ &.{ "--filter", "bad", "--head", "2", "--tail", "1" }, "bad 2 bad\n" },
        .{ &.{ "--filter", "none" }, "" },
    };
    for (cases) |case| try expectShown(project.path, case[0], case[1]);
}

test "show output: a line of 3 MiB is not cut, and an empty file has none" {
    const long = try gpa.alloc(u8, 3 << 20);
    defer gpa.free(long);
    @memset(long, 'x');
    long[long.len - 1] = '\n';
    var project: Project = try .init(long);
    defer project.deinit();
    try expectShown(project.path, &.{}, long);
    try project.tmp.dir.writeFile(io, .{ .sub_path = "logs/a.log", .data = "" });
    try expectShown(project.path, &.{}, "");
}

test "show output: the file belongs to the folder of zr.toml" {
    var project: Project = try .init("text\n");
    defer project.deinit();
    const logs = try std.fs.path.join(gpa, &.{ project.path, "logs" });
    defer gpa.free(logs);
    try expectShown(logs, &.{}, "text\n");
    try expectShown(logs, &.{ "--config", "../zr.toml" }, "text\n");
}

test "show output: why there is nothing to show" {
    var project: Project = try .init("");
    defer project.deinit();
    const Case = struct { []const u8, []const u8 };
    const cases = [_]Case{
        .{ "b", "logs/b.log: FileNotFound" },
        .{ "none", "the task 'none' has no output_file" },
        .{ "gone", "'gone' not found" },
    };
    for (cases) |case| {
        const args = [_][]const u8{ "show", case[0], "--output" };
        var result = try helpers.runZr(gpa, &args, project.path);
        defer result.deinit();
        errdefer std.debug.print("{s}: {s}\n", .{ case[0], result.stderr });
        try std.testing.expectEqual(1, result.exit_code);
        try std.testing.expect(std.mem.find(u8, result.stderr, case[1]) != null);
    }
}

test "show output: --follow shows what comes, also when the task starts again" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var project: Project = try .init("no 0\nyes 1\nyes 2\n");
    defer project.deinit();
    const args = [_][]const u8{
        "show", "a", "--output", "--follow", "--tail", "1", "--filter", "yes",
    };
    var session: Session = try .start(project.tmp.dir, &args);
    defer session.deinit();
    try session.expect("yes 2\n");
    var file = try project.tmp.dir.openFile(io, "logs/a.log", .{ .mode = .read_write });
    defer file.close(io);
    try file.writePositionalAll(io, "no 3\nyes 4\nyes", try file.length(io));
    try session.expect("yes 4\n");
    try file.writePositionalAll(io, " 5\n", try file.length(io));
    try session.expect("yes 5\n");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "logs/a.log", .data = "yes 6\n" });
    try session.expect("yes 6\n");
    const shown = session.shown.items;
    try std.testing.expectEqualStrings("yes 2\nyes 4\nyes 5\nyes 6\n", shown);
}
