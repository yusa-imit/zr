//! The line at the end of a run that counts its tasks.

const std = @import("std");
const color = @import("color.zig");

pub fn printSummary(
    w: *std.Io.Writer,
    use_color: bool,
    passed: usize,
    failed: usize,
    skipped: usize,
    elapsed_ms: u64,
) !void {
    try color.printBold(w, use_color, "{d}", .{passed + failed + skipped});
    try w.writeAll(" tasks");
    const parts = .{
        .{ "✓ {d} passed", "v {d} passed", passed, color.Style{ .fg = .green } },
        .{ "✗ {d} failed", "x {d} failed", failed, color.Style{ .fg = .red } },
        .{ "⊘ {d} skipped", "- {d} skipped", skipped, color.Style{ .fg = .yellow } },
    };
    inline for (parts) |part| {
        const text, const plain, const count, const style = part;
        if (count > 0) {
            try w.writeAll("  ");
            if (use_color) {
                try color.print(w, true, style, text, .{count});
            } else {
                try w.print(plain, .{count});
            }
        }
    }
    try color.printDim(w, use_color, "  ({d}ms)", .{elapsed_ms});
    try w.writeByte('\n');
}

test printSummary {
    const Case = struct { bool, [3]usize, []const u8 };
    for ([_]Case{
        .{ false, .{ 8, 2, 1 }, "11 tasks  v 8 passed  x 2 failed  - 1 skipped  (42ms)\n" },
        .{ false, .{ 5, 0, 0 }, "5 tasks  v 5 passed  (42ms)\n" },
        .{
            true,
            .{ 3, 1, 0 },
            "\x1b[1m4\x1b[0m tasks  \x1b[32m✓ 3 passed\x1b[0m  \x1b[31m✗ 1 failed\x1b[0m" ++
                "\x1b[2m  (42ms)\x1b[0m\n",
        },
    }) |case| {
        const use_color, const counts, const expected = case;
        var buffer: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        try printSummary(&w, use_color, counts[0], counts[1], counts[2], 42);
        try std.testing.expectEqualStrings(expected, w.buffered());
    }
}
