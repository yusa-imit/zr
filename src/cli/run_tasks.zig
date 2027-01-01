//! One run of `zr run`: finds out what its tasks need, runs them with the hooks around them, and
//! tells how it went.

const std = @import("std");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const env_cmd = @import("env.zig");
const history = @import("../history/store.zig");
const last_failures = @import("last_failures.zig");
const loader = @import("../config/loader.zig");
const run_answers = @import("run_answers.zig");
const run_preview = @import("run_preview.zig");
const scheduler = @import("../exec/scheduler.zig");
const stdx = @import("../stdx.zig");
const RunOptions = @import("run_options.zig").RunOptions;
const Report = @import("run_report.zig");
const task_output = @import("../exec/task_output.zig");
const TaskContext = @import("../exec/task_context.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Names = []const []const u8;
const Outputs = scheduler.Outputs;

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
    const wanted = try arena.alloc(run_answers.Group, groups.len);
    const words = try arena.alloc([]const u8, groups.len);
    var names: std.ArrayList([]const u8) = .empty;
    for (groups, wanted, words) |group, *of_group, *word| {
        of_group.* = .{ .names = group.names };
        word.* = group.word;
        try names.appendSlice(arena, group.names);
    }
    const asks_on = if (options.as_json) ew else w;
    const answers = try run_answers.collect(
        io,
        arena,
        config,
        wanted,
        options,
        "run",
        asks_on,
        ew,
    ) orelse return 1;
    var one: Run = .{
        .io = io,
        .gpa = gpa,
        .arena = arena,
        .config = config,
        .options = options,
        .names = names.items,
        .title = try std.mem.join(arena, ",", words),
        .answers = &answers,
        .w = w,
        .ew = ew,
    };
    if (options.show_env) if (!try one.printEnv()) return 1;
    if (options.is_dry) {
        run_preview.print(io, arena, config, &answers, options, w) catch |err|
            return one.explain("run", one.names, err);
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
        if (!try self.runHook("before_all", self.config.settings.before_all)) return 1;

        var outputs: Outputs = .init(self.gpa);
        defer scheduler.freeOutputs(&outputs);
        var run_options = try self.answers.schedulerOptions(self.arena, self.config, options);
        run_options.notify_override = options.notify;
        run_options.only_mode = options.only;
        run_options.keep_going = self.names.len > 1 and !options.fail_fast;
        run_options.task_outputs = &outputs;
        const steps = self.answers.steps;
        const start = Io.Timestamp.now(self.io, .real);
        try common.showSoFar(self.w, self.ew);
        const started = scheduler.runSteps(self.io, self.gpa, self.config, steps, run_options);
        var result = started catch |err|
            return self.explain("run", self.names, err);
        defer result.deinit(self.gpa);
        const settings = &self.config.settings;
        if (result.was_ended) {
            // That is no failure, but what the run leaves behind has to go.
            _ = try self.runHook("after_all", settings.after_all);
            return 1;
        }
        const elapsed: u64 =
            @intCast(@max(0, start.durationTo(.now(self.io, .real)).toMilliseconds()));

        try self.report(&result, elapsed, &outputs);
        // The tasks have run, also if nobody can write that down.
        self.note(&result, elapsed) catch |err| {
            const text = "run: this run can't be noted: {t}\n";
            try color.printWarning(self.ew, options.use_color, text, .{err});
        };
        if (result.total_success) {
            _ = try self.runHook("on_success", settings.on_success);
        } else {
            _ = try self.runHook("on_error", settings.on_error);
        }
        _ = try self.runHook("after_all", settings.after_all);
        return if (result.total_success) 0 else 1;
    }

    /// Says why the tasks called `names` could not start.
    fn explain(self: *Run, where: []const u8, names: Names, err: anyerror) !u8 {
        const use_color = self.options.use_color;
        const ew = self.ew;
        const config = self.config;
        try common.explainFailure(self.io, self.gpa, config, names, err, where, ew, use_color);
        return 1;
    }

    /// Runs the tasks that `[settings]` has for a moment of each run, and says whether they passed.
    fn runHook(self: *Run, comptime moment: []const u8, tasks: ?Names) !bool {
        const names = tasks orelse return true;
        if (names.len == 0) return true;
        const is_first = comptime std.mem.eql(u8, moment, "before_all");
        const use_color = self.options.use_color;
        if (!self.options.as_json) {
            try color.printDim(self.w, use_color, "⟳ Running " ++ moment ++ " hooks...\n", .{});
        }
        const where = "run: " ++ moment;
        const answers = try self.askForHook(where, names) orelse return false;
        try common.showSoFar(self.w, self.ew);
        const run_options = try answers.schedulerOptions(self.arena, self.config, self.options);
        const started =
            scheduler.runSteps(self.io, self.gpa, self.config, answers.steps, run_options);
        var result = started catch |err| {
            _ = try self.explain(where, names, err);
            return false;
        };
        defer result.deinit(self.gpa);
        if (result.was_ended) return false;
        const problem = if (!result.total_success)
            "a task of " ++ moment ++ " has failed"
        else if (is_first and answers.refused.len > 0)
            "nothing runs without a yes to the tasks of " ++ moment
        else
            return true;
        try color.printError(self.ew, use_color, "run: {s}\n", .{problem});
        return false;
    }

    /// What `tasks` need to know. The parameters that are given are for the tasks of the run.
    fn askForHook(self: *Run, where: []const u8, tasks: Names) !?run_answers.Answers {
        var options = self.options.*;
        options.params = .empty;
        options.values = .empty;
        options.only = false;
        options.are_inputs_shared = true;
        const groups = [_]run_answers.Group{.{ .names = tasks }};
        const w = if (options.as_json) self.ew else self.w;
        return run_answers.collect(
            self.io,
            self.arena,
            self.config,
            &groups,
            &options,
            where,
            w,
            self.ew,
        );
    }

    /// Shows the variables of each task. False if one can't run with them.
    fn printEnv(self: *Run) !bool {
        const config = self.config;
        const command: env_cmd.Command =
            .of(self.io, self.gpa, self.options, self.w, self.ew);
        for (self.answers.steps) |step| for (step.names) |name| {
            const context: TaskContext = .{
                .config = config,
                .task = config.tasks.getPtr(name).?,
                .root = common.folderOf(self.options.config_path),
                .values = .{ .params = step.params, .vars = &config.vars, .env = step.env },
                .run_env = step.env,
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
        const about: Report = .{
            .results = results,
            .is_success = result.total_success,
            .elapsed_ms = elapsed,
        };
        if (options.as_json) {
            try about.writeJson(self.w);
        } else {
            try about.printLines("", self.w, self.ew, options.use_color);
        }
        const left_out = try self.leftOut(results);
        if (options.fail_fast and left_out.len > 0) {
            const text = "run: --fail-fast has left out {s}\n";
            const list = try std.mem.join(self.arena, ", ", left_out);
            try color.printError(self.ew, options.use_color, text, .{list});
        }
        if (options.show_outputs and outputs.count() > 0) {
            try color.printDim(self.w, options.use_color, "\nCaptured outputs:\n", .{});
            for (try stdx.sortedKeys(self.arena, outputs.*)) |name| {
                try color.printDim(self.w, options.use_color, "  {s}: ", .{name});
                const output = outputs.get(name).?;
                const text = try task_output.hidden(self.arena, output.text, output.secrets);
                try self.w.print("{s}\n", .{text});
            }
        }
        if (options.junit) |path| {
            self.writeXml(&about, path) catch |err| {
                const text = "run: Failed to write JUnit XML to '{s}': {}\n";
                try color.printError(self.ew, options.use_color, text, .{ path, err });
            };
        }
        if (options.summary and !options.as_json) {
            try about.printTable(self.w, options.use_color);
        }
    }

    /// The wanted tasks that did not get their turn because another one has failed.
    fn leftOut(self: *Run, results: []const scheduler.TaskResult) error{OutOfMemory}!Names {
        var names: std.ArrayList([]const u8) = .empty;
        for (self.names) |name| {
            for (results) |result| {
                if (std.mem.eql(u8, result.task_name, name)) break;
            } else try names.append(self.arena, name);
        }
        return names.items;
    }

    fn writeXml(self: *Run, about: *const Report, path: []const u8) !void {
        const file = try Io.Dir.cwd().createFile(self.io, path, .{});
        defer file.close(self.io);
        var buffer: [4096]u8 = undefined;
        var writer = file.writerStreaming(self.io, &buffer);
        try about.writeXml(&writer.interface, self.title);
        try writer.interface.flush();
    }

    /// Writes down what has run, for `zr history` and `--retry-failed`.
    fn note(self: *Run, result: *const scheduler.ScheduleResult, elapsed: u64) !void {
        const results = result.results.items;
        var failed: std.ArrayList([]const u8) = .empty;
        for (results) |one| {
            const task = self.config.tasks.getPtr(one.task_name).?;
            if (one.success or task.allow_failure) continue;
            try failed.append(self.arena, one.task_name);
        }
        try failed.appendSlice(self.arena, try self.leftOut(results));
        try last_failures.save(self.io, self.arena, self.options.config_path, failed.items);
        var retries: u32 = 0;
        for (results) |one| retries += one.retry_count;
        const tags = self.options.tags_added.items;
        try history.append(self.io, self.arena, &.{
            .timestamp = Io.Timestamp.now(self.io, .real).toSeconds(),
            .task_name = self.title,
            .success = result.total_success,
            .duration_ms = elapsed,
            .task_count = @intCast(results.len),
            .retry_count = retries,
            .runtime_tags = try std.mem.join(self.arena, ",", tags),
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
