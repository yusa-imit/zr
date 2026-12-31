//! `zr explain`: all that runs for some tasks, in this order, with the settings of each.

const std = @import("std");
const color = @import("../output/color.zig");
const columns = @import("../output/columns.zig");
const common = @import("common.zig");
const graph_cmd = @import("graph.zig");
const history = @import("../history/store.zig");
const options = @import("options.zig");
const run_command = @import("run_command.zig");
const run_preview = @import("run_preview.zig");
const scheduler = @import("../exec/scheduler.zig");
const show = @import("show.zig");
const task_graph = @import("../graph/task_graph.zig");
const types = @import("../config/types.zig");
const Plan = @import("../exec/plan.zig");
const RunOptions = @import("run_options.zig").RunOptions;
const Skipped = @import("../exec/worker.zig").Skipped;
const TaskContext = @import("../exec/task_context.zig");
const Times = @import("../history/stats.zig").Times;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Text = []const u8;
const Texts = []const Text;

pub const SYNTAX: options.Syntax = .{
    .command = "explain",
    .help =
    \\Usage: zr explain <task>... [options]
    \\
    \\Shows what would run for these tasks, and in which order.
    \\
    \\Options:
    \\  --tree        Show only the names, each above those that it needs
    \\  --json        Print JSON
    \\  -h, --help    Show this help
    \\
    ,
    .flags = &.{ .{ .name = "tree", .type = .bool }, .{ .name = "json", .type = .bool } },
    .words = &.{"task name"},
    .takes_more = true,
};

pub const Format = enum { text, tree, json };

pub fn run(
    io: Io,
    gpa: Allocator,
    args: Texts,
    settings: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    const use_color = settings.use_color;
    var given: options.Args(SYNTAX) = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var config = try common.loadConfig(io, gpa, settings, ew) orelse return 1;
    defer config.deinit();
    const words = given.parser.positional.items;
    const names = try arena.alloc(Text, words.len);
    for (names, words) |*name, word| {
        name.* = try run_command.findOne(arena, &config, word, "explain", use_color, ew) orelse
            return 1;
    }
    const format: Format = if (settings.as_json or given.has("json"))
        .json
    else if (given.has("tree")) .tree else .text;
    return explain(io, arena, &config, &.{.{ .names = names }}, settings, format, w, ew);
}

/// Explains the tasks of `steps`, which are in `config`.
pub fn explain(
    io: Io,
    arena: Allocator,
    config: *const types.Config,
    steps: []const scheduler.Step,
    settings: *const RunOptions,
    format: Format,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    const root = common.folderOf(settings.config_path);
    const use_color = settings.use_color;
    var wanted: std.ArrayList(Text) = .empty;
    for (steps) |step| try wanted.appendSlice(arena, step.names);
    const names = wanted.items;
    const plan = Plan.of(io, arena, config, steps, .{
        .root = root,
        .only_mode = settings.only,
        .force_run = settings.force,
        .left_out = settings.skip.items,
    }) catch |err| {
        try common.explainFailure(io, arena, config, names, err, "explain", ew, use_color);
        return 1;
    };
    if (format == .tree) {
        const graph = try graph_cmd.ofTasks(io, arena, config, root);
        try graph.writeNeeds(arena, names, w, use_color);
        return 0;
    }
    var planned: std.ArrayList(Plan.Planned) = .empty;
    for (plan.levels) |level| for (level) |task| {
        if (task.skipped != .left_out) try planned.append(arena, task);
    };
    if (format == .json) {
        const rows = try arena.alloc(Row, planned.items.len);
        for (rows, planned.items) |*row, one| {
            const task = config.tasks.getPtr(one.name).?;
            const needs = try task_graph.dependencies(io, arena, config, task, .{ .root = root });
            row.* = try .of(arena, task, needs);
            row.skipped = one.skipped;
        }
        const all = .{ .tasks = rows, .total = rows.len };
        const how: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
        try w.print("{f}\n", .{std.json.fmt(all, how)});
        return 0;
    }

    const list = try std.mem.join(arena, ", ", names);
    try w.print("{f} for {s}:\n", .{ columns.counted(planned.items.len, "task"), list });
    // One can explain a task without a history
    const records = history.readLast(io, arena, 1000) catch &.{};
    for (planned.items, 1..) |one, number| {
        const task = config.tasks.getPtr(one.name).?;
        try w.print("\n{d}. ", .{number});
        try color.printBold(w, use_color, "{s}", .{task.name});
        if (one.skipped) |reason| {
            try color.printDim(w, use_color, "  ({s})", .{reason.text()});
        } else if (try Times.of(arena, records, task.name)) |times| {
            try color.printDim(w, use_color, "  [{f}]", .{times});
        }
        try w.writeByte('\n');
        try show.writeSettings(arena, task, "   ", w);
    }
    try run_preview.writeTotal(arena, plan, records, w, use_color);
    return 0;
}

/// What `--json` prints for a task. A field that is null is left out.
const Row = struct {
    name: Text,
    cmd: Text,
    deps: Texts,
    share_output_env_var: ?Text,
    input_prompts: ?[]const Prompt,
    redact: ?Texts,
    /// `true` or the question.
    confirm: ?std.json.Value,
    confirm_if: ?Text,
    /// Why it would not run.
    skipped: ?Skipped = null,

    const Prompt = struct {
        name: Text,
        prompt: Text,
        default: ?Text,
        type: ?Text,
        choices: ?Texts,
    };

    fn of(arena: Allocator, task: *const types.Task, needs: Texts) error{OutOfMemory}!Row {
        const prompts = try arena.alloc(Prompt, task.input_prompts.len);
        for (prompts, task.input_prompts) |*prompt, given| prompt.* = .{
            .name = given.name,
            .prompt = given.prompt,
            .default = if (given.secret and given.default != null) "[HIDDEN]" else given.default,
            .type = if (given.type == .string) null else @tagName(given.type),
            .choices = if (given.choices.len > 0) given.choices else null,
        };
        const variable = try TaskContext.outputVariable(arena, task.name);
        return .{
            .name = task.name,
            .cmd = task.cmd,
            .deps = needs,
            .share_output_env_var = if (task.share_output) variable else null,
            .input_prompts = if (prompts.len > 0) prompts else null,
            .redact = if (task.redact.len > 0) task.redact else null,
            .confirm = if (task.confirm) |text| switch (text.len) {
                0 => .{ .bool = true },
                else => .{ .string = text },
            } else null,
            .confirm_if = task.confirm_if,
        };
    }
};
