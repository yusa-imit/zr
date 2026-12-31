//! What zr says about the commands that it does not have any more.

const std = @import("std");
const helpers = @import("helpers.zig");

test "a command that was removed says so" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "mcp", "lsp", "plugin", "registry" }) |command| {
        var result = try helpers.runZr(allocator, &.{ command, "--help" }, null);
        defer result.deinit();
        try std.testing.expectEqual(1, result.exit_code);
        errdefer std.debug.print("zr {s}: {s}\n", .{ command, result.stderr });
        try std.testing.expect(std.mem.find(u8, result.stderr, "removed in 2.0.0") != null);
        try std.testing.expect(std.mem.find(u8, result.stderr, "zr 1.114.0") != null);
    }
}

test "a section that was removed is an error that names it" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const config = try helpers.writeTmpConfig(allocator, tmp.dir,
        \\[tasks.build]
        \\cmd = "echo built"
        \\
        \\[plugins.env]
        \\source = "builtin:env"
        \\
    );
    defer allocator.free(config);
    for ([_][]const []const u8{ &.{ "run", "build" }, &.{"list"}, &.{"validate"} }) |command| {
        var args: [4][]const u8 = .{ "--config", config, command[0], "" };
        if (command.len == 2) args[3] = command[1];
        var result = try helpers.runZr(allocator, args[0 .. 2 + command.len], null);
        defer result.deinit();
        errdefer std.debug.print("zr {s}: {s}\n", .{ command[0], result.stderr });
        try std.testing.expectEqual(1, result.exit_code);
        const expected = "zr.toml:4: the section [plugins.env] was removed in 2.0.0";
        try std.testing.expect(std.mem.find(u8, result.stderr, expected) != null);
        try std.testing.expect(std.mem.find(u8, result.stdout, "built") == null);
    }
}
