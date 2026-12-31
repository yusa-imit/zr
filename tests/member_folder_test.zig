//! The tasks of a member of a workspace run in its folder, with its files, as if zr was started
//! there.

const std = @import("std");
const io = std.testing.io;
const gpa = std.testing.allocator;
const helpers = @import("helpers.zig");

const FILES = [_][2][]const u8{
    .{ "zr.toml", "[workspace]\nmembers = [\"app\", \"lib\"]\n" },
    .{ ".env", "ONE=workspace\nTWO=workspace\n" },
    .{ "lib/zr.toml", "[tasks.build]\ncmd = \"echo ran-lib\"\n" },
    .{ "app/.env", "ONE=member\n" },
    .{ "app/task.env", "THREE=file\n" },
    .{ "app/sub/in-sub.txt", "" },
    .{
        "app/zr.toml",
        \\[tasks.build]
        \\cmd = "echo ran-app; ls"
        \\[tasks.say]
        \\cmd = "echo said-$ONE-$TWO-$THREE"
        \\env_file = "task.env"
        \\[tasks.sub]
        \\cmd = "ls"
        \\cwd = "sub"
        \\[tasks.made]
        \\cmd = "echo ran-made; touch out.txt"
        \\sources = ["zr.toml"]
        \\generates = ["out.txt"]
        \\[workspace]
        \\dependencies = ["lib"]
        \\
    },
};

const Project = struct {
    tmp: std.testing.TmpDir,

    fn init() !Project {
        const tmp = std.testing.tmpDir(.{});
        for (FILES) |file| {
            const path, const text = file;
            if (std.fs.path.dirname(path)) |folder| try tmp.dir.createDirPath(io, folder);
            try tmp.dir.writeFile(io, .{ .sub_path = path, .data = text });
        }
        return .{ .tmp = tmp };
    }

    fn deinit(self: *Project) void {
        self.tmp.cleanup();
    }

    /// Runs zr in `folder`. Fails unless it succeeds, prints `text` and leaks nothing. The caller
    /// frees what it printed.
    fn run(self: *Project, folder: []const u8, args: []const []const u8, text: []const u8) ![]u8 {
        const path = try self.tmp.dir.realPathFileAlloc(io, folder, gpa);
        defer gpa.free(path);
        var result = try helpers.runZr(gpa, args, path);
        defer result.deinit();
        errdefer std.debug.print("{s}{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expectEqual(0, result.exit_code);
        try std.testing.expect(std.mem.find(u8, result.stdout, text) != null);
        try std.testing.expect(std.mem.find(u8, result.stderr, "leaked") == null);
        return gpa.dupe(u8, result.stdout);
    }

    /// The same from the folder of the workspace and from the one of the member.
    fn expectSame(self: *Project, task: []const u8, text: []const u8) !void {
        gpa.free(try self.run(".", &.{ "workspace", "run", task }, text));
        gpa.free(try self.run("app", &.{ "run", task }, text));
    }

    fn commit(self: *Project) !void {
        const path = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(path);
        const commands = [_][]const []const u8{
            &.{ "git", "init", "-q", "." },
            &.{ "git", "add", "." },
            &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "all" },
        };
        for (commands) |argv| {
            const result = try std.process.run(gpa, io, .{
                .argv = argv,
                .cwd = .{ .path = path },
            });
            defer gpa.free(result.stdout);
            defer gpa.free(result.stderr);
            try std.testing.expectEqual(0, result.term.exited);
        }
    }
};

test "member: a task runs in the folder of the member" {
    var project: Project = try .init();
    defer project.deinit();
    try project.expectSame("build", "task.env");
}

test "member: the cwd of a task counts from there" {
    var project: Project = try .init();
    defer project.deinit();
    try project.expectSame("sub", "in-sub.txt");
}

test "member: its files of the environment, and then the .env of the workspace" {
    var project: Project = try .init();
    defer project.deinit();
    try project.expectSame("say", "said-member-workspace-file");
}

test "member: what is up to date" {
    var project: Project = try .init();
    defer project.deinit();
    gpa.free(try project.run(".", &.{ "workspace", "run", "made" }, "ran-made"));
    const again = try project.run("app", &.{ "run", "made" }, "");
    defer gpa.free(again);
    try std.testing.expect(std.mem.find(u8, again, "ran-made") == null);
}

test "member: only those that a change affects" {
    var project: Project = try .init();
    defer project.deinit();
    try project.commit();
    try project.tmp.dir.writeFile(io, .{ .sub_path = "app/new.txt", .data = "" });
    const args = [_][]const u8{ "--affected", "HEAD", "workspace", "run", "build" };
    const output = try project.run(".", &args, "ran-app");
    defer gpa.free(output);
    try std.testing.expect(std.mem.find(u8, output, "ran-lib") == null);
}

test "member: those that depend on a changed one, without that one" {
    var project: Project = try .init();
    defer project.deinit();
    try project.commit();
    const file = "[tasks.build]\ncmd = \"echo ran-new-lib\"\n";
    try project.tmp.dir.writeFile(io, .{ .sub_path = "lib/zr.toml", .data = file });
    const args = [_][]const u8{ "affected", "build", "--include-dependents", "--exclude-self" };
    const output = try project.run(".", &args, "ran-app");
    defer gpa.free(output);
    try std.testing.expect(std.mem.find(u8, output, "ran-new-lib") == null);
}
