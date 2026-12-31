//! Texts below each other, in columns that a terminal shows as straight: 한글 takes four places
//! there, and six bytes.

const std = @import("std");
const sailor = @import("sailor");
const Writer = std.Io.Writer;

/// How many places a terminal needs for `text`.
pub fn widthOf(text: []const u8) usize {
    return sailor.unicode.UnicodeWidth.stringWidth(text);
}

/// How many places the longest of `texts` needs.
pub fn widthOfAll(texts: []const []const u8) usize {
    var width: usize = 0;
    for (texts) |text| width = @max(width, widthOf(text));
    return width;
}

/// `text` with blanks after it, up to `width` places. Printed with `{f}`.
pub fn pad(text: []const u8, width: usize) Padded {
    return .{ .text = text, .width = width };
}

const Padded = struct {
    text: []const u8,
    width: usize,

    pub fn format(self: Padded, w: *Writer) Writer.Error!void {
        try w.writeAll(self.text);
        try w.splatByteAll(' ', self.width -| widthOf(self.text));
    }
};

test pad {
    var buffer: [64]u8 = undefined;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "", "      |" },
        .{ "test", "test  |" },
        .{ "한글", "한글  |" },
        .{ "deploy", "deploy|" },
        .{ "documents", "documents|" },
    };
    for (cases) |case| {
        const text, const expected = case;
        const found = try std.fmt.bufPrint(&buffer, "{f}|", .{pad(text, 6)});
        try std.testing.expectEqualStrings(expected, found);
    }
    try std.testing.expectEqual(5, widthOfAll(&.{ "a", "한글", "tests", "" }));
}
