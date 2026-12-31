//! What happens to a task that takes longer than its `timeout`.

const std = @import("std");
const helpers = @import("helpers.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

const SETTINGS =
    \\[tasks.slow]
    \\cmd = "(sleep 0.7; echo late > late.txt) & sleep 20; echo end"
    \\timeout = "200ms"
    \\silent = true
    \\
    \\[[tasks.slow.hooks]]
    \\point = "timeout"
    \\cmd = "echo hook-timeout $ZR_EXIT_CODE"
    \\
    \\[[tasks.slow.hooks]]
    \\point = "failure"
    \\cmd = "echo hook-failure"
    \\
    \\[tasks.fast]
    \\cmd = "echo ran"
    \\timeout = "20s"
    \\
    \\[[tasks.fast.hooks]]
    \\point = "timeout"
    \\cmd = "echo hook-timeout"
    \\
    \\[tasks.again]
    \\cmd = "echo x >> runs.txt; sleep 20"
    \\timeout = "100ms"
    \\retry = { max = 1, on_codes = [124] }
    \\
;

fn expectRun(dir: *std.testing.TmpDir, task: []const u8, code: u8) !helpers.ZrResult {
    const path = try dir.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    const start = std.Io.Timestamp.now(io, .awake);
    var result = try helpers.runZr(gpa, &.{ "run", task }, path);
    errdefer result.deinit();
    errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
    // Far less than what the command takes.
    try std.testing.expect(start.durationTo(.now(io, .awake)).toMilliseconds() < 10_000);
    try std.testing.expectEqual(code, result.exit_code);
    return result;
}

test "timeout: the command ends with all that it has started, and the hooks for it run" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = SETTINGS });
    {
        var result = try expectRun(&tmp, "slow", 1);
        defer result.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
        const hooks = "hook-timeout 124\nhook-failure\n";
        try std.testing.expect(std.mem.find(u8, result.stdout, hooks) != null);
        const text = "[slow]: stopped after its timeout of 200ms";
        try std.testing.expect(std.mem.find(u8, result.stderr, text) != null);
    }
    try io.sleep(.fromMilliseconds(900), .awake);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "late.txt", .{}));

    var fast = try expectRun(&tmp, "fast", 0);
    defer fast.deinit();
    try std.testing.expect(std.mem.startsWith(u8, fast.stdout, "ran\n"));
    try std.testing.expect(std.mem.find(u8, fast.stdout, "hook") == null);
}

test "timeout: its exit code is 124, which on_codes can name" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = SETTINGS });
    var result = try expectRun(&tmp, "again", 1);
    defer result.deinit();
    const runs = try tmp.dir.readFileAlloc(io, "runs.txt", gpa, .limited(100));
    defer gpa.free(runs);
    try std.testing.expectEqualStrings("x\nx\n", runs);
}
