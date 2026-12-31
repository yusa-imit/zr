//! Reads a file with a `NAME=value` in each line.

const std = @import("std");
const fs_util = @import("../util/fs_util.zig");

const Allocator = std.mem.Allocator;

pub const Pair = [2][]const u8;

const file_size_max = 1024 * 1024;

/// The variables in the file at `path`, in its order.
pub fn read(io: std.Io, arena: Allocator, path: []const u8) ![]const Pair {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    return parse(arena, try fs_util.readToEndAlloc(io, file, arena, file_size_max));
}

/// The variables in `text`.
fn parse(arena: Allocator, text: []const u8) error{OutOfMemory}![]const Pair {
    var pairs: std.ArrayList(Pair) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |given| {
        const line = trim(given);
        if (std.mem.startsWith(u8, line, "#")) continue;
        const sign = std.mem.findScalar(u8, line, '=') orelse continue;
        // So that a shell can read the file too.
        const left = std.mem.cutPrefix(u8, line[0..sign], "export ") orelse line[0..sign];
        const name = trim(left);
        if (!std.process.Environ.Map.validateKeyForPut(name)) continue;
        try pairs.append(arena, .{ name, try valueOf(arena, trim(line[sign + 1 ..])) });
    }
    return pairs.items;
}

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, &std.ascii.whitespace);
}

/// What `text` stands for, which is all after the `=`. If a quote has no end, or there is more
/// after it, it is a part of the value.
fn valueOf(arena: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    if (text.len == 0) return text;
    const quote = text[0];
    if (quote != '"' and quote != '\'') return withoutComment(text);
    var value: std.ArrayList(u8) = .empty;
    var index: usize = 1;
    while (index < text.len) : (index += 1) {
        const byte = text[index];
        if (byte == quote) {
            const rest = trim(text[index + 1 ..]);
            return if (rest.len == 0 or rest[0] == '#') value.items else text;
        }
        if (byte == '\\' and quote == '"' and index + 1 < text.len) {
            index += 1;
            switch (text[index]) {
                'n' => try value.append(arena, '\n'),
                'r' => try value.append(arena, '\r'),
                't' => try value.append(arena, '\t'),
                '\\', '"' => |escaped| try value.append(arena, escaped),
                else => |other| try value.appendSlice(arena, &.{ '\\', other }),
            }
        } else try value.append(arena, byte);
    }
    return text;
}

/// A `#` after a space starts a comment. Without one it is a part of the value.
fn withoutComment(text: []const u8) []const u8 {
    for (text[1..], text[0 .. text.len - 1], 1..) |byte, before, index| {
        if (byte == '#' and std.ascii.isWhitespace(before)) return trim(text[0..index]);
    }
    return text;
}

test "parse" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, []const Pair }{
        .{ "", &.{} },
        .{ "# A=1\n \n#\nno sign\n=no name\nexport =x", &.{} },
        .{ "A=1\r\nB=\nA=2", &.{ .{ "A", "1" }, .{ "B", "" }, .{ "A", "2" } } },
        .{ " A = with = sign ", &.{.{ "A", "with = sign" }} },
        .{ "export A=1\nexported=2", &.{ .{ "A", "1" }, .{ "exported", "2" } } },
        .{ "A=\nB=\"\"\nC=''", &.{ .{ "A", "" }, .{ "B", "" }, .{ "C", "" } } },
        .{ "A=a#b\nB=a #b", &.{ .{ "A", "a#b" }, .{ "B", "a" } } },
        .{ "A=#a\nB= # a", &.{ .{ "A", "#a" }, .{ "B", "# a" } } },
        .{ "A=\" a # b \"#c\nB=' a ' # c", &.{ .{ "A", " a # b " }, .{ "B", " a " } } },
        .{ "A=\"\\n\\r\\t\\\\\\\"\\$\\'\"", &.{.{ "A", "\n\r\t\\\"\\$\\'" }} },
        .{ "A='\\n\\' b'\nB='\\n\"'", &.{ .{ "A", "'\\n\\' b'" }, .{ "B", "\\n\"" } } },
        .{ "A=\"a\nB=\"a\\", &.{ .{ "A", "\"a" }, .{ "B", "\"a\\" } } },
        .{ "A=\"\nB=\"a\\\"", &.{ .{ "A", "\"" }, .{ "B", "\"a\\\"" } } },
    }) |case| {
        const pairs = try parse(arena.allocator(), case[0]);
        try std.testing.expectEqualDeep(case[1], pairs);
    }
}
