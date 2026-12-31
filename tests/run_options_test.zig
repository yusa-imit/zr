//! The options and words after `zr run`: a wrong one is named, and then nothing runs.

const std = @import("std");
const io = std.testing.io;
const gpa = std.testing.allocator;
const helpers = @import("helpers.zig");

const SETTINGS =
    \\[tasks.lint]
    \\cmd = "echo lint >> runs.txt"
    \\tags = ["fast"]
    \\
    \\[tasks.build]
    \\cmd = "echo build $X >> runs.txt"
    \\deps = ["lint"]
    \\tags = ["slow"]
    \\
    \\[tasks.add]
    \\cmd = "echo {{count}} {{unit}} >> runs.txt"
    \\params = [{ name = "count" }, { name = "unit", default = "m" }]
    \\
    \\[tasks."two words"]
    \\cmd = "echo two >> runs.txt"
    \\
    \\[tasks.bad]
    \\cmd = "echo bad >> runs.txt; exit 3"
    \\
;

const Expected = struct {
    code: u8 = 0,
    /// What the tasks wrote into `runs.txt`.
    runs: []const u8 = "",
    stderr: []const u8 = "",
    stdout: []const u8 = "",
};

/// Runs `zr run` with `args` in a new project.
fn expectRun(args: []const []const u8, expected: Expected) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = SETTINGS });
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);

    const all_args = try std.mem.concat(gpa, []const u8, &.{ &.{"run"}, args });
    defer gpa.free(all_args);
    var result = try helpers.runZr(gpa, all_args, path);
    defer result.deinit();
    errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });

    const runs = tmp.dir.readFileAlloc(io, "runs.txt", gpa, .limited(1 << 16)) catch "";
    defer gpa.free(runs);
    try std.testing.expectEqualStrings(expected.runs, runs);
    try std.testing.expect(std.mem.find(u8, result.stderr, expected.stderr) != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, expected.stdout) != null);
    try std.testing.expectEqual(expected.code, result.exit_code);
}

fn expectRefused(args: []const []const u8, stderr: []const u8) !void {
    try expectRun(args, .{ .code = 1, .stderr = stderr });
}

test "run: an unknown option runs nothing" {
    const dry = "run: unknown option --dryrun\n\n  Hint: did you mean --dry-run?";
    try expectRefused(&.{ "build", "--dryrun" }, dry);
    try expectRefused(&.{ "--dryrun", "build" }, dry);
    try expectRefused(&.{ "build", "--skipp=lint" }, "run: unknown option --skipp=lint");
    try expectRefused(&.{ "build", "-x" }, "run: unknown option -x");
    try expectRefused(&.{ "--explain", "build", "--wrong" }, "run: unknown option --wrong");
}

test "run: an option without its value, or with a wrong one, runs nothing" {
    try expectRefused(&.{ "build", "--skip" }, "run: missing value after --skip");
    try expectRefused(&.{ "build", "--tag" }, "run: missing value after --tag");
    const text = "run: --param needs name=value, not 'count'";
    try expectRefused(&.{ "add", "--param", "count" }, text);
    try expectRefused(&.{ "build", "--env=X" }, "run: --env needs name=value, not 'X'");
    try expectRefused(&.{ "build", "--only=yes" }, "run: wrong value --only=yes");
}

test "run: a value that no parameter takes runs nothing" {
    const text = "run: 'build' takes no value 'lint'\n\n  Hint: to run both: zr run build,lint";
    try expectRefused(&.{ "build", "lint" }, text);
    try expectRefused(&.{ "add", "1", "m", "x" }, "run: 'add' takes no value 'x'");
    try expectRefused(&.{ "lint,build", "x" }, "run: 'lint' takes no value 'x'");
}

test "run: values for the parameters" {
    try expectRun(&.{ "add", "3" }, .{ .runs = "3 m\n" });
    try expectRun(&.{ "add", "-3", "km" }, .{ .runs = "-3 km\n" });
    try expectRun(&.{ "add", "-0.5" }, .{ .runs = "-0.5 m\n" });
    try expectRun(&.{ "add", "unit=km", "count=3" }, .{ .runs = "3 km\n" });
    try expectRun(&.{ "add", "--param", "count=3", "--param=unit=km" }, .{ .runs = "3 km\n" });
}

test "run: options stand before the task or after it, with = or a space" {
    const both: Expected = .{ .runs = "lint\nbuild 1\n" };
    try expectRun(&.{ "build", "--env", "X=1" }, both);
    try expectRun(&.{ "--env=X=1", "build" }, both);
    try expectRun(&.{ "--fail-fast", "--env", "X=1", "build" }, both);
    const build: Expected = .{ .runs = "build\n" };
    try expectRun(&.{ "--skip", "lint", "build" }, build);
    try expectRun(&.{ "build", "--skip=lint" }, build);
    try expectRun(&.{ "--summary", "--only", "build" }, build);
    try expectRun(&.{ "--fail-fast", "bad,lint" }, .{ .code = 1, .runs = "bad\n" });
}

test "run: a tag narrows the named tasks down" {
    const none = "run: No tasks match";
    try expectRefused(&.{ "build", "--tag=fast" }, none);
    try expectRefused(&.{ "--tag", "fast", "build" }, none);
    try expectRun(&.{ "lint", "--tag", "fast" }, .{ .runs = "lint\n" });
    try expectRun(&.{ "lint,build", "--exclude-tag=slow" }, .{ .runs = "lint\n" });
    try expectRun(&.{ "--tag", "fast" }, .{ .runs = "lint\n" });
    try expectRun(&.{ "li*", "--explain" }, .{ .stdout = "Execution plan for: lint" });
}

test "run: a name with a space" {
    try expectRun(&.{"two words"}, .{ .runs = "two\n" });
    try expectRun(&.{ "two words, lint", "--skip=x y" }, .{ .runs = "two\nlint\n" });
}

test "run: what is after -- belongs to the task" {
    try expectRun(&.{ "lint", "--", "--dryrun", "x" }, .{ .runs = "lint\n" });
}

test "run: a report of several tasks" {
    const text = "run: --junit works with one task, not with 2";
    try expectRefused(&.{ "lint,build", "--junit", "out.xml" }, text);
}

test "run: a preview of --retry-failed leaves the tasks to retry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = SETTINGS });
    try tmp.dir.createDirPath(io, ".zr");
    const failures = ".zr/last-failures.txt";
    try tmp.dir.writeFile(io, .{ .sub_path = failures, .data = "bad\nlint\n" });
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    var result = try helpers.runZr(gpa, &.{ "run", "--retry-failed", "--dry-run" }, path);
    defer result.deinit();
    const left = try tmp.dir.readFileAlloc(io, failures, gpa, .limited(1 << 16));
    defer gpa.free(left);
    try std.testing.expectEqualStrings("bad\nlint\n", left);
}

test "run: --help before or after the task" {
    try expectRun(&.{"--help"}, .{ .stdout = "Usage: zr run [TASK|PATTERN]" });
    try expectRun(&.{ "--fail-fast", "-h" }, .{ .stdout = "Usage: zr run [TASK|PATTERN]" });
    try expectRun(&.{ "add", "--help" }, .{ .stdout = "Usage: zr run add" });
}
