//! `zr run --dry-run`: what would run, and what it would ask for.

const std = @import("std");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const loader = @import("../config/loader.zig");
const history = @import("../history/store.zig");
const stdx = @import("../stdx.zig");
const types = @import("../config/types.zig");
const Duration = @import("../history/stats.zig").Duration;
const Times = @import("../history/stats.zig").Times;
const Answers = @import("run_answers.zig").Answers;
const RunOptions = @import("run_options.zig").RunOptions;
const Plan = @import("../exec/plan.zig");
const Skipped = @import("../exec/worker.zig").Skipped;

const Io = std.Io;

pub fn print(
    io: Io,
    arena: std.mem.Allocator,
    config: *const loader.Config,
    answers: *const Answers,
    options: *const RunOptions,
    w: *Io.Writer,
) !void {
    const left_out = [_][]const []const u8{ options.skip.items, answers.refused };
    const plan: Plan = try .of(io, arena, config, answers.steps, .{
        .root = common.folderOf(options.config_path),
        .only_mode = options.only,
        .force_run = options.force,
        .left_out = try std.mem.concat(arena, []const u8, &left_out),
    });
    if (options.only) {
        const text = "(--only mode: dependencies skipped)\n";
        try color.printDim(w, options.use_color, text, .{});
    }
    try color.printBold(w, options.use_color, "Dry run — execution plan:\n", .{});
    try writePlan(io, arena, plan, w, options.use_color);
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

/// What runs, level by level, with how long it took before.
pub fn writePlan(
    io: Io,
    arena: std.mem.Allocator,
    plan: Plan,
    w: *Io.Writer,
    use_color: bool,
) !void {
    if (plan.levels.len == 0) return color.printDim(w, use_color, "  (no tasks to run)\n", .{});
    // One can plan without a history
    const records = history.readLast(io, arena, 1000) catch &.{};
    for (plan.levels, 0..) |level, index| {
        try color.printDim(w, use_color, "  Level {d}  ", .{index});
        const is_alone = level.len == 1;
        if (!is_alone) try color.printDim(w, use_color, "[parallel]\n", .{});
        for (level) |task| {
            if (!is_alone) try w.writeAll("    ");
            if (task.skipped) |reason| {
                try color.printDim(w, use_color, "- {s} ({s})\n", .{ task.name, reason.text() });
                continue;
            }
            try color.printInfo(w, use_color, "{s}", .{task.name});
            if (try Times.of(arena, records, task.name)) |times| {
                try color.printDim(w, use_color, "  [{f}]", .{times});
            }
            try w.writeByte('\n');
        }
    }
    try writeTotal(arena, plan, records, w, use_color);
}

/// How long the plan would take, by how long its tasks have taken. Nothing if nobody knows.
pub fn writeTotal(
    arena: std.mem.Allocator,
    plan: Plan,
    records: []const history.Record,
    w: *Io.Writer,
    use_color: bool,
) !void {
    var is_known = false;
    var total_ms: u64 = 0;
    for (plan.levels) |level| {
        // Those of a level run at the same time.
        var longest_ms: u64 = 0;
        for (level) |task| {
            if (task.skipped != null) continue;
            const times = try Times.of(arena, records, task.name) orelse continue;
            is_known = true;
            longest_ms = @max(longest_ms, times.avg_ms);
        }
        total_ms += longest_ms;
    }
    if (!is_known) return;
    try color.printDim(w, use_color, "\nEstimated total time: ", .{});
    try color.printInfo(w, use_color, "{f}\n", .{Duration{ .ms = total_ms }});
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
    const both = [_]history.Record{ slow, fast };
    const Case = struct { ?Skipped, []const history.Record, []const u8 };
    for ([_]Case{
        .{ null, &.{}, "" },
        .{ null, &.{fast}, "\nEstimated total time: → 0ms\n" },
        .{ null, &both, "\nEstimated total time: → 5ms\n" },
        .{ .up_to_date, &both, "\nEstimated total time: → 0ms\n" },
        .{ .up_to_date, &.{slow}, "" },
    }) |case| {
        const skipped, const records, const expected = case;
        const plan: Plan = .{ .levels = &.{
            &.{ .{ .name = "fast" }, .{ .name = "new" } },
            &.{.{ .name = "slow", .skipped = skipped }},
        } };
        var w: Io.Writer.Allocating = .init(arena.allocator());
        try writeTotal(arena.allocator(), plan, records, &w.writer, false);
        try std.testing.expectEqualStrings(expected, w.written());
    }
}
