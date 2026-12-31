/// Terminal progress bar for task execution feedback.
///
/// Renders a compact progress bar to stderr (or any writer) when a TTY is detected.
/// Uses ANSI escape codes for in-place updates via carriage return (\r).
///
/// Backed by `sailor.progress.Bar` for bar rendering.
///
/// Thread-safety: `tick()` and `finish()` are NOT thread-safe; call from a
/// single coordinating thread (e.g., the scheduler's main thread between levels).
const std = @import("std");
const sailor = @import("sailor");

/// Render a one-shot summary bar (used after `scheduler.run` to summarize results).
/// Shows passed/failed/skipped counts in a compact line.
pub fn printSummary(
    writer: *std.Io.Writer,
    use_color: bool,
    passed: usize,
    failed: usize,
    skipped: usize,
    elapsed_ms: u64,
) !void {
    const total = passed + failed + skipped;
    if (use_color) {
        try sailor.color.printStyled(writer, .{
            .attrs = .{ .bold = true },
        }, "{d}", .{total});
        try writer.writeAll(" tasks ");
        if (passed > 0) {
            try sailor.color.printStyled(writer, .{
                .fg = .{ .basic = .green },
            }, "\xe2\x9c\x93 {d} passed", .{passed});
        }
        if (failed > 0) {
            if (passed > 0) try writer.writeAll("  ");
            try sailor.color.printStyled(writer, .{
                .fg = .{ .basic = .red },
            }, "\xe2\x9c\x97 {d} failed", .{failed});
        }
        if (skipped > 0) {
            if (passed > 0 or failed > 0) try writer.writeAll("  ");
            try sailor.color.printStyled(writer, .{
                .fg = .{ .basic = .yellow },
            }, "\xe2\x8a\x98 {d} skipped", .{skipped});
        }
        try sailor.color.printStyled(writer, .{
            .attrs = .{ .dim = true },
        }, "  ({d}ms)", .{elapsed_ms});
        try writer.writeAll("\n");
    } else {
        try writer.print("{d} tasks", .{total});
        if (passed > 0) try writer.print("  v {d} passed", .{passed});
        if (failed > 0) try writer.print("  x {d} failed", .{failed});
        if (skipped > 0) try writer.print("  - {d} skipped", .{skipped});
        try writer.print("  ({d}ms)\n", .{elapsed_ms});
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "printSummary: no-color format" {
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    try printSummary(&writer, false, 8, 2, 1, 1234);

    const out = buf[0..writer.end];
    try std.testing.expect(std.mem.indexOf(u8, out, "11 tasks") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "8 passed") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "2 failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "1 skipped") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "1234ms") != null);
}

test "printSummary: all passed no-color" {
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    try printSummary(&writer, false, 5, 0, 0, 42);

    const out = buf[0..writer.end];
    try std.testing.expect(std.mem.indexOf(u8, out, "5 tasks") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "5 passed") != null);
    // No "failed" or "skipped" in output
    try std.testing.expect(std.mem.indexOf(u8, out, "failed") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "skipped") == null);
}

test "printSummary: color mode contains ANSI codes" {
    var buf: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);

    try printSummary(&writer, true, 3, 1, 0, 99);

    const out = buf[0..writer.end];
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[") != null);
}
