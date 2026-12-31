//! Writes the tasks of the zr.toml that `zr init` makes.

const std = @import("std");
const sigil = @import("sigil");

const Value = sigil.core.Value;

pub const Task = struct {
    name: []const u8,
    description: ?[]const u8 = null,
    tags: []const []const u8 = &.{},
    env: ?*const std.StringHashMap([]const u8) = null,
    deps: []const []const u8 = &.{},
    commands: []const []const u8,
    /// Between two commands: one after the other, until one fails.
    separator: []const u8 = " && ",
};

/// Writes `task` as a table with an empty line after it.
pub fn write(gpa: std.mem.Allocator, writer: *std.Io.Writer, task: Task) !void {
    var tree: sigil.core.ValueTree = undefined; // `init` sets it.
    tree.init(gpa);
    defer tree.deinit();
    const arena = tree.arena.allocator();

    var table = try tree.new_map(5);
    if (task.description) |text| try table.put("description", .{ .string = text });
    if (task.tags.len > 0) try table.put("tags", try list(arena, task.tags));
    if (task.env) |env| if (env.count() > 0) try table.put("env", try variables(&tree, env));
    if (task.deps.len > 0) try table.put("deps", try list(arena, task.deps));
    const command = try std.mem.join(arena, task.separator, task.commands);
    try table.put("cmd", .{ .string = if (command.len > 0) command else "true" });

    try writer.writeAll("[tasks.");
    try writeKey(writer, task.name);
    try writer.writeAll("]\n");
    var problem: sigil.core.Diagnostics = undefined;
    try sigil.toml.write_value(writer, .{ .map = table }, .{ .depth_max = 8 }, &problem);
    try writer.writeByte('\n');
}

fn writeKey(writer: *std.Io.Writer, key: []const u8) !void {
    for (key) |char| switch (char) {
        'A'...'Z', 'a'...'z', '0'...'9', '_', '-' => {},
        else => break,
    } else if (key.len > 0) return writer.writeAll(key);
    try writer.writeByte('"');
    try sigil.core.unicode_escape.write_escaped(writer, key, .minimal);
    try writer.writeByte('"');
}

fn list(arena: std.mem.Allocator, texts: []const []const u8) !Value {
    const values = try arena.alloc(Value, texts.len);
    for (values, texts) |*value, text| value.* = .{ .string = text };
    return .{ .array = values };
}

/// In the order of their names, because a hash map has none.
fn variables(tree: *sigil.core.ValueTree, env: *const std.StringHashMap([]const u8)) !Value {
    const names = try tree.arena.allocator().alloc([]const u8, env.count());
    var keys = env.keyIterator();
    for (names) |*name| name.* = keys.next().?.*;
    std.mem.sort([]const u8, names, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    var map = try tree.new_map(env.count());
    for (names) |name| try map.put(name, .{ .string = env.get(name).? });
    return .{ .map = map };
}

test "a task with everything" {
    const gpa = std.testing.allocator;
    var env: std.StringHashMap([]const u8) = .init(gpa);
    defer env.deinit();
    try env.put("B", "2");
    try env.put("A", "a \"b\"");
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write(gpa, &writer, .{
        .name = "build:prod",
        .description = "Says \"hi\"",
        .tags = &.{"build"},
        .env = &env,
        .deps = &.{ "lint", "test" },
        .commands = &.{ "echo \"C:\\dir\"", "make" },
    });
    try write(gpa, &writer, .{ .name = "nothing", .commands = &.{} });
    try std.testing.expectEqualStrings(
        \\[tasks."build:prod"]
        \\description = "Says \"hi\""
        \\tags = ["build"]
        \\env = { A = "a \"b\"", B = "2" }
        \\deps = ["lint", "test"]
        \\cmd = "echo \"C:\\dir\" && make"
        \\
        \\[tasks.nothing]
        \\cmd = "true"
        \\
        \\
    , writer.buffered());
}
