//! `{{name}}` in the settings of a task.

const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Map = std.StringHashMap([]const u8);

/// What a name can stand for. A parameter comes before a variable of `[vars]`.
pub const Values = struct {
    params: ?*const Map = null,
    vars: ?*const Map = null,
    /// What the tasks with `share_output` have printed, for `{{output.NAME}}`.
    outputs: ?*const Map = null,

    pub fn get(values: Values, name: []const u8) ?[]const u8 {
        if (std.mem.cutPrefix(u8, name, "output.")) |task| {
            return (values.outputs orelse return null).get(task);
        }
        for ([_]?*const Map{ values.params, values.vars }) |map| {
            if ((map orelse continue).get(name)) |value| return value;
        }
        return null;
    }
};

/// `text` with the value for each `{{name}}` that has one. The result is in `arena` or is `text`.
pub fn fill(arena: Allocator, text: []const u8, values: Values) error{OutOfMemory}![]const u8 {
    if (std.mem.find(u8, text, "{{") == null) return text;
    var result: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.find(u8, rest, "{{")) |start| {
        const length = std.mem.find(u8, rest[start..], "}}") orelse break;
        const end = start + length + 2;
        try result.appendSlice(arena, rest[0..start]);
        const value = values.get(rest[start + 2 .. end - 2]) orelse rest[start..end];
        try result.appendSlice(arena, value);
        rest = rest[end..];
    }
    try result.appendSlice(arena, rest);
    return result.items;
}

/// `text` with the value for each `${matrix.NAME}` that has one: that of `MATRIX_NAME` in `env`.
pub fn fillMatrix(
    arena: Allocator,
    text: []const u8,
    env: []const [2][]const u8,
) error{OutOfMemory}![]const u8 {
    var result = text;
    for (env) |pair| {
        const name = std.mem.cutPrefix(u8, pair[0], "MATRIX_") orelse continue;
        result = try replace(arena, result, "matrix.", name, pair[1]);
    }
    return result;
}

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

test "fillMatrix" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const env = [_][2][]const u8{ .{ "MATRIX_os", "linux" }, .{ "OTHER", "x" } };
    for ([_][2][]const u8{
        .{ "a ${matrix.os}${matrix.os}", "a linuxlinux" },
        .{ "${matrix.other} ${os} ${matrix.os", "${matrix.other} ${os} ${matrix.os" },
        .{ "{{matrix.os}} {{matrix.other}} {{os}}", "linux {{matrix.other}} {{os}}" },
    }) |case| {
        const text = try fillMatrix(arena.allocator(), case[0], &env);
        try std.testing.expectEqualStrings(case[1], text);
    }
}

test "fill" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var maps: [3]Map = @splat(.init(gpa));
    defer for (&maps) |*map| map.deinit();
    const values: Values = .{ .params = &maps[0], .vars = &maps[1], .outputs = &maps[2] };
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
    }) |case| {
        try std.testing.expectEqualStrings(case[1], try fill(arena.allocator(), case[0], values));
        const same = try fill(arena.allocator(), case[0], .{});
        try std.testing.expectEqualStrings(case[0], same);
    }
}
