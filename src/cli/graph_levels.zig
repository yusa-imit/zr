//! `zr graph` without a type: the tasks in levels. Those of one level can run at once.

const std = @import("std");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const graph_ascii = @import("../graph/ascii.zig");
const topo_sort = @import("../graph/topo_sort.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const Task = struct {
    name: []const u8,
    deps: []const []const u8,

    fn isBefore(_: void, a: Task, b: Task) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

const Level = struct { index: usize, tasks: []const Task };

pub const Shape = enum { json, tree, text };

pub fn write(
    io: Io,
    gpa: Allocator,
    config_path: []const u8,
    shape: Shape,
    w: *Io.Writer,
    ew: *Io.Writer,
    use_color: bool,
) !u8 {
    var config = try common.loadConfig(io, gpa, config_path, null, ew, use_color) orelse return 1;
    defer config.deinit();
    var dag = try common.buildDag(io, gpa, &config, common.folderOf(config_path));
    defer dag.deinit();
    if (try common.findCircle(gpa, &config, &dag, "graph", ew, use_color)) return 1;
    if (shape == .tree) {
        try graph_ascii.renderGraph(gpa, w, &dag, .{ .use_color = use_color });
        return 0;
    }

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const found = try topo_sort.getExecutionLevels(arena, &dag);
    const levels = try arena.alloc(Level, found.levels.items.len);
    for (levels, found.levels.items, 0..) |*level, names, index| {
        var tasks: std.ArrayList(Task) = .empty;
        for (names.items) |name| {
            const task = config.tasks.getPtr(name) orelse continue;
            try tasks.append(arena, .{ .name = name, .deps = task.deps });
        }
        std.mem.sort(Task, tasks.items, {}, Task.isBefore);
        level.* = .{ .index = index, .tasks = tasks.items };
    }
    if (shape == .json) {
        try w.print("{f}\n", .{std.json.fmt(.{ .levels = levels }, .{})});
        return 0;
    }

    try color.printHeader(w, use_color, "Dependency Graph:\n", .{});
    for (levels) |level| {
        try color.printDim(w, use_color, "  Level {d}:\n", .{level.index});
        for (level.tasks) |task| {
            try w.writeAll("    ");
            try color.printInfo(w, use_color, "{s}", .{task.name});
            for (task.deps, 0..) |dep, index| {
                const mark = if (index == 0) " -> [" else ", ";
                try color.printDim(w, use_color, "{s}{s}", .{ mark, dep });
            }
            if (task.deps.len > 0) try color.printDim(w, use_color, "]", .{});
            try w.writeByte('\n');
        }
    }
    return 0;
}
