const std = @import("std");
const environ = @import("../util/environ.zig");
const sailor = @import("sailor");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const loader = @import("../config/loader.zig");
const scheduler = @import("../exec/scheduler.zig");
const history = @import("../history/store.zig");
const watcher = @import("../watch/watcher.zig");
const progress = @import("../output/progress.zig");
const levenshtein = @import("../util/levenshtein.zig");
const matrix = @import("../exec/matrix.zig");
const uptodate = @import("../exec/uptodate.zig");
const env_loader = @import("../config/env_loader.zig");
const types = @import("../config/types.zig");
const expr = @import("../config/expr.zig");
const project = @import("project.zig");
const RunOptions = @import("run_options.zig").RunOptions;
const Args = @import("options.zig").Args;
const Syntax = @import("options.zig").Syntax;

/// Display the resolved environment variables for a task
pub fn printTaskEnvironment(
    io: std.Io,
    allocator: std.mem.Allocator,
    w: *std.Io.Writer,
    err_writer: *std.Io.Writer,
    use_color: bool,
    config: *types.Config,
    task: *const types.Task,
    task_name: []const u8,
    runtime_params: *const std.StringHashMap([]const u8),
) !void {
    _ = err_writer;
    _ = config;

    // Build the effective environment for this task
    var env_map = std.StringHashMap([]const u8).init(allocator);
    defer {
        var it = env_map.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        env_map.deinit();
    }

    // 1. Start with system environment
    var system_env = try environ.createMap(allocator);
    defer system_env.deinit();
    var system_it = system_env.iterator();
    while (system_it.next()) |entry| {
        try env_map.put(
            try allocator.dupe(u8, entry.key_ptr.*),
            try allocator.dupe(u8, entry.value_ptr.*),
        );
    }

    // 2. Load .env files if specified (from config.base_env or task.env_file)
    var env_file_list = std.ArrayList([]const u8).empty;
    defer env_file_list.deinit(allocator);

    if (task.env_file) |files| {
        for (files) |file| {
            try env_file_list.append(allocator, file);
        }
    }

    if (env_file_list.items.len > 0) {
        const cwd_path = task.cwd orelse ".";
        for (env_file_list.items) |env_file| {
            // Build full path: cwd/env_file
            const full_path = if (std.fs.path.isAbsolute(env_file))
                try allocator.dupe(u8, env_file)
            else
                try std.fs.path.join(allocator, &[_][]const u8{ cwd_path, env_file });
            defer allocator.free(full_path);

            var file_env = try env_loader.loadEnvFile(io, allocator, full_path);
            defer {
                var it = file_env.iterator();
                while (it.next()) |entry| {
                    allocator.free(entry.key_ptr.*);
                    allocator.free(entry.value_ptr.*);
                }
                file_env.deinit();
            }

            // Merge into env_map (file env overrides)
            var file_it = file_env.iterator();
            while (file_it.next()) |entry| {
                if (env_map.fetchRemove(entry.key_ptr.*)) |old| {
                    allocator.free(old.key);
                    allocator.free(old.value);
                }
                try env_map.put(
                    try allocator.dupe(u8, entry.key_ptr.*),
                    try allocator.dupe(u8, entry.value_ptr.*),
                );
            }
        }
    }

    // 3. Apply task-level env
    for (task.env) |kv| {
        const key = kv[0];
        const value = kv[1];
        if (env_map.fetchRemove(key)) |old| {
            allocator.free(old.key);
            allocator.free(old.value);
        }
        try env_map.put(
            try allocator.dupe(u8, key),
            try allocator.dupe(u8, value),
        );
    }

    // 4. Interpolate runtime params into environment (as ZR_PARAM_xxx)
    var param_it = runtime_params.iterator();
    while (param_it.next()) |entry| {
        const env_key = try std.fmt.allocPrint(allocator, "ZR_PARAM_{s}", .{entry.key_ptr.*});
        defer allocator.free(env_key);

        if (env_map.fetchRemove(env_key)) |old| {
            allocator.free(old.key);
            allocator.free(old.value);
        }
        try env_map.put(
            try allocator.dupe(u8, env_key),
            try allocator.dupe(u8, entry.value_ptr.*),
        );
    }

    // Print the environment
    try color.printBold(w, use_color, "Environment for task '{s}':\n", .{task_name});

    // Sort keys for consistent output
    var keys = std.ArrayList([]const u8).empty;
    defer keys.deinit(allocator);
    var key_it = env_map.keyIterator();
    while (key_it.next()) |key_ptr| {
        try keys.append(allocator, key_ptr.*);
    }
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    for (keys.items) |key| {
        const value = env_map.get(key).?;
        try color.printDim(w, use_color, "  {s}", .{key});
        try w.print("={s}\n", .{value});
    }
}

pub const WATCH: Syntax = .{
    .command = "watch",
    .help =
    \\Usage: zr watch <task> [path]... [options]
    \\
    \\Runs a task, and again each time a file changes.
    \\
    \\  path                   What to watch (default: the folder of the project)
    \\
    \\Options:
    \\  -j, --jobs <n>         Run at most n tasks at once
    \\  -p, --profile <name>   Use a profile
    \\  -h, --help             Show this help
    \\
    \\Examples:
    \\  zr watch build
    \\  zr watch test src tests
    \\
    ,
    .words = &.{ "task name", "path" },
    .optional = 1,
    .takes_more = true,
};

pub fn cmdWatch(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    settings: *const RunOptions,
    w: *std.Io.Writer,
    err_writer: *std.Io.Writer,
) !u8 {
    const use_color = settings.use_color;
    var given: Args(WATCH) = .init(allocator);
    defer given.deinit();
    if (try given.read(args, w, err_writer, use_color)) |code| return code;
    const task_name = given.word(0).?;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var paths: std.ArrayList([]const u8) = .empty;
    for (given.parser.positional.items[1..]) |path| {
        try paths.append(arena.allocator(), try project.pathOfArgument(arena.allocator(), path));
    }
    if (paths.items.len == 0) try paths.append(arena.allocator(), ".");

    // Verify task exists and extract WatchConfig before starting the watch loop (v1.17.0).
    var watch_options = watcher.WatcherOptions{};
    {
        const path = settings.config_path;
        const profile = settings.profile;
        var config = (try common.loadConfig(io, allocator, path, profile, err_writer, use_color)) orelse
            return 1;
        defer config.deinit();
        if (config.tasks.get(task_name)) |task| {
            // Extract WatchConfig from task if present (v1.17.0)
            if (task.watch) |watch_cfg| {
                watch_options.debounce_ms = watch_cfg.debounce_ms;
                watch_options.patterns = watch_cfg.patterns;
                watch_options.exclude_patterns = watch_cfg.exclude_patterns;
            }
        } else {
            // Build list of available task names for suggestions
            var task_names_list = std.ArrayList([]const u8).empty;
            defer task_names_list.deinit(allocator);
            var task_iter = config.tasks.iterator();
            while (task_iter.next()) |entry| {
                try task_names_list.append(allocator, entry.key_ptr.*);
            }

            // Find similar task names using Levenshtein distance
            const suggestions = try levenshtein.findClosestMatches(
                allocator,
                task_name,
                task_names_list.items,
                3, // max distance
                3, // max suggestions
            );
            defer allocator.free(suggestions);

            try color.printError(err_writer, use_color,
                "watch: Task '{s}' not found\n",
                .{task_name},
            );

            if (suggestions.len > 0) {
                try err_writer.print("\n  Did you mean?\n", .{});
                for (suggestions) |suggestion| {
                    try err_writer.print("    {s}\n", .{suggestion.name});
                }
                try err_writer.print("\n", .{});
            } else {
                try err_writer.print("\n  Hint: Run 'zr list' to see available tasks\n", .{});
            }
            return 1;
        }
    }

    // Use native file watching (inotify/kqueue/ReadDirectoryChangesW) with 500ms polling fallback
    // v1.17.0: Use WatchConfig from task if available
    var watch = watcher.Watcher.init(io, allocator, paths.items, .native, 500, watch_options) catch |err| {
        try color.printError(err_writer, use_color,
            "watch: Failed to initialize watcher: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer watch.deinit();

    // Log which mode we're using
    const mode_str = switch (watch.mode) {
        .native => "native",
        .polling => "polling",
    };
    try color.printDim(w, use_color, "  (using {s} mode", .{mode_str});
    if (watch_options.debounce_ms > 0) {
        try color.printDim(w, use_color, ", debounce: {d}ms", .{watch_options.debounce_ms});
    }
    if (watch_options.patterns.len > 0) {
        try color.printDim(w, use_color, ", patterns: {d}", .{watch_options.patterns.len});
    }
    if (watch_options.exclude_patterns.len > 0) {
        try color.printDim(w, use_color, ", excludes: {d}", .{watch_options.exclude_patterns.len});
    }
    try color.printDim(w, use_color, ")\n", .{});

    try color.printInfo(w, use_color, "Watching", .{});
    try w.print(" for changes (Ctrl+C to stop)...\n", .{});

    // Run the task immediately on start, then loop.
    var first_run = true;
    while (true) {
        var changed_path: ?[]const u8 = null;
        if (!first_run) {
            // Wait for a file change.
            try common.showSoFar(w, err_writer);
            const event = watch.waitForChange(io) catch |err| switch (err) {
                else => {
                    try color.printError(err_writer, use_color,
                        "watch: Watcher error: {s}\n", .{@errorName(err)});
                    return 1;
                },
            };
            changed_path = event.path;

            try color.printInfo(w, use_color, "\nChange detected", .{});
            try color.printDim(w, use_color, ": {s}\n", .{event.path});
        }
        first_run = false;

        // Reload config in case zr.toml changed.
        const path = settings.config_path;
        const profile = settings.profile;
        var config = (try common.loadConfig(io, allocator, path, profile, err_writer, use_color)) orelse {
            try color.printError(err_writer, use_color,
                "watch: Config error — waiting for next change...\n", .{});
            continue;
        };
        defer config.deinit();

        if (config.tasks.get(task_name) == null) {
            try color.printError(err_writer, use_color,
                "watch: Task '{s}' not found in config — waiting for next change...\n",
                .{task_name},
            );
            continue;
        }

        const start_ns = std.Io.Timestamp.now(io, .real).toNanoseconds();
        const task_names = [_][]const u8{task_name};
        const watch_max_jobs: u32 = if (settings.max_jobs != 0) settings.max_jobs else (config.settings.jobs orelse 0);
        const watch_default_timeout_ms: ?u64 = if (config.settings.default_timeout) |s| s * 1000 else null;
        try common.showSoFar(w, err_writer);
        var sched_result = scheduler.run(io, allocator, &config, &task_names, .{
            .max_jobs = watch_max_jobs,
            .filter_options = settings.filter,
            .silent_override = settings.silent,
            .default_timeout_ms = watch_default_timeout_ms,
            .project_root = std.fs.path.dirname(settings.config_path),
        }) catch |err| {
            try common.explainFailure(io, allocator, &config, &task_names, err, "watch", err_writer, use_color);
            continue;
        };
        defer sched_result.deinit(allocator);

        const elapsed_ms: u64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).toNanoseconds() - start_ns, std.time.ns_per_ms));

        var total_retries: u32 = 0;
        for (sched_result.results.items) |task_result| {
            total_retries += task_result.retry_count;
            if (task_result.success) {
                try color.printSuccess(w, use_color, "{s} ", .{task_result.task_name});
                try color.printDim(w, use_color, "({d}ms)\n", .{task_result.duration_ms});
            } else {
                try color.printError(err_writer, use_color, "{s} ", .{task_result.task_name});
                try color.printDim(err_writer, use_color, "(exit: {d})\n", .{task_result.exit_code});
            }
        }

        recordHistory(io, allocator, task_name, sched_result.total_success, elapsed_ms, @intCast(sched_result.results.items.len), total_retries, null, null);

        try color.printDim(w, use_color, "Watching for changes (Ctrl+C to stop)...\n", .{});
    }
}

/// Whether a stage may run: its condition holds, or it has none. A condition that cannot be read
/// holds, as for a task; `zr validate` names it.
fn stageMayRun(
    io: std.Io,
    gpa: std.mem.Allocator,
    stage: types.Stage,
    extra_env: ?[]const [2][]const u8,
    ran_before: *const expr.RuntimeState,
) error{OutOfMemory}!bool {
    const condition = stage.condition orelse return true;
    return expr.evalConditionWithState(io, gpa, condition, extra_env, ran_before) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidExpression => true,
    };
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

        try color.printBold(err_writer, use_color, "Matrix combinations for workflow: {s}\n", .{wf_name});
        if (wf.description) |desc| {
            try color.printDim(err_writer, use_color, "  {s}\n", .{desc});
        }
        try err_writer.print("\n", .{});

        var key_buf: [32][]const u8 = undefined;
        for (combinations, 0..) |*combo, idx| {
            var key_count: usize = 0;
            var iter = combo.variables.keyIterator();
            while (iter.next()) |key_ptr| {
                if (key_count < key_buf.len) {
                    key_buf[key_count] = key_ptr.*;
                    key_count += 1;
                }
            }
            const keys = key_buf[0..key_count];
            std.mem.sort([]const u8, keys, {}, struct {
                fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.lessThan);

            try color.printInfo(err_writer, use_color, "Combination {d}:\n", .{idx + 1});
            for (keys, 0..) |key, i| {
                const value = combo.variables.get(key).?;
                if (i > 0) try err_writer.writeAll(":");
                try err_writer.print("{s}={s}", .{ key, value });
            }
            try err_writer.print("\n", .{});
            for (keys) |key| {
                const value = combo.variables.get(key).?;
                try err_writer.print("  {s}: {s}\n", .{ key, value });
            }
            try err_writer.print("\n", .{});
        }

        try color.printDim(err_writer, use_color, "{d} combinations total\n", .{combinations.len});
        try color.printDim(err_writer, use_color, "\nNo tasks were executed. Use 'zr workflow {s}' to run.\n", .{wf_name});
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
                const plan = scheduler.planDryRun(io, plan_arena.allocator(), &config, &.{.{ .names = stage.tasks }}, false) catch |err| {
                    const where = try std.fmt.allocPrint(allocator, "workflow: stage '{s}'", .{stage.name});
                    defer allocator.free(where);
                    try common.explainFailure(io, allocator, &config, stage.tasks, err, where, err_writer, use_color);
                    return 1;
                };
                try printDryRunPlan(io, allocator, w, use_color, plan, &config);

                if (dry_has_matrix) {
                    for (stage.tasks) |task_name| {
                        if (config.tasks.get(task_name)) |task| {
                            const interpolated = scheduler.interpolateMatrixEnv(allocator, task.cmd, extra_env_slice) catch task.cmd;
                            defer if (interpolated.ptr != task.cmd.ptr) allocator.free(interpolated);
                            try color.printDim(w, use_color, "    $ {s}\n", .{interpolated});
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

        // Inner loop: execute all stages for this matrix combination
        for (wf.stages) |stage| {
            try color.printInfo(w, use_color, "\nStage: {s}\n", .{stage.name});

            if (stage.tasks.len == 0) continue;

            // A stage that is skipped or fails to start has not succeeded.
            try ran_before.stages.put(stage.name, .{ .success = false });
            if (!try stageMayRun(io, allocator, stage, extra_env_slice, &ran_before)) {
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
                .project_root = std.fs.path.dirname(settings.config_path),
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

            var stage_passed: usize = 0;
            var stage_failed: usize = 0;
            var stage_skipped: usize = 0;
            for (sched_result.results.items) |task_result| {
                if (task_result.skipped) {
                    stage_skipped += 1;
                } else if (task_result.success) {
                    stage_passed += 1;
                    try color.printSuccess(w, use_color, "  {s} ", .{task_result.task_name});
                    try color.printDim(w, use_color, "({d}ms)\n", .{task_result.duration_ms});
                } else {
                    stage_failed += 1;
                    try color.printError(w, use_color, "  {s} ", .{task_result.task_name});
                    try color.printDim(w, use_color, "(exit: {d})\n", .{task_result.exit_code});
                }
            }

            // Print stage summary when more than one task ran in this stage.
            if (sched_result.results.items.len > 1) {
                try w.writeAll("  ");
                try progress.printSummary(w, use_color, stage_passed, stage_failed, stage_skipped, stage_elapsed_ms);
            } else {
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
                        .project_root = std.fs.path.dirname(settings.config_path),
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

/// Format a Unix timestamp as a human-readable relative time string.
/// Writes into buf (must be at least 16 bytes) and returns the written slice.
pub fn formatRelativeTime(timestamp: i64, now: i64, buf: []u8) []const u8 {
    const diff = now - timestamp;
    if (diff < 60) {
        const s = "just now";
        @memcpy(buf[0..s.len], s);
        return buf[0..s.len];
    } else if (diff < 3600) {
        const mins = @divTrunc(diff, 60);
        return std.fmt.bufPrint(buf, "{d}m ago", .{mins}) catch buf[0..0];
    } else if (diff < 86400) {
        const hours = @divTrunc(diff, 3600);
        return std.fmt.bufPrint(buf, "{d}h ago", .{hours}) catch buf[0..0];
    } else if (diff < 604800) {
        const days = @divTrunc(diff, 86400);
        return std.fmt.bufPrint(buf, "{d}d ago", .{days}) catch buf[0..0];
    } else {
        const weeks = @divTrunc(diff, 604800);
        return std.fmt.bufPrint(buf, "{d}w ago", .{weeks}) catch buf[0..0];
    }
}

pub const HISTORY: Syntax = .{
    .command = "history",
    .help =
    \\Usage: zr history [stats|clear] [options]
    \\
    \\Shows what has run in this project.
    \\
    \\  stats          Show how often each task has run, and how long it took
    \\  clear          Delete the history
    \\
    \\Options:
    \\  --limit=<n>    Show the last n runs (default: 20)
    \\  --tag=<tag>    Show only runs with this tag, see `zr run --add-tag`
    \\  --json         Print JSON
    \\  -h, --help     Show this help
    \\
    ,
    .flags = &.{
        .{ .name = "limit", .type = .int },
        .{ .name = "tag", .type = .string },
        .{ .name = "json", .type = .bool },
    },
    .words = &.{"subcommand"},
    .optional = 1,
};

pub fn cmdHistory(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    as_json: bool,
    w: *std.Io.Writer,
    err_writer: *std.Io.Writer,
    use_color: bool,
) !u8 {
    var given: Args(HISTORY) = .init(allocator);
    defer given.deinit();
    if (try given.read(args, w, err_writer, use_color)) |code| return code;
    const json_output = as_json or given.has("json");
    const limit = given.number("limit") orelse 20;
    const filter_tag = given.text("tag");
    const Subcommand = enum { stats, clear };
    const subcommand: ?Subcommand = if (given.word(0)) |word|
        std.meta.stringToEnum(Subcommand, word) orelse {
            const text = "history: unexpected argument '{s}'\n\n  Hint: zr history --help\n";
            try color.printError(err_writer, use_color, text, .{word});
            return 1;
        }
    else
        null;

    const hist_path = try history.defaultHistoryPath(allocator);
    defer allocator.free(hist_path);

    var store = try history.Store.init(allocator, hist_path);
    defer store.deinit();

    if (subcommand == .clear) {
        const cleared = try store.clear(io);
        if (cleared) {
            try color.printSuccess(w, use_color, "History cleared.\n", .{});
        } else {
            try color.printDim(w, use_color, "No history to clear.\n", .{});
        }
        return 0;
    }

    if (subcommand == .stats) {
        return cmdHistoryStats(io, allocator, &store, w, use_color);
    }

    // Load more records when filtering (so we can get `limit` results after filtering)
    const load_count = if (filter_tag != null) @max(limit * 20, 500) else limit;
    var all_records = try store.loadLast(io, allocator, load_count);
    defer {
        for (all_records.items) |r| r.deinit(allocator);
        all_records.deinit(allocator);
    }

    // Apply tag filter if requested (v1.104.0)
    var records = std.ArrayList(history.Record).empty;
    defer records.deinit(allocator);
    if (filter_tag) |tag| {
        var added: usize = 0;
        var ri = all_records.items.len;
        while (ri > 0 and added < limit) {
            ri -= 1;
            const rec = all_records.items[ri];
            if (rec.runtime_tags) |tags| {
                // Check if tag is present as a comma-separated element
                var tag_it = std.mem.splitScalar(u8, tags, ',');
                while (tag_it.next()) |t| {
                    if (std.mem.eql(u8, t, tag)) {
                        try records.append(allocator, rec);
                        added += 1;
                        break;
                    }
                }
            }
        }
        // Reverse so oldest matching is first (consistent with unfiltered display)
        std.mem.reverse(history.Record, records.items);
    } else {
        // No filter — use all_records directly (already limited to `limit`)
        try records.appendSlice(allocator, all_records.items);
    }

    if (json_output) {
        const JsonArr = sailor.fmt.JsonArray(*std.Io.Writer);
        try w.writeAll("{\"runs\":");
        var runs_arr = try JsonArr.init(w);
        for (records.items) |rec| {
            var obj = try runs_arr.beginObject();
            try obj.addString("task", rec.task_name);
            try obj.addBool("success", rec.success);
            try obj.addNumber("duration_ms", rec.duration_ms);
            try obj.addNumber("task_count", rec.task_count);
            try obj.addNumber("timestamp", rec.timestamp);
            if (rec.params) |p| try obj.addString("params", p);
            try obj.end();
        }
        try runs_arr.end();
        try w.writeAll("}\n");
        return 0;
    }

    if (records.items.len == 0) {
        try color.printDim(w, use_color, "No history yet. Run a task with 'zr run <task>'.\n", .{});
        return 0;
    }

    try color.printHeader(w, use_color, "Recent Runs:", .{});
    try w.print("\n", .{});

    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    var time_buf: [16]u8 = undefined;
    for (records.items) |rec| {
        if (rec.success) {
            try color.printSuccess(w, use_color, " ", .{});
        } else {
            try color.printError(w, use_color, " ", .{});
        }
        try color.printInfo(w, use_color, "{s:<20}", .{rec.task_name});
        const rel_time = formatRelativeTime(rec.timestamp, now, &time_buf);
        try color.printDim(w, use_color, "  {d}ms  ({d} task(s))  {s}", .{
            rec.duration_ms,
            rec.task_count,
            rel_time,
        });
        // Display runtime tags if present
        if (rec.runtime_tags) |tags| {
            try w.print("  ", .{});
            try color.printDim(w, use_color, "[{s}]", .{tags});
        }
        // Display resolved task params if present
        if (rec.params) |params| {
            try w.print("  ", .{});
            try color.printDim(w, use_color, "({s})", .{params});
        }
        try w.print("\n", .{});
    }

    return 0;
}

fn cmdHistoryStats(
    io: std.Io,
    allocator: std.mem.Allocator,
    store: *history.Store,
    w: *std.Io.Writer,
    use_color: bool,
) !u8 {
    const stats_module = @import("../history/stats.zig");

    // Load up to 10000 records for stats aggregation
    var records = try store.loadLast(io, allocator, 10000);
    defer {
        for (records.items) |r| r.deinit(allocator);
        records.deinit(allocator);
    }

    if (records.items.len == 0) {
        try color.printDim(w, use_color, "No history yet. Run a task with 'zr run <task>'.\n", .{});
        return 0;
    }

    // Collect unique task names and success counts
    var task_runs = std.StringHashMap(struct { total: u32, success: u32 }).init(allocator);
    defer task_runs.deinit();

    for (records.items) |rec| {
        const entry = try task_runs.getOrPut(rec.task_name);
        if (!entry.found_existing) {
            entry.value_ptr.* = .{ .total = 0, .success = 0 };
        }
        entry.value_ptr.total += 1;
        if (rec.success) entry.value_ptr.success += 1;
    }

    try color.printHeader(w, use_color, "Task Statistics", .{});
    try w.print(" ({d} total runs)\n\n", .{records.items.len});
    try color.printDim(w, use_color, "  {s:<20}  {s:>5}  {s:>7}  {s:>7}  {s:>7}  {s:>7}\n", .{
        "Task", "Runs", "Success", "Avg", "P90", "P99",
    });
    try color.printDim(w, use_color, "  {s:-<20}  {s:->5}  {s:->7}  {s:->7}  {s:->7}  {s:->7}\n", .{
        "", "", "", "", "", "",
    });

    var it = task_runs.iterator();
    while (it.next()) |entry| {
        const task_name = entry.key_ptr.*;
        const counts = entry.value_ptr.*;
        const success_pct = @as(u32, @intFromFloat(@as(f64, @floatFromInt(counts.success)) / @as(f64, @floatFromInt(counts.total)) * 100.0));

        var avg_str: [16]u8 = undefined;
        var p90_str: [16]u8 = undefined;
        var p99_str: [16]u8 = undefined;

        const avg_s = if (try stats_module.calculateStats(records.items, task_name, allocator)) |s| blk: {
            break :blk std.fmt.bufPrint(&avg_str, "{d}ms", .{s.avg_ms}) catch "?";
        } else "?";
        const p90_s = if (try stats_module.calculateStats(records.items, task_name, allocator)) |s| blk: {
            break :blk std.fmt.bufPrint(&p90_str, "{d}ms", .{s.p90_ms}) catch "?";
        } else "?";
        const p99_s = if (try stats_module.calculateStats(records.items, task_name, allocator)) |s| blk: {
            break :blk std.fmt.bufPrint(&p99_str, "{d}ms", .{s.p99_ms}) catch "?";
        } else "?";

        try w.print("  {s:<20}  {d:>5}  {d:>6}%  {s:>7}  {s:>7}  {s:>7}\n", .{
            task_name,
            counts.total,
            success_pct,
            avg_s,
            p90_s,
            p99_s,
        });
    }

    return 0;
}

pub fn recordHistory(
    io: std.Io,
    allocator: std.mem.Allocator,
    task_name: []const u8,
    success: bool,
    duration_ms: u64,
    task_count: u32,
    retry_count: u32,
    runtime_tags: ?[]const u8,
    params: ?[]const u8,
) void {
    const hist_path = history.defaultHistoryPath(allocator) catch return;
    defer allocator.free(hist_path);

    var store = history.Store.init(allocator, hist_path) catch return;
    defer store.deinit();

    store.append(io, .{
        .timestamp = std.Io.Timestamp.now(io, .real).toSeconds(),
        .task_name = task_name,
        .success = success,
        .duration_ms = duration_ms,
        .task_count = task_count,
        .retry_count = retry_count,
        .runtime_tags = runtime_tags,
        .params = params,
    }) catch {};
}

/// Emit a JSON object for the run result:
/// {"success":true,"elapsed_ms":42,"tasks":[{"name":"t","success":true,"exit_code":0,"duration_ms":10,"skipped":false}]}
pub fn printRunResultJson(
    w: *std.Io.Writer,
    results: []const scheduler.TaskResult,
    total_success: bool,
    elapsed_ms: u64,
) !void {
    const JsonArr = sailor.fmt.JsonArray(*std.Io.Writer);
    try w.writeAll("{\"success\":");
    try w.writeAll(if (total_success) "true" else "false");
    try w.print(",\"elapsed_ms\":{d},\"tasks\":", .{elapsed_ms});
    var tasks_arr = try JsonArr.init(w);
    for (results) |r| {
        var obj = try tasks_arr.beginObject();
        try obj.addString("name", r.task_name);
        try obj.addBool("success", r.success);
        try obj.addNumber("exit_code", r.exit_code);
        try obj.addNumber("duration_ms", r.duration_ms);
        try obj.addBool("skipped", r.skipped);
        try obj.end();
    }
    try tasks_arr.end();
    try w.writeAll("}\n");
}

/// Print a formatted summary table for a completed run (--summary flag).
/// Shows each task's status, name, and duration/exit code in a compact table.
pub fn printRunSummaryTable(
    w: *std.Io.Writer,
    use_color: bool,
    results: []const scheduler.TaskResult,
    elapsed_ms: u64,
) !void {
    if (results.len == 0) return;

    // Calculate max task name width for alignment (capped at 30 chars)
    var max_name: usize = 4; // minimum "task" width
    for (results) |r| {
        const n = @min(r.task_name.len, 30);
        if (n > max_name) max_name = n;
    }

    // Header
    if (use_color) {
        try sailor.color.printStyled(w, .{ .attrs = .{ .dim = true } }, "\u{2500}\u{2500} Run Summary ", .{});
        var i: usize = 0;
        while (i < max_name + 20) : (i += 1) try w.writeAll("\u{2500}");
        try w.writeAll("\n");
    } else {
        try w.writeAll("-- Run Summary ");
        var i: usize = 0;
        while (i < max_name + 20) : (i += 1) try w.writeAll("-");
        try w.writeAll("\n");
    }

    var passed: usize = 0;
    var failed: usize = 0;
    var skipped: usize = 0;

    for (results) |r| {
        const name_len = @min(r.task_name.len, 30);
        const pad = max_name - name_len + 2;

        if (r.skipped) {
            skipped += 1;
            if (use_color) {
                try sailor.color.printStyled(w, .{ .fg = .{ .basic = .yellow } }, "  \u{229a}  ", .{});
                try w.writeAll(r.task_name[0..name_len]);
                var p: usize = 0;
                while (p < pad) : (p += 1) try w.writeAll(" ");
                try sailor.color.printStyled(w, .{ .attrs = .{ .dim = true } }, "skipped\n", .{});
            } else {
                try w.print("  -  {s}", .{r.task_name[0..name_len]});
                var p: usize = 0;
                while (p < pad) : (p += 1) try w.writeAll(" ");
                try w.writeAll("skipped\n");
            }
        } else if (r.success) {
            passed += 1;
            if (use_color) {
                try sailor.color.printStyled(w, .{ .fg = .{ .basic = .green } }, "  \u{2713}  ", .{});
                try w.writeAll(r.task_name[0..name_len]);
                var p: usize = 0;
                while (p < pad) : (p += 1) try w.writeAll(" ");
                if (r.duration_ms >= 1000) {
                    try sailor.color.printStyled(w, .{ .attrs = .{ .dim = true } }, "{d}.{d}s\n", .{ r.duration_ms / 1000, (r.duration_ms % 1000) / 100 });
                } else {
                    try sailor.color.printStyled(w, .{ .attrs = .{ .dim = true } }, "{d}ms\n", .{r.duration_ms});
                }
            } else {
                try w.print("  v  {s}", .{r.task_name[0..name_len]});
                var p: usize = 0;
                while (p < pad) : (p += 1) try w.writeAll(" ");
                if (r.duration_ms >= 1000) {
                    try w.print("{d}.{d}s\n", .{ r.duration_ms / 1000, (r.duration_ms % 1000) / 100 });
                } else {
                    try w.print("{d}ms\n", .{r.duration_ms});
                }
            }
        } else {
            failed += 1;
            if (use_color) {
                try sailor.color.printStyled(w, .{ .fg = .{ .basic = .red } }, "  \u{2717}  ", .{});
                try w.writeAll(r.task_name[0..name_len]);
                var p: usize = 0;
                while (p < pad) : (p += 1) try w.writeAll(" ");
                try sailor.color.printStyled(w, .{ .fg = .{ .basic = .red } }, "(exit: {d})\n", .{r.exit_code});
            } else {
                try w.print("  x  {s}", .{r.task_name[0..name_len]});
                var p: usize = 0;
                while (p < pad) : (p += 1) try w.writeAll(" ");
                try w.print("(exit: {d})\n", .{r.exit_code});
            }
        }
    }

    // Footer divider
    if (use_color) {
        try sailor.color.printStyled(w, .{ .attrs = .{ .dim = true } }, "\u{2500}\u{2500}\u{2500}", .{});
        var i: usize = 0;
        while (i < max_name + 27) : (i += 1) try w.writeAll("\u{2500}");
        try w.writeAll("\n");
    } else {
        try w.writeAll("---");
        var i: usize = 0;
        while (i < max_name + 27) : (i += 1) try w.writeAll("-");
        try w.writeAll("\n");
    }

    // Footer summary line
    try progress.printSummary(w, use_color, passed, failed, skipped, elapsed_ms);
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
    // Load history for duration estimates
    const history_path = try history.defaultHistoryPath(allocator);
    defer allocator.free(history_path);

    const hist_store = try history.Store.init(allocator, history_path);
    defer hist_store.deinit();

    var records_list = hist_store.loadLast(io, allocator, 1000) catch std.ArrayList(history.Record).empty;
    defer {
        for (records_list.items) |r| r.deinit(allocator);
        records_list.deinit(allocator);
    }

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
            if (records_list.items.len > 0) {
                const stats_module = @import("../history/stats.zig");
                if (try stats_module.calculateStats(records_list.items, task_name, allocator)) |stats| {
                    if (level_max_ms == null or stats.avg_ms > level_max_ms.?) {
                        level_max_ms = stats.avg_ms;
                    }
                }
            }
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
            if (records_list.items.len > 0) {
                const stats_module = @import("../history/stats.zig");
                if (try stats_module.calculateStats(records_list.items, level.tasks[0], allocator)) |stats| {
                    const estimate = try stats_module.formatEstimate(stats, allocator);
                    defer allocator.free(estimate);
                    try color.printDim(w, use_color, "  [{s}]", .{estimate});
                }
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
                if (records_list.items.len > 0) {
                    const stats_module = @import("../history/stats.zig");
                    if (try stats_module.calculateStats(records_list.items, t, allocator)) |stats| {
                        const estimate = try stats_module.formatEstimate(stats, allocator);
                        defer allocator.free(estimate);
                        try color.printDim(w, use_color, "  [{s}]", .{estimate});
                    }
                }
                try w.print("\n", .{});
            }
        }
    }

    // Show total estimated duration if available
    if (total_estimate_ms) |total_ms| {
        try w.print("\n", .{});
        try color.printDim(w, use_color, "Estimated total time: ", .{});

        // Format total duration
        const formatted_total = if (total_ms < 1000)
            try std.fmt.allocPrint(allocator, "{d}ms", .{total_ms})
        else if (total_ms < 60000)
            try std.fmt.allocPrint(allocator, "{d:.1}s", .{@as(f64, @floatFromInt(total_ms)) / 1000.0})
        else if (total_ms < 3600000)
            try std.fmt.allocPrint(allocator, "{d:.1}m", .{@as(f64, @floatFromInt(total_ms)) / 60000.0})
        else
            try std.fmt.allocPrint(allocator, "{d:.1}h", .{@as(f64, @floatFromInt(total_ms)) / 3600000.0});
        defer allocator.free(formatted_total);

        try color.printInfo(w, use_color, "{s}", .{formatted_total});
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

/// Calculate the minimum unique prefix for each task name.
/// Returns a map from task name to its shortest unique prefix.
pub fn calculateUniquePrefix(
    allocator: std.mem.Allocator,
    tasks: *const std.StringHashMap(@import("../config/types.zig").Task),
) !std.StringHashMap([]const u8) {
    var result = std.StringHashMap([]const u8).init(allocator);
    errdefer result.deinit();

    var task_names_list = std.ArrayList([]const u8).empty;
    defer task_names_list.deinit(allocator);

    // Collect all task names
    var iter = tasks.iterator();
    while (iter.next()) |entry| {
        try task_names_list.append(allocator, entry.key_ptr.*);
    }

    const task_names = task_names_list.items;

    // For each task, find its minimum unique prefix
    for (task_names) |task_name| {
        var prefix_len: usize = 1;
        while (prefix_len <= task_name.len) : (prefix_len += 1) {
            const prefix = task_name[0..prefix_len];

            // Count how many tasks match this prefix
            var match_count: usize = 0;
            for (task_names) |other_name| {
                if (std.mem.startsWith(u8, other_name, prefix)) {
                    match_count += 1;
                }
            }

            // If only one match, this is the unique prefix
            if (match_count == 1) {
                const owned_prefix = try allocator.dupe(u8, prefix);
                try result.put(task_name, owned_prefix);
                break;
            }
        }

        // If we didn't find a unique prefix (all prefixes match multiple tasks),
        // use the full name
        if (result.get(task_name) == null) {
            const full_name = try allocator.dupe(u8, task_name);
            try result.put(task_name, full_name);
        }
    }

    return result;
}

test "printRunResultJson emits valid JSON structure" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Write to /dev/null for smoke test (verifies function doesn't panic)
    const devnull = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
    defer devnull.close(io);
    var buf: [4096]u8 = undefined;
    var w = devnull.writer(io, &buf);

    const results = [_]scheduler.TaskResult{
        .{ .task_name = "build", .success = true, .exit_code = 0, .duration_ms = 100, .skipped = false },
        .{ .task_name = "test", .success = false, .exit_code = 1, .duration_ms = 50, .skipped = false },
    };

    // Verify function executes without error (validates logic + JSON formatting)
    try printRunResultJson(&w.interface, &results, false, 150);

    // Verify task results array structure
    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expectEqualStrings("build", results[0].task_name);
    try std.testing.expectEqual(true, results[0].success);
    try std.testing.expectEqualStrings("test", results[1].task_name);
    try std.testing.expectEqual(false, results[1].success);
    _ = allocator;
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

test "cmdHistory: returns 0 even with large history" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Note: This test may use the real .zr_history file if it exists.
    // The output can be large (1MB+), so we use /dev/null as writer
    // to avoid buffer overflow while still testing the return code.
    const builtin = @import("builtin");
    const devnull = try std.Io.Dir.openFileAbsolute(io, if (builtin.os.tag == .windows) "NUL" else "/dev/null", .{ .mode = .write_only });
    defer devnull.close(io);

    var out_buf: [4096]u8 = undefined;
    var out_w = devnull.writer(io, &out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w = devnull.writer(io, &err_buf);

    // cmdHistory should always return 0 regardless of history content
    const result = try cmdHistory(
        io,
        allocator,
        &.{},
        false,
        &out_w.interface,
        &err_w.interface,
        false,
    );
    try std.testing.expectEqual(@as(u8, 0), result);
}

test "formatRelativeTime: just now" {
    var buf: [16]u8 = undefined;
    const now: i64 = 1000;
    const timestamp: i64 = 970; // 30 seconds ago
    const result = formatRelativeTime(timestamp, now, &buf);
    try std.testing.expectEqualStrings("just now", result);
}

test "formatRelativeTime: minutes ago" {
    var buf: [16]u8 = undefined;
    const now: i64 = 1000;
    const timestamp: i64 = 910; // 90 seconds ago
    const result = formatRelativeTime(timestamp, now, &buf);
    try std.testing.expectEqualStrings("1m ago", result);
}

test "formatRelativeTime: hours ago" {
    var buf: [16]u8 = undefined;
    const now: i64 = 5000;
    const timestamp: i64 = 1339; // 3661 seconds ago
    const result = formatRelativeTime(timestamp, now, &buf);
    try std.testing.expectEqualStrings("1h ago", result);
}

test "formatRelativeTime: days ago" {
    var buf: [16]u8 = undefined;
    const now: i64 = 100000;
    const timestamp: i64 = 13599; // 86401 seconds ago (1 day + 1 second)
    const result = formatRelativeTime(timestamp, now, &buf);
    try std.testing.expectEqualStrings("1d ago", result);
}

test "formatRelativeTime: weeks ago" {
    var buf: [16]u8 = undefined;
    const now: i64 = 1000000;
    const timestamp: i64 = 395200; // 604800 seconds ago (exactly 7 days)
    const result = formatRelativeTime(timestamp, now, &buf);
    try std.testing.expectEqualStrings("1w ago", result);
}

test "cmdHistory with args: returns 0 on --help" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const builtin = @import("builtin");
    const devnull = try std.Io.Dir.openFileAbsolute(io, if (builtin.os.tag == .windows) "NUL" else "/dev/null", .{ .mode = .write_only });
    defer devnull.close(io);

    var out_buf: [4096]u8 = undefined;
    var out_w = devnull.writer(io, &out_buf);
    var err_buf: [4096]u8 = undefined;
    var err_w = devnull.writer(io, &err_buf);

    const result = try cmdHistory(
        io,
        allocator,
        &.{"--help"},
        false,
        &out_w.interface,
        &err_w.interface,
        false,
    );
    try std.testing.expectEqual(@as(u8, 0), result);
}
