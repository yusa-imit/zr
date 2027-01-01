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

/// `1 task`, `2 tasks` or `2 repositories`. Printed with `{f}`.
pub fn counted(count: usize, noun: []const u8) Counted {
    return .{ .count = count, .noun = noun };
}

const Counted = struct {
    count: usize,
    noun: []const u8,

    pub fn format(self: Counted, w: *Writer) Writer.Error!void {
        try w.print("{d} {f}", .{ self.count, Plural{ .noun = self.noun, .count = self.count } });
    }
};

/// Several of what `noun` says.
pub fn plural(noun: []const u8) Plural {
    return .{ .noun = noun };
}

const Plural = struct {
    noun: []const u8,
    count: usize = 2,

    pub fn format(self: Plural, w: *Writer) Writer.Error!void {
        if (self.count == 1) return w.writeAll(self.noun);
        const start = std.mem.cutSuffix(u8, self.noun, "y") orelse self.noun;
        try w.print("{s}{s}", .{ start, if (start.len < self.noun.len) "ies" else "s" });
    }
};

test counted {
    var buffer: [64]u8 = undefined;
    const cases = [_]struct { usize, []const u8, []const u8 }{
        .{ 0, "task", "0 tasks" },              .{ 1, "failed task", "1 failed task" },
        .{ 12, "task", "12 tasks" },            .{ 1, "repository", "1 repository" },
        .{ 2, "repository", "2 repositories" },
    };
    for (cases) |case| {
        const count, const noun, const expected = case;
        const found = try std.fmt.bufPrint(&buffer, "{f}", .{counted(count, noun)});
        try std.testing.expectEqualStrings(expected, found);
    }
}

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
