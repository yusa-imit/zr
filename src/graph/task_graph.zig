//! Which tasks have to run for the ones that are asked for, and which of them before which.

const std = @import("std");
const expr = @import("../config/expr.zig");
const types = @import("../config/types.zig");
const DAG = @import("dag.zig").DAG;

const Allocator = std.mem.Allocator;
const Names = std.StringHashMap(void);

/// What `task` needs, of every kind: `deps`, `deps_serial`, `deps_if` whose condition holds and
/// `deps_optional` that exist. The names are those in `config`.
pub fn dependencies(
    io: std.Io,
    arena: Allocator,
    config: *const types.Config,
    task: *const types.Task,
) error{OutOfMemory}![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    try names.appendSlice(arena, task.deps);
    try names.appendSlice(arena, task.deps_serial);
    for (task.deps_if) |dep| {
        const holds = expr.evalConditionalDep(
            io,
            arena,
            dep.condition,
            task.env,
            task.params,
            task.tags,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidExpression => false,
        };
        if (holds) try names.append(arena, dep.task);
    }
    for (task.deps_optional) |name| {
        if (config.tasks.contains(name)) try names.append(arena, name);
    }
    return names.items;
}

/// The tasks called `names` and all that they need, each with an edge to those that have to be done
/// before it. With `is_alone`, no task but `names`.
pub fn graphOf(
    io: std.Io,
    gpa: Allocator,
    config: *const types.Config,
    names: []const []const u8,
    is_alone: bool,
) error{ OutOfMemory, TaskNotFound }!DAG {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var graph: DAG = .init(gpa);
    errdefer graph.deinit();

    // Each task once, in the order in which they are found. The list grows while it is walked.
    var tasks: std.ArrayList(*const types.Task) = .empty;
    for (names) |name| {
        if (graph.nodes().contains(name)) continue;
        try tasks.append(arena, config.tasks.getPtr(name) orelse return error.TaskNotFound);
        try graph.addNode(name);
    }
    var index: usize = 0;
    while (index < tasks.items.len) : (index += 1) {
        const task = tasks.items[index];
        for (try dependencies(io, arena, config, task)) |name| {
            if (!graph.nodes().contains(name)) {
                if (is_alone) continue;
                try tasks.append(arena, config.tasks.getPtr(name) orelse
                    return error.TaskNotFound);
            }
            try graph.addEdge(task.name, name);
        }
    }

    // All of them are found before the first one is added, because only what a task needs counts.
    var orders: std.ArrayList(Order) = .empty;
    for (tasks.items) |task| try findOrders(arena, &graph, task.deps_serial, &orders);
    for (orders.items) |order| {
        // An order gives way to what a task needs, and to an order that was found before it.
        const contradicts = try reach(arena, &graph, order.before, null);
        if (!contradicts.contains(order.after)) try graph.addEdge(order.after, order.before);
    }
    return graph;
}

/// Of two tasks, neither of which needs the other, the one that has to be done `before` the other.
const Order = struct { before: []const u8, after: []const u8 };

/// The orders that make `serial` run one after the other, each with all that it needs.
fn findOrders(
    arena: Allocator,
    graph: *const DAG,
    serial: []const []const u8,
    orders: *std.ArrayList(Order),
) error{OutOfMemory}!void {
    var done: Names = .init(arena);
    var last: ?[]const u8 = null;
    for (serial) |name| {
        // Something before it may need it already.
        if (!graph.nodes().contains(name) or done.contains(name)) continue;
        const own = try reach(arena, graph, name, &done);
        var members = own.keyIterator();
        while (members.next()) |member| {
            const before = last orelse break;
            // The others wait for the ones that need nothing else of `own`.
            if (needsOneOf(graph, member.*, &own)) continue;
            try orders.append(arena, .{ .before = before, .after = member.* });
        }
        members = own.keyIterator();
        while (members.next()) |member| try done.put(member.*, {});
        last = name;
    }
}

/// `name` and all that it needs, directly or not, but for those in `without`.
fn reach(
    arena: Allocator,
    graph: *const DAG,
    name: []const u8,
    without: ?*const Names,
) error{OutOfMemory}!Names {
    var found: Names = .init(arena);
    var open: std.ArrayList([]const u8) = .empty;
    try open.append(arena, name);
    while (open.pop()) |next| {
        if (without) |names| if (names.contains(next)) continue;
        if ((try found.getOrPut(next)).found_existing) continue;
        for (graph.graph.getNeighbors(next) orelse &.{}) |edge| try open.append(arena, edge.target);
    }
    return found;
}

fn needsOneOf(graph: *const DAG, name: []const u8, names: *const Names) bool {
    for (graph.graph.getNeighbors(name) orelse &.{}) |edge| {
        if (names.contains(edge.target)) return true;
    }
    return false;
}
