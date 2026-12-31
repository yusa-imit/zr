//! `$NAME` and `${NAME}` in a command belong to the shell, and in `env` and `cwd` to zr.

const std = @import("std");
const io = std.testing.io;
const gpa = std.testing.allocator;
const helpers = @import("helpers.zig");

const SETTINGS =
    \\[tasks.loop]
    \\cmd = "for f in one two; do echo \"[${f}]\"; done"
    \\
    \\[tasks.file]
    \\cmd = "echo \"[${HOST}]\""
    \\env_file = "own.env"
    \\
    \\[tasks.text]
    \\cmd = "echo \"[${TEXT}]\""
    \\env = { TEXT = "it's \"x\"; exit 3" }
    \\
    \\[tasks.kept]
    \\cmd = "echo \"[\\${TEXT}]\" '[${TEXT}]'"
    \\env = { TEXT = "x" }
    \\
    \\[tasks.value]
    \\cmd = "echo \"[$FULL]\""
    \\env = { PLACE = "here", FULL = "${PLACE}, \\${PLACE}, ${NOBODY_HAS_THIS}" }
    \\
    \\[tasks.kept_result]
    \\cmd = "echo ran-with-${TOOL} >> runs.txt"
    \\sources = ["zr.toml"]
    \\cache = true
    \\
    \\[tasks.both]
    \\cmd = "echo \"[$PLACE]\""
    \\env = { PLACE = "here" }
    \\env_file = "own.env"
    \\
    \\[profiles.other]
    \\env = { PLACE = "there" }
    \\
;

fn expectOutput(args: []const []const u8, expected: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = SETTINGS });
    try tmp.dir.writeFile(io, .{ .sub_path = "own.env", .data = "HOST=example\nPLACE=file\n" });
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    const all_args = try std.mem.concat(gpa, []const u8, &.{ &.{"run"}, args });
    defer gpa.free(all_args);
    var result = try helpers.runZr(gpa, all_args, path);
    defer result.deinit();
    errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
    try std.testing.expect(std.mem.startsWith(u8, result.stdout, expected));
    try std.testing.expectEqual(0, result.exit_code);
}

test "shell variables: a command has its own, and the ones of the task" {
    try expectOutput(&.{"loop"}, "[one]\n[two]\n");
    try expectOutput(&.{"file"}, "[example]\n");
    try expectOutput(&.{"text"}, "[it's \"x\"; exit 3]\n");
    try expectOutput(&.{"kept"}, "[${TEXT}] [${TEXT}]\n");
}

test "shell variables: a value refers to others once, also with a profile" {
    try expectOutput(&.{"value"}, "[here, ${PLACE}, ]\n");
    try expectOutput(&.{ "value", "--profile", "other" }, "[there, ${PLACE}, ]\n");
}

test "shell variables: the one of a profile wins, also over env_file" {
    try expectOutput(&.{"both"}, "[here]\n");
    try expectOutput(&.{ "both", "--profile", "other" }, "[there]\n");
}

test "shell variables: a kept result counts for the variables that the command names" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = SETTINGS });
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    var env = try helpers.testEnviron(gpa);
    defer env.deinit();
    for ([_][]const u8{ "a", "b", "a" }) |tool| {
        try env.put("TOOL", tool);
        var result = try helpers.runZrEnv(gpa, &.{ "run", "kept_result" }, path, &env);
        defer result.deinit();
        try std.testing.expectEqual(0, result.exit_code);
    }
    const runs = try tmp.dir.readFileAlloc(io, "runs.txt", gpa, .limited(1 << 10));
    defer gpa.free(runs);
    try std.testing.expectEqualStrings("ran-with-a\nran-with-b\n", runs);
}
