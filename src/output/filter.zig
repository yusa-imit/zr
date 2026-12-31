//! Which lines of what a task prints are shown, and what is marked in them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// Each of the texts can be several, with a `|` between them. An empty one asks for nothing.
pub const Options = struct {
    /// Only lines with this are shown.
    grep: []const u8 = "",
    /// Lines with this are not shown.
    grep_v: []const u8 = "",
    /// This is marked in the lines that are shown.
    highlight: []const u8 = "",
    /// How many lines before and after one with `grep` are shown too.
    context: u32 = 0,

    pub fn isEnabled(self: Options) bool {
        return self.grep.len > 0 or self.grep_v.len > 0 or self.highlight.len > 0;
    }
};

/// For the lines of one stream.
pub const Filter = struct {
    gpa: Allocator,
    options: Options,
    use_color: bool,
    /// The last lines that are not shown, unless the next one has what `grep` asks for.
    before: std.ArrayList([]const u8) = .empty,
    /// How many lines are still shown because of the one before them.
    after: u32 = 0,

    pub fn deinit(self: *Filter) void {
        for (self.before.items) |line| self.gpa.free(line);
        self.before.deinit(self.gpa);
    }

    /// Writes `line` if it is shown, with those before it that are shown because of it.
    pub fn write(self: *Filter, line: []const u8, w: *Writer) !void {
        const options = &self.options;
        if (find(options.grep_v, line, 0) != null) return;
        if (options.grep.len > 0 and find(options.grep, line, 0) == null) {
            if (self.after == 0) return self.keep(line);
            self.after -= 1;
        } else {
            for (self.before.items) |other| {
                try self.writeLine(other, w);
                self.gpa.free(other);
            }
            self.before.clearRetainingCapacity();
            self.after = options.context;
        }
        try self.writeLine(line, w);
    }

    fn keep(self: *Filter, line: []const u8) error{OutOfMemory}!void {
        if (self.options.context == 0) return;
        try self.before.ensureTotalCapacity(self.gpa, self.options.context);
        const own = try self.gpa.dupe(u8, line);
        if (self.before.items.len == self.options.context) {
            self.gpa.free(self.before.orderedRemove(0));
        }
        self.before.appendAssumeCapacity(own);
    }

    fn writeLine(self: *const Filter, line: []const u8, w: *Writer) Writer.Error!void {
        var end: usize = 0;
        while (self.use_color) {
            const place = find(self.options.highlight, line, end) orelse break;
            try w.print("{s}\x1b[1;33m{s}\x1b[0m", .{
                line[end..place.start], line[place.start..place.end],
            });
            end = place.end;
        }
        try w.print("{s}\n", .{line[end..]});
    }
};

const Place = struct { start: usize, end: usize };

/// The first place from `from` on where one of `texts` stands in `line`, and the longest one there.
fn find(texts: []const u8, line: []const u8, from: usize) ?Place {
    var first: ?Place = null;
    var each = std.mem.tokenizeScalar(u8, texts, '|');
    while (each.next()) |text| {
        const start = std.mem.findPos(u8, line, from, text) orelse continue;
        const place: Place = .{ .start = start, .end = start + text.len };
        if (first) |other| {
            if (other.start < start or (other.start == start and other.end >= place.end)) continue;
        }
        first = place;
    }
    return first;
}

test "Filter" {
    const lines = "one\ntwo bad\nthree\nfour\nfive\nsix worse\nseven bad, worst\n";
    const mark = "\x1b[1;33m";
    const Case = struct { Options, []const u8 };
    for ([_]Case{
        .{ .{}, lines },
        .{ .{ .grep = "bad" }, "two bad\nseven bad, worst\n" },
        .{ .{ .grep = "x|bad||wors" }, "two bad\nsix worse\nseven bad, worst\n" },
        .{ .{ .grep_v = "bad|o" }, "three\nfive\n" },
        .{ .{ .grep = "bad", .grep_v = "two" }, "seven bad, worst\n" },
        .{ .{ .grep = "four", .context = 1 }, "three\nfour\nfive\n" },
        .{ .{ .grep = "bad", .context = 1 }, "one\ntwo bad\nthree\nsix worse\nseven bad, worst\n" },
        .{ .{ .grep = "bad", .context = 9 }, lines },
        .{ .{ .grep = "four", .grep_v = "five", .context = 1 }, "three\nfour\nsix worse\n" },
        .{
            .{ .grep = "seven", .highlight = "wors|worst|ad, w|e" },
            "s" ++ mark ++ "e\x1b[0mv" ++ mark ++ "e\x1b[0mn b" ++ mark ++ "ad, w\x1b[0morst\n",
        },
        .{
            .{ .grep = "seven", .highlight = "wors|worst" },
            "seven bad, " ++ mark ++ "worst\x1b[0m\n",
        },
    }) |case| {
        var w: Writer.Allocating = .init(std.testing.allocator);
        defer w.deinit();
        var filter: Filter =
            .{ .gpa = std.testing.allocator, .options = case[0], .use_color = true };
        defer filter.deinit();
        var each = std.mem.tokenizeScalar(u8, lines, '\n');
        while (each.next()) |line| try filter.write(line, &w.writer);
        try std.testing.expectEqualStrings(case[1], w.written());
    }
}
