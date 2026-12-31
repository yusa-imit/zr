//! `zr workflow`: runs the stages of a workflow, one after another, once for each combination of
//! its matrix.

const std = @import("std");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const expr = @import("../config/expr.zig");
const levenshtein = @import("../util/levenshtein.zig");
const options = @import("options.zig");
const placeholders = @import("../config/placeholders.zig");
const run_answers = @import("run_answers.zig");
const run_preview = @import("run_preview.zig");
const scheduler = @import("../exec/scheduler.zig");
const types = @import("../config/types.zig");
const Report = @import("run_report.zig");
const RunOptions = @import("run_options.zig").RunOptions;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Text = []const u8;

pub const SYNTAX: options.Syntax = .{
    .command = "workflow",
    .help =
    \\Usage: zr workflow <name> [options]
    \\       zr w/<name>
    \\
    \\Runs a workflow of the settings.
    \\
    \\Options:
    \\  --matrix-show          Show the combinations of the matrix, and run nothing
    \\  -n, --dry-run          Show what would run, and run nothing
    \\  --yes                  Say yes to all that ask first: tasks and stages
    \\  --non-interactive      Ask nothing. What needs a yes is left out
    \\  --input <name=value>   Answer a question of a task beforehand
    \\  -j, --jobs <n>         Run at most n tasks at once
    \\  -p, --profile <name>   Use a profile
    \\  -h, --help             Show this help
    \\
    ,
    .flags = &.{
        .{ .name = "matrix-show", .type = .bool },
        .{ .name = "yes", .type = .bool },
        .{ .name = "non-interactive", .type = .bool },
        .{ .name = "input", .type = .string },
    },
    .words = &.{"workflow name"},
};

/// `zr workflow`.
pub fn run(
    io: Io,
    gpa: Allocator,
    args: []const Text,
    settings: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    const use_color = settings.use_color;
    var given: options.Args(SYNTAX) = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    const path = settings.config_path;
    const loaded = try common.loadConfig(io, gpa, path, settings.profile, ew, use_color);
    var config = loaded orelse return 1;
    defer config.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const name = given.word(0).?;
    const workflow = config.workflows.getPtr(name) orelse {
        try explainMissing(arena, &config, name, use_color, ew);
        return 1;
    };
    var own_settings = settings.*;
    own_settings.yes = given.has("yes");
    own_settings.non_interactive = given.has("non-interactive");
    if (!try takeInputs(arena, args, &own_settings.inputs, use_color, ew)) return 1;
    var flow: Flow = .{
        .io = io,
        .gpa = gpa,
        .arena = arena,
        .config = &config,
        .settings = own_settings,
        .root = common.folderOf(path),
        .workflow = workflow,
        .retries_left = workflow.retry_budget,
        .w = w,
        .ew = ew,
        .use_color = use_color,
    };
    if (given.has("matrix-show")) return flow.showCombinations();
    if (workflow.combinations.len == 0) {
        const text = "workflow: the matrix of '{s}' leaves out every combination\n";
        try color.printError(ew, use_color, text, .{name});
        return 1;
    }
    return if (settings.is_dry) flow.preview() else flow.runAll();
}

/// Adds the answers in `args`, where `--input` can stand more than once.
fn takeInputs(
    arena: Allocator,
    args: []const Text,
    inputs: *@FieldType(RunOptions, "inputs"),
    use_color: bool,
    ew: *Io.Writer,
) !bool {
    for (args, 0..) |arg, index| {
        const pair = std.mem.cutPrefix(u8, arg, "--input=") orelse pair: {
            if (!std.mem.eql(u8, arg, "--input")) continue;
            break :pair args[index + 1];
        };
        const name, const value = std.mem.cutScalar(u8, pair, '=') orelse {
            const text = "workflow: --input needs name=value, not '{s}'\n";
            try color.printError(ew, use_color, text, .{pair});
            return false;
        };
        try inputs.put(arena, name, value);
    }
    return true;
}

fn explainMissing(
    arena: Allocator,
    config: *const types.Config,
    name: Text,
    use_color: bool,
    ew: *Io.Writer,
) !void {
    try color.printError(ew, use_color, "workflow: '{s}' not found\n", .{name});
    const names = try arena.alloc(Text, config.workflows.count());
    var keys = config.workflows.keyIterator();
    for (names) |*one| one.* = keys.next().?.*;
    const like = try levenshtein.findClosestMatches(arena, name, names, 3, 3);
    if (like.len == 0) return ew.writeAll("\n  Hint: Run 'zr list' to see available workflows\n");
    try ew.writeAll("\n  Did you mean?\n");
    for (like) |one| try ew.print("    {s}\n", .{one.name});
    try ew.writeByte('\n');
}

/// A run of all stages with the variables of one combination.
const Turn = struct {
    env: [][2]Text,
    /// The stages and tasks that have run, for conditions.
    before: expr.RuntimeState,
    outputs: scheduler.Outputs,
};

const Flow = struct {
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    config: *const types.Config,
    /// With the answers to all questions so far.
    settings: RunOptions,
    root: Text,
    workflow: *const types.Workflow,
    /// Null if there is no limit.
    retries_left: ?u32,
    w: *Io.Writer,
    ew: *Io.Writer,
    use_color: bool,

    fn runAll(self: *Flow) !u8 {
        const w = self.w;
        const name = self.workflow.name;
        try color.printBold(w, self.use_color, "Workflow: {s}", .{name});
        if (self.workflow.description) |text| try self.dim(" — {s}", .{text});
        try w.writeByte('\n');
        const count = self.workflow.combinations.len;
        if (self.hasMatrix()) {
            try self.dim("  Running {d} matrix combinations sequentially\n", .{count});
        }

        const start = Io.Timestamp.now(self.io, .awake);
        var is_success = true;
        for (0..count) |index| {
            var turn: Turn = .{
                .env = try self.startCombination(index),
                .before = .init(self.arena),
                .outputs = .init(self.gpa),
            };
            defer scheduler.freeOutputs(&turn.outputs);
            for (self.workflow.stages) |*stage| {
                if (try self.runStage(stage, &turn)) continue;
                is_success = false;
                if (!stage.fail_fast) continue;
                const text = "workflow: stage '{s}' failed, so the workflow ends (fail_fast)\n";
                try color.printError(self.ew, self.use_color, text, .{stage.name});
                return 1;
            }
        }
        const elapsed = self.msSince(start);
        try w.writeByte('\n');
        if (!is_success) {
            const text = "Workflow '{s}' finished with failures ({d}ms)\n";
            try color.printError(w, self.use_color, text, .{ name, elapsed });
            return 1;
        }
        try color.printSuccess(w, self.use_color, "Workflow '{s}' completed ({d}ms)\n", .{
            name,
            elapsed,
        });
        if (self.hasMatrix()) {
            try self.dim("  All {d} matrix combinations succeeded\n", .{count});
        }
        return 0;
    }

    /// Without a matrix there is one combination, with nothing in it.
    fn hasMatrix(self: *const Flow) bool {
        const combinations = self.workflow.combinations;
        return combinations.len != 1 or combinations[0].len > 0;
    }

    fn msSince(self: *const Flow, start: Io.Timestamp) u64 {
        const elapsed = start.durationTo(.now(self.io, .awake));
        return @intCast(@max(0, elapsed.toMilliseconds()));
    }

    /// Says which combination comes now. Returns its variables.
    fn startCombination(self: *const Flow, index: usize) ![][2]Text {
        const combinations = self.workflow.combinations;
        const env = try self.arena.alloc([2]Text, combinations[index].len);
        if (!self.hasMatrix()) return env;
        const text = "=== Matrix combination {d}/{d} ===\n";
        try self.w.writeByte('\n');
        try color.printInfo(self.w, self.use_color, text, .{ index + 1, combinations.len });
        for (env, combinations[index]) |*variable, pair| {
            try self.dim("  {s}: {s}\n", .{ pair[0], pair[1] });
            const name = try std.mem.concat(self.arena, u8, &.{ "MATRIX_", pair[0] });
            variable.* = .{ name, pair[1] };
        }
        return env;
    }

    /// Whether the stage has not failed.
    fn runStage(self: *Flow, stage: *const types.Stage, turn: *Turn) !bool {
        try self.w.writeByte('\n');
        try color.printInfo(self.w, self.use_color, "Stage: {s}\n", .{stage.name});
        if (stage.tasks.len == 0) return true;
        // One that is skipped has not succeeded.
        try turn.before.stages.put(stage.name, .{ .success = false });
        const facts: expr.Facts = .{
            .env = turn.env,
            .values = .{ .vars = &self.config.vars },
            .state = &turn.before,
            .root = self.root,
        };
        const condition = stage.condition orelse "true";
        if (!try expr.holds(self.io, self.gpa, condition, &facts)) {
            try self.dim("  Stage '{s}' skipped (condition)\n", .{stage.name});
            return true;
        }
        if (stage.approval and !try self.isApproved(stage.name)) return true;

        const start = Io.Timestamp.now(self.io, .awake);
        if (try self.runTasks(tasksOf(stage), try self.placeOf(stage), turn)) {
            try turn.before.stages.put(stage.name, .{ .success = true });
            if (stage.tasks.len == 1) {
                const text = "  Stage '{s}' done ({d}ms)\n";
                try self.dim(text, .{ stage.name, self.msSince(start) });
            }
            return true;
        }
        const task = stage.on_failure orelse return false;
        const text = "  Running on_failure task: {s}\n";
        try color.printWarning(self.w, self.use_color, text, .{task});
        const failure: run_answers.Group = .{ .names = &.{task} };
        _ = try self.runTasks(failure, "workflow: on_failure", turn);
        return false;
    }

    fn tasksOf(stage: *const types.Stage) run_answers.Group {
        const params = stage.params;
        return .{ .names = stage.tasks, .params = params, .is_serial = !stage.parallel };
    }

    /// For what goes wrong before a task runs.
    fn placeOf(self: *const Flow, stage: *const types.Stage) error{OutOfMemory}!Text {
        return std.fmt.allocPrint(self.arena, "workflow: stage '{s}'", .{stage.name});
    }

    /// Asks whether a stage may run. Only `y` says yes; without an answer the stage is skipped.
    fn isApproved(self: *const Flow, stage: Text) !bool {
        if (self.settings.yes) return true;
        if (self.settings.non_interactive) {
            try self.dim("  Stage '{s}' skipped (it needs a yes)\n", .{stage});
            return false;
        }
        const question = "  Manual approval required. Continue? (y/N): ";
        try color.printWarning(self.w, self.use_color, question, .{});
        var buffer: [common.ANSWER_BYTES_MAX]u8 = undefined;
        const answer = try common.readAnswer(self.io, self.w, &buffer);
        if (std.ascii.eqlIgnoreCase(answer, "y")) return true;
        const reason = if (answer.len > 0) "by user" else "(no input)";
        try self.dim("  Stage '{s}' skipped {s}\n", .{ stage, reason });
        return false;
    }

    /// Runs `tasks` and notes them in `turn`. Returns whether all went well.
    fn runTasks(self: *Flow, tasks: run_answers.Group, where: Text, turn: *Turn) !bool {
        const answers = try self.ask(tasks, where) orelse return false;
        try common.showSoFar(self.w, self.ew);
        const start = Io.Timestamp.now(self.io, .awake);
        const jobs = self.settings.max_jobs;
        const default_timeout = self.config.settings.default_timeout;
        const run_options: scheduler.SchedulerConfig = .{
            .max_jobs = if (jobs != 0) jobs else self.config.settings.jobs orelse 0,
            .use_color = self.use_color,
            .retry_budget = self.retries_left,
            .extra_env = turn.env,
            .filter_options = self.settings.filter,
            .silent_override = self.settings.silent,
            .force_run = self.settings.force,
            .skip_tasks = answers.refused,
            .default_timeout_ms = if (default_timeout) |seconds| seconds * 1000 else null,
            .project_root = self.root,
            .ran_before = &turn.before,
            .task_outputs = &turn.outputs,
        };
        const started =
            scheduler.runSteps(self.io, self.gpa, self.config, answers.steps, run_options);
        var result = started catch |err| {
            try self.explain(tasks.names, err, where);
            return false;
        };
        defer result.deinit(self.gpa);
        const report: Report = .{
            .results = result.results.items,
            .is_success = result.total_success,
            .elapsed_ms = self.msSince(start),
        };
        try report.printLines("  ", self.w, self.ew, self.use_color);
        for (report.results) |*one| {
            if (self.retries_left) |*left| left.* -|= one.retry_count;
            // The name in `one` is freed with the result.
            const name = self.config.tasks.getKey(one.task_name) orelse continue;
            const state: expr.RuntimeState.TaskState =
                .{ .success = one.success, .duration_ms = one.duration_ms };
            try turn.before.tasks.put(name, state);
        }
        return result.total_success;
    }

    /// What `tasks` need to know, or null if something is wrong with them. An answer counts for all
    /// stages.
    fn ask(self: *Flow, tasks: run_answers.Group, where: Text) !?run_answers.Answers {
        const groups = [_]run_answers.Group{tasks};
        const answers = try run_answers.collect(
            self.io,
            self.arena,
            self.config,
            &groups,
            &self.settings,
            where,
            self.w,
            self.ew,
        ) orelse return null;
        var given = answers.given.iterator();
        while (given.next()) |one| {
            try self.settings.inputs.put(self.arena, one.key_ptr.*, one.value_ptr.*);
        }
        return answers;
    }

    /// Says why `names` could not start.
    fn explain(self: *const Flow, names: []const Text, err: anyerror, where: Text) !void {
        const io = self.io;
        const use_color = self.use_color;
        const config = self.config;
        try common.explainFailure(io, self.gpa, config, names, err, where, self.ew, use_color);
    }

    // ---- without running -----------------------------------------------------------------------

    fn preview(self: *Flow) !u8 {
        const w = self.w;
        try color.printBold(w, self.use_color, "Dry run — workflow: {s}\n", .{self.workflow.name});
        if (self.workflow.description) |text| try self.dim("  {s}\n", .{text});
        const place: run_preview.Place = .{
            .io = self.io,
            .arena = self.arena,
            .config = self.config,
            .root = self.root,
            .use_color = self.use_color,
        };
        for (0..self.workflow.combinations.len) |index| {
            const env = try self.startCombination(index);
            for (self.workflow.stages) |*stage| {
                try w.writeByte('\n');
                try color.printInfo(w, self.use_color, "Stage: {s}\n", .{stage.name});
                if (stage.condition) |text| try self.dim("  only if: {s}\n", .{text});
                const where = try self.placeOf(stage);
                const answers = try self.ask(tasksOf(stage), where) orelse return 1;
                const all = scheduler.planDryRun(
                    self.io,
                    self.arena,
                    self.config,
                    answers.steps,
                    false,
                    self.root,
                ) catch |err| {
                    try self.explain(stage.tasks, err, where);
                    return 1;
                };
                try run_preview.writePlan(place, all, w);
                if (!self.hasMatrix()) continue;
                for (stage.tasks) |name| {
                    const text = self.config.tasks.getPtr(name).?.cmd;
                    const command = try placeholders.fill(self.arena, text, .{ .env = env });
                    try self.dim("    $ {s}\n", .{command});
                }
            }
        }
        try self.dim("\nNo tasks were executed.\n", .{});
        return 0;
    }

    /// Prints each combination of the matrix.
    fn showCombinations(self: *const Flow) !u8 {
        const w = self.w;
        const workflow = self.workflow;
        if (!self.hasMatrix()) {
            const text = "workflow '{s}' has no matrix configuration\n";
            try color.printWarning(self.ew, self.use_color, text, .{workflow.name});
            return 0;
        }
        const title = "Matrix combinations for workflow: {s}\n";
        try color.printBold(w, self.use_color, title, .{workflow.name});
        if (workflow.description) |text| try self.dim("  {s}\n", .{text});
        for (workflow.combinations, 1..) |pairs, number| {
            try w.writeByte('\n');
            try color.printInfo(w, self.use_color, "Combination {d}:\n", .{number});
            for (pairs) |pair| try w.print("  {s}: {s}\n", .{ pair[0], pair[1] });
        }
        try self.dim("\n{d} combinations total\n", .{workflow.combinations.len});
        const hint = "\nNo tasks were executed. Use 'zr workflow {s}' to run.\n";
        try self.dim(hint, .{workflow.name});
        return 0;
    }

    fn dim(self: *const Flow, comptime format: Text, args: anytype) !void {
        try color.printDim(self.w, self.use_color, format, args);
    }
};
