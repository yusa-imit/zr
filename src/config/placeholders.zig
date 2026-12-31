//! `{{name}}` and `${matrix.name}` in the settings of a task.

const std = @import("std");

const Allocator = std.mem.Allocator;

const matrix = "matrix.";

pub const Map = std.StringHashMap([]const u8);

/// What a name can stand for. A parameter comes before a variable of `[vars]`.
pub const Values = struct {
    params: ?*const Map = null,
    vars: ?*const Map = null,
    /// What the tasks with `share_output` have printed, for `{{output.NAME}}`.
    outputs: ?*const Map = null,
    /// The variables with those of a matrix among them: `MATRIX_NAME` is for `matrix.NAME`.
    env: []const [2][]const u8 = &.{},

    pub fn get(values: Values, name: []const u8) ?[]const u8 {
        if (std.mem.cutPrefix(u8, name, matrix)) |variable| for (values.env) |pair| {
            const own = std.mem.cutPrefix(u8, pair[0], "MATRIX_") orelse continue;
            if (std.mem.eql(u8, own, variable)) return pair[1];
        };
        if (std.mem.cutPrefix(u8, name, "output.")) |task| {
            return (values.outputs orelse return null).get(task);
        }
        for ([_]?*const Map{ values.params, values.vars }) |map| {
            if ((map orelse continue).get(name)) |value| return value;
        }
        return null;
    }
};

/// `text` with the value for each `{{name}}` and each `${matrix.name}` that has one. The result is
/// in `arena` or is `text`.
pub fn fill(arena: Allocator, text: []const u8, values: Values) error{OutOfMemory}![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var rest = text;
    while (Mark.first(rest)) |mark| {
        const end = mark.start + mark.text.len;
        try result.appendSlice(arena, rest[0..mark.start]);
        try result.appendSlice(arena, values.get(mark.name) orelse mark.text);
        rest = rest[end..];
    }
    if (rest.len == text.len) return text;
    try result.appendSlice(arena, rest);
    return result.items;
}

/// A place in a text that a value can stand for.
const Mark = struct {
    start: usize,
    text: []const u8,
    name: []const u8,

    fn first(text: []const u8) ?Mark {
        const one = between(text, "{{", "", "}}");
        const other = between(text, "${", matrix, "}");
        if (one == null or other == null) return one orelse other;
        return if (one.?.start < other.?.start) one else other;
    }

    /// The first one that starts with `open` and `prefix`. The prefix is a part of the name.
    fn between(
        text: []const u8,
        comptime open: []const u8,
        comptime prefix: []const u8,
        comptime close: []const u8,
    ) ?Mark {
        const start = std.mem.find(u8, text, open ++ prefix) orelse return null;
        const rest = text[start..];
        const length = std.mem.find(u8, rest, close) orelse return null;
        return .{
            .start = start,
            .text = rest[0 .. length + close.len],
            .name = rest[open.len..length],
        };
    }
};

/// `text` with `value` for each `${NAME}` and each `{{NAME}}`, where NAME is `prefix` and `name`.
/// The result is in `arena` or is `text`.
pub fn replace(
    arena: Allocator,
    text: []const u8,
    prefix: []const u8,
    name: []const u8,
    value: []const u8,
) error{OutOfMemory}![]const u8 {
    var result = text;
    for ([_][2][]const u8{ .{ "${", "}" }, .{ "{{", "}}" } }) |signs| {
        if (std.mem.find(u8, result, signs[0]) == null) continue;
        const mark = try std.mem.concat(arena, u8, &.{ signs[0], prefix, name, signs[1] });
        result = try std.mem.replaceOwned(u8, arena, result, mark, value);
    }
    return result;
}

test "fill" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var maps: [3]Map = @splat(.init(gpa));
    defer for (&maps) |*map| map.deinit();
    const values: Values = .{
        .params = &maps[0],
        .vars = &maps[1],
        .outputs = &maps[2],
        .env = &.{ .{ "MATRIX_os", "linux" }, .{ "arch", "arm" } },
    };
    try maps[0].put("who", "you");
    try maps[1].put("who", "all");
    try maps[1].put("where", "{{who}}");
    try maps[2].put("build", "1.0");
    for ([_][2][]const u8{
        .{ "", "" },
        .{ "no name", "no name" },
        .{ "{{who}}{{where}}", "you{{who}}" },
        .{ "v{{output.build}} {{build}} {{output.who}}", "v1.0 {{build}} {{output.who}}" },
        .{ "{who} {{who", "{who} {{who" },
        .{ "{{}} }} {{ who }}", "{{}} }} {{ who }}" },
        .{ "a ${matrix.os}${matrix.os}", "a linuxlinux" },
        .{ "${matrix.arch} ${os} ${matrix.os", "${matrix.arch} ${os} ${matrix.os" },
        .{ "${who} {{matrix.os}} {{matrix.arch}} {{os}}", "${who} linux {{matrix.arch}} {{os}}" },
        .{ "${matrix.os}-{{who}}-${matrix.os}", "linux-you-linux" },
    }) |case| {
        try std.testing.expectEqualStrings(case[1], try fill(arena.allocator(), case[0], values));
        const same = try fill(arena.allocator(), case[0], .{});
        try std.testing.expectEqualStrings(case[0], same);
    }
}
