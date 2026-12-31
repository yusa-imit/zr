//! zr started in a folder below the one of zr.toml does what it does there. Only the paths in its
//! arguments count from where it was started.

const std = @import("std");
const io = std.testing.io;
const gpa = std.testing.allocator;
const helpers = @import("helpers.zig");

const SETTINGS =
    \\[tasks.where]
    \\cmd = "pwd; ls"
    \\cwd = "web"
    \\[tasks.build]
    \\cmd = "echo ran-build; cat in.txt > out.txt"
    \\sources = ["in.txt"]
    \\generates = ["out.txt"]
    \\[tasks.say]
    \\cmd = "echo said-$FROM_DOTENV-$FROM_FILE-$FROM_ARGUMENT"
    \\env_file = "task.env"
    \\[workspace]
    \\members = ["web"]
    \\
;

const Project = struct {
    tmp: std.testing.TmpDir,

    fn init() !Project {
        const tmp = std.testing.tmpDir(.{});
        const files = [_][2][]const u8{
            .{ "zr.toml", SETTINGS },
            .{ ".env", "FROM_DOTENV=dotenv\n" },
            .{ "task.env", "FROM_FILE=file\n" },
            .{ "in.txt", "1" },
            .{ "web/in-web.txt", "" },
            .{ "web/zr.toml", "[tasks.dev]\ncmd = \"echo dev\"\n" },
            .{ "below/deep/here.env", "FROM_ARGUMENT=argument\n" },
        };
        for (files) |file| {
            const path, const text = file;
            if (std.fs.path.dirname(path)) |folder| try tmp.dir.createDirPath(io, folder);
            try tmp.dir.writeFile(io, .{ .sub_path = path, .data = text });
        }
        return .{ .tmp = tmp };
    }

    fn deinit(self: *Project) void {
        self.tmp.cleanup();
    }

    /// Runs zr in `folder` and fails unless it succeeds and prints `text`.
    fn expect(
        self: *Project,
        folder: []const u8,
        args: []const []const u8,
        text: []const u8,
    ) !void {
        const path = try self.tmp.dir.realPathFileAlloc(io, folder, gpa);
        defer gpa.free(path);
        var result = try helpers.runZr(gpa, args, path);
        defer result.deinit();
        errdefer std.debug.print("{s}{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expectEqual(0, result.exit_code);
        try std.testing.expect(std.mem.find(u8, result.stdout, text) != null);
    }

    fn has(self: *Project, path: []const u8) bool {
        self.tmp.dir.access(io, path, .{}) catch return false;
        return true;
    }
};

test "from below: the cwd of a task" {
    var project: Project = try .init();
    defer project.deinit();
    try project.expect("below/deep", &.{ "run", "where" }, "in-web.txt");
}

test "from below: the files of the environment" {
    var project: Project = try .init();
    defer project.deinit();
    try project.expect("below/deep", &.{ "run", "say" }, "said-dotenv-file-\n");
}

test "from below: what is up to date" {
    var project: Project = try .init();
    defer project.deinit();
    try project.expect("below/deep", &.{ "run", "build" }, "ran-build");
    try project.expect("below/deep", &.{ "list", "--status" }, "✓");
    try project.expect("below/deep", &.{ "run", "build", "--dry-run" }, "✓");
}

test "from below: one history" {
    var project: Project = try .init();
    defer project.deinit();
    try project.expect("below/deep", &.{ "run", "build" }, "ran-build");
    try std.testing.expect(project.has(".zr_history"));
    try std.testing.expect(!project.has("below/deep/.zr_history"));
    try project.expect(".", &.{"history"}, "build");
    try project.expect("below", &.{"history"}, "build");
}

test "from below: the members of the workspace" {
    var project: Project = try .init();
    defer project.deinit();
    try project.expect("below/deep", &.{ "workspace", "list" }, "web");
    try project.expect("below/deep", &.{ "workspace", "run", "dev" }, "dev");
}

test "from below: paths in arguments count from there" {
    var project: Project = try .init();
    defer project.deinit();
    const args = [_][]const u8{ "run", "say", "--env-file", "here.env", "--junit", "report.xml" };
    try project.expect("below/deep", &args, "said-dotenv-file-argument");
    try std.testing.expect(project.has("below/deep/report.xml"));
    try std.testing.expect(!project.has("report.xml"));
}

test "--config: its folder is the one of the project" {
    var project: Project = try .init();
    defer project.deinit();
    const args = [_][]const u8{ "--config", "../zr.toml", "run", "say" };
    try project.expect("below", &args, "said-dotenv-file-\n");
    try project.expect(".", &.{ "--config", "web/zr.toml", "run", "dev" }, "dev");
    try std.testing.expect(project.has("web/.zr_history"));
}

test "from below: init makes a project there" {
    var project: Project = try .init();
    defer project.deinit();
    try project.expect("below/deep", &.{"init"}, "");
    try std.testing.expect(project.has("below/deep/zr.toml"));
}
