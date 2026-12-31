//! `zr validate`, and what other commands say about the same mistakes.

const std = @import("std");
const helpers = @import("helpers.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

const Text = []const u8;

/// Runs `zr` with `args` where zr.toml is `settings`.
fn runWith(settings: Text, args: []const Text) !helpers.ZrResult {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    gpa.free(try helpers.writeTmpConfig(gpa, tmp.dir, settings));
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    return helpers.runZr(gpa, args, path);
}

fn expect(settings: Text, args: []const Text, code: u8, stdout: Text, stderr: Text) !void {
    var result = try runWith(settings, args);
    defer result.deinit();
    errdefer std.debug.print("{s}\n{s}\n", .{ settings, result.stderr });
    try std.testing.expectEqualStrings(stdout, result.stdout);
    try std.testing.expectEqualStrings(stderr, result.stderr);
    try std.testing.expectEqual(code, result.exit_code);
}

/// Looks for `texts` on the stderr of a command that fails.
fn expectRefused(settings: Text, args: []const Text, texts: []const Text) !void {
    var result = try runWith(settings, args);
    defer result.deinit();
    errdefer std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
    try std.testing.expectEqual(1, result.exit_code);
    for (texts) |text| try std.testing.expect(std.mem.find(u8, result.stderr, text) != null);
}

test "settings without a mistake" {
    const cases = [_][2]Text{
        .{ "", "0 tasks" },
        .{ "[tasks.a]\ncmd = 'a'\n", "1 task" },
        .{
            \\[tasks]
            \\a = { cmd = "a", tags = [], deps = [] }
            \\"with space" = { cmd = "b", deps_optional = ["gone"] }
            \\all = { deps_serial = ["a"], deps_if = [{ task = "with space", condition = "true" }] }
            \\[tasks.m]
            \\cmd = "m ${matrix.os}"
            \\matrix = { os = ["linux", "macos"] }
            \\deps = ["a"]
            \\[workflows.w]
            \\tasks = ["a", "all"]
            \\[workspace]
            \\members = ["x"]
            \\
            ,
            "4 tasks, 1 workflow",
        },
    };
    for (cases) |case| {
        const stdout = try std.mem.concat(gpa, u8, &.{ "✓ Configuration valid: ", case[1], "\n" });
        defer gpa.free(stdout);
        try expect(case[0], &.{"validate"}, 0, stdout, "");
        try expect(case[0], &.{ "validate", "--strict" }, 0, stdout, "");
    }
}

test "names that lead nowhere" {
    try expect(
        \\[settings]
        \\before_all = ["one"]
        \\after_all = ["build"]
        \\on_error = ["two"]
        \\[tasks.build]
        \\cmd = "b"
        \\deps = ["biuld", "completely-different"]
        \\concurrency_group = "disk"
        \\[tasks.all]
        \\deps_serial = ["build", "x"]
        \\deps_if = [{ task = "y", condition = "false" }]
        \\[tasks.m]
        \\cmd = "m"
        \\matrix = { os = ["linux", "macos"] }
        \\deps = ["z"]
        \\[concurrency_groups.disc]
        \\[profiles.p.tasks.bulid]
        \\cmd = "other"
        \\[[workflows.w.stages]]
        \\name = "first"
        \\tasks = ["build", "tset"]
        \\on_failure = "clean"
        \\
    , &.{"validate"}, 1, "",
        \\✗ tasks.all.deps_serial: there is no task "x"
        \\✗ tasks.all.deps_if: there is no task "y"
        \\✗ tasks.build.deps: there is no task "biuld". Did you mean "build"?
        \\✗ tasks.build.deps: there is no task "completely-different"
        \\✗ tasks.build.concurrency_group: there is no [concurrency_groups.disk]
        \\✗ tasks.m.deps: there is no task "z"
        \\✗ workflows.w, stage first: there is no task "tset"
        \\✗ workflows.w, stage first: there is no task "clean"
        \\✗ profiles.p.tasks: there is no task "bulid". Did you mean "build"?
        \\✗ settings.before_all: there is no task "one"
        \\✗ settings.on_error: there is no task "two"
        \\✗ Configuration not valid: 11 errors
        \\
    );
}

test "what has no effect is a warning, and an error with --strict" {
    const settings =
        \\[tasks.a]
        \\description = "nothing"
        \\[tasks.b]
        \\cmd = "  "
        \\[tasks.c]
        \\cmd = "c"
        \\cache = true
        \\[workflows.w]
        \\description = "nothing"
        \\[[workflows.x.stages]]
        \\tasks = ["c", "c"]
        \\
    ;
    const warnings =
        \\⚠ tasks.a: it has neither a command nor a dependency
        \\⚠ tasks.b: it has neither a command nor a dependency
        \\⚠ tasks.c.cache: it has no effect without `sources`
        \\⚠ workflows.w: it has no stage
        \\⚠ workflows.x, stage stage-1: "c" is there twice, and runs once
        \\
    ;
    const stdout = "✓ Configuration valid: 3 tasks, 2 workflows, 5 warnings\n";
    try expect(settings, &.{"validate"}, 0, stdout, warnings);
    const strict = warnings ++ "✗ Configuration not valid: 5 warnings\n";
    try expect(settings, &.{ "validate", "--strict" }, 1, "", strict);
}

test "the reader names the place of a mistake" {
    const field = "[tasks.a]\ncmd = 'a'\ntimeuot = '1s'\n";
    try expectRefused(field, &.{"validate"}, &.{"zr.toml:3:1: tasks.a: unknown field \"timeuot\""});
    try expectRefused("[tasks.a\ncmd = 'a'\n", &.{"validate"}, &.{"zr.toml:1:"});
}

test "tasks that need each other are refused and named" {
    // It depends on where the search begins which of the two is first.
    const settings =
        \\[tasks.start]
        \\cmd = "echo start"
        \\deps = ["a"]
        \\[tasks.a]
        \\cmd = "echo a"
        \\deps_serial = ["b"]
        \\[tasks.b]
        \\cmd = "echo b"
        \\deps = ["a"]
        \\[[workflows.w.stages]]
        \\name = "first"
        \\tasks = ["start"]
        \\
    ;
    try expectRefused(settings, &.{"validate"}, &.{"✗ tasks: circular dependency: a → b → a"});
    try expectRefused(settings, &.{ "graph", "--ascii" }, &.{"circular dependency"});
    try expectRefused(settings, &.{ "run", "start" }, &.{"run: circular dependency: a → b → a"});
    try expectRefused(settings, &.{ "run", "start", "--dry-run" }, &.{"a → b → a"});
    const where = "workflow: stage 'first': circular dependency: a → b → a";
    try expectRefused(settings, &.{ "workflow", "w" }, &.{where});
}

test "a circle through a condition is an error only if the condition holds" {
    const start =
        \\[tasks.a]
        \\deps_if = [{ task = "b", condition = "true" }]
        \\[tasks.b]
        \\cmd = "b"
        \\deps_if = [{ task = "a", condition =
    ;
    const circle = "tasks: circular dependency: a → b → a";
    try expectRefused(start ++ " 'true' }]\n", &.{"validate"}, &.{"✗ " ++ circle});
    const warning = "⚠ " ++ circle ++ ", if all conditions hold\n";
    const stdout = "✓ Configuration valid: 2 tasks, 1 warning\n";
    try expect(start ++ " 'false' }]\n", &.{"validate"}, 0, stdout, warning);
}

test "a task that needs one that is not there is refused, and both are named" {
    const settings =
        \\[tasks.start]
        \\cmd = "echo start"
        \\deps = ["middle"]
        \\[tasks.middle]
        \\deps_serial = ["biuld"]
        \\[tasks.build]
        \\cmd = "echo build"
        \\[[workflows.w.stages]]
        \\tasks = ["biuld"]
        \\
    ;
    try expectRefused(settings, &.{ "run", "start" }, &.{"task 'middle' needs 'biuld'"});
    try expectRefused(settings, &.{ "workflow", "w" }, &.{"task 'biuld' not found"});
}

test "validate --schema" {
    var result = try runWith("[tasks.a", &.{ "validate", "--schema" });
    defer result.deinit();
    try std.testing.expectEqual(0, result.exit_code);
    for ([_]Text{
        "\n[tasks.NAME]\ncmd = \"text\"\n",
        "\n[[workflows.NAME.stages]]\n",
        "\npoint = \"before\"  # or \"after\"",
        "\ntimeout = \"30s\"  # or \"500ms\", \"5m\", \"2h\"\n",
    }) |text| try std.testing.expect(std.mem.find(u8, result.stdout, text) != null);
}
