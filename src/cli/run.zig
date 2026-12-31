const std = @import("std");
const environ = @import("../util/environ.zig");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const loader = @import("../config/loader.zig");
const scheduler = @import("../exec/scheduler.zig");
const history = @import("../history/store.zig");
const Duration = @import("../history/stats.zig").Duration;
const Times = @import("../history/stats.zig").Times;
const Report = @import("run_report.zig");
const levenshtein = @import("../util/levenshtein.zig");
const matrix = @import("../exec/matrix.zig");
const uptodate = @import("../exec/uptodate.zig");
const placeholders = @import("../config/placeholders.zig");
const types = @import("../config/types.zig");
const expr = @import("../config/expr.zig");
const project = @import("project.zig");
const RunOptions = @import("run_options.zig").RunOptions;
const Args = @import("options.zig").Args;
const Syntax = @import("options.zig").Syntax;

/// Prints each combination of the matrix of `workflow`.
fn printCombinations(
    workflow: *const types.Workflow,
    combinations: []const matrix.MatrixCombination,
    w: *std.Io.Writer,
    use_color: bool,
) !void {
    const format = "Matrix combinations for workflow: {s}\n";
    try color.printBold(w, use_color, format, .{workflow.name});
    if (workflow.description) |text| try color.printDim(w, use_color, "  {s}\n", .{text});
    try w.writeAll("\n");

    var buffer: [32][]const u8 = undefined;
    for (combinations, 1..) |*combination, number| {
        var names: std.ArrayList([]const u8) = .initBuffer(&buffer);
        var each = combination.variables.keyIterator();
        while (each.next()) |name| names.appendBounded(name.*) catch break;
        std.mem.sort([]const u8, names.items, {}, isBefore);

        try color.printInfo(w, use_color, "Combination {d}:\n", .{number});
        for (names.items, 0..) |name, index| {
            if (index > 0) try w.writeAll(":");
            try w.print("{s}={s}", .{ name, combination.variables.get(name).? });
        }
        try w.writeAll("\n");
        for (names.items) |name| {
            try w.print("  {s}: {s}\n", .{ name, combination.variables.get(name).? });
        }
        try w.writeAll("\n");
    }

    try color.printDim(w, use_color, "{d} combinations total\n", .{combinations.len});
    const hint = "\nNo tasks were executed. Use 'zr workflow {s}' to run.\n";
    try color.printDim(w, use_color, hint, .{workflow.name});
}

fn isBefore(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Asks whether a stage may run. Only `y` says yes; without an answer the stage is skipped.
fn askApproval(io: std.Io, stage_name: []const u8, w: *std.Io.Writer, use_color: bool) !bool {
    try color.printWarning(w, use_color, "  Manual approval required. Continue? (y/N): ", .{});
    var buf: [common.ANSWER_BYTES_MAX]u8 = undefined;
    const answer = try common.readAnswer(io, w, &buf);
    if (std.ascii.eqlIgnoreCase(answer, "y")) return true;
    const reason = if (answer.len > 0) "by user" else "(no input)";
    try color.printDim(w, use_color, "  Stage '{s}' skipped {s}\n", .{ stage_name, reason });
    return false;
}

/// Notes the tasks of a stage for the conditions after it. The names are those of the settings,
/// because the results are freed with their stage.
fn noteTasks(
    ran_before: *expr.RuntimeState,
    config: *const loader.Config,
    results: []const scheduler.TaskResult,
) error{OutOfMemory}!void {
    for (results) |result| {
        const name = config.tasks.getKey(result.task_name) orelse continue;
        try ran_before.tasks.put(name, .{
            .success = result.success,
            .duration_ms = result.duration_ms,
        });
    }
}

pub const WORKFLOW: Syntax = .{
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
    \\  -j, --jobs <n>         Run at most n tasks at once
    \\  -p, --profile <name>   Use a profile
    \\  -h, --help             Show this help
    \\
    ,
    .flags = &.{.{ .name = "matrix-show", .type = .bool }},
    .words = &.{"workflow name"},
};

pub fn cmdWorkflow(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    settings: *const RunOptions,
    w: *std.Io.Writer,
    err_writer: *std.Io.Writer,
) !u8 {
    const use_color = settings.use_color;
    var given: Args(WORKFLOW) = .init(allocator);
    defer given.deinit();
    if (try given.read(args, w, err_writer, use_color)) |code| return code;
    const wf_name = given.word(0).?;
    var config = (try common.loadConfig(io, allocator, settings.config_path, settings.profile, err_writer, use_color)) orelse return 1;
    defer config.deinit();

    // [settings] overrides apply to workflow execution
    const wf_max_jobs: u32 =
        if (settings.max_jobs != 0) settings.max_jobs else config.settings.jobs orelse 0;
    const wf_default_timeout_ms: ?u64 = if (config.settings.default_timeout) |s| s * 1000 else null;

    const wf = config.workflows.get(wf_name) orelse {
        // Build list of available workflow names for suggestions
        var workflow_names_list = std.ArrayList([]const u8).empty;
        defer workflow_names_list.deinit(allocator);
        var wf_iter = config.workflows.iterator();
        while (wf_iter.next()) |entry| {
            try workflow_names_list.append(allocator, entry.key_ptr.*);
        }

        // Find similar workflow names using Levenshtein distance
        const suggestions = try levenshtein.findClosestMatches(
            allocator,
            wf_name,
            workflow_names_list.items,
            3, // max distance
            3, // max suggestions
        );
        defer allocator.free(suggestions);

        try color.printError(err_writer, use_color,
            "workflow: '{s}' not found\n",
            .{wf_name},
        );

        // If wf_name looks like a flag, provide a different hint
        if (std.mem.startsWith(u8, wf_name, "-")) {
            try err_writer.print("\n  Hint: Unknown flag '{s}'. Run 'zr --help' to see available options\n", .{wf_name});
        } else if (suggestions.len > 0) {
            try err_writer.print("\n  Did you mean?\n", .{});
            for (suggestions) |suggestion| {
                try err_writer.print("    {s}\n", .{suggestion.name});
            }
            try err_writer.print("\n", .{});
        } else {
            try err_writer.print("\n  Hint: Run 'zr list' to see available workflows\n", .{});
        }
        return 1;
    };

    const root = common.folderOf(settings.config_path);

    // Expand matrix combinations if workflow has matrix config
    var combinations: []matrix.MatrixCombination = &[_]matrix.MatrixCombination{};
    defer {
        for (combinations) |*combo| combo.deinit();
        allocator.free(combinations);
    }

    if (wf.matrix) |*matrix_cfg| {
        combinations = try matrix.expandMatrix(allocator, matrix_cfg);
    }

    // If --matrix-show, display all combinations and exit
    if (given.has("matrix-show")) {
        if (wf.matrix == null) {
            try color.printWarning(err_writer, use_color, "workflow '{s}' has no matrix configuration\n", .{wf_name});
            return 0;
        }

        try printCombinations(&wf, combinations, err_writer, use_color);
        return 0;
    }

    // Dry-run: show per-stage execution plans without running.
    if (settings.is_dry) {
        try color.printBold(w, use_color, "Dry run — workflow: {s}\n", .{wf_name});
        if (wf.description) |desc| {
            try color.printDim(w, use_color, "  {s}\n", .{desc});
        }

        const dry_has_matrix = wf.matrix != null and combinations.len > 0;
        const dry_num_combinations = if (dry_has_matrix) combinations.len else 1;

        for (0..dry_num_combinations) |combo_idx| {
            var extra_env_list: std.ArrayList([2][]const u8) = .empty;
            defer {
                for (extra_env_list.items) |pair| {
                    allocator.free(pair[0]);
                    allocator.free(pair[1]);
                }
                extra_env_list.deinit(allocator);
            }

            if (dry_has_matrix) {
                const combo = &combinations[combo_idx];
                try color.printInfo(w, use_color, "\n=== Matrix combination {d}/{d} ===\n", .{ combo_idx + 1, dry_num_combinations });
                var iter = combo.variables.iterator();
                while (iter.next()) |entry| {
                    try color.printDim(w, use_color, "  {s}: {s}\n", .{ entry.key_ptr.*, entry.value_ptr.* });
                    const env_key = try std.fmt.allocPrint(allocator, "MATRIX_{s}", .{entry.key_ptr.*});
                    const env_value = try allocator.dupe(u8, entry.value_ptr.*);
                    try extra_env_list.append(allocator, .{ env_key, env_value });
                }
            }
            const extra_env_slice: ?[][2][]const u8 = if (extra_env_list.items.len > 0) extra_env_list.items else null;

            for (wf.stages) |stage| {
                try color.printInfo(w, use_color, "\nStage: {s}\n", .{stage.name});
                if (stage.condition) |condition| {
                    try color.printDim(w, use_color, "  only if: {s}\n", .{condition});
                }
                if (stage.tasks.len == 0) {
                    try color.printDim(w, use_color, "  (no tasks)\n", .{});
                    continue;
                }
                var plan_arena: std.heap.ArenaAllocator = .init(allocator);
                defer plan_arena.deinit();
                const plan = scheduler.planDryRun(io, plan_arena.allocator(), &config, &.{.{ .names = stage.tasks }}, false, root) catch |err| {
                    const where = try std.fmt.allocPrint(allocator, "workflow: stage '{s}'", .{stage.name});
                    defer allocator.free(where);
                    try common.explainFailure(io, allocator, &config, stage.tasks, err, where, err_writer, use_color);
                    return 1;
                };
                try printDryRunPlan(io, allocator, w, use_color, plan, &config);

                if (dry_has_matrix) {
                    for (stage.tasks) |task_name| {
                        if (config.tasks.get(task_name)) |task| {
                            const env = extra_env_slice orelse &.{};
                            const cmd = try placeholders.fillMatrix(plan_arena.allocator(), task.cmd, env);
                            try color.printDim(w, use_color, "    $ {s}\n", .{cmd});
                        }
                    }
                }
            }
        }
        try color.printDim(w, use_color, "\nNo tasks were executed.\n", .{});
        return 0;
    }

    // Matrix execution: if workflow has matrix config, run it once per combination.
    // Each combination's variables are injected as MATRIX_* environment variables.
    const num_combinations = if (combinations.len > 0) combinations.len else 1;
    const has_matrix = wf.matrix != null and combinations.len > 0;

    if (has_matrix) {
        try color.printBold(w, use_color, "Workflow: {s}", .{wf_name});
        if (wf.description) |desc| {
            try color.printDim(w, use_color, " — {s}", .{desc});
        }
        try w.print("\n", .{});
        try color.printDim(w, use_color, "  Running {d} matrix combinations sequentially\n", .{num_combinations});
    } else {
        try color.printBold(w, use_color, "Workflow: {s}", .{wf_name});
        if (wf.description) |desc| {
            try color.printDim(w, use_color, " — {s}", .{desc});
        }
        try w.print("\n", .{});
    }

    const overall_start_ns = std.Io.Timestamp.now(io, .real).toNanoseconds();
    var any_failed = false;

    // Outer loop: iterate through matrix combinations (or run once if no matrix)
    for (0..num_combinations) |combo_idx| {
        // Build extra_env from matrix combination variables
        var extra_env_list: std.ArrayList([2][]const u8) = .empty;
        defer {
            for (extra_env_list.items) |pair| {
                allocator.free(pair[0]);
                allocator.free(pair[1]);
            }
            extra_env_list.deinit(allocator);
        }

        if (has_matrix) {
            const combo = &combinations[combo_idx];
            try color.printInfo(w, use_color, "\n=== Matrix combination {d}/{d} ===\n", .{ combo_idx + 1, num_combinations });
            var iter = combo.variables.iterator();
            while (iter.next()) |entry| {
                try color.printDim(w, use_color, "  {s}: {s}\n", .{ entry.key_ptr.*, entry.value_ptr.* });
                // Add MATRIX_<KEY>=<value> to extra_env
                const env_key = try std.fmt.allocPrint(allocator, "MATRIX_{s}", .{entry.key_ptr.*});
                const env_value = try allocator.dupe(u8, entry.value_ptr.*);
                try extra_env_list.append(allocator, .{ env_key, env_value });
            }
        }

        const extra_env_slice: ?[][2][]const u8 = if (extra_env_list.items.len > 0) extra_env_list.items else null;

        // What the conditions of the stages and their tasks see. Each combination has its own.
        var ran_before = expr.RuntimeState.init(allocator);
        defer ran_before.deinit();
        const facts: expr.Facts = .{
            .env = extra_env_slice orelse &.{},
            .values = .{ .vars = &config.vars },
            .state = &ran_before,
            .root = root,
        };

        // Inner loop: execute all stages for this matrix combination
        for (wf.stages) |stage| {
            try color.printInfo(w, use_color, "\nStage: {s}\n", .{stage.name});

            if (stage.tasks.len == 0) continue;

            // A stage that is skipped or fails to start has not succeeded.
            try ran_before.stages.put(stage.name, .{ .success = false });
            const condition = stage.condition orelse "true";
            if (!try expr.holds(io, allocator, condition, &facts)) {
                try color.printDim(w, use_color, "  Stage '{s}' skipped (condition)\n", .{stage.name});
                continue;
            }

            if (stage.approval and !try askApproval(io, stage.name, w, use_color)) continue;

            const stage_start_ns = std.Io.Timestamp.now(io, .real).toNanoseconds();

            // Build runtime_params from stage.task_params
            var stage_runtime_params = std.StringHashMap([]const u8).init(allocator);
            defer stage_runtime_params.deinit();
            for (stage.task_params) |param_pair| {
                // param_pair is ["taskname", "key=value"]
                const param_str = param_pair[1];
                if (std.mem.indexOf(u8, param_str, "=")) |eq_idx| {
                    const key = param_str[0..eq_idx];
                    const val = param_str[eq_idx + 1 ..];
                    try stage_runtime_params.put(key, val);
                }
            }

            try common.showSoFar(w, err_writer);
            var sched_result = scheduler.runSteps(io, allocator, &config, &.{.{ .names = stage.tasks, .params = &stage_runtime_params }}, .{
                .inherit_stdio = true,
                .max_jobs = wf_max_jobs,
                .retry_budget = wf.retry_budget,
                .extra_env = extra_env_slice,
                .filter_options = settings.filter,
                .silent_override = settings.silent,
                .default_timeout_ms = wf_default_timeout_ms,
                .project_root = root,
                .ran_before = &ran_before,
            }) catch |err| {
            const where = try std.fmt.allocPrint(allocator, "workflow: stage '{s}'", .{stage.name});
            defer allocator.free(where);
            try common.explainFailure(io, allocator, &config, stage.tasks, err, where, err_writer, use_color);
            if (stage.fail_fast) return 1;
            any_failed = true;
            continue;
        };
        defer sched_result.deinit(allocator);
            try noteTasks(&ran_before, &config, sched_result.results.items);
            try ran_before.stages.put(stage.name, .{ .success = sched_result.total_success });

            const stage_elapsed_ms: u64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).toNanoseconds() - stage_start_ns, std.time.ns_per_ms));

            const report: Report = .{
                .results = sched_result.results.items,
                .is_success = sched_result.total_success,
                .elapsed_ms = stage_elapsed_ms,
            };
            try report.printLines("  ", w, err_writer, use_color);
            if (report.results.len == 1) {
                try color.printDim(w, use_color, "  Stage '{s}' done ({d}ms)\n", .{ stage.name, stage_elapsed_ms });
            }

            if (!sched_result.total_success) {
                any_failed = true;

                // Execute on_failure task if defined
                if (stage.on_failure) |failure_task| {
                    try color.printWarning(w, use_color, "  Running on_failure task: {s}\n", .{failure_task});
                    try common.showSoFar(w, err_writer);
                    var failure_result = scheduler.run(io, allocator, &config, &[_][]const u8{failure_task}, .{
                        .inherit_stdio = true,
                        .max_jobs = wf_max_jobs,
                        .extra_env = extra_env_slice,
                        .filter_options = settings.filter,
                        .silent_override = settings.silent,
                        .default_timeout_ms = wf_default_timeout_ms,
                        .project_root = root,
                        .ran_before = &ran_before,
                    }) catch |err| {
                        try color.printError(err_writer, use_color, "workflow: on_failure task '{s}' failed: {s}\n", .{ failure_task, @errorName(err) });
                        if (stage.fail_fast) return 1;
                        continue;
                    };
                    defer failure_result.deinit(allocator);

                    if (!failure_result.total_success) {
                        try color.printError(err_writer, use_color, "workflow: on_failure task '{s}' did not succeed\n", .{failure_task});
                    }
                }

                if (stage.fail_fast) {
                    try color.printError(err_writer, use_color, "\nworkflow: Stage '{s}' failed — stopping (fail_fast)\n", .{stage.name});
                    return 1;
                }
            }
        }
        // End of stages loop for this matrix combination
    }
    // End of matrix combinations loop

    const overall_elapsed_ms: u64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).toNanoseconds() - overall_start_ns, std.time.ns_per_ms));

    try w.print("\n", .{});
    if (!any_failed) {
        try color.printSuccess(w, use_color,
            "Workflow '{s}' completed ({d}ms)\n", .{ wf_name, overall_elapsed_ms });
        if (has_matrix) {
            try color.printDim(w, use_color,
                "  All {d} matrix combinations succeeded\n", .{num_combinations});
        }
        return 0;
    } else {
        try color.printError(w, use_color,
            "Workflow '{s}' finished with failures ({d}ms)\n", .{ wf_name, overall_elapsed_ms });
        return 1;
    }
}

/// Get up-to-date status symbol for a task.
/// Returns: "✓" (up-to-date), "✗" (stale), or "?" (never-run/no generates).
fn getTaskStatus(io: std.Io, allocator: std.mem.Allocator, task: loader.Task) ![]const u8 {
    if (task.generates.len == 0) {
        return "?"; // No generates = can't determine
    }

    const is_up_to_date = uptodate.isUpToDate(io, allocator, task.sources, task.generates, null) catch false;
    return if (is_up_to_date) "✓" else "✗";
}

/// Print a formatted dry-run plan showing execution levels, task names, and up-to-date status.
pub fn printDryRunPlan(io: std.Io, allocator: std.mem.Allocator, w: *std.Io.Writer, use_color: bool, plan: scheduler.DryRunPlan, config: *const loader.Config) !void {
    // One can plan without a history
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const records = history.readLast(io, arena, 1000) catch &.{};

    try color.printBold(w, use_color, "Dry run — execution plan:\n", .{});
    if (plan.levels.len == 0) {
        try color.printDim(w, use_color, "  (no tasks to run)\n", .{});
        return;
    }

    // Calculate total estimated duration (sum of critical path)
    var total_estimate_ms: ?u64 = null;
    for (plan.levels) |level| {
        if (level.tasks.len == 0) continue;

        // For each level, find the longest estimated task (since they run in parallel)
        var level_max_ms: ?u64 = null;
        for (level.tasks) |task_name| {
            const times = try Times.of(arena, records, task_name) orelse continue;
            level_max_ms = @max(level_max_ms orelse 0, times.avg_ms);
        }

        if (level_max_ms) |max_ms| {
            if (total_estimate_ms) |current| {
                total_estimate_ms = current + max_ms;
            } else {
                total_estimate_ms = max_ms;
            }
        }
    }

    for (plan.levels, 0..) |level, i| {
        if (level.tasks.len == 0) continue;
        if (level.tasks.len == 1) {
            try color.printDim(w, use_color, "  Level {d}  ", .{i});

            // Show up-to-date status
            const task = config.tasks.get(level.tasks[0]);
            if (task) |t| {
                const status = try getTaskStatus(io, allocator, t);
                try w.print("[{s}] ", .{status});
            }

            try color.printInfo(w, use_color, "{s}", .{level.tasks[0]});

            // Show duration estimate
            if (try Times.of(arena, records, level.tasks[0])) |times| {
                try color.printDim(w, use_color, "  [{f}]", .{times});
            }
            try w.print("\n", .{});
        } else {
            try color.printDim(w, use_color, "  Level {d}  ", .{i});
            try color.printDim(w, use_color, "[parallel]\n", .{});
            for (level.tasks) |t| {
                try w.print("    ", .{});

                // Show up-to-date status
                const task = config.tasks.get(t);
                if (task) |task_ptr| {
                    const status = try getTaskStatus(io, allocator, task_ptr);
                    try w.print("[{s}] ", .{status});
                }

                try color.printInfo(w, use_color, "{s}", .{t});

                // Show duration estimate
                if (try Times.of(arena, records, t)) |times| {
                    try color.printDim(w, use_color, "  [{f}]", .{times});
                }
                try w.print("\n", .{});
            }
        }
    }

    // Show total estimated duration if available
    if (total_estimate_ms) |total_ms| {
        try w.print("\n", .{});
        try color.printDim(w, use_color, "Estimated total time: ", .{});

        const total: Duration = .{ .ms = total_ms };
        try color.printInfo(w, use_color, "{f}", .{total});
        try w.print("\n", .{});
    }

    try color.printDim(w, use_color, "\nNo tasks were executed.\n", .{});
}

/// Result of prefix matching
pub const PrefixMatchResult = struct {
    /// Exact match found
    exact: ?[]const u8,
    /// Prefix matches (when no exact match)
    prefix_matches: [][]const u8,
};

/// Find tasks matching a given prefix.
/// Returns exact match if found, otherwise all tasks with matching prefix.
pub fn findTasksByPrefix(
    allocator: std.mem.Allocator,
    task_name: []const u8,
    tasks: *const std.StringHashMap(@import("../config/types.zig").Task),
) !PrefixMatchResult {
    // Check for exact match in task names first
    if (tasks.get(task_name)) |_| {
        const empty_slice = try allocator.alloc([]const u8, 0);
        return PrefixMatchResult{
            .exact = task_name,
            .prefix_matches = empty_slice,
        };
    }

    // Check for exact match in task aliases
    var iter = tasks.iterator();
    while (iter.next()) |entry| {
        for (entry.value_ptr.aliases) |alias| {
            if (std.mem.eql(u8, alias, task_name)) {
                // Alias exact match found - return task name
                const empty_slice = try allocator.alloc([]const u8, 0);
                return PrefixMatchResult{
                    .exact = entry.key_ptr.*,
                    .prefix_matches = empty_slice,
                };
            }
        }
    }

    // Find prefix matches in task names and aliases
    var matches = std.ArrayList([]const u8).empty;
    errdefer matches.deinit(allocator);

    var iter2 = tasks.iterator();
    while (iter2.next()) |entry| {
        // Check task name prefix
        if (std.mem.startsWith(u8, entry.key_ptr.*, task_name)) {
            try matches.append(allocator, entry.key_ptr.*);
        } else {
            // Check alias prefixes
            for (entry.value_ptr.aliases) |alias| {
                if (std.mem.startsWith(u8, alias, task_name)) {
                    try matches.append(allocator, entry.key_ptr.*);
                    break; // Only add each task once
                }
            }
        }
    }

    return PrefixMatchResult{
        .exact = null,
        .prefix_matches = try matches.toOwnedSlice(allocator),
    };
}

test "printDryRunPlan: empty plan" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var out_buf: [4096]u8 = undefined;
    const stdout = std.Io.File.stdout();
    var out_w = stdout.writer(io, &out_buf);

    const plan: scheduler.DryRunPlan = .{ .levels = &.{} };

    // Create a minimal dummy config (empty task map)
    const config = loader.Config.init(allocator);

    // printDryRunPlan should return without error on empty plan
    try printDryRunPlan(io, allocator, &out_w.interface, false, plan, &config);
}
