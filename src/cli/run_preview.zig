//! `zr run --dry-run`: what would run, and what it would ask for.

const std = @import("std");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const loader = @import("../config/loader.zig");
const scheduler = @import("../exec/scheduler.zig");
const types = @import("../config/types.zig");
const printDryRunPlan = @import("run.zig").printDryRunPlan;
const Answers = @import("run_answers.zig").Answers;
const RunOptions = @import("run_options.zig").RunOptions;

const Io = std.Io;

pub fn print(
    io: Io,
    arena: std.mem.Allocator,
    config: *const loader.Config,
    answers: *const Answers,
    options: *const RunOptions,
    w: *Io.Writer,
) !void {
    const root = common.folderOf(options.config_path);
    const plan = try scheduler.planDryRun(io, arena, config, answers.steps, options.only, root);
    if (options.only) {
        const text = "(--only mode: dependencies skipped)\n";
        try color.printDim(w, options.use_color, text, .{});
    }
    try printDryRunPlan(io, arena, w, options.use_color, plan, config);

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
    var env = options.env.iterator();
    while (env.next()) |variable| {
        try preview.title("CLI env overrides:\n");
        try w.print("  {s}={s}\n", .{ variable.key_ptr.*, variable.value_ptr.* });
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
