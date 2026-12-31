//! `zr show`: the settings of a task, or what it has written into its `output_file`.

const std = @import("std");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const options = @import("options.zig");
const run_command = @import("run_command.zig");
const show_output = @import("show_output.zig");
const types = @import("../config/types.zig");
const Writer = std.Io.Writer;

pub const SYNTAX: options.Syntax = .{
    .command = "show",
    .help =
    \\Usage: zr show <task> [options]
    \\
    \\Shows all settings of a task, or what it has written into its `output_file`.
    \\
    \\The settings have the form of a zr.toml, with those from a template or a mixin.
    \\
    \\Options:
    \\  --output           Show what the task has written
    \\  -h, --help         Show this help
    \\
    \\Options for --output:
    \\  --search <text>    Only lines with this text, and mark it
    \\  --filter <text>    Only lines with this text
    \\  --head <n>         Only the first n lines
    \\  --tail <n>         Only the last n lines
    \\  --follow           Go on while the file grows
    \\  --no-pager         Print a long text at once
    \\
    ,
    .flags = &.{
        .{ .name = "output", .type = .bool },
        .{ .name = "search", .type = .string },
        .{ .name = "filter", .type = .string },
        .{ .name = "head", .type = .int },
        .{ .name = "tail", .type = .int },
        .{ .name = "follow", .type = .bool },
        .{ .name = "no-pager", .type = .bool },
    },
    .words = &.{"task name"},
};

/// `zr show`.
pub fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    config_path: []const u8,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
    use_color: bool,
) !u8 {
    var given: options.Args(SYNTAX) = .init(allocator);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    var config = (try common.loadConfig(io, allocator, config_path, null, ew, use_color)) orelse
        return 1;
    defer config.deinit();
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const word = given.word(0).?;
    const name = try run_command.findOne(arena.allocator(), &config, word, "show", use_color, ew) orelse
        return 1;
    const task = config.tasks.getPtr(name).?;
    if (!given.has("output")) {
        try showTask(task, w, use_color);
        return 0;
    }
    const file = task.output_file orelse {
        const text = "show: the task '{s}' has no output_file\n";
        try color.printError(ew, use_color, text, .{name});
        return 1;
    };
    const root = std.fs.path.dirname(config_path);
    const path = try std.fs.path.join(arena.allocator(), &.{ root orelse "", file });
    show_output.show(io, allocator, path, &.{
        .search = given.text("search") orelse "",
        .filter = given.text("filter") orelse "",
        .tail = given.number("tail"),
        .head = given.number("head"),
        .follow = given.has("follow"),
        .has_pager = !given.has("no-pager"),
        .use_color = use_color,
    }, w) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => |e| return e,
        else => {
            const hint = "\n\n  Hint: The task writes this file when it runs\n";
            try color.printError(ew, use_color, "show: {s}: {t}" ++ hint, .{ path, err });
            return 1;
        },
    };
    return 0;
}

/// What zr has worked out about a task, or takes from other settings.
const NOT_SETTINGS = [_][]const u8{
    "name", "env_explicit_count", "inherited", "source_file", "variant_of",
};

/// All that is set for `task`, with the names and in the form of a zr.toml.
fn showTask(task: *const types.Task, w: *Writer, use_color: bool) Writer.Error!void {
    try color.printBold(w, use_color, "[tasks.{f}]\n", .{Key{ .text = task.name }});
    const fields = @typeInfo(types.Task).@"struct";
    const default: types.Task = .{ .name = "" };
    inline for (fields.field_names) |field| {
        const is_setting = comptime for (NOT_SETTINGS) |other| {
            if (std.mem.eql(u8, field, other)) break false;
        } else true;
        if (is_setting and !isSame(@field(task, field), @field(default, field))) {
            try writeSetting(w, task, field);
            try w.writeByte('\n');
        }
    }
}

fn writeSetting(w: *Writer, task: *const types.Task, comptime field: []const u8) !void {
    const Special = enum { confirm, env, input_prompts, retry_on_codes, none };
    const special: Special = comptime std.meta.stringToEnum(Special, field) orelse .none;
    try w.writeAll(if (special == .input_prompts) "input_prompt = " else field ++ " = ");
    switch (special) {
        .confirm => {
            const question = task.confirm.?;
            try if (question.len > 0) writeValue(w, question) else w.writeAll("true");
        },
        .env => try writePairs(w, task.env, task.secrets orelse &.{}),
        .retry_on_codes => {
            for (task.retry_on_codes, 0..) |code, index| {
                try w.print("{s}{d}", .{ if (index == 0) "[" else ", ", code });
            }
            try w.writeByte(']');
        },
        .input_prompts, .none => try writeValue(w, @field(task, field)),
    }
}

/// Whether a setting has its default, which for a list is that it is empty.
fn isSame(value: anytype, default: @TypeOf(value)) bool {
    return switch (@typeInfo(@TypeOf(value))) {
        .pointer => std.mem.eql(u8, std.mem.sliceAsBytes(value), std.mem.sliceAsBytes(default)),
        .optional => value == null,
        else => std.meta.eql(value, default),
    };
}

/// In TOML, where a text has the same escapes as in JSON.
fn writeValue(w: *Writer, value: anytype) Writer.Error!void {
    const T = @TypeOf(value);
    if (T == []const u8) return std.json.Stringify.encodeJsonString(value, .{}, w);
    if (T == []const [2][]const u8) return writePairs(w, value, &.{});
    if (T == std.StringHashMap([]const u8)) return writeMap(w, value);
    if (T == types.TaskDescription) return switch (value) {
        .string => |text| writeValue(w, text),
        .rich => |both| writeTable(w, both),
    };
    switch (@typeInfo(T)) {
        .pointer => {
            try w.writeByte('[');
            for (value, 0..) |item, index| {
                if (index > 0) try w.writeAll(", ");
                try writeValue(w, item);
            }
            try w.writeByte(']');
        },
        .optional => try writeValue(w, value.?),
        .@"struct" => try writeTable(w, value),
        .@"enum" => try w.print("\"{t}\"", .{value}),
        else => try w.print("{}", .{value}),
    }
}

/// Without what is not set.
fn writeTable(w: *Writer, table: anytype) Writer.Error!void {
    var before: []const u8 = "{ ";
    inline for (@typeInfo(@TypeOf(table)).@"struct".field_names) |field| {
        const value = @field(table, field);
        const is_set = switch (@typeInfo(@TypeOf(value))) {
            .pointer => value.len > 0,
            .optional => value != null,
            else => true,
        };
        if (is_set) {
            try w.print("{s}{s} = ", .{ before, field });
            try writeValue(w, value);
            before = ", ";
        }
    }
    try w.writeAll(" }");
}

fn writePairs(w: *Writer, pairs: []const [2][]const u8, secrets: []const []const u8) !void {
    for (pairs, 0..) |pair, index| {
        const is_secret = for (secrets) |name| {
            if (std.mem.eql(u8, name, pair[0])) break true;
        } else false;
        const value = if (is_secret) "***" else pair[1];
        try w.writeAll(if (index == 0) "{ " else ", ");
        try w.print("{f} = {f}", .{ Key{ .text = pair[0] }, std.json.fmt(value, .{}) });
    }
    try w.writeAll(" }");
}

fn writeMap(w: *Writer, map: std.StringHashMap([]const u8)) Writer.Error!void {
    var before: []const u8 = "{ ";
    var each = map.iterator();
    while (each.next()) |entry| {
        const key: Key = .{ .text = entry.key_ptr.* };
        try w.print("{s}{f} = {f}", .{ before, key, std.json.fmt(entry.value_ptr.*, .{}) });
        before = ", ";
    }
    try w.writeAll(" }");
}

const Key = struct {
    text: []const u8,

    pub fn format(self: Key, w: *Writer) Writer.Error!void {
        const is_bare = self.text.len > 0 and for (self.text) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') break false;
        } else true;
        try if (is_bare) w.writeAll(self.text) else w.print("{f}", .{std.json.fmt(self.text, .{})});
    }
};
