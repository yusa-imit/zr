//! What `--format json` prints: JSON and nothing else, whatever the names and commands hold.

const std = @import("std");
const helpers = @import("helpers.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

const SETTINGS =
    \\[tasks."a\"b"]
    \\cmd = 'echo "x\y"; echo to-err >&2'
    \\description = "say \"hi\" \\ \n next"
    \\tags = ["t\"g"]
    \\aliases = ["al\"ias"]
    \\deps = ["c"]
    \\confirm_if = 'env.NONE == "1"'
    \\redact = ["Q\"R"]
    \\input_prompt = [{ name = "v", prompt = "\"1\"?", default = "\"", choices = ["\"", "2"] }]
    \\
    \\[tasks.c]
    \\cmd = "echo from-c"
    \\confirm = true
    \\
    \\[tasks.filtered]
    \\cmd = "echo one; echo two"
    \\redact = ["HOME"]
    \\
    \\[settings]
    \\before_all = ["filtered"]
    \\
    \\[workspace]
    \\members = ["member"]
    \\
;

const Project = struct {
    tmp: std.testing.TmpDir,

    fn init() !Project {
        const tmp = std.testing.tmpDir(.{});
        try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = SETTINGS });
        try tmp.dir.createDir(io, "member", .default_dir);
        const settings = "[tasks.t]\ncmd = \"echo from-member\"\n";
        try tmp.dir.writeFile(io, .{ .sub_path = "member/zr.toml", .data = settings });
        return .{ .tmp = tmp };
    }

    fn run(self: *Project, args: []const []const u8) !helpers.ZrResult {
        const path = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(path);
        return helpers.runZr(gpa, args, path);
    }
};

test "json: nothing else is on stdout" {
    var project: Project = try .init();
    defer project.tmp.cleanup();
    const commands = [_][]const []const u8{
        &.{ "run", "a\"b", "--yes", "--non-interactive" },
        &.{ "run", "filtered", "--grep", "one" },
        &.{ "workspace", "run", "t" },
        &.{"list"},
        &.{ "explain", "a\"b" },
        &.{ "run", "a\"b", "--explain" },
        &.{"graph"},
        &.{"tags"},
        &.{"status"},
        &.{"history"},
        &.{ "cache", "status" },
        &.{ "workspace", "list" },
    };
    for (commands) |command| {
        const args = try std.mem.concat(gpa, []const u8, &.{ command, &.{ "--format", "json" } });
        defer gpa.free(args);
        var result = try project.run(args);
        defer result.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expectEqual(0, result.exit_code);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
        defer parsed.deinit();
    }
}

test "json: what the tasks print is on stderr" {
    var project: Project = try .init();
    defer project.tmp.cleanup();
    const args = [_][]const u8{ "run", "a\"b", "--yes", "--non-interactive", "--json" };
    var result = try project.run(&args);
    defer result.deinit();
    errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
    for ([_][]const u8{ "from-c\n", "to-err\n" }) |text| {
        try std.testing.expect(std.mem.find(u8, result.stderr, text) != null);
    }
    try std.testing.expect(std.mem.startsWith(u8, result.stdout, "{"));
}

test "json: a question is on stderr" {
    var project: Project = try .init();
    defer project.tmp.cleanup();
    const args = [_][]const u8{ "run", "c", "--json" };
    var result = try helpers.runZrWithStdin(gpa, project.tmp.dir, &args, "y\n");
    defer result.deinit();
    errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
    try std.testing.expect(std.mem.find(u8, result.stderr, "[y/N]") != null);
    try std.testing.expect(std.mem.startsWith(u8, result.stdout, "{"));
}

test "json: a command that has none says so" {
    var project: Project = try .init();
    defer project.tmp.cleanup();
    const commands = [_][]const []const u8{
        &.{ "show", "c" },
        &.{ "which", "c" },
        &.{"validate"},
        &.{"env"},
        &.{ "export", "--task", "c" },
        &.{ "run", "c", "--dry-run" },
        &.{ "run", "c", "--show-env" },
    };
    for (commands) |command| {
        const args = try std.mem.concat(gpa, []const u8, &.{ command, &.{"--format=json"} });
        defer gpa.free(args);
        var result = try project.run(args);
        defer result.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expectEqual(1, result.exit_code);
        try std.testing.expectEqualStrings("", result.stdout);
        try std.testing.expect(std.mem.find(u8, result.stderr, "no JSON") != null);
    }
}
