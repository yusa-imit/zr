//! `deps_serial`: tasks that run one after the other, and otherwise like all dependencies.

const std = @import("std");
const io = std.testing.io;
const helpers = @import("helpers.zig");

const SETTINGS =
    \\[tasks.gen]
    \\cmd = "sleep 0.1; echo ran-gen"
    \\[tasks.build]
    \\cmd = "echo ran-build; test -f zr.toml && echo in-project"
    \\deps = ["gen"]
    \\[tasks.clean]
    \\cmd = "sleep 0.1; echo ran-clean"
    \\[tasks.never]
    \\cmd = "echo ran-never"
    \\condition = "false"
    \\[tasks.main]
    \\cmd = "echo ran-main"
    \\deps_serial = ["clean", "never", "build"]
    \\[tasks.lint]
    \\cmd = "echo ran-lint"
    \\deps = ["build"]
    \\[tasks.all]
    \\deps = ["lint", "main"]
    \\[tasks.there]
    \\cmd = "echo ran-there"
    \\deps_serial = ["clean", "build"]
    \\[tasks.back]
    \\cmd = "echo ran-back"
    \\deps_serial = ["build", "clean"]
    \\[tasks.both]
    \\deps = ["there", "back"]
    \\[tasks.a]
    \\cmd = "echo a"
    \\deps_serial = ["b"]
    \\[tasks.b]
    \\cmd = "echo b"
    \\deps_serial = ["a"]
    \\[tasks.fails]
    \\cmd = "exit 4"
    \\[tasks.stops]
    \\cmd = "echo ran-stops"
    \\deps_serial = ["fails", "clean"]
    \\
;

fn runHere(folder: []const u8, args: []const []const u8) !helpers.ZrResult {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = SETTINGS });
    try tmp.dir.createDirPath(io, "below");
    const path = try tmp.dir.realPathFileAlloc(io, folder, gpa);
    defer gpa.free(path);
    return helpers.runZr(gpa, args, path);
}

/// Fails unless each of `texts` is in `output` once, in this order.
fn expectInOrder(output: []const u8, texts: []const []const u8) !void {
    errdefer std.debug.print("{s}\n", .{output});
    var end: usize = 0;
    for (texts) |text| {
        errdefer std.debug.print("where is \"{s}\"?\n", .{text});
        try std.testing.expectEqual(1, std.mem.count(u8, output, text));
        const start = std.mem.indexOf(u8, output, text).?;
        try std.testing.expect(start >= end);
        end = start + text.len;
    }
}

test "deps_serial: what a dependency needs runs too, after the one before it" {
    var result = try runHere(".", &.{ "run", "main" });
    defer result.deinit();
    try std.testing.expectEqual(0, result.exit_code);
    const expected = [_][]const u8{ "ran-clean", "ran-gen", "ran-build", "ran-main" };
    try expectInOrder(result.stdout, &expected);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "ran-never") == null);
}

test "deps_serial: a task that several need runs once" {
    var result = try runHere(".", &.{ "run", "all" });
    defer result.deinit();
    try std.testing.expectEqual(0, result.exit_code);
    try expectInOrder(result.stdout, &.{ "ran-clean", "ran-gen", "ran-build" });
    try expectInOrder(result.stdout, &.{"ran-lint"});
    try expectInOrder(result.stdout, &.{"ran-main"});
}

test "deps_serial: runs in the folder of zr.toml" {
    var result = try runHere("below", &.{ "run", "main" });
    defer result.deinit();
    try expectInOrder(result.stdout, &.{ "ran-build", "in-project" });
}

test "deps_serial: --skip leaves one out" {
    var result = try runHere(".", &.{ "run", "main", "--skip", "clean" });
    defer result.deinit();
    try std.testing.expectEqual(0, result.exit_code);
    try expectInOrder(result.stdout, &.{ "ran-gen", "ran-build", "ran-main" });
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "ran-clean") == null);
}

test "deps_serial: a dry run shows them in their order" {
    var result = try runHere(".", &.{ "run", "main", "--dry-run" });
    defer result.deinit();
    try std.testing.expectEqual(0, result.exit_code);
    const start = std.mem.indexOf(u8, result.stdout, "Level 0") orelse return error.NoPlan;
    try expectInOrder(result.stdout[start..], &.{ "clean", "gen", "build", "main" });
}

test "deps_serial: orders that contradict each other are no circle" {
    var result = try runHere(".", &.{ "run", "both" });
    defer result.deinit();
    try std.testing.expectEqual(0, result.exit_code);
    try expectInOrder(result.stdout, &.{"ran-clean"});
    try expectInOrder(result.stdout, &.{"ran-build"});
    try expectInOrder(result.stdout, &.{"ran-there"});
    try expectInOrder(result.stdout, &.{"ran-back"});
}

test "deps_serial: a circle is an error" {
    var result = try runHere(".", &.{ "run", "a" });
    defer result.deinit();
    try std.testing.expectEqual(1, result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "a → b → a") != null);
}

test "deps_serial: nothing runs after one that failed" {
    var result = try runHere(".", &.{ "run", "stops" });
    defer result.deinit();
    try std.testing.expectEqual(1, result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "ran-") == null);
}
