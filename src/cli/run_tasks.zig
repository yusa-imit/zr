//! One run of `zr run`: finds out what its tasks need, runs them with the hooks around them, and
//! tells how it went.

const std = @import("std");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const env_cmd = @import("env.zig");
const env_file = @import("../config/env_file.zig");
const history = @import("../history/store.zig");
const junit = @import("junit.zig");
const last_failures = @import("last_failures.zig");
const loader = @import("../config/loader.zig");
const printSummary = @import("../output/progress.zig").printSummary;
const run_answers = @import("run_answers.zig");
const run_cmd = @import("run.zig");
const run_preview = @import("run_preview.zig");
const scheduler = @import("../exec/scheduler.zig");
const RunOptions = @import("run_options.zig").RunOptions;
const TaskContext = @import("../exec/task_context.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Names = []const []const u8;
const Outputs = std.StringHashMap([]const u8);

/// Tasks that start together, and what `zr run` calls them.
pub const Group = struct { word: []const u8, names: Names };

/// Runs the tasks of one group after the other. Returns the code with which zr ends.
pub fn run(
    io: Io,
    gpa: Allocator,
    config: *loader.Config,
    groups: []const Group,
    options: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    if (options.as_json and (options.show_env or options.is_dry)) {
        const option = if (options.show_env) "--show-env" else "--dry-run";
        const text = "run: there is no JSON for {s}\n\n  Hint: zr explain <task> --json\n";
        try color.printError(ew, options.use_color, text, .{option});
        return 1;
    }
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const names = try arena.alloc(Names, groups.len);
    const words = try arena.alloc([]const u8, groups.len);
    for (groups, names, words) |group, *of_group, *word| {
        of_group.* = group.names;
        word.* = group.word;
    }
    const asks_on = if (options.as_json) ew else w;
    const answers =
        try run_answers.collect(io, arena, config, names, options, asks_on, ew) orelse return 1;
    var one: Run = .{
        .io = io,
        .gpa = gpa,
        .arena = arena,
        .config = config,
        .options = options,
        .names = try std.mem.concat(arena, []const u8, names),
        .title = try std.mem.join(arena, ",", words),
        .answers = &answers,
        .w = w,
        .ew = ew,
    };
    if (options.show_env) if (!try one.printEnv()) return 1;
    if (options.is_dry) {
        run_preview.print(io, arena, config, &answers, options, w) catch |err|
            return one.explain(err);
        return 0;
    }
    return one.run();
}

const Run = struct {
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    config: *loader.Config,
    options: *const RunOptions,
    names: Names,
    title: []const u8,
    answers: *const run_answers.Answers,
    w: *Io.Writer,
    ew: *Io.Writer,

    fn run(self: *Run) !u8 {
        const options = self.options;
        const env = try self.readEnv();
        if (!try self.runHook("before_all", self.config.settings.before_all)) return 1;

        var outputs: Outputs = .init(self.gpa);
        defer {
            var each = outputs.iterator();
            while (each.next()) |output| {
                self.gpa.free(output.key_ptr.*);
                self.gpa.free(output.value_ptr.*);
            }
            outputs.deinit();
        }
        const skipped = [_]Names{ options.skip.items, self.answers.refused };
        const start = Io.Timestamp.now(self.io, .real);
        try common.showSoFar(self.w, self.ew);
        var result = scheduler.runSteps(self.io, self.gpa, self.config, self.answers.steps, .{
            .max_jobs = self.jobs(),
            .keeps_stdout_clean = self.options.as_json,
            .use_color = options.use_color,
            .filter_options = options.filter,
            .silent_override = options.silent,
            .force_run = options.force,
            .skip_tasks = try std.mem.concat(self.arena, []const u8, &skipped),
            .notify_override = options.notify,
            .only_mode = options.only,
            .keep_going = self.names.len > 1 and !options.fail_fast,
            .task_outputs = &outputs,
            .default_timeout_ms = self.timeout(),
            .extra_env = env,
            .project_root = std.fs.path.dirname(options.config_path),
            .output_on_failure = options.output_on_failure,
        }) catch |err| return self.explain(err);
        defer result.deinit(self.gpa);
        const elapsed: u64 =
            @intCast(@max(0, start.durationTo(.now(self.io, .real)).toMilliseconds()));

        try self.report(&result, elapsed, &outputs);
        // The tasks have run, also if nobody can write that down.
        self.note(&result, elapsed) catch |err| {
            const text = "run: this run can't be noted: {t}\n";
            try color.printWarning(self.ew, options.use_color, text, .{err});
        };
        const settings = &self.config.settings;
        if (result.total_success) {
            _ = try self.runHook("on_success", settings.on_success);
        } else {
            _ = try self.runHook("on_error", settings.on_error);
        }
        _ = try self.runHook("after_all", settings.after_all);
        return if (result.total_success) 0 else 1;
    }

    fn jobs(self: *const Run) u32 {
        if (self.options.max_jobs != 0) return self.options.max_jobs;
        return self.config.settings.jobs orelse 0;
    }

    fn timeout(self: *const Run) ?u64 {
        const seconds = self.config.settings.default_timeout orelse return null;
        return seconds * 1000;
    }

    /// Says why the tasks could not start.
    fn explain(self: *Run, err: anytype) !u8 {
        const use_color = self.options.use_color;
        const names = self.names;
        const ew = self.ew;
        try common.explainFailure(self.io, self.gpa, self.config, names, err, "run", ew, use_color);
        return 1;
    }

    /// Runs the tasks that `[settings]` has for a moment of each run, and says whether they passed.
    fn runHook(self: *Run, comptime moment: []const u8, tasks: ?Names) !bool {
        const names = tasks orelse return true;
        if (names.len == 0) return true;
        const use_color = self.options.use_color;
        if (!self.options.as_json) {
            try color.printDim(self.w, use_color, "⟳ Running " ++ moment ++ " hooks...\n", .{});
        }
        try common.showSoFar(self.w, self.ew);
        var result = scheduler.run(self.io, self.gpa, self.config, names, .{
            .max_jobs = self.jobs(),
            .keeps_stdout_clean = self.options.as_json,
            .use_color = use_color,
            .default_timeout_ms = self.timeout(),
            .project_root = std.fs.path.dirname(self.options.config_path),
        }) catch |err| {
            const text = "run: the tasks of " ++ moment ++ " can't start: {t}\n";
            try color.printError(self.ew, use_color, text, .{err});
            return false;
        };
        defer result.deinit(self.gpa);
        if (result.total_success) return true;
        const text = "run: a task of " ++ moment ++ " has failed\n";
        try color.printError(self.ew, use_color, text, .{});
        return false;
    }

    /// The variables of `--env-file`, and then those of `--env`, which win.
    fn readEnv(self: *Run) !?[][2][]const u8 {
        var env: std.ArrayList([2][]const u8) = .empty;
        for (self.options.env_files.items) |path| {
            const pairs = env_file.read(self.io, self.arena, path) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.FileNotFound => {
                    try self.ew.print("Warning: env file not found: {s}\n", .{path});
                    continue;
                },
                else => {
                    try self.ew.print("Warning: env file {s}: {t}\n", .{ path, err });
                    continue;
                },
            };
            try env.appendSlice(self.arena, pairs);
        }
        var variables = self.options.env.iterator();
        while (variables.next()) |variable| {
            try env.append(self.arena, .{ variable.key_ptr.*, variable.value_ptr.* });
        }
        return if (env.items.len > 0) env.items else null;
    }

    /// Shows the variables of each task. False if one can't run with them.
    fn printEnv(self: *Run) !bool {
        const config = self.config;
        const command: env_cmd.Command =
            .of(self.io, self.gpa, self.options, self.w, self.ew);
        const run_env = try self.readEnv() orelse &.{};
        for (self.answers.steps) |step| for (step.names) |name| {
            const context: TaskContext = .{
                .config = config,
                .task = config.tasks.getPtr(name).?,
                .root = std.fs.path.dirname(self.options.config_path) orelse ".",
                .values = .{ .params = step.params, .vars = &config.vars },
                .run_env = run_env,
            };
            if (!try env_cmd.printTask(command, self.arena, &context, false)) return false;
            if (!self.options.is_dry) try self.w.writeByte('\n');
        };
        return true;
    }

    fn report(
        self: *Run,
        result: *const scheduler.ScheduleResult,
        elapsed: u64,
        outputs: *const Outputs,
    ) !void {
        const options = self.options;
        const results = result.results.items;
        if (options.as_json) {
            try run_cmd.printRunResultJson(self.w, results, result.total_success, elapsed);
        } else {
            try self.printResults(results, elapsed);
        }
        if (options.fail_fast and self.names.len > 1) for (results) |one| {
            if (one.success) continue;
            const text = "run: Task '{s}' failed — stopping (--fail-fast)\n";
            try color.printError(self.ew, options.use_color, text, .{one.task_name});
        };
        if (options.show_outputs and outputs.count() > 0) {
            try color.printDim(self.w, options.use_color, "\nCaptured outputs:\n", .{});
            var each = outputs.iterator();
            while (each.next()) |output| {
                try color.printDim(self.w, options.use_color, "  {s}: ", .{output.key_ptr.*});
                try self.w.print("{s}\n", .{output.value_ptr.*});
            }
        }
        if (options.junit) |path| {
            junit.writeJunitXml(self.io, self.gpa, path, self.title, results, elapsed) catch |err| {
                const text = "run: Failed to write JUnit XML to '{s}': {}\n";
                try color.printError(self.ew, options.use_color, text, .{ path, err });
            };
        }
        if (options.summary and !options.as_json) {
            try run_cmd.printRunSummaryTable(self.w, options.use_color, results, elapsed);
        }
    }

    fn printResults(self: *Run, results: []const scheduler.TaskResult, elapsed: u64) !void {
        const use_color = self.options.use_color;
        // Failures go to stderr, where they are to be seen with --quiet too.
        var passed: usize = 0;
        var failed: usize = 0;
        for (results) |one| {
            if (one.success) {
                if (one.skipped) continue;
                passed += 1;
                try color.printSuccess(self.w, use_color, "{s} ", .{one.task_name});
                try color.printDim(self.w, use_color, "({d}ms)\n", .{one.duration_ms});
                continue;
            }
            try color.printError(self.ew, use_color, "{s} ", .{one.task_name});
            if (one.skipped) {
                const text = "(not run, because a task that it needs has failed)\n";
                try color.printDim(self.ew, use_color, text, .{});
            } else {
                failed += 1;
                try color.printDim(self.ew, use_color, "(exit: {d})\n", .{one.exit_code});
            }
        }
        const skipped = results.len - passed - failed;
        if (results.len > 1) {
            try printSummary(self.w, use_color, passed, failed, skipped, elapsed);
        }
    }

    /// Writes down what has run, for `zr history` and `--retry-failed`.
    fn note(self: *Run, result: *const scheduler.ScheduleResult, elapsed: u64) !void {
        const results = result.results.items;
        const failed = if (result.total_success) &.{} else results;
        try last_failures.save(self.io, self.arena, self.options.config_path, failed);
        var retries: u32 = 0;
        for (results) |one| retries += one.retry_count;
        const tags = self.options.tags_added.items;
        const joined = if (tags.len > 0) try std.mem.join(self.arena, ",", tags) else null;
        const store: history.Store = try .init(self.arena, history.PATH);
        try store.append(self.io, .{
            .timestamp = Io.Timestamp.now(self.io, .real).toSeconds(),
            .task_name = self.title,
            .success = result.total_success,
            .duration_ms = elapsed,
            .task_count = @intCast(results.len),
            .retry_count = retries,
            .runtime_tags = joined,
            .params = try self.givenValues(),
        });
    }

    /// The values that the user has given, but for the answers to secret questions.
    fn givenValues(self: *Run) error{OutOfMemory}!?[]const u8 {
        var pairs: std.ArrayList([2][]const u8) = .empty;
        var values = self.answers.given.iterator();
        while (values.next()) |value| {
            if (self.config.isSecretInput(value.key_ptr.*)) continue;
            try pairs.append(self.arena, .{ value.key_ptr.*, value.value_ptr.* });
        }
        std.mem.sort([2][]const u8, pairs.items, {}, struct {
            fn lessThan(_: void, a: [2][]const u8, b: [2][]const u8) bool {
                return std.mem.lessThan(u8, a[0], b[0]);
            }
        }.lessThan);
        return history.joinParams(self.arena, pairs.items);
    }
};
