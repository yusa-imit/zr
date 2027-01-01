//! The styles of zr's messages. Nothing has one without `use_color`, which main.zig finds out.

const std = @import("std");
const sailor = @import("sailor");
const Writer = std.Io.Writer;

pub const Style = sailor.color.Style;

pub fn print(
    w: *Writer,
    use_color: bool,
    style: Style,
    comptime format: []const u8,
    args: anytype,
) Writer.Error!void {
    try sailor.color.printStyled(w, if (use_color) style else .{}, format, args);
}

pub fn printSuccess(
    w: *Writer,
    use_color: bool,
    comptime format: []const u8,
    args: anytype,
) Writer.Error!void {
    try print(w, use_color, .{ .fg = .bright_green }, "✓", .{});
    try w.print(" " ++ format, args);
}

pub fn printError(
    w: *Writer,
    use_color: bool,
    comptime format: []const u8,
    args: anytype,
) Writer.Error!void {
    try print(w, use_color, .{ .fg = .bright_red }, "✗", .{});
    try w.print(" " ++ format, args);
}

pub fn printInfo(
    w: *Writer,
    use_color: bool,
    comptime format: []const u8,
    args: anytype,
) Writer.Error!void {
    try print(w, use_color, .{ .fg = .bright_cyan }, "→", .{});
    try w.print(" " ++ format, args);
}

pub fn printWarning(
    w: *Writer,
    use_color: bool,
    comptime format: []const u8,
    args: anytype,
) Writer.Error!void {
    try print(w, use_color, .{ .fg = .bright_yellow }, "⚠", .{});
    try w.print(" " ++ format, args);
}

pub fn printBold(
    w: *Writer,
    use_color: bool,
    comptime format: []const u8,
    args: anytype,
) Writer.Error!void {
    try print(w, use_color, .{ .bold = true }, format, args);
}

pub fn printDim(
    w: *Writer,
    use_color: bool,
    comptime format: []const u8,
    args: anytype,
) Writer.Error!void {
    try print(w, use_color, .{ .dim = true }, format, args);
}

/// A bold line of its own.
pub fn printHeader(
    w: *Writer,
    use_color: bool,
    comptime format: []const u8,
    args: anytype,
) Writer.Error!void {
    try print(w, use_color, .{ .fg = .bright_white, .bold = true }, format, args);
    try w.writeByte('\n');
}

test "a style ends behind its text, and without colors there is none" {
    var buffer: [256]u8 = undefined;
    for ([_]bool{ true, false }, [_][]const u8{
        "\x1b[92m✓\x1b[0m a 1\n\x1b[1mb\x1b[0m\x1b[97m\x1b[1mc\x1b[0m\n",
        "✓ a 1\nbc\n",
    }) |use_color, expected| {
        var w: Writer = .fixed(&buffer);
        try printSuccess(&w, use_color, "a {d}\n", .{1});
        try printBold(&w, use_color, "b", .{});
        try printHeader(&w, use_color, "c", .{});
        try std.testing.expectEqualStrings(expected, w.buffered());
    }
}
