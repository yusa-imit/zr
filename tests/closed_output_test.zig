//! What zr does when nobody reads its output, or when it can't be written.

const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("helpers.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

/// Runs `script` in a folder with 2000 tasks, with zr in `$ZR`.
fn expectAfter(script: []const u8, stdout: []const u8, stderr: []const u8) !void {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var settings: std.Io.Writer.Allocating = .init(gpa);
    defer settings.deinit();
    for (0..2000) |number| {
        const format = "[tasks.task-{d}]\ncmd = \"true\"\ndescription = \"{s}\"\n";
        const text = "A line for the list, long enough to fill the pipe with 2000 of them";
        try settings.writer.print(format, .{ number, text });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = settings.written() });
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    const zr = try std.Io.Dir.cwd().realPathFileAlloc(io, helpers.ZR_BIN, gpa);
    defer gpa.free(zr);
    var env = try helpers.testEnviron(gpa);
    defer env.deinit();
    try env.put("ZR", zr);
    const result = try std.process.run(gpa, io, .{
        .argv = &.{ "sh", "-c", script },
        .cwd = .{ .path = path },
        .environ_map = &env,
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try std.testing.expectEqualStrings(stderr, result.stderr);
    try std.testing.expectEqualStrings(stdout, result.stdout);
}

test "closed output: a pipe that is closed early is no error to speak of" {
    // 141 is what the shell shows for a program that a closed pipe has ended.
    const script = "exec 3>&1; { \"$ZR\" list; echo $? >&3; } | head -n 1 > /dev/null";
    try expectAfter(script, "141\n", "");
}

test "closed output: an output that is lost is an error" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const text = "✗ zr: can't write the output: NoSpaceLeft\n";
    try expectAfter("\"$ZR\" list > /dev/full; echo $?", "1\n", text);
    try expectAfter("\"$ZR\" --version > /dev/full; echo $?", "1\n", text);
}

test "closed output: an error names the folder" {
    const script = "HOME=/dev/null/x \"$ZR\" completion bash --install; echo $?";
    try expectAfter(script, "1\n", "✗ completion --install: /dev/null/x: NotDir\n");
}
