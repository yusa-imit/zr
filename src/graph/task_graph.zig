//! Which tasks have to run for the ones that are asked for, and which of them before which.

const std = @import("std");
const expr = @import("../config/expr.zig");
const placeholders = @import("../config/placeholders.zig");
const task_env = @import("../config/task_env.zig");
const types = @import("../config/types.zig");
const DAG = @import("dag.zig").DAG;

const Allocator = std.mem.Allocator;
const Names = std.StringHashMap(void);

const Params = std.StringHashMap([]const u8);

/// What `task` needs, of every kind: `deps`, `deps_serial`, `deps_if` whose condition holds and
/// `deps_optional` that exist. The names are those in `config`. `facts` says where the project is,
/// which variables this run adds, and which values the parameters have. One that has none has its
/// default. Without `facts`, all conditions count as true.
pub fn dependencies(
    io: std.Io,
    arena: Allocator,
    config: *const types.Config,
    task: *const types.Task,
    facts: ?expr.Facts,
) error{OutOfMemory}![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    try names.appendSlice(arena, task.deps);
    try names.appendSlice(arena, task.deps_serial);
    if (task.deps_if.len > 0) {
        var params = try cloneParams(arena, facts orelse .{});
        try addDefaults(&params, task);
        const own = try factsOf(io, arena, config, task, &params, facts orelse .{});
        for (task.deps_if) |dep| {
            const is_wanted = facts == null or try expr.holds(io, arena, dep.condition, &own);
            if (is_wanted) try names.append(arena, dep.task);
        }
    }
    for (task.deps_optional) |name| {
        if (config.tasks.contains(name)) try names.append(arena, name);
    }
    return names.items;
}

/// What a condition of `task` can ask for before it runs, with the parameters `params`. The place
/// and the variables of this run are those in `facts`.
pub fn factsOf(
    io: std.Io,
    arena: Allocator,
    config: *const types.Config,
    task: *const types.Task,
    params: *const Params,
    facts: expr.Facts,
) error{OutOfMemory}!expr.Facts {
    const values: placeholders.Values = .{ .params = params, .vars = &config.vars };
    const root = facts.root;
    const env = try task_env.beforeRun(io, arena, .{
        .task = task,
        .root = root,
        .values = values,
        .run = facts.env,
    });
    return .{ .env = env, .values = values, .tags = task.tags, .root = root };
}

fn cloneParams(arena: Allocator, facts: expr.Facts) error{OutOfMemory}!Params {
    const params = facts.values.params orelse return .init(arena);
    return params.cloneWithAllocator(arena);
}

fn addDefaults(params: *Params, task: *const types.Task) error{OutOfMemory}!void {
    for (task.task_params) |param| {
        const default = param.default orelse continue;
        const place = try params.getOrPut(param.name);
        if (!place.found_existing) place.value_ptr.* = default;
    }
}

/// The tasks of `names` that are there, all that they need, and so on. The default of a task comes
/// before the one of something that it needs.
pub fn withDependencies(
    io: std.Io,
    arena: Allocator,
    config: *const types.Config,
    names: []const []const u8,
    facts: ?expr.Facts,
) error{OutOfMemory}![]const *const types.Task {
    var params = try cloneParams(arena, facts orelse .{});
    var own = facts;
    if (own) |*given| given.values.params = &params;
    var tasks: std.array_hash_map.String(*const types.Task) = .empty;
    var next = names;
    var index: usize = 0;
    // Each task is there once, so this ends.
    while (true) : (index += 1) {
        for (next) |name| {
            const task = config.tasks.getPtr(name) orelse continue;
            try tasks.put(arena, name, task);
        }
        if (index == tasks.count()) return tasks.values();
        const task = tasks.values()[index];
        try addDefaults(&params, task);
        next = try dependencies(io, arena, config, task, own);
    }
}

/// The tasks called `names` and all that they need, each with an edge to those that have to be done
/// before it. With `is_alone`, no task but `names`.
pub fn graphOf(
    io: std.Io,
    gpa: Allocator,
    config: *const types.Config,
    names: []const []const u8,
    is_alone: bool,
    facts: expr.Facts,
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
        for (try dependencies(io, arena, config, task, facts)) |name| {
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

/// Tasks among `names` and what they need of which each needs the next one, and the last one the
/// first. Null if there are none.
pub fn findCircle(
    arena: Allocator,
    graph: *const DAG,
    names: []const []const u8,
) error{OutOfMemory}!?[]const []const u8 {
    const State = enum { on_path, done };
    const Step = struct { name: []const u8, edge: usize = 0 };
    var states: std.StringHashMap(State) = .init(arena);
    var path: std.ArrayList(Step) = .empty;
    for (names) |name| {
        if (states.contains(name)) continue;
        try states.put(name, .on_path);
        try path.append(arena, .{ .name = name });
        while (path.items.len > 0) {
            const step = &path.items[path.items.len - 1];
            const edges = graph.graph.getNeighbors(step.name) orelse &.{};
            if (step.edge == edges.len) {
                try states.put(step.name, .done);
                _ = path.pop();
                continue;
            }
            const target = edges[step.edge].target;
            step.edge += 1;
            const state = try states.getOrPut(target);
            if (!state.found_existing) {
                state.value_ptr.* = .on_path;
                try path.append(arena, .{ .name = target });
            } else if (state.value_ptr.* == .on_path) {
                var circle: std.ArrayList([]const u8) = .empty;
                for (path.items) |on_path| {
                    const is_first = std.mem.eql(u8, on_path.name, target);
                    if (is_first or circle.items.len > 0) try circle.append(arena, on_path.name);
                }
                return circle.items;
            }
        }
    }
    return null;
}

/// A name that is no task, and the task that needs it. Null if it was asked for.
pub const Missing = struct { name: []const u8, needed_by: ?[]const u8 };

/// The first of `names` and what they need that is no task in `config`.
pub fn findMissing(
    arena: Allocator,
    config: *const types.Config,
    graph: *const DAG,
    names: []const []const u8,
) error{OutOfMemory}!?Missing {
    for (names) |name| {
        if (!config.tasks.contains(name)) return .{ .name = name, .needed_by = null };
        const needed = try reach(arena, graph, name, null);
        var tasks = needed.keyIterator();
        while (tasks.next()) |task| {
            for (graph.graph.getNeighbors(task.*) orelse &.{}) |edge| {
                if (config.tasks.contains(edge.target)) continue;
                return .{ .name = edge.target, .needed_by = task.* };
            }
        }
    }
    return null;
}

const testing = std.testing;

test "findCircle: the tasks in their order, without those that only lead to it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var graph: DAG = .init(testing.allocator);
    defer graph.deinit();
    for ([_][2][]const u8{
        .{ "start", "a" },    .{ "a", "leaf" }, .{ "a", "b" }, .{ "b", "c" }, .{ "c", "a" },
        .{ "other", "leaf" },
    }) |edge| try graph.addEdge(edge[0], edge[1]);
    const circle = try findCircle(arena.allocator(), &graph, &.{ "other", "start" });
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "a", "b", "c" }), circle.?);
    try testing.expectEqual(null, try findCircle(arena.allocator(), &graph, &.{"other"}));
}

test "graphOf: serial dependencies wait for what the ones before them need" {
    const gpa = testing.allocator;
    var config: types.Config = .init(gpa);
    defer config.deinit();
    for ([_]types.Task{
        .{ .name = "clean", .cmd = "true" },
        .{ .name = "gen", .cmd = "true" },
        .{ .name = "build", .cmd = "true", .deps = &.{"gen"} },
        .{ .name = "main", .cmd = "true", .deps_serial = &.{ "clean", "build", "gen" } },
    }) |task| try config.putTask(task);
    var graph = try graphOf(testing.io, gpa, &config, &.{"main"}, false, .{});
    defer graph.deinit();
    try testing.expect(graph.graph.containsEdge("gen", "clean"));
    try testing.expect(graph.graph.containsEdge("build", "gen"));
    // "build" waits for "clean" already, through "gen", and "gen" cannot wait for "build".
    try testing.expect(!graph.graph.containsEdge("build", "clean"));
    try testing.expect(!graph.graph.containsEdge("gen", "build"));

    var alone = try graphOf(testing.io, gpa, &config, &.{ "main", "clean" }, true, .{});
    defer alone.deinit();
    try testing.expectEqual(2, alone.nodeCount());
    try testing.expectError(
        error.TaskNotFound,
        graphOf(testing.io, gpa, &config, &.{"gone"}, false, .{}),
    );
}
