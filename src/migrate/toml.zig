//! Writes the variables and tasks of the zr.toml that `zr init` makes.

const std = @import("std");
const sigil = @import("sigil");

const Text = []const u8;
const Texts = []const Text;
pub const Pair = [2]Text;

pub const Var = union(enum) {
    text: Text,
    /// Its output is the value.
    command: Text,
};

pub const Param = struct { name: Text, default: ?Text = null };

/// The fields are settings, in the order in which they are written.
pub const Task = struct {
    name: Text,
    /// A line above the task.
    comment: Text = "",
    description: Text = "",
    aliases: Texts = &.{},
    internal: bool = false,
    confirm: Text = "",
    params: []const Param = &.{},
    deps: Texts = &.{},
    deps_serial: Texts = &.{},
    sources: Texts = &.{},
    generates: Texts = &.{},
    env: []const Pair = &.{},
    env_file: Texts = &.{},
    cwd: Text = "",
    allow_failure: bool = false,
    /// May have several lines.
    cmd: Text = "",
};

/// Writes `task` as a table with an empty line after it.
pub fn write(w: *std.Io.Writer, task: *const Task) !void {
    if (task.comment.len > 0) try w.print("# {s}\n", .{task.comment});
    try w.writeAll("[tasks.");
    try writeKey(w, task.name);
    try w.writeAll("]\n");
    const settings = @typeInfo(Task).@"struct".field_names;
    inline for (settings[2 .. settings.len - 1]) |name| {
        const value = @field(task, name);
        const is_set = if (@TypeOf(value) == bool) value else value.len > 0;
        if (is_set) try writeSetting(w, name, value);
    }
    const is_long = std.mem.findScalar(u8, task.cmd, '\n') != null and
        std.mem.find(u8, task.cmd, "'''") == null;
    if (is_long) {
        try w.print("cmd = '''\n{s}\n'''\n", .{task.cmd});
    } else if (task.cmd.len > 0) {
        try writeSetting(w, "cmd", task.cmd);
    } else if (task.deps.len + task.deps_serial.len == 0) {
        try writeSetting(w, "cmd", @as(Text, "true"));
    }
    try w.writeByte('\n');
}

pub fn writeVars(w: *std.Io.Writer, vars: *const std.array_hash_map.String(Var)) !void {
    try w.writeAll("[vars]\n");
    for (vars.keys(), vars.values()) |name, variable| switch (variable) {
        .text => |text| try writeSetting(w, name, text),
        .command => |command| {
            const pairs: []const Pair = &.{.{ "cmd", command }};
            try writeSetting(w, name, pairs);
        },
    };
    try w.writeByte('\n');
}

fn writeSetting(w: *std.Io.Writer, name: Text, value: anytype) !void {
    try writeKey(w, name);
    try w.writeAll(" = ");
    switch (@TypeOf(value)) {
        bool => try w.print("{}", .{value}),
        Text => try writeText(w, value),
        []const Pair => try writeTable(w, value),
        else => {
            try w.writeByte('[');
            for (value, 0..) |item, index| {
                if (index > 0) try w.writeAll(", ");
                if (@TypeOf(item) == Text) try writeText(w, item) else try writeParam(w, item);
            }
            try w.writeByte(']');
        },
    }
    try w.writeByte('\n');
}

fn writeParam(w: *std.Io.Writer, param: Param) !void {
    const pairs = [_]Pair{ .{ "name", param.name }, .{ "default", param.default orelse "" } };
    try writeTable(w, pairs[0..if (param.default == null) 1 else 2]);
}

fn writeTable(w: *std.Io.Writer, pairs: []const Pair) !void {
    try w.writeAll("{ ");
    for (pairs, 0..) |pair, index| {
        if (index > 0) try w.writeAll(", ");
        try writeKey(w, pair[0]);
        try w.writeAll(" = ");
        try writeText(w, pair[1]);
    }
    try w.writeAll(" }");
}

fn writeKey(w: *std.Io.Writer, key: Text) !void {
    for (key) |char| switch (char) {
        'A'...'Z', 'a'...'z', '0'...'9', '_', '-' => {},
        else => return writeText(w, key),
    };
    if (key.len > 0) try w.writeAll(key) else try writeText(w, key);
}

fn writeText(w: *std.Io.Writer, text: Text) !void {
    try w.writeByte('"');
    try sigil.core.unicode_escape.write_escaped(w, text, .minimal);
    try w.writeByte('"');
}

test "variables, and a task with everything" {
    const gpa = std.testing.allocator;
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var vars: std.array_hash_map.String(Var) = .empty;
    defer vars.deinit(gpa);
    try vars.put(gpa, "a", .{ .text = "1 \"b\"" });
    try vars.put(gpa, "c", .{ .command = "date" });
    try writeVars(&output.writer, &vars);
    try write(&output.writer, &.{
        .name = "build:prod",
        .comment = "Why",
        .description = "Says \"hi\"",
        .aliases = &.{"b"},
        .internal = true,
        .confirm = "Sure?",
        .params = &.{ .{ .name = "x" }, .{ .name = "y", .default = "1" } },
        .deps = &.{ "lint", "test" },
        .deps_serial = &.{"clean"},
        .sources = &.{"*.c"},
        .generates = &.{"out"},
        .env = &.{ .{ "B", "2" }, .{ "a b", "a \"b\"" } },
        .env_file = &.{".env"},
        .cwd = "sub",
        .allow_failure = true,
        .cmd = "echo \"C:\\dir\"",
    });
    try write(&output.writer, &.{ .name = "nothing" });
    try write(&output.writer, &.{ .name = "all", .deps = &.{"nothing"} });
    try write(&output.writer, &.{ .name = "lines", .cmd = "a '\\n' &&\nb" });
    try write(&output.writer, &.{ .name = "quotes", .cmd = "a ''' &&\nb" });
    try std.testing.expectEqualStrings(
        \\[vars]
        \\a = "1 \"b\""
        \\c = { cmd = "date" }
        \\
        \\# Why
        \\[tasks."build:prod"]
        \\description = "Says \"hi\""
        \\aliases = ["b"]
        \\internal = true
        \\confirm = "Sure?"
        \\params = [{ name = "x" }, { name = "y", default = "1" }]
        \\deps = ["lint", "test"]
        \\deps_serial = ["clean"]
        \\sources = ["*.c"]
        \\generates = ["out"]
        \\env = { B = "2", "a b" = "a \"b\"" }
        \\env_file = [".env"]
        \\cwd = "sub"
        \\allow_failure = true
        \\cmd = "echo \"C:\\dir\""
        \\
        \\[tasks.nothing]
        \\cmd = "true"
        \\
        \\[tasks.all]
        \\deps = ["nothing"]
        \\
        \\[tasks.lines]
        \\cmd = '''
        \\a '\n' &&
        \\b
        \\'''
        \\
        \\[tasks.quotes]
        \\cmd = "a ''' &&\nb"
        \\
        \\
    , output.written());
}
