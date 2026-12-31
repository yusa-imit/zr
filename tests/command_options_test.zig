//! What a command does not know, it names, and then it does nothing. `zr run` has its own file.

const std = @import("std");
const io = std.testing.io;
const gpa = std.testing.allocator;
const helpers = @import("helpers.zig");

const Args = []const []const u8;

const SETTINGS =
    \\[tasks.build]
    \\cmd = "echo built >> runs.txt"
    \\tags = ["ci"]
    \\
    \\[tasks.test]
    \\cmd = "echo tested >> runs.txt"
    \\deps = ["build"]
    \\
    \\[workflows.release]
    \\stages = [{ name = "all", tasks = ["build"] }]
    \\
;

/// A project with a second file of settings, whose only task is `other`.
const Project = struct {
    tmp: std.testing.TmpDir,
    path: [:0]u8,
    env: std.process.Environ.Map,

    fn init() !Project {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = SETTINGS });
        const other = "[tasks.other]\ncmd = \"echo other\"\n";
        try tmp.dir.writeFile(io, .{ .sub_path = "other.toml", .data = other });
        const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(path);
        var env: std.process.Environ.Map = .init(gpa);
        errdefer env.deinit();
        try env.put("HOME", path);
        return .{ .tmp = tmp, .path = path, .env = env };
    }

    fn deinit(project: *Project) void {
        project.env.deinit();
        gpa.free(project.path);
        project.tmp.cleanup();
    }

    fn expectRefused(project: *Project, args: Args, stderr: []const u8) !void {
        var result = try helpers.runZrEnv(gpa, args, project.path, &project.env);
        defer result.deinit();
        errdefer std.debug.print("{s} ...\n{s}|{s}\n", .{ args[0], result.stdout, result.stderr });
        try std.testing.expect(std.mem.find(u8, result.stderr, stderr) != null);
        try std.testing.expectEqualStrings("", result.stdout);
        try std.testing.expectEqual(1, result.exit_code);
    }
};

test "an unknown option, or a word too many, is refused by every command" {
    var project: Project = try .init();
    defer project.deinit();
    // Each would do something if the last word were not there.
    const commands = [_]struct { name: []const u8, words: Args }{
        .{ .name = "affected", .words = &.{ "affected", "build" } },
        .{ .name = "cache status", .words = &.{ "cache", "status" } },
        .{ .name = "cd", .words = &.{ "cd", "app" } },
        .{ .name = "clean", .words = &.{ "clean", "--cache" } },
        .{ .name = "completion", .words = &.{ "completion", "bash" } },
        .{ .name = "env", .words = &.{"env"} },
        .{ .name = "export", .words = &.{"export"} },
        .{ .name = "graph", .words = &.{"graph"} },
        .{ .name = "graph", .words = &.{ "graph", "--type=tasks" } },
        .{ .name = "help", .words = &.{ "help", "build" } },
        .{ .name = "history", .words = &.{ "history", "clear" } },
        .{ .name = "init", .words = &.{"init"} },
        .{ .name = "list", .words = &.{ "list", "build" } },
        .{ .name = "man", .words = &.{ "man", "build" } },
        .{ .name = "repo graph", .words = &.{ "repo", "graph" } },
        .{ .name = "repo run", .words = &.{ "repo", "run", "build" } },
        .{ .name = "repo status", .words = &.{ "repo", "status" } },
        .{ .name = "repo sync", .words = &.{ "repo", "sync" } },
        .{ .name = "shell-hook", .words = &.{ "shell-hook", "bash" } },
        .{ .name = "show", .words = &.{ "show", "build" } },
        .{ .name = "status", .words = &.{"status"} },
        .{ .name = "tags", .words = &.{ "tags", "ci" } },
        .{ .name = "upgrade", .words = &.{"upgrade"} },
        .{ .name = "validate", .words = &.{"validate"} },
        .{ .name = "which", .words = &.{ "which", "build" } },
        .{ .name = "workflow", .words = &.{ "workflow", "release" } },
        .{ .name = "workspace list", .words = &.{ "workspace", "list" } },
        .{ .name = "workspace run", .words = &.{ "workspace", "run", "build" } },
        .{ .name = "workspace sync", .words = &.{ "workspace", "sync", "zr-repos.toml" } },
    };
    for (commands) |command| {
        inline for (.{
            .{ "--wrong", "{s}: unknown option --wrong\n" },
            .{ "extra", "{s}: unexpected argument 'extra'\n" },
        }) |case| {
            const last, const format = case;
            const args = try std.mem.concat(gpa, []const u8, &.{ command.words, &.{last} });
            defer gpa.free(args);
            const text = try std.fmt.allocPrint(gpa, format, .{command.name});
            defer gpa.free(text);
            try project.expectRefused(args, text);
        }
    }
    // These take any number of words.
    inline for (.{ "cache clear", "explain build", "watch build" }) |command| {
        const name = if (command[0] == 'c') command else command[0 .. command.len - " build".len];
        const args: []const []const u8 = comptime words: {
            const space = std.mem.findScalar(u8, command, ' ').?;
            break :words &.{ command[0..space], command[space + 1 ..], "--wrong" };
        };
        const hint = "\n  Hint: zr " ++ name ++ " --help\n";
        try project.expectRefused(args, name ++ ": unknown option --wrong\n" ++ hint);
    }
}

test "a typing error in an option gets a hint" {
    var project: Project = try .init();
    defer project.deinit();
    const hint = "list: unknown option --tag=ci\n\n  Hint: did you mean --tags?\n";
    try project.expectRefused(&.{ "list", "--tag=ci" }, hint);
    try project.tmp.dir.deleteFile(io, "zr.toml");
    // It made a file with an example before.
    const from_npm = "init: unknown option --form-npm\n\n  Hint: did you mean --from-npm?\n";
    try project.expectRefused(&.{ "init", "--form-npm" }, from_npm);
    const file = project.tmp.dir.access(io, "zr.toml", .{});
    try std.testing.expectError(error.FileNotFound, file);
}

test "a missing word or a wrong value is named" {
    var project: Project = try .init();
    defer project.deinit();
    const cases = [_]struct { Args, []const u8 }{
        .{ &.{"which"}, "which: missing task name\n" },
        .{ &.{"watch"}, "watch: missing task name\n" },
        .{ &.{"workflow"}, "workflow: missing workflow name\n" },
        .{ &.{"cd"}, "cd: missing workspace member\n" },
        .{ &.{"explain"}, "explain: missing task name\n" },
        .{ &.{"show"}, "show: missing task name\n" },
        .{ &.{"shell-hook"}, "shell-hook: missing shell\n" },
        .{ &.{ "completion", "--install" }, "completion: missing shell\n" },
        .{ &.{ "workspace", "run" }, "workspace run: missing task name\n" },
        .{ &.{ "history", "--limit=many" }, "history: wrong value --limit=many\n" },
        .{ &.{ "history", "--limit=-1" }, "history: wrong value --limit=-1\n" },
        .{ &.{ "history", "claer" }, "history: unexpected argument 'claer'\n" },
        .{ &.{ "show", "build", "--output", "--head", "x" }, "show: wrong value x\n" },
        .{ &.{ "list", "--tags" }, "list: missing value after --tags\n" },
        .{ &.{ "list", "--recent=x" }, "list: wrong value --recent=x\n" },
        .{
            &.{ "list", "--sort=size" },
            "list: wrong value --sort=size\n\n  Hint: name, freq, time, recent or priority\n",
        },
        .{
            &.{ "graph", "--type", "x" },
            "graph: wrong value --type=x\n\n  Hint: workspace or tasks\n",
        },
        .{ &.{ "graph", "--format=x" }, "graph: wrong value --format=x\n" },
        .{ &.{ "history", "--format=csv" }, "--format: unknown format 'csv'\n" },
    };
    for (cases) |case| try project.expectRefused(case[0], case[1]);
}

test "graph: reads the file of --config in every format" {
    var project: Project = try .init();
    defer project.deinit();
    inline for (.{ &.{}, &.{"--type=tasks"}, &.{"--format=dot"}, &.{"--ascii"} }) |more| {
        const args: Args = &.{ "graph", "--config", "other.toml" };
        const all = try std.mem.concat(gpa, []const u8, &.{ args, @as(Args, more) });
        defer gpa.free(all);
        var result = try helpers.runZrEnv(gpa, all, project.path, &project.env);
        defer result.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expect(std.mem.find(u8, result.stdout, "other") != null);
        try std.testing.expect(std.mem.find(u8, result.stdout, "build") == null);
        try std.testing.expectEqual(0, result.exit_code);
    }
}
