//! The examples are files that zr can read.

const std = @import("std");
const helpers = @import("helpers.zig");

const io = std.testing.io;

test "every example is a valid configuration" {
    const allocator = std.testing.allocator;
    var examples = try std.Io.Dir.cwd().openDir(io, "examples", .{ .iterate = true });
    defer examples.close(io);
    var count: u32 = 0;
    var entries = examples.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const config = try std.fmt.allocPrint(allocator, "examples/{s}/zr.toml", .{entry.name});
        defer allocator.free(config);
        var result = try helpers.runZr(allocator, &.{ "--config", config, "validate" }, null);
        defer result.deinit();
        errdefer std.debug.print("{s}: {s}\n", .{ config, result.stderr });
        try std.testing.expectEqual(0, result.exit_code);
        count += 1;
    }
    try std.testing.expect(count > 10);
}
