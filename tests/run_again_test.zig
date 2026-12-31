//! `zr !!` and `zr !-N` run a task of the history again, with the values that it had.

const std = @import("std");
const io = std.testing.io;
const gpa = std.testing.allocator;
const helpers = @import("helpers.zig");

const SETTINGS =
    \\[tasks.add]
    \\cmd = "printf '%s|' \"$COUNT\" \"$UNIT\" >> runs.txt"
    \\env = { COUNT = "{{count}}", UNIT = "{{unit}}" }
    \\params = [{ name = "count" }, { name = "unit", default = "m" }]
    \\
    \\[tasks.all]
    \\cmd = "printf 'all|' >> runs.txt"
    \\deps = ["one"]
    \\
    \\[tasks.one]
    \\cmd = "printf 'one|' >> runs.txt"
    \\
    \\[tasks.login]
    \\cmd = "printf '%s|' \"$TOKEN\" >> runs.txt"
    \\env = { TOKEN = "{{token}}" }
    \\input_prompt = [{ name = "token", prompt = "Token", type = "secret" }]
    \\
;

const Project = struct {
    tmp: std.testing.TmpDir,

    fn init() !Project {
        const tmp = std.testing.tmpDir(.{});
        try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = SETTINGS });
        try tmp.dir.createDirPath(io, "deep/down");
        return .{ .tmp = tmp };
    }

    fn deinit(self: *Project) void {
        self.tmp.cleanup();
    }

    /// Runs zr in `folder` and checks its exit code, `runs.txt` after it, and what it says.
    fn expect(
        self: *Project,
        folder: []const u8,
        args: []const []const u8,
        code: u8,
        runs: []const u8,
        text: []const u8,
    ) !void {
        const path = try self.tmp.dir.realPathFileAlloc(io, folder, gpa);
        defer gpa.free(path);
        var result = try helpers.runZr(gpa, args, path);
        defer result.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
        const found = try self.read("runs.txt");
        defer gpa.free(found);
        try std.testing.expectEqualStrings(runs, found);
        try std.testing.expectEqual(code, result.exit_code);
        const is_said = std.mem.find(u8, result.stdout, text) != null or
            std.mem.find(u8, result.stderr, text) != null;
        try std.testing.expect(is_said);
        try self.tmp.dir.writeFile(io, .{ .sub_path = "runs.txt", .data = "" });
    }

    fn read(self: *Project, path: []const u8) ![]const u8 {
        const limit: std.Io.Limit = .limited(1 << 16);
        return self.tmp.dir.readFileAlloc(io, path, gpa, limit) catch |err| switch (err) {
            error.FileNotFound => gpa.dupe(u8, ""),
            else => |e| return e,
        };
    }
};

test "run again: the last run, or one before it, with its values" {
    var project: Project = try .init();
    defer project.deinit();
    try project.expect(".", &.{"!!"}, 1, "", "No task history found");
    try project.expect(".", &.{ "run", "add", "3", "unit=km" }, 0, "3|km|", "");
    try project.expect(".", &.{ "run", "all" }, 0, "one|all|", "");
    try project.expect(".", &.{"!!"}, 0, "one|all|", "Re-running: all");
    // The one just before is `!!` itself.
    try project.expect("deep/down", &.{"!-3"}, 0, "3|km|", "Re-running: add count=3 unit=km");
    try project.expect(".", &.{"!-5"}, 1, "", "only 4 tasks");
}

test "run again: values with characters that the history uses itself" {
    var project: Project = try .init();
    defer project.deinit();
    const long: [3000]u8 = @splat('x');
    const values = [_][]const u8{ "a,unit=b", "one\ttwo\nthree", "50%, 2%2C", "", &long };
    for (values) |value| {
        const word = try std.mem.concat(gpa, u8, &.{ "count=", value });
        defer gpa.free(word);
        const runs = try std.mem.concat(gpa, u8, &.{ value, "|m|" });
        defer gpa.free(runs);
        try project.expect(".", &.{ "run", "add", word }, 0, runs, "");
        try project.expect(".", &.{"!!"}, 0, runs, "");
    }
}

test "run again: it takes the options of run" {
    var project: Project = try .init();
    defer project.deinit();
    try project.expect(".", &.{ "run", "all" }, 0, "one|all|", "");
    try project.expect(".", &.{ "!!", "--only" }, 0, "all|", "");
    try project.expect(".", &.{ "!!", "--dry-run" }, 0, "", "Dry run");
    try project.expect(".", &.{ "!!", "--onyl" }, 1, "", "run: unknown option --onyl");
}

test "run again: an answer to a secret question is not in the history" {
    var project: Project = try .init();
    defer project.deinit();
    const input = "token=sesame";
    try project.expect(".", &.{ "run", "login", "--input", input }, 0, "sesame|", "");
    const text = try project.read(".zr_history");
    defer gpa.free(text);
    try std.testing.expect(std.mem.find(u8, text, "login") != null);
    try std.testing.expect(std.mem.find(u8, text, "sesame") == null);
    try project.expect(".", &.{"!!"}, 1, "", "--input token=VALUE");
    try project.expect(".", &.{ "!!", "--input", input }, 0, "sesame|", "");
}
