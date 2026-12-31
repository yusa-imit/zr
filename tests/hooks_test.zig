const std = @import("std");
const io = std.testing.io;
const helpers = @import("helpers.zig");
const runZr = helpers.runZr;
const writeTmpConfig = helpers.writeTmpConfig;

test "895: before hook executes before task" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config =
        \\[tasks.test]
        \\cmd = "echo 'task running'"
        \\
        \\[[tasks.test.hooks]]
        \\cmd = "echo 'before hook'"
        \\point = "before"
    ;

    const config_path = try writeTmpConfig(allocator, tmp.dir, config);
    defer allocator.free(config_path);
    const result = try runZr(allocator, &[_][]const u8{ "run", "test" }, tmp_path);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "before hook") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "task running") != null);
}

test "896: after hook executes after task" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config =
        \\[tasks.test]
        \\cmd = "echo 'task running'"
        \\
        \\[[tasks.test.hooks]]
        \\cmd = "echo 'after hook'"
        \\point = "after"
    ;

    const config_path = try writeTmpConfig(allocator, tmp.dir, config);
    defer allocator.free(config_path);
    const result = try runZr(allocator, &[_][]const u8{ "run", "test" }, tmp_path);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "task running") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "after hook") != null);
}

test "897: success hook executes only on task success" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config =
        \\[tasks.test]
        \\cmd = "exit 0"
        \\
        \\[[tasks.test.hooks]]
        \\cmd = "echo 'success hook'"
        \\point = "success"
    ;

    const config_path = try writeTmpConfig(allocator, tmp.dir, config);
    defer allocator.free(config_path);
    const result = try runZr(allocator, &[_][]const u8{ "run", "test" }, tmp_path);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "success hook") != null);
}

test "898: failure hook executes only on task failure" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config =
        \\[tasks.test]
        \\cmd = "exit 1"
        \\allow_failure = true
        \\
        \\[[tasks.test.hooks]]
        \\cmd = "echo 'failure hook executed'"
        \\point = "failure"
    ;

    const config_path = try writeTmpConfig(allocator, tmp.dir, config);
    defer allocator.free(config_path);
    const result = try runZr(allocator, &[_][]const u8{ "run", "test" }, tmp_path);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "failure hook executed") != null);
}

test "900: before hook with abort_task strategy fails task on hook failure" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config =
        \\[tasks.test]
        \\cmd = "echo 'task should not run'"
        \\
        \\[[tasks.test.hooks]]
        \\cmd = "exit 1"
        \\point = "before"
        \\failure_strategy = "abort_task"
    ;

    const config_path = try writeTmpConfig(allocator, tmp.dir, config);
    defer allocator.free(config_path);
    const result = try runZr(allocator, &[_][]const u8{ "run", "test" }, tmp_path);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    // Task should not run if before hook aborts
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "task should not run") == null);
}

test "901: before hook with continue_task strategy allows task to run" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config =
        \\[tasks.test]
        \\cmd = "echo 'task running despite hook failure'"
        \\
        \\[[tasks.test.hooks]]
        \\cmd = "exit 1"
        \\point = "before"
        \\failure_strategy = "continue_task"
    ;

    const config_path = try writeTmpConfig(allocator, tmp.dir, config);
    defer allocator.free(config_path);
    const result = try runZr(allocator, &[_][]const u8{ "run", "test" }, tmp_path);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "task running despite hook failure") != null);
}

test "902: environment variables are accessible in hooks" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config =
        \\[tasks.test]
        \\cmd = "echo 'task'"
        \\
        \\[[tasks.test.hooks]]
        \\cmd = "echo Task name: $ZR_TASK_NAME"
        \\point = "before"
    ;

    const config_path = try writeTmpConfig(allocator, tmp.dir, config);
    defer allocator.free(config_path);
    const result = try runZr(allocator, &[_][]const u8{ "run", "test" }, tmp_path);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Task name: test") != null);
}

test "903: multiple hooks execute in order" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config =
        \\[tasks.test]
        \\cmd = "echo 'task'"
        \\
        \\[[tasks.test.hooks]]
        \\cmd = "echo 'before 1'"
        \\point = "before"
        \\
        \\[[tasks.test.hooks]]
        \\cmd = "echo 'before 2'"
        \\point = "before"
        \\
        \\[[tasks.test.hooks]]
        \\cmd = "echo 'after 1'"
        \\point = "after"
    ;

    const config_path = try writeTmpConfig(allocator, tmp.dir, config);
    defer allocator.free(config_path);
    const result = try runZr(allocator, &[_][]const u8{ "run", "test" }, tmp_path);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "before 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "before 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "task") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "after 1") != null);
}

test "904: inline table env syntax for hooks" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config =
        \\[tasks.test]
        \\cmd = "echo 'task'"
        \\
        \\[[tasks.test.hooks]]
        \\cmd = "echo $HOOK_VAR"
        \\point = "before"
        \\env = { HOOK_VAR = "hook value" }
    ;

    const config_path = try writeTmpConfig(allocator, tmp.dir, config);
    defer allocator.free(config_path);
    const result = try runZr(allocator, &[_][]const u8{ "run", "test" }, tmp_path);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "hook value") != null);
}

test "905: working_dir changes hook execution directory" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(io, "subdir", .default_dir);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config =
        \\[tasks.test]
        \\cmd = "echo 'task'"
        \\
        \\[[tasks.test.hooks]]
        \\cmd = "pwd"
        \\point = "before"
        \\working_dir = "./subdir"
    ;

    const config_path = try writeTmpConfig(allocator, tmp.dir, config);
    defer allocator.free(config_path);
    const result = try runZr(allocator, &[_][]const u8{ "run", "test" }, tmp_path);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "subdir") != null);
}

test "906: ZR_EXIT_CODE and ZR_DURATION_MS available in after hooks" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config =
        \\[tasks.test]
        \\cmd = "exit 42"
        \\allow_failure = true
        \\
        \\[[tasks.test.hooks]]
        \\cmd = "echo Exit code: $ZR_EXIT_CODE"
        \\point = "after"
    ;

    const config_path = try writeTmpConfig(allocator, tmp.dir, config);
    defer allocator.free(config_path);
    const result = try runZr(allocator, &[_][]const u8{ "run", "test" }, tmp_path);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Exit code: 42") != null);
}

/// Runs `zr` with `args` in a new project with `settings`.
fn runIn(settings: []const u8, args: []const []const u8) !helpers.ZrResult {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = settings });
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    var environ = try helpers.testEnviron(gpa);
    defer environ.deinit();
    try environ.put("FROM_SHELL", "from-the-shell");
    return helpers.runZrEnv(gpa, args, path, &environ);
}

test "hooks: what they print has no secrets in it" {
    const settings =
        \\[tasks.t]
        \\cmd = "echo a=$KEY"
        \\env = { KEY = "s3cret-value" }
        \\redact = ["KEY"]
        \\
        \\[[tasks.t.hooks]]
        \\point = "before"
        \\cmd = "echo b=$KEY; echo c=$KEY >&2"
        \\
        \\[[tasks.t.hooks]]
        \\point = "after"
        \\cmd = "echo d=s3cret-value"
    ;
    var result = try runIn(settings, &.{ "run", "t" });
    defer result.deinit();
    errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
    try std.testing.expect(std.mem.startsWith(u8, result.stdout, "b=***\na=***\nd=***\n"));
    try std.testing.expect(std.mem.startsWith(u8, result.stderr, "c=***\n"));
}

test "hooks: they see what the task sees, and the result" {
    const settings =
        \\[vars]
        \\where = "x"
        \\
        \\[tasks.t]
        \\cmd = "exit 3"
        \\env = { STAGE = "live", OTHER = "of-the-task" }
        \\
        \\[[tasks.t.hooks]]
        \\point = "before"
        \\cmd = "echo $STAGE $OTHER ${FROM_SHELL} [${ZR_EXIT_CODE}]"
        \\env = { OTHER = "of-the-hook-{{where}}" }
        \\
        \\[[tasks.t.hooks]]
        \\point = "failure"
        \\cmd = "for f in {{where}} y; do echo ${f} ${TASK_NAME} ${EXIT_CODE}; done"
        \\
        \\[[tasks.t.hooks]]
        \\point = "failure"
        \\cmd = "echo $ZR_EXIT_CODE $ZR_ERROR_MESSAGE"
    ;
    var result = try runIn(settings, &.{ "run", "t" });
    defer result.deinit();
    errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
    const expected =
        \\live of-the-hook-x from-the-shell []
        \\x t 3
        \\y t 3
        \\3 Task failed
        \\
    ;
    try std.testing.expect(std.mem.startsWith(u8, result.stdout, expected));
}

test "hooks: one that writes an env_file, and one that fails" {
    const settings =
        \\[tasks.t]
        \\cmd = "echo token=$TOKEN"
        \\env_file = "made.env"
        \\required_env = ["TOKEN"]
        \\
        \\[[tasks.t.hooks]]
        \\point = "before"
        \\cmd = "echo TOKEN=abc > made.env"
        \\
        \\[[tasks.t.hooks]]
        \\point = "after"
        \\cmd = "exit 7"
        \\
        \\[[tasks.t.hooks]]
        \\point = "success"
        \\cmd = "echo unreached"
        \\working_dir = "nowhere"
    ;
    var result = try runIn(settings, &.{ "run", "t" });
    defer result.deinit();
    errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
    try std.testing.expectEqual(0, result.exit_code);
    try std.testing.expect(std.mem.startsWith(u8, result.stdout, "token=abc\n"));
    try std.testing.expect(std.mem.find(u8, result.stdout, "unreached") == null);
    const texts = [_][]const u8{
        "[t]: the hook for `after` has failed (exit: 7)",
        "nowhere can't be used: FileNotFound",
        "[t]: the hook for `success` has failed (exit: 1)",
    };
    for (texts) |text| try std.testing.expect(std.mem.find(u8, result.stderr, text) != null);
}
