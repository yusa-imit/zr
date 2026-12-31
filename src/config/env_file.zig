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

/// The variables in `text`. The result points into it.
fn parse(arena: Allocator, text: []const u8) error{OutOfMemory}![]const Pair {
    const space = &std.ascii.whitespace;
    var pairs: std.ArrayList(Pair) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |given| {
        const line = std.mem.trim(u8, given, space);
        if (std.mem.startsWith(u8, line, "#")) continue;
        const sign = std.mem.findScalar(u8, line, '=') orelse continue;
        const name = std.mem.trim(u8, line[0..sign], space);
        if (name.len == 0) continue;
        const value = std.mem.trim(u8, line[sign + 1 ..], space);
        try pairs.append(arena, .{ name, withoutQuotes(value) });
    }
    return pairs.items;
}

fn withoutQuotes(value: []const u8) []const u8 {
    if (value.len < 2) return value;
    const quote = value[0];
    const has_quotes = (quote == '"' or quote == '\'') and value[value.len - 1] == quote;
    return if (has_quotes) value[1 .. value.len - 1] else value;
}

test "parse" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text =
        \\# A = comment
        \\A=1
        \\  B = with = sign  
        \\C="two words"
        \\D='one'
        \\E=
        \\F="
        \\
        \\no sign
        \\=no name
        \\A=2
    ;
    const expected = [_]Pair{
        .{ "A", "1" },         .{ "B", "with = sign" },
        .{ "C", "two words" }, .{ "D", "one" },
        .{ "E", "" },          .{ "F", "\"" },
        .{ "A", "2" },
    };
    const pairs = try parse(arena.allocator(), text);
    try std.testing.expectEqualDeep(@as([]const Pair, &expected), pairs);
}
