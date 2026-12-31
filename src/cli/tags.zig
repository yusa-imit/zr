//! `zr tags`: the tags of the tasks, or the tasks with one of them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const color = @import("../output/color.zig");
const columns = @import("../output/columns.zig");
const common = @import("common.zig");
const options = @import("options.zig");
const stdx = @import("../stdx.zig");
const types = @import("../config/types.zig");
const RunOptions = @import("run_options.zig").RunOptions;

const Text = []const u8;
const Writer = std.Io.Writer;
const Order = enum { name, count };

pub const SYNTAX: options.Syntax = .{
    .command = "tags",
    .help =
    \\Usage: zr tags [tag] [options]
    \\
    \\Lists all tags, or the tasks with one tag.
    \\
    \\Options:
    \\  --sort=<key>    name (default), or count, which puts the most used tag first
    \\  --json          Print JSON
    \\  -h, --help      Show this help
    \\
    \\Examples:
    \\  zr tags
    \\  zr tags ci
    \\  zr tags --sort=count
    \\
    ,
    .flags = &.{ .{ .name = "sort", .type = .string }, .{ .name = "json", .type = .bool } },
    .choices = &.{.{ .flag = "sort", .names = std.meta.fieldNames(Order) }},
    .words = &.{"tag"},
    .optional = 1,
};

pub fn run(
    io: std.Io,
    gpa: Allocator,
    args: []const Text,
    settings: *const RunOptions,
    w: *Writer,
    ew: *Writer,
) !u8 {
    const use_color = settings.use_color;
    var given: options.Args(SYNTAX) = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    var config = try common.loadConfig(io, gpa, settings, ew) orelse return 1;
    defer config.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const as_json = settings.as_json or given.has("json");
    const tags = try collect(arena, &config, given.choice(Order, "sort") orelse .name);
    const wanted = given.word(0) orelse {
        if (as_json) try w.print("{f}\n", .{std.json.fmt(tags, .{})});
        if (!as_json) try printTags(arena, tags, w, use_color);
        if (!as_json and tags.len == 0) try color.printDim(w, use_color, "No tags\n", .{});
        return 0;
    };
    const tag = for (tags) |*tag| {
        if (std.mem.eql(u8, tag.tag, wanted)) break tag;
    } else {
        const text = "tags: no task has the tag '{s}'\n\n  Hint: zr tags lists all\n";
        try color.printError(ew, use_color, text, .{wanted});
        return 1;
    };
    if (as_json) {
        try printJson(arena, &config, tag, w);
    } else {
        try printTasks(&config, tag, w, use_color);
    }
    return 0;
}

const Tag = struct {
    tag: Text,
    count: usize,
    /// In the order of their names.
    tasks: []const Text,

    fn comesBefore(order: Order, a: Tag, b: Tag) bool {
        if (order == .count and a.count != b.count) return a.count > b.count;
        return stdx.isBefore({}, a.tag, b.tag);
    }
};

fn collect(arena: Allocator, config: *const types.Config, order: Order) ![]const Tag {
    var tasks_of: std.array_hash_map.String(std.ArrayList(Text)) = .empty;
    for (try stdx.sortedKeys(arena, &config.tasks)) |name| {
        for (config.tasks.get(name).?.tags) |tag| {
            const entry = try tasks_of.getOrPutValue(arena, tag, .empty);
            const tasks = entry.value_ptr;
            // A task can have a tag twice, of its own and from a mixin.
            const last = tasks.getLastOrNull() orelse "";
            if (!std.mem.eql(u8, last, name)) try tasks.append(arena, name);
        }
    }
    const tags = try arena.alloc(Tag, tasks_of.count());
    for (tags, tasks_of.keys(), tasks_of.values()) |*tag, name, tasks| {
        tag.* = .{ .tag = name, .count = tasks.items.len, .tasks = tasks.items };
    }
    std.mem.sort(Tag, tags, order, Tag.comesBefore);
    return tags;
}

fn printTags(arena: Allocator, tags: []const Tag, w: *Writer, use_color: bool) !void {
    const names = try arena.alloc(Text, tags.len);
    for (names, tags) |*name, tag| name.* = tag.tag;
    const width = columns.widthOfAll(names);
    for (tags) |tag| {
        try color.printBold(w, use_color, "  {f}  ", .{columns.pad(tag.tag, width)});
        const plural = if (tag.count == 1) "" else "s";
        try color.printDim(w, use_color, "{d} task{s}\n", .{ tag.count, plural });
    }
}

fn printTasks(config: *const types.Config, tag: *const Tag, w: *Writer, use_color: bool) !void {
    try color.printBold(w, use_color, "Tasks tagged '{s}':\n", .{tag.tag});
    const width = columns.widthOfAll(tag.tasks);
    for (tag.tasks) |name| {
        const task = config.tasks.getPtr(name).?;
        const about = if (task.description) |text| text.getShort() else task.cmd;
        const line = std.mem.sliceTo(about, '\n');
        try w.print("  {f}", .{columns.pad(name, if (line.len > 0) width + 2 else 0)});
        try color.printDim(w, use_color, "{s}\n", .{line});
    }
}

fn printJson(arena: Allocator, config: *const types.Config, tag: *const Tag, w: *Writer) !void {
    const Task = struct { name: Text, description: ?Text };
    const tasks = try arena.alloc(Task, tag.tasks.len);
    for (tasks, tag.tasks) |*task, name| {
        const description = config.tasks.getPtr(name).?.description;
        const short = if (description) |text| text.getShort() else null;
        task.* = .{ .name = name, .description = short };
    }
    const without_null: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    try w.print("{f}\n", .{std.json.fmt(tasks, without_null)});
}
