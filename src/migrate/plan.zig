//! What the file of another tool becomes: tasks and variables of zr, and what is left out.

const std = @import("std");
const shell_words = @import("../util/shell_words.zig");
const toml = @import("toml.zig");

const Allocator = std.mem.Allocator;
const Text = []const u8;
const Texts = []const Text;

const Plan = @This();

pub const Error = error{OutOfMemory};

/// The program that the file is for, as it is called in a shell.
tool: Text,
/// All of the plan is in it.
arena: Allocator,
vars: std.array_hash_map.String(toml.Var) = .empty,
tasks: std.ArrayList(toml.Task) = .empty,
/// What is in the file and not in the plan.
missing: std.ArrayList(Text) = .empty,

pub fn addMissing(self: *Plan, comptime format: Text, args: anytype) Error!void {
    try self.missing.append(self.arena, try std.fmt.allocPrint(self.arena, format, args));
}

/// Adds a task that calls the other tool. `reason` says why. What zr knows of the task beside its
/// commands is in `task`, and `more` comes after the name in the call.
pub fn addCall(self: *Plan, task: toml.Task, reason: Text, more: Text) Error!void {
    const name = try shell_words.quote(self.arena, task.name);
    try self.tasks.append(self.arena, .{
        .name = task.name,
        .comment = reason,
        .description = task.description,
        .aliases = task.aliases,
        .internal = task.internal,
        .params = task.params,
        .cmd = try std.fmt.allocPrint(self.arena, "{s} {s}{s}", .{ self.tool, name, more }),
    });
}

/// One command that runs `lines` one after the other, until one fails. Each has a shell of its own,
/// so a `cd` does not count for the next one.
pub fn join(arena: Allocator, lines: Texts) Error!Text {
    if (lines.len == 1) return lines[0];
    var command: std.ArrayList(u8) = .empty;
    for (lines, 0..) |line, index| {
        if (index > 0) try command.appendSlice(arena, " &&\n");
        if (isSimple(line)) {
            try command.appendSlice(arena, line);
        } else {
            // A comment goes on to the end of the line.
            const end = if (std.mem.findScalar(u8, line, '#') == null) ")" else "\n)";
            try command.print(arena, "({s}{s}", .{ line, end });
        }
    }
    return command.items;
}

/// `line`, but as one that never fails.
pub fn ignoreFailure(arena: Allocator, line: Text) Error!Text {
    const parts = [_]Text{ "(", line, ") || true" };
    if (isSimple(line)) return std.mem.concat(arena, u8, &.{ line, " || true" });
    return std.mem.concat(arena, u8, &parts);
}

/// Whether it is only a call, which changes nothing in the shell.
fn isSimple(line: Text) bool {
    const joined = std.mem.count(u8, line, "\\\n");
    if (std.mem.count(u8, line, "\n") > joined) return false;
    if (std.mem.findAny(u8, line, ";&|#") != null) return false;
    const end = std.mem.findAny(u8, line, " =") orelse line.len;
    const ShellCommand = enum {
        @".",
        alias,
        cd,
        eval,
        exec,
        exit,
        @"export",
        set,
        source,
        trap,
        umask,
    };
    return (end == line.len or line[end] == ' ') and
        std.meta.stringToEnum(ShellCommand, line[0..end]) == null;
}

/// The whole zr.toml.
pub fn write(self: *const Plan, file: Text, w: *std.Io.Writer) !void {
    try w.print("# Made from {s} by `zr init`\n", .{file});
    try w.writeAll("# Docs: https://github.com/yusa-imit/zr\n\n");
    if (self.vars.count() > 0) try toml.writeVars(w, &self.vars);
    for (self.tasks.items) |*task| try toml.write(w, task);
}

const testing = std.testing;

test "join" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("a; b", try join(arena.allocator(), &.{"a; b"}));
    try testing.expectEqualStrings(
        \\mkdir -p out &&
        \\(cd out && make) &&
        \\(a || true) &&
        \\(b # c
        \\) &&
        \\(cd out) &&
        \\(a
        \\b) &&
        \\a \
        \\  b &&
        \\echo done
    , try join(arena.allocator(), &.{
        "mkdir -p out", "cd out && make", "a || true", "b # c",
        "cd out",       "a\nb",           "a \\\n  b", "echo done",
    }));
}

test "ignoreFailure" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("a b || true", try ignoreFailure(arena.allocator(), "a b"));
    try testing.expectEqualStrings("(a; b) || true", try ignoreFailure(arena.allocator(), "a; b"));
}

test "addCall" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var plan: Plan = .{ .tool = "just", .arena = arena.allocator() };
    const task: toml.Task = .{ .name = "it's", .params = &.{.{ .name = "to" }} };
    try plan.addCall(task, "no reason", " \"{{to}}\"");
    try testing.expectEqualStrings("just 'it'\\''s' \"{{to}}\"", plan.tasks.items[0].cmd);
}
