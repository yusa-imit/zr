//! The messages on the desktop, with a program in place of the one of the system.

const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("helpers.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

const SETTINGS =
    \\[tasks.quiet]
    \\cmd = "true"
    \\
    \\[tasks.good]
    \\cmd = "true"
    \\notify = true
    \\
    \\[tasks.bad]
    \\cmd = "false"
    \\notify = true
    \\notify_title = "-\"T\" $(x)"
    \\
    \\[tasks.good-if-good]
    \\cmd = "true"
    \\notify = true
    \\notify_on = "success"
    \\
    \\[tasks.bad-if-good]
    \\cmd = "false"
    \\notify = true
    \\notify_on = "success"
    \\
    \\[tasks.good-if-bad]
    \\cmd = "true"
    \\notify = true
    \\notify_on = "failure"
    \\
    \\[tasks.bad-if-bad]
    \\cmd = "false"
    \\notify = true
    \\notify_on = "failure"
    \\
;

const Case = struct { args: []const []const u8, shown: ?[]const u8 };

test "notify: a message for the results that are asked for" {
    const name = if (builtin.os.tag == .macos) "osascript" else "notify-send";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = SETTINGS });
    try tmp.dir.createDir(io, "bin", .default_dir);
    // The title and the text are the last two arguments everywhere.
    const program = "#!/bin/sh\necho noise\nwhile [ $# -gt 2 ]; do shift; done\n" ++
        "printf '%s|%s' \"$1\" \"$2\" > shown.txt\n";
    var bin = try tmp.dir.openDir(io, "bin", .{});
    defer bin.close(io);
    try bin.writeFile(io, .{
        .sub_path = name,
        .data = program,
        .flags = .{ .permissions = .executable_file },
    });
    var env = try helpers.testEnviron(gpa);
    defer env.deinit();
    const old = env.get("PATH").?;
    const programs = try std.fmt.allocPrint(gpa, "{s}/bin:{s}", .{ path, old });
    defer gpa.free(programs);
    try env.put("PATH", programs);

    const cases = [_]Case{
        .{ .args = &.{ "run", "quiet" }, .shown = null },
        .{ .args = &.{ "run", "quiet", "--notify" }, .shown = "zr|quiet succeeded" },
        .{ .args = &.{ "run", "good" }, .shown = "zr|good succeeded" },
        .{ .args = &.{ "run", "bad" }, .shown = "-\"T\" $(x)|bad failed" },
        .{ .args = &.{ "run", "good-if-good" }, .shown = "zr|good-if-good succeeded" },
        .{ .args = &.{ "run", "bad-if-good" }, .shown = null },
        .{ .args = &.{ "run", "good-if-bad" }, .shown = null },
        .{ .args = &.{ "run", "bad-if-bad" }, .shown = "zr|bad-if-bad failed" },
    };
    for (cases) |case| {
        errdefer std.debug.print("after {s}\n", .{case.args[1]});
        var result = try helpers.runZrEnv(gpa, case.args, path, &env);
        defer result.deinit();
        try std.testing.expect(std.mem.find(u8, result.stdout, "noise") == null);
        const shown = tmp.dir.readFileAlloc(io, "shown.txt", gpa, .limited(100)) catch |err| {
            try std.testing.expectEqual(error.FileNotFound, err);
            try std.testing.expectEqual(null, case.shown);
            continue;
        };
        defer gpa.free(shown);
        try std.testing.expectStringStartsWith(shown, case.shown.?);
        try tmp.dir.deleteFile(io, "shown.txt");
    }
}
