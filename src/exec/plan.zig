//! What a run would do if nothing fails: for `--dry-run`, `zr explain` and `zr list --status`.

const std = @import("std");
const cache = @import("cache.zig");
const expr = @import("../config/expr.zig");
const scheduler = @import("scheduler.zig");
const task_env = @import("../config/task_env.zig");
const task_graph = @import("../graph/task_graph.zig");
const topo_sort = @import("../graph/topo_sort.zig");
const types = @import("../config/types.zig");
const Skipped = @import("worker.zig").Skipped;
const TaskContext = @import("task_context.zig");

const Allocator = std.mem.Allocator;
const Step = scheduler.Step;

const Plan = @This();

/// One after the other. The tasks of one run at the same time.
levels: []const []const Planned,

pub const Planned = struct {
    name: []const u8,
    /// Why it would not run, or null if it would.
    skipped: ?Skipped = null,
};

pub const Options = struct {
    /// The folder of the settings.
    root: []const u8 = ".",
    /// Without what the tasks need.
    only_mode: bool = false,
    /// Also those that are up to date.
    force_run: bool = false,
    left_out: []const []const u8 = &.{},
};

/// What `scheduler.runSteps` would do with `steps`. What is new in it is in `arena`.
pub fn of(
    io: std.Io,
    arena: Allocator,
    config: *const types.Config,
    steps: []const Step,
    options: Options,
) scheduler.SchedulerError!Plan {
    var planner: Planner = .{
        .io = io,
        .arena = arena,
        .config = config,
        .options = &options,
        .news = .init(arena),
        .state = .init(arena),
    };
    var turns: scheduler.Turns = .init(arena, steps);
    var levels: std.ArrayList([]const Planned) = .empty;
    for (steps, 0..) |step, index| {
        const facts: expr.Facts =
            .{ .env = step.env, .values = .{ .params = step.params }, .root = options.root };
        const graph =
            try task_graph.graphOf(io, arena, config, step.names, options.only_mode, facts);
        const found = topo_sort.getExecutionLevels(arena, &graph) catch return error.CycleDetected;
        for (found.levels.items) |names| {
            var level: std.ArrayList(Planned) = .empty;
            for (try scheduler.sortLevel(arena, config, names.items)) |task| {
                if (turns.isOver(task.name, index)) continue;
                try turns.ended.put(task.name, .{ .step = index, .is_ok = true });
                try level.append(arena, try planner.plan(step, task));
            }
            if (level.items.len > 0) try levels.append(arena, level.items);
        }
    }
    return .{ .levels = levels.items };
}

const Planner = struct {
    io: std.Io,
    arena: Allocator,
    config: *const types.Config,
    options: *const Options,
    /// The tasks that would have something to do. What needs one of them has something to do too.
    news: std.StringHashMap(void),
    /// What the conditions of the tasks can ask for.
    state: expr.RuntimeState,

    fn plan(
        self: *Planner,
        step: Step,
        task: *const types.Task,
    ) error{OutOfMemory}!Planned {
        const context = try self.contextOf(step, task);
        const facts = context.facts(step.env);
        const needs =
            try task_graph.dependencies(self.io, self.arena, self.config, task, facts);
        const has_news = for (needs) |name| {
            if (self.news.contains(name)) break true;
        } else false;
        const skipped = try self.whySkipped(&context, has_news);
        // Without a command it only stands for the tasks that it needs.
        const is_news = skipped == null and (has_news or task.cmd.len > 0);
        if (is_news) try self.news.put(task.name, {});
        try self.state.tasks.put(task.name, .{ .success = true, .duration_ms = 0 });
        return .{ .name = task.name, .skipped = skipped };
    }

    fn contextOf(
        self: *const Planner,
        step: Step,
        task: *const types.Task,
    ) error{OutOfMemory}!TaskContext {
        const root = self.options.root;
        var context: TaskContext = try .withDefaults(self.arena, self.config, task, root);
        if (step.params) |params| context.values.params = params;
        context.values.env = step.env;
        context.run_env = step.env;
        return context;
    }

    fn whySkipped(
        self: *const Planner,
        context: *const TaskContext,
        has_news: bool,
    ) error{OutOfMemory}!?Skipped {
        const task = context.task;
        for (self.options.left_out) |name| {
            if (std.mem.eql(u8, name, task.name)) return .left_out;
        }
        if (try context.whyNot(self.io, self.arena, &self.state)) |reason| return reason;
        if (has_news or self.options.force_run) return null;
        if (context.looksIntoCache()) return if (try self.isKept(context)) .cached else null;
        return if (context.isUpToDate(self.io, self.arena)) .up_to_date else null;
    }

    fn isKept(self: *const Planner, context: *const TaskContext) error{OutOfMemory}!bool {
        var problem: task_env.Problem = .{};
        const env = context.variables(self.io, self.arena, &problem) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.CircularReference => return false,
        };
        const request = try context.cacheRequest(self.io, self.arena, &env);
        const slot = cache.Slot.init(self.io, self.arena, request) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            // The run says why.
            else => return false,
        };
        return if (slot) |one| one.isThere() else false;
    }
};

test "of: what a step has done is over for the next one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var config: types.Config = .init(arena);
    for ([_]types.Task{
        .{ .name = "base", .cmd = "true" },
        .{ .name = "mid", .cmd = "true", .deps = &.{"base"} },
        .{ .name = "top", .cmd = "true", .deps = &.{"mid"} },
        .{ .name = "early", .cmd = "true", .deps = &.{"base"}, .priority = 1 },
        .{ .name = "x", .cmd = "true", .deps = &.{"y"} },
        .{ .name = "y", .cmd = "true", .deps = &.{"x"} },
    }) |task| try config.putTask(task);

    const io = std.testing.io;
    const steps = [_]Step{ .{ .names = &.{ "mid", "early" } }, .{ .names = &.{ "top", "base" } } };
    const left_out: Options = .{ .left_out = &.{"mid"} };
    const all: Plan = try .of(io, arena, &config, &steps, left_out);
    try std.testing.expectEqualDeep(Plan{ .levels = &.{
        &.{.{ .name = "base" }},
        &.{ .{ .name = "early" }, .{ .name = "mid", .skipped = .left_out } },
        &.{.{ .name = "top" }},
    } }, all);

    const top = [_]Step{.{ .names = &.{"top"} }};
    const alone: Plan = try .of(io, arena, &config, &top, .{ .only_mode = true });
    try std.testing.expectEqualDeep(Plan{ .levels = &.{&.{.{ .name = "top" }}} }, alone);

    const circle = Plan.of(io, arena, &config, &.{.{ .names = &.{"x"} }}, .{});
    try std.testing.expectError(error.CycleDetected, circle);
}
