//! Which tasks have to run for the ones that are asked for, and which of them before which.

const std = @import("std");
const expr = @import("../config/expr.zig");
const stdx = @import("../stdx.zig");
const placeholders = @import("../config/placeholders.zig");
const task_env = @import("../config/task_env.zig");
const types = @import("../config/types.zig");
const Needs = @import("needs.zig");

const Allocator = std.mem.Allocator;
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

/// The tasks called `names` and all that they need, with what has to be done before each of them.
/// With `is_alone`, no task but `names`.
pub fn graphOf(
    io: std.Io,
    arena: Allocator,
    config: *const types.Config,
    names: []const []const u8,
    is_alone: bool,
    facts: expr.Facts,
) error{ OutOfMemory, TaskNotFound }!Needs {
    var graph: Needs = .init(arena);
    for (names) |name| try graph.add(name);
    // It grows while it is walked. Each task is there once, so this ends.
    var index: usize = 0;
    while (index < graph.all.count()) : (index += 1) {
        const name = graph.all.keys()[index];
        const task = config.tasks.getPtr(name) orelse return error.TaskNotFound;
        for (try dependencies(io, arena, config, task, facts)) |needed| {
            if (is_alone and !graph.all.contains(needed)) continue;
            try graph.addNeed(name, needed);
        }
    }

    // All of them are found before the first one is added, because only what a task needs counts.
    var orders: std.ArrayList(Order) = .empty;
    for (graph.all.keys()) |name| {
        try findOrders(arena, &graph, config.tasks.getPtr(name).?.deps_serial, &orders);
    }
    for (orders.items) |order| {
        // An order gives way to what a task needs, and to an order that was found before it.
        const contradicts = try graph.reach(arena, order.before, &.empty);
        if (!contradicts.contains(order.after)) try graph.addNeed(order.after, order.before);
    }
    return graph;
}

/// All tasks, each with what it needs. A dependency that is no task is in it too. Without `facts`,
/// all conditions count as true.
pub fn ofAll(
    io: std.Io,
    arena: Allocator,
    config: *const types.Config,
    facts: ?expr.Facts,
) error{OutOfMemory}!Needs {
    var graph: Needs = .init(arena);
    for (try stdx.sortedKeys(arena, &config.tasks)) |name| {
        try graph.add(name);
        const task = config.tasks.getPtr(name).?;
        for (try dependencies(io, arena, config, task, facts)) |needed| {
            try graph.addNeed(name, needed);
        }
    }
    return graph;
}

/// Of two tasks, neither of which needs the other, the one that has to be done `before` the other.
const Order = struct { before: []const u8, after: []const u8 };

/// The orders that make `serial` run one after the other, each with all that it needs.
fn findOrders(
    arena: Allocator,
    graph: *const Needs,
    serial: []const []const u8,
    orders: *std.ArrayList(Order),
) error{OutOfMemory}!void {
    var done: Needs.Set = .empty;
    var last: ?[]const u8 = null;
    for (serial) |name| {
        // Something before it may need it already.
        if (!graph.all.contains(name) or done.contains(name)) continue;
        const own = try graph.reach(arena, name, &done);
        for (own.keys()) |member| {
            const before = last orelse break;
            // The others wait for the ones that need nothing else of `own`.
            const waits = for (graph.of(member)) |needed| {
                if (own.contains(needed)) break true;
            } else false;
            if (!waits) try orders.append(arena, .{ .before = before, .after = member });
        }
        for (own.keys()) |member| try done.put(arena, member, {});
        last = name;
    }
}

/// A name that is no task, and the task that needs it. Null if it was asked for.
pub const Missing = struct { name: []const u8, needed_by: ?[]const u8 };

/// The first of `names` and what they need that is no task in `config`.
pub fn findMissing(
    arena: Allocator,
    config: *const types.Config,
    graph: *const Needs,
    names: []const []const u8,
) error{OutOfMemory}!?Missing {
    for (names) |name| {
        if (!config.tasks.contains(name)) return .{ .name = name, .needed_by = null };
        for ((try graph.reach(arena, name, &.empty)).keys()) |task| {
            for (graph.of(task)) |needed| {
                if (!config.tasks.contains(needed)) return .{ .name = needed, .needed_by = task };
            }
        }
    }
    return null;
}

const testing = std.testing;

test "ofAll: what counts as a need" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var config: types.Config = .init(arena);
    for ([_]types.Task{
        .{ .name = "a", .cmd = "true" },
        .{ .name = "b", .cmd = "true" },
        .{
            .name = "all",
            .cmd = "true",
            .deps = &.{ "a", "gone" },
            .deps_serial = &.{"a"},
            .deps_if = &.{
                .{ .task = "b", .condition = "false" },
                .{ .task = "c", .condition = "true" },
            },
            .deps_optional = &.{ "gone too", "d" },
        },
        .{ .name = "c", .cmd = "true" },
        .{ .name = "d", .cmd = "true" },
    }) |task| try config.putTask(task);
    const now = try ofAll(testing.io, arena, &config, .{});
    const expected: []const []const u8 = &.{ "a", "gone", "c", "d" };
    try testing.expectEqualDeep(expected, now.of("all"));
    const maybe = try ofAll(testing.io, arena, &config, null);
    try testing.expect(maybe.has("all", "b"));
    try testing.expectEqualDeep(
        Missing{ .name = "gone", .needed_by = "all" },
        (try findMissing(arena, &config, &now, &.{ "a", "all" })).?,
    );
}

test "graphOf: serial dependencies wait for what the ones before them need" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var config: types.Config = .init(arena);
    for ([_]types.Task{
        .{ .name = "clean", .cmd = "true" },
        .{ .name = "gen", .cmd = "true" },
        .{ .name = "build", .cmd = "true", .deps = &.{"gen"} },
        .{ .name = "main", .cmd = "true", .deps_serial = &.{ "clean", "build", "gen" } },
    }) |task| try config.putTask(task);
    const graph = try graphOf(testing.io, arena, &config, &.{"main"}, false, .{});
    try testing.expect(graph.has("gen", "clean"));
    try testing.expect(graph.has("build", "gen"));
    // "build" waits for "clean" already, through "gen", and "gen" cannot wait for "build".
    try testing.expect(!graph.has("build", "clean"));
    try testing.expect(!graph.has("gen", "build"));

    const alone = try graphOf(testing.io, arena, &config, &.{ "main", "clean" }, true, .{});
    try testing.expectEqual(2, alone.all.count());
    const gone = graphOf(testing.io, arena, &config, &.{"gone"}, false, .{});
    try testing.expectError(error.TaskNotFound, gone);
}
