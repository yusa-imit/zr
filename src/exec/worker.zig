//! Runs one task: its hooks, its command and the retries, and what becomes of its output.

const std = @import("std");
const cache = @import("cache.zig");
const expr = @import("../config/expr.zig");
const notification = @import("notification.zig");
const owned = @import("../config/owned.zig");
const placeholders = @import("../config/placeholders.zig");
const process = @import("process.zig");
const task_env = @import("../config/task_env.zig");
const task_output = @import("task_output.zig");
const types = @import("../config/types.zig");
const uptodate = @import("uptodate.zig");
const Options = @import("scheduler.zig").SchedulerConfig;
const Output = @import("scheduler.zig").Output;
const TaskContext = @import("task_context.zig");
const TaskOutput = task_output.TaskOutput;

const Allocator = std.mem.Allocator;
const Names = []const []const u8;
const Pair = [2][]const u8;

const Worker = @This();

shared: *Shared,
arena: Allocator,
context: TaskContext,
/// The tasks that it needs.
needs: Names,
variables: task_env.Variables = .empty,
/// `variables` for a process.
env: []const Pair = &.{},
/// The texts to hide in what the task and its hooks print.
secrets: []const []const u8 = &.{},

/// Why a task did not run.
pub const Skipped = enum {
    /// By an option, or because nobody has said yes.
    left_out,
    condition,
    skip_if,
    up_to_date,
    cached,
    /// The only one without `success`.
    blocked,

    pub fn text(self: Skipped) []const u8 {
        return switch (self) {
            .left_out => "left out",
            .condition => "its condition is false",
            .skip_if => "its skip_if is true",
            .up_to_date => "up to date",
            .cached => "from the cache",
            .blocked => "not run, because a task that it needs has failed",
        };
    }
};

pub const TaskResult = struct {
    task_name: []const u8,
    success: bool = false,
    exit_code: u8 = 0,
    duration_ms: u64 = 0,
    skipped: ?Skipped = null,
    /// Whether the task was stopped after its timeout.
    has_timed_out: bool = false,
    /// Number of retry attempts (0 if succeeded on first try).
    retry_count: u32 = 0,
};

/// How many retries all tasks of a run have together.
pub const Budget = struct {
    left: std.atomic.Value(u32),

    pub fn init(count: u32) Budget {
        return .{ .left = .init(count) };
    }

    /// False if none is left.
    fn take(self: *Budget) bool {
        var left = self.left.load(.monotonic);
        while (left > 0) {
            left = self.left.cmpxchgWeak(left, left - 1, .monotonic, .monotonic) orelse return true;
        }
        return false;
    }
};

/// `Refused` is for a task that can't run. The worker has said why.
const Error = error{ OutOfMemory, Refused };

/// What the tasks of a run have in common.
pub const Shared = struct {
    io: std.Io,
    gpa: Allocator,
    options: *const Options,
    results: *std.ArrayList(TaskResult),
    /// For `results`, `news` and `options.task_outputs`.
    mutex: std.Io.Mutex = .init,
    has_failed: std.atomic.Value(bool) = .init(false),
    /// The tasks that had something to do. What needs one of them has something to do too.
    news: std.StringHashMap(void),
    retry_budget: ?Budget,

    /// Adds the result of `task`. Without memory for it the run has failed.
    pub fn note(shared: *Shared, task: *const types.Task, result: TaskResult, is_news: bool) void {
        if (!result.success and result.skipped == null and !task.allow_failure) {
            shared.has_failed.store(true, .release);
        }
        shared.add(task, result, is_news) catch shared.has_failed.store(true, .release);
    }

    fn add(
        shared: *Shared,
        task: *const types.Task,
        result: TaskResult,
        is_news: bool,
    ) error{OutOfMemory}!void {
        var own = result;
        own.task_name = try shared.gpa.dupe(u8, task.name);
        errdefer shared.gpa.free(own.task_name);
        shared.mutex.lockUncancelable(shared.io);
        defer shared.mutex.unlock(shared.io);
        if (is_news) try shared.news.put(task.name, {});
        try shared.results.append(shared.gpa, own);
    }

    /// Whether `condition` holds. Beside `facts` it sees what ran before this run and the tasks
    /// that this run has finished.
    pub fn isTrue(
        shared: *Shared,
        condition: []const u8,
        facts: expr.Facts,
    ) error{OutOfMemory}!bool {
        var state: expr.RuntimeState = .init(shared.gpa);
        defer state.deinit();
        if (shared.options.ran_before) |before| {
            var stages = before.stages.iterator();
            while (stages.next()) |stage| try state.stages.put(stage.key_ptr.*, stage.value_ptr.*);
            var tasks = before.tasks.iterator();
            while (tasks.next()) |task| try state.tasks.put(task.key_ptr.*, task.value_ptr.*);
        }
        {
            // The names stay where they are while the list grows, so the state can point at them.
            shared.mutex.lockUncancelable(shared.io);
            defer shared.mutex.unlock(shared.io);
            for (shared.results.items) |result| {
                try state.tasks.put(result.task_name, .{
                    .success = result.success,
                    .duration_ms = result.duration_ms,
                });
            }
        }
        var all = facts;
        all.state = &state;
        return expr.holds(shared.io, shared.gpa, condition, &all);
    }
};

/// Runs the task of `context`, which needs the tasks `needs`, and notes its result.
pub fn run(shared: *Shared, context: TaskContext, needs: Names) void {
    var arena: std.heap.ArenaAllocator = .init(shared.gpa);
    defer arena.deinit();
    var worker: Worker =
        .{ .shared = shared, .arena = arena.allocator(), .context = context, .needs = needs };
    worker.work() catch |err| {
        switch (err) {
            error.OutOfMemory => worker.tell("✗ [{s}]: there is not enough memory", .{}),
            error.Refused => {},
        }
        shared.note(context.task, .{ .task_name = context.task.name, .exit_code = 1 }, false);
    };
}

fn work(self: *Worker) Error!void {
    const task = self.context.task;
    try self.addOutputs();
    if (self.hasHookBefore()) {
        try self.readVariables(false);
        if (!try self.runHooks(.before, null)) return error.Refused;
    }
    // A hook may have written an `env_file`.
    try self.readVariables(true);
    const has_news = self.hasNews();
    if (!has_news and self.isUpToDate(try self.context.folder(self.arena))) {
        const result: TaskResult =
            .{ .task_name = task.name, .success = true, .skipped = .up_to_date };
        return self.finish(result, false);
    }
    // Without a command it only stands for the tasks that it needs.
    if (task.cmd.len == 0) {
        const result: TaskResult = .{ .task_name = task.name, .success = true };
        try self.runHooksAfter(&result);
        return self.finish(result, has_news);
    }

    const options = try self.outputOptions();
    var output: ?TaskOutput = if (options) |*one| try self.open(one) else null;
    defer if (output) |*one| one.deinit();
    const out = if (output) |*one| one else null;
    const slot = if (self.hasCache()) try self.findSlot() else null;
    if (!self.shared.options.force_run) if (slot) |*place| {
        if (try place.restore(out.?)) |hit| {
            if (task.share_output) try self.shareOutput(out.?);
            return self.finish(.{
                .task_name = task.name,
                .success = true,
                .duration_ms = hit.duration_ms,
                .skipped = .cached,
            }, hit.has_changed_files);
        }
    };
    const result = try self.runWithRetries(out);
    try self.runHooksAfter(&result);
    self.notify(&result);
    if (out) |one| try self.keepOutput(one, &result, if (slot) |*place| place else null);
    self.finish(result, true);
}

fn finish(self: *Worker, result: TaskResult, is_news: bool) void {
    self.shared.note(self.context.task, result, is_news);
}

/// Says something about the task, whose name is the first of the arguments.
fn tell(self: *const Worker, comptime text: []const u8, args: anytype) void {
    const all = .{self.context.task.name} ++ args;
    const line = std.fmt.allocPrint(self.arena, text ++ "\n", all) catch return;
    std.Io.File.stderr().writeStreamingAll(self.shared.io, line) catch {
        // Nobody listens.
    };
}

fn hasHookBefore(self: *const Worker) bool {
    for (self.context.task.hooks) |hook| if (hook.point == .before) return true;
    return false;
}

/// Adds what the tasks before this one have printed for it.
fn addOutputs(self: *Worker) error{OutOfMemory}!void {
    const arena = self.arena;
    const shared = self.shared;
    const all = shared.options.task_outputs orelse return;
    const outputs = try arena.create(placeholders.Map);
    outputs.* = .init(arena);
    var run_env: std.ArrayList(Pair) = .empty;
    try run_env.appendSlice(arena, self.context.run_env);
    var secrets: std.ArrayList([]const u8) = .empty;
    // Another task may add its own meanwhile.
    shared.mutex.lockUncancelable(shared.io);
    defer shared.mutex.unlock(shared.io);
    var each = all.iterator();
    while (each.next()) |output| {
        const text = try arena.dupe(u8, output.value_ptr.text);
        try secrets.appendSlice(arena, try owned.copy(arena, output.value_ptr.secrets));
        try outputs.put(try arena.dupe(u8, output.key_ptr.*), text);
        const name = try TaskContext.outputVariable(arena, output.key_ptr.*);
        try run_env.append(arena, .{ name, text });
    }
    self.context.values.outputs = outputs;
    self.context.run_env = run_env.items;
    self.context.secrets_before = secrets.items;
}

/// Hands what the task has printed to the tasks after it.
fn shareOutput(self: *Worker, output: *TaskOutput) error{OutOfMemory}!void {
    const shared = self.shared;
    const outputs = shared.options.task_outputs orelse return;
    const gpa = shared.gpa;
    const all = try output.text(.out);
    defer gpa.free(all);
    const text = std.mem.trimEnd(u8, all, " \t\r\n");
    var secrets: std.ArrayList([]const u8) = .empty;
    for (self.secrets) |secret| {
        if (std.mem.find(u8, text, secret) != null) try secrets.append(self.arena, secret);
    }
    const kept = try owned.copy(gpa, Output{ .text = text, .secrets = secrets.items });
    errdefer owned.free(gpa, kept);
    const name = try gpa.dupe(u8, self.context.task.name);
    errdefer gpa.free(name);
    shared.mutex.lockUncancelable(shared.io);
    defer shared.mutex.unlock(shared.io);
    try outputs.ensureUnusedCapacity(1);
    if (outputs.fetchRemove(name)) |old| {
        gpa.free(old.key);
        owned.free(gpa, old.value);
    }
    outputs.putAssumeCapacity(name, kept);
}

/// Finds out the variables of the task, and if `is_last`, whether those that it needs are there.
fn readVariables(self: *Worker, is_last: bool) Error!void {
    const arena = self.arena;
    const task = self.context.task;
    var problem: task_env.Problem = .{};
    self.variables = self.context.variables(self.shared.io, arena, &problem) catch |err| {
        switch (err) {
            error.OutOfMemory => |e| return e,
            error.CircularReference => {},
        }
        self.tellProblem(&problem);
        return error.Refused;
    };
    self.env = try task_env.pairsOf(arena, &self.variables);
    self.secrets = try self.context.secrets(arena, &self.variables);
    if (!is_last) return;
    self.tellProblem(&problem);
    const required = [_]struct { []const u8, ?Names }{
        .{ "environment variables", task.required_env },
        .{ "secrets", task.secrets },
    };
    for (required) |kind| {
        const names = try TaskContext.missing(arena, kind[1] orelse continue, &self.variables);
        if (names.len == 0) continue;
        const list = try std.mem.join(arena, "\n  - ", names);
        const text = "\n✗ [{s}]: Missing required {s}:\n  - {s}\n\n" ++
            "  Hint: Set them in your shell or add to .env file\n";
        self.tell(text, .{ kind[0], list });
        return error.Refused;
    }
}

fn tellProblem(self: *Worker, problem: *const task_env.Problem) void {
    const text = std.fmt.allocPrint(self.arena, "{f}", .{problem}) catch return;
    std.Io.File.stderr().writeStreamingAll(self.shared.io, text) catch {
        // Nobody listens.
    };
}

/// Whether one of the tasks that this one needs had something to do.
fn hasNews(self: *Worker) bool {
    const shared = self.shared;
    shared.mutex.lockUncancelable(shared.io);
    defer shared.mutex.unlock(shared.io);
    for (self.needs) |name| if (shared.news.contains(name)) return true;
    return false;
}

fn hasCache(self: *const Worker) bool {
    return self.context.task.cache and self.context.config.cache.enabled;
}

/// Whether what the task makes is newer than what it is made from. The cache looks at the contents.
fn isUpToDate(self: *Worker, folder: []const u8) bool {
    const task = self.context.task;
    if (self.shared.options.force_run or task.generates.len == 0) return false;
    if (self.hasCache() and task.sources.len > 0) return false;
    const io = self.shared.io;
    return uptodate.isUpToDate(io, self.arena, task.sources, task.generates, folder) catch false;
}

/// Where the result of the task is kept. Says why if it is not.
fn findSlot(self: *Worker) error{OutOfMemory}!?cache.Slot {
    const io = self.shared.io;
    const request = try self.context.cacheRequest(io, self.arena, &self.variables);
    const slot = cache.Slot.init(io, self.arena, request) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {
            self.tell("⚠ [{s}]: a source can't be read: {t}", .{err});
            return null;
        },
    };
    if (slot == null) {
        self.tell("⚠ [{s}]: `cache` has no effect, because `sources` names no file", .{});
    }
    return slot;
}

/// Whether what the task prints may be seen.
fn isVisible(self: *Worker) error{OutOfMemory}!bool {
    if (!self.shared.options.inherit_stdio) return false;
    const condition = self.context.task.output_if orelse return true;
    return self.shared.isTrue(condition, self.context.facts(self.env));
}

fn isQuiet(self: *const Worker) bool {
    const options = self.shared.options;
    const task = self.context.task;
    return options.silent_override or options.output_on_failure or task.silent or
        task.output_mode == .buffer;
}

/// What to do with the output of the task, or null if it has the terminal for itself.
fn outputOptions(self: *Worker) error{OutOfMemory}!?task_output.Options {
    const task = self.context.task;
    const options = self.shared.options;
    const is_quiet = self.isQuiet();
    const is_visible = try self.isVisible();
    const keeps = task.share_output or self.hasCache() or is_quiet or
        task.retry.needsOutput();
    const has_filter = options.filter_options.isEnabled();
    const is_gone = task.output_mode == .discard or task.output_file != null;
    const is_plain = !is_gone and !keeps and !has_filter and self.secrets.len == 0;
    if (is_plain and is_visible) return null;
    return .{
        .is_shown = is_visible and !is_quiet and !is_gone,
        .keeps_stdout_clean = options.keeps_stdout_clean,
        .filter = options.filter_options,
        .use_color = options.use_color,
        .file = if (task.output_file) |path| try self.context.path(self.arena, path) else null,
        .keeps = keeps,
        .secrets = self.secrets,
    };
}

fn open(self: *Worker, options: *const task_output.Options) Error!TaskOutput {
    const shared = self.shared;
    return TaskOutput.init(shared.io, shared.gpa, options.*) catch |err| {
        self.tell("✗ [{s}]: {s}: {t}", .{ options.file orelse "output", err });
        return error.Refused;
    };
}

/// Runs the command of the task, and again if it fails and may do so.
fn runWithRetries(self: *Worker, output: ?*TaskOutput) error{OutOfMemory}!TaskResult {
    const task = self.context.task;
    const shared = self.shared;
    const cmd = try self.context.command(self.arena);
    const folder = try self.context.folder(self.arena);
    const timeout_ms = task.timeout_ms orelse shared.options.default_timeout_ms;
    const retry = &task.retry;
    const seed = std.Io.Timestamp.now(shared.io, .real).toNanoseconds();
    var generator: std.Random.DefaultPrng = .init(@truncate(@abs(seed)));
    var result: TaskResult = .{ .task_name = task.name };
    while (true) : (result.retry_count += 1) {
        const ended = self.runProcess(cmd, folder, self.env, timeout_ms, output);
        result.success = ended.success;
        result.exit_code = ended.exit_code;
        result.duration_ms = ended.duration_ms;
        result.has_timed_out = ended.has_timed_out;
        if (ended.success or result.retry_count == retry.max orelse 0) return result;
        const text = if (retry.needsOutput()) try output.?.text(null) else "";
        defer if (retry.needsOutput()) shared.gpa.free(text);
        if (!retry.isWorthIt(ended.exit_code, text)) return result;
        if (shared.retry_budget) |*budget| if (!budget.take()) return result;
        const wait_ms = retry.waitMs(result.retry_count, generator.random());
        const wait: std.Io.Duration = .fromMilliseconds(std.math.lossyCast(i64, wait_ms));
        shared.io.sleep(wait, .awake) catch return result;
        if (output) |one| one.restart();
    }
}

/// Runs a command of the task or of a hook. Says why if it can't start or takes too long.
fn runProcess(
    self: *Worker,
    cmd: []const u8,
    folder: []const u8,
    env: []const Pair,
    timeout_ms: ?u64,
    output: ?*TaskOutput,
) process.ProcessResult {
    const io = self.shared.io;
    if (self.shared.options.shows_commands) {
        const text = std.mem.trimEnd(u8, cmd, "\n");
        // Without memory to hide the secrets, nothing of the command is shown.
        const shown = task_output.hidden(self.arena, text, self.secrets) catch "";
        self.tell("[{s}] $ {s}", .{shown});
    }
    const result = process.run(io, self.shared.gpa, .{
        .cmd = cmd,
        .cwd = folder,
        .env = env,
        .inherit_stdio = output == null,
        .keeps_stdout_clean = self.shared.options.keeps_stdout_clean,
        .timeout_ms = timeout_ms,
        .output_callback = if (output != null) TaskOutput.callback else null,
        .output_ctx = output,
    }) catch |err| {
        if (std.Io.Dir.cwd().access(io, folder, .{})) |_| {
            self.tell("✗ [{s}]: the command can't start: {t}", .{err});
        } else |reason| {
            self.tell("✗ [{s}]: the folder {s} can't be used: {t}", .{ folder, reason });
        }
        return .{ .exit_code = 1, .duration_ms = 0, .success = false };
    };
    if (result.has_timed_out) {
        const limit: std.Io.Duration = .fromMilliseconds(std.math.lossyCast(i64, timeout_ms.?));
        self.tell("✗ [{s}]: stopped after its timeout of {f}", .{limit});
    }
    return result;
}

fn runHooksAfter(self: *Worker, result: *const TaskResult) Error!void {
    _ = try self.runHooks(.after, result);
    if (result.has_timed_out) _ = try self.runHooks(.timeout, result);
    _ = try self.runHooks(if (result.success) .success else .failure, result);
}

/// Runs the hooks for `point`. False if one has failed that ends the task with it.
fn runHooks(self: *Worker, point: types.HookPoint, result: ?*const TaskResult) Error!bool {
    for (self.context.task.hooks) |*hook| {
        if (hook.point != point) continue;
        const ended = try self.runHook(hook, result);
        if (ended.success) continue;
        const text = "⚠ [{s}]: the hook for `{t}` has failed (exit: {d})";
        self.tell(text, .{ point, ended.exit_code });
        if (hook.failure_strategy == .abort_task) return false;
    }
    return true;
}

/// A hook gets the variables of the task, those about its result, and its own.
fn runHook(
    self: *Worker,
    hook: *const types.TaskHook,
    result: ?*const TaskResult,
) Error!process.ProcessResult {
    const arena = self.arena;
    const values = self.context.values;
    var env: std.ArrayList(Pair) = .empty;
    try env.appendSlice(arena, self.env);
    // Without `ZR_`, zr used to replace them itself.
    for ([_][]const u8{ "", "ZR_" }) |start| {
        try env.append(arena, .{ try join(arena, start, "TASK_NAME"), self.context.task.name });
        const one = result orelse continue;
        const code = try std.fmt.allocPrint(arena, "{d}", .{one.exit_code});
        const duration = try std.fmt.allocPrint(arena, "{d}", .{one.duration_ms});
        try env.append(arena, .{ try join(arena, start, "EXIT_CODE"), code });
        try env.append(arena, .{ try join(arena, start, "DURATION_MS"), duration });
        if (one.success) continue;
        try env.append(arena, .{ try join(arena, start, "ERROR_MESSAGE"), "Task failed" });
    }
    for (hook.env) |pair| {
        try env.append(arena, .{ pair[0], try placeholders.fill(arena, pair[1], values) });
    }
    const run_options = self.shared.options;
    const is_quiet = run_options.silent_override or run_options.output_on_failure;
    const options: task_output.Options = .{
        .is_shown = run_options.inherit_stdio and !is_quiet,
        .keeps = is_quiet,
        .keeps_stdout_clean = run_options.keeps_stdout_clean,
        .use_color = run_options.use_color,
        .secrets = self.secrets,
    };
    const is_plain = options.is_shown and options.secrets.len == 0;
    var output: ?TaskOutput = if (is_plain) null else try self.open(&options);
    defer if (output) |*one| one.deinit();
    const given = hook.working_dir orelse ".";
    const folder = try self.context.path(arena, try placeholders.fill(arena, given, values));
    const cmd = try placeholders.fill(arena, hook.cmd, values);
    const out = if (output) |*one| one else null;
    const result_of_hook = self.runProcess(cmd, folder, env.items, null, out);
    if (is_quiet and !result_of_hook.success) out.?.showKept() catch {
        // Nobody listens.
    };
    return result_of_hook;
}

fn join(arena: Allocator, start: []const u8, end: []const u8) error{OutOfMemory}![]const u8 {
    return std.mem.concat(arena, u8, &.{ start, end });
}

/// Shows the message on the desktop that `notify` asks for.
fn notify(self: *Worker, result: *const TaskResult) void {
    const task = self.context.task;
    if (!self.shared.options.notify_override and !task.notify) return;
    switch (task.notify_on) {
        .always => {},
        .success => if (!result.success) return,
        .failure => if (result.success) return,
    }
    const end = if (result.success) "succeeded" else "failed";
    const duration: std.Io.Duration = .fromMilliseconds(@intCast(result.duration_ms));
    const format = "{s} {s} in {f}";
    const text = std.fmt.allocPrint(self.arena, format, .{ task.name, end, duration }) catch return;
    notification.send(self.shared.io, self.arena, task.notify_title orelse "zr", text);
}

/// Shows, shares and keeps the output of a task that has ended.
fn keepOutput(
    self: *Worker,
    output: *TaskOutput,
    result: *const TaskResult,
    slot: ?*const cache.Slot,
) error{OutOfMemory}!void {
    const task = self.context.task;
    if (!result.success) {
        if (!self.isQuiet()) return;
        if (self.shared.options.output_on_failure) self.tell("Output ({s}):", .{});
        output.showKept() catch {
            // Nobody listens.
        };
        return;
    }
    if (task.share_output) try self.shareOutput(output);
    // The tasks after it would get `***` from the cache.
    if (task.share_output and output.has_hidden) return;
    const place = slot orelse return;
    place.save(output, result.duration_ms) catch |err| {
        self.tell("⚠ [{s}]: the result can't be kept in " ++ cache.FOLDER ++ ": {t}", .{err});
    };
}

test "Budget: no more than what it had" {
    var budget: Budget = .init(2);
    for ([_]bool{ true, true, false, false }) |is_there| {
        try std.testing.expectEqual(is_there, budget.take());
    }
}
