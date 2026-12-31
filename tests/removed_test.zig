//! What zr says about the commands that it does not have any more.

const std = @import("std");
const helpers = @import("helpers.zig");

test "a command that was removed says so" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "mcp", "lsp" }) |command| {
        var result = try helpers.runZr(allocator, &.{ command, "--help" }, null);
        defer result.deinit();
        try std.testing.expectEqual(1, result.exit_code);
        errdefer std.debug.print("zr {s}: {s}\n", .{ command, result.stderr });
        try std.testing.expect(std.mem.find(u8, result.stderr, "removed in 2.0.0") != null);
        try std.testing.expect(std.mem.find(u8, result.stderr, "zr 1.114.0") != null);
    }
}
