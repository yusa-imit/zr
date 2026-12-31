//! `zr run --dry-run`: what would run, and what it would ask for.

const std = @import("std");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const loader = @import("../config/loader.zig");
const history = @import("../history/store.zig");
const scheduler = @import("../exec/scheduler.zig");
const stdx = @import("../stdx.zig");
const types = @import("../config/types.zig");
const Duration = @import("../history/stats.zig").Duration;
const Times = @import("../history/stats.zig").Times;
const Answers = @import("run_answers.zig").Answers;
const RunOptions = @import("run_options.zig").RunOptions;
const TaskContext = @import("../exec/task_context.zig");

const Io = std.Io;

pub fn print(
    io: Io,
    arena: std.mem.Allocator,
    config: *const loader.Config,
    answers: *const Answers,
    options: *const RunOptions,
    w: *Io.Writer,
) !void {
    const place: Place = .{
        .io = io,
        .arena = arena,
        .config = config,
        .root = common.folderOf(options.config_path),
        .use_color = options.use_color,
        .left_out = try std.mem.concat(
            arena,
            []const u8,
            &.{ options.skip.items, answers.refused },
        ),
    };
    const only = options.only;
    const plan = try scheduler.planDryRun(io, arena, config, answers.steps, only, place.root);
    if (only) {
        const text = "(--only mode: dependencies skipped)\n";
        try color.printDim(w, options.use_color, text, .{});
    }
    try color.printBold(w, options.use_color, "Dry run — execution plan:\n", .{});
    try writePlan(place, plan, w);
    try color.printDim(w, options.use_color, "\nNo tasks were executed.\n", .{});

    var preview: Preview = .{ .w = w, .use_color = options.use_color };
    for (answers.tasks) |task| for (task.input_prompts) |*question| {
        try preview.title("Input prompts:\n");
        try printQuestion(question, answers.given.get(question.name), w);
    };
    preview.start();
    for (answers.tasks) |task| {
        if (task.confirm == null and task.confirm_if == null) continue;
        try preview.title("Confirmations required:\n");
        try printConfirm(task, w);
    }
    preview.start();
    for (answers.tasks) |task| {
        const secrets = task.secrets orelse continue;
        if (secrets.len == 0) continue;
        try preview.title("Secrets required:\n");
        try preview.list(task.name, "", secrets);
    }
    preview.start();
    for (try stdx.sortedKeys(arena, options.env)) |name| {
        try preview.title("CLI env overrides:\n");
        try w.print("  {s}={s}\n", .{ name, options.env.get(name).? });
    }
    preview.start();
    inline for (.{ "before_all", "after_all", "on_success", "on_error" }) |name| {
        const tasks = @field(config.settings, name) orelse &.{};
        if (tasks.len > 0) {
            try preview.title("Run lifecycle hooks:\n");
            try preview.list(name, "", tasks);
        }
    }
    preview.start();
    if (options.tags_added.items.len > 0) {
        try preview.title("Runtime tags:\n");
        try preview.list("each task", "+", options.tags_added.items);
    }
}

pub const Place = struct {
    io: Io,
    arena: std.mem.Allocator,
    config: *const types.Config,
    root: []const u8,
    use_color: bool,
    /// Those of the plan that don't run.
    left_out: []const []const u8 = &.{},

    pub fn isLeftOut(self: *const Place, name: []const u8) bool {
        for (self.left_out) |other| if (std.mem.eql(u8, other, name)) return true;
        return false;
    }
};

/// What runs, level by level, with how long it took before.
pub fn writePlan(place: Place, plan: scheduler.DryRunPlan, w: *Io.Writer) !void {
    const use_color = place.use_color;
    if (plan.levels.len == 0) return color.printDim(w, use_color, "  (no tasks to run)\n", .{});
    // One can plan without a history
    const records = history.readLast(place.io, place.arena, 1000) catch &.{};
    for (plan.levels, 0..) |level, index| {
        try color.printDim(w, use_color, "  Level {d}  ", .{index});
        const is_alone = level.tasks.len == 1;
        if (!is_alone) try color.printDim(w, use_color, "[parallel]\n", .{});
        for (level.tasks) |name| {
            if (!is_alone) try w.writeAll("    ");
            try writeTask(place, name, try Times.of(place.arena, records, name), w);
        }
    }
    try writeTotal(place, plan, records, w);
}

/// How long the plan would take, by how long its tasks have taken. Nothing if nobody knows.
pub fn writeTotal(
    place: Place,
    plan: scheduler.DryRunPlan,
    records: []const history.Record,
    w: *Io.Writer,
) !void {
    const use_color = place.use_color;
    var is_known = false;
    var total_ms: u64 = 0;
    for (plan.levels) |level| {
        // Those of a level run at the same time.
        var longest_ms: u64 = 0;
        for (level.tasks) |name| {
            if (place.isLeftOut(name)) continue;
            const times = try Times.of(place.arena, records, name) orelse continue;
            is_known = true;
            longest_ms = @max(longest_ms, times.avg_ms);
        }
        total_ms += longest_ms;
    }
    if (!is_known) return;
    try color.printDim(w, use_color, "\nEstimated total time: ", .{});
    try color.printInfo(w, use_color, "{f}\n", .{Duration{ .ms = total_ms }});
}

fn writeTask(place: Place, name: []const u8, times: ?Times, w: *Io.Writer) !void {
    if (place.isLeftOut(name)) {
        try w.print("[-] {s}", .{name});
        return color.printDim(w, place.use_color, "  (left out)\n", .{});
    }
    const task = place.config.tasks.getPtr(name).?;
    const context: TaskContext = try .withDefaults(place.arena, place.config, task, place.root);
    if (try context.isUpToDate(place.io, place.arena)) |is_done| {
        try w.writeAll(if (is_done) "[✓] " else "[✗] ");
    } else {
        try w.writeAll("[?] ");
    }
    try color.printInfo(w, place.use_color, "{s}", .{name});
    if (times) |all| try color.printDim(w, place.use_color, "  [{f}]", .{all});
    try w.writeByte('\n');
}

const Preview = struct {
    w: *Io.Writer,
    use_color: bool,
    has_title: bool = false,

    /// Starts a part, which has a title only if there is something in it.
    fn start(preview: *Preview) void {
        preview.has_title = false;
    }

    fn title(preview: *Preview, comptime text: []const u8) !void {
        if (preview.has_title) return;
        preview.has_title = true;
        try preview.w.writeByte('\n');
        try color.printBold(preview.w, preview.use_color, text, .{});
    }

    fn list(
        preview: *Preview,
        name: []const u8,
        sign: []const u8,
        items: []const []const u8,
    ) error{WriteFailed}!void {
        try preview.w.print("  {s}: ", .{name});
        for (items, 0..) |item, index| {
            if (index > 0) try preview.w.writeAll(", ");
            try preview.w.print("{s}{s}", .{ sign, item });
        }
        try preview.w.writeByte('\n');
    }
};

fn printQuestion(
    question: *const types.InputPrompt,
    answer: ?[]const u8,
    w: *Io.Writer,
) error{WriteFailed}!void {
    try w.print("  {s}: {s}", .{ question.name, question.prompt });
    if (answer) |value| {
        try w.print(" (value: {s})\n", .{if (question.secret) "[HIDDEN]" else value});
    } else if (question.default) |value| {
        try w.print(" [default: {s}]\n", .{if (question.secret) "[HIDDEN]" else value});
    } else {
        try w.writeAll(" (required)\n");
    }
}

fn printConfirm(task: *const types.Task, w: *Io.Writer) error{WriteFailed}!void {
    try w.print("  {s}: ", .{task.name});
    const text = task.confirm orelse "";
    if (text.len > 0) try w.writeAll(text) else try w.print("Run task '{s}'?", .{task.name});
    if (task.confirm_if) |condition| try w.print(" (if {s})", .{condition});
    try w.writeByte('\n');
}

test "writeTotal: a task that took no time has a time too" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const plan: scheduler.DryRunPlan = .{ .levels = &.{
        .{ .tasks = &.{ "fast", "new" } },
        .{ .tasks = &.{"slow"} },
    } };
    const fast: history.Record = .{
        .timestamp = 0,
        .task_name = "fast",
        .success = true,
        .duration_ms = 0,
        .task_count = 1,
    };
    var slow = fast;
    slow.task_name = "slow";
    slow.duration_ms = 5;
    var config: types.Config = .init(arena.allocator());
    var place: Place = .{
        .io = std.testing.io,
        .arena = arena.allocator(),
        .config = &config,
        .root = ".",
        .use_color = false,
    };
    const both = [_]history.Record{ slow, fast };
    for ([_]struct { []const []const u8, []const history.Record, []const u8 }{
        .{ &.{}, &.{}, "" },
        .{ &.{}, &.{fast}, "\nEstimated total time: → 0ms\n" },
        .{ &.{}, &both, "\nEstimated total time: → 5ms\n" },
        .{ &.{"slow"}, &both, "\nEstimated total time: → 0ms\n" },
        .{ &.{ "slow", "fast" }, &both, "" },
    }) |case| {
        place.left_out = case[0];
        var w: Io.Writer.Allocating = .init(arena.allocator());
        try writeTotal(place, plan, case[1], &w.writer);
        try std.testing.expectEqualStrings(case[2], w.written());
    }
}
