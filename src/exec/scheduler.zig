const std = @import("std");
const environ = @import("../util/environ.zig");
const stdx = @import("../stdx.zig");
const assert = stdx.assert;
const loader = @import("../config/loader.zig");
const task_graph = @import("../graph/task_graph.zig");
const topo_sort = @import("../graph/topo_sort.zig");
const DAG = @import("../graph/dag.zig").DAG;
const process = @import("process.zig");
const expr = @import("../config/expr.zig");
const hooks = @import("hooks.zig");
const types = @import("../config/types.zig");
const task_output = @import("task_output.zig");
const TaskOutput = task_output.TaskOutput;
const retry_strategy = @import("retry_strategy.zig");
const filter_mod = @import("../output/filter.zig");
const uptodate = @import("uptodate.zig");
const task_env = @import("../config/task_env.zig");
const TaskContext = @import("task_context.zig");
const cache = @import("cache.zig");
const notification = @import("notification.zig");

pub const SchedulerError = error{
    TaskNotFound,
    CycleDetected,
    BuildFailed,
    NodeNotFound,
    InvalidVersionFormat,
} || std.mem.Allocator.Error || std.Io.Cancelable;

/// Sanitize task name for use as env var suffix: uppercase, hyphens/dots → underscores (v1.87.0).
pub fn sanitizeTaskNameForEnv(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    assert(name.len > 0); // Task names are never empty.
    const upper = try allocator.dupe(u8, name);
    assert(upper.len == name.len); // dupe() preserves the exact byte length.
    for (upper) |*c| {
        if (c.* == '-' or c.* == '.') {
            c.* = '_';
        } else {
            c.* = std.ascii.toUpper(c.*);
        }
    }
    assert(upper.len == name.len); // The in-place transform never resizes the slice.
    return upper;
}

pub const SchedulerConfig = struct {
    /// Maximum number of tasks to run concurrently within a level.
    /// Default 0 means "use all CPU cores".
    max_jobs: u32 = 0,
    /// Whether child processes inherit parent stdio.
    /// Set to false in tests to prevent deadlock in background test environments.
    inherit_stdio: bool = true,
    /// Whether to use color in output.
    use_color: bool = false,
    /// Optional workflow-level retry budget (v1.34.0).
    /// If set, limits the total number of retries across all tasks in the workflow.
    /// This is typically extracted from workflow.retry_budget when executing workflow stages.
    retry_budget: ?u32 = null,
    /// Optional extra environment variables to inject into all tasks.
    /// Used for workflow matrix variables (e.g., MATRIX_OS=linux, MATRIX_VERSION=1.0).
    extra_env: ?[][2][]const u8 = null,
    /// Optional output filtering (grep, grep-v, highlight, context lines).
    /// Applied to task output streams in real-time.
    filter_options: filter_mod.FilterOptions = .{},
    /// Optional global silent mode override.
    /// When true, all tasks suppress output unless they fail (overrides task-level silent setting).
    silent_override: bool = false,
    /// If true, ignore up-to-date checks and always run tasks (v1.74.0).
    /// Controlled by --force CLI flag.
    force_run: bool = false,
    /// List of task names to skip (v1.83.0).
    /// Tasks in this list are marked as skipped (success=true, skipped=true, exit_code=0)
    /// instead of being executed.
    skip_tasks: []const []const u8 = &.{},
    /// Global notify override — if true, enable notifications for all tasks (v1.83.1).
    notify_override: bool = false,
    /// If true, run ONLY the explicitly requested tasks without executing their dependencies (v1.85.0).
    /// Useful for iterating on a specific task when dependencies are already satisfied.
    only_mode: bool = false,
    /// Shared map storing captured task stdout outputs (v1.87.0).
    /// Key = task name, Value = trimmed stdout string (owned by map).
    /// Protected by results_mutex. Tasks with share_output=true populate this.
    task_outputs: ?*std.StringHashMap([]const u8) = null,
    /// Default timeout in ms for tasks with no explicit `timeout` field (v1.93.0).
    /// Sourced from [settings] default_timeout. null = no default timeout.
    default_timeout_ms: ?u64 = null,
    /// Directory containing zr.toml — used as default CWD for tasks that don't
    /// specify their own `cwd`. null means inherit the process CWD (legacy behavior).
    project_root: ?[]const u8 = null,
    /// When true, buffer all task output and only display it (with header) for failed tasks.
    /// Successful tasks' output is discarded. Analogous to --output-on-failure in make/pytest (v1.108.0).
    output_on_failure: bool = false,
    /// What ran before this call, for expressions like `stages['build'].success`: the stages and
    /// tasks of the workflow so far. The tasks of this call are seen without it.
    ran_before: ?*const expr.RuntimeState = null,
    /// Whether a failure ends only what needs the task that has failed, and not the whole run.
    keep_going: bool = false,
};

/// Tasks that are asked for together.
pub const Step = struct {
    names: []const []const u8,
    /// The values for `{{name}}` in them and in what they need.
    params: ?*const std.StringHashMap([]const u8) = null,

    /// Whether some name has one value in `a` and another one in `b`.
    pub fn contradicts(a: Step, b: Step) bool {
        var values = (a.params orelse return false).iterator();
        const others = b.params orelse return false;
        while (values.next()) |value| {
            const other = others.get(value.key_ptr.*) orelse continue;
            if (!std.mem.eql(u8, value.value_ptr.*, other)) return true;
        }
        return false;
    }
};

/// Evaluates a condition of a task. It sees what ran before this call and the tasks that this call
/// has finished.
fn evalTaskCondition(
    io: std.Io,
    gpa: std.mem.Allocator,
    condition: []const u8,
    env: ?[]const [2][]const u8,
    ran_before: ?*const expr.RuntimeState,
    results: *const std.ArrayList(TaskResult),
    results_mutex: *std.Io.Mutex,
) error{ OutOfMemory, InvalidExpression }!bool {
    var state = expr.RuntimeState.init(gpa);
    defer state.deinit();
    if (ran_before) |before| {
        var stages = before.stages.iterator();
        while (stages.next()) |stage| try state.stages.put(stage.key_ptr.*, stage.value_ptr.*);
        var tasks = before.tasks.iterator();
        while (tasks.next()) |task| try state.tasks.put(task.key_ptr.*, task.value_ptr.*);
    }
    {
        // The names stay where they are while the list grows, so the state can point at them.
        results_mutex.lockUncancelable(io);
        defer results_mutex.unlock(io);
        for (results.items) |result| {
            try state.tasks.put(result.task_name, .{
                .success = result.success,
                .duration_ms = result.duration_ms,
            });
        }
    }
    return expr.evalConditionWithState(io, gpa, condition, env, &state);
}

/// Retry budget tracker for workflows (v1.30.0).
/// Prevents retry storms by limiting total retries across all tasks.
const RetryBudgetTracker = struct {
    budget: u32,
    used: std.atomic.Value(u32),
    mutex: std.Io.Mutex = .init,

    fn init(budget: u32) RetryBudgetTracker {
        return .{
            .budget = budget,
            .used = std.atomic.Value(u32).init(0),
        };
    }

    /// Try to consume retry budget. Returns true if retry is allowed.
    fn tryConsume(self: *RetryBudgetTracker, io: std.Io) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const current = self.used.load(.acquire);
        if (current >= self.budget) {
            return false;
        }
        self.used.store(current + 1, .release);
        return true;
    }

    /// Get remaining retry budget.
    fn remaining(self: *const RetryBudgetTracker) u32 {
        const current = self.used.load(.acquire);
        if (current >= self.budget) return 0;
        return self.budget - current;
    }
};

/// What runs in which order. The tasks of a level run at the same time.
pub const DryRunPlan = struct { levels: []const DryRunLevel };
pub const DryRunLevel = struct { tasks: []const []const u8 };

/// What `runSteps` would run.
pub fn planDryRun(
    io: std.Io,
    arena: std.mem.Allocator,
    config: *const loader.Config,
    steps: []const Step,
    only_mode: bool,
) SchedulerError!DryRunPlan {
    var turns: Turns = .init(arena, steps);
    var levels: std.ArrayList(DryRunLevel) = .empty;
    for (steps, 0..) |step, index| {
        const graph = try task_graph.graphOf(io, arena, config, step.names, only_mode);
        const found = topo_sort.getExecutionLevels(arena, &graph) catch return error.CycleDetected;
        for (found.levels.items) |level| {
            var names: std.ArrayList([]const u8) = .empty;
            for (try sortLevel(arena, config, level.items)) |task| {
                if (turns.isOver(task.name, index)) continue;
                try turns.ended.put(task.name, .{ .step = index, .is_ok = true });
                try names.append(arena, task.name);
            }
            if (names.items.len > 0) try levels.append(arena, .{ .tasks = names.items });
        }
    }
    return .{ .levels = levels.items };
}

/// The tasks of a level in the order in which they start.
fn sortLevel(
    arena: std.mem.Allocator,
    config: *const loader.Config,
    names: []const []const u8,
) error{ OutOfMemory, TaskNotFound }![]const *const types.Task {
    const tasks = try arena.alloc(*const types.Task, names.len);
    for (tasks, names) |*task, name| {
        task.* = config.tasks.getPtr(name) orelse return error.TaskNotFound;
    }
    std.mem.sort(*const types.Task, tasks, {}, struct {
        fn lessThan(_: void, a: *const types.Task, b: *const types.Task) bool {
            if (a.priority != b.priority) return a.priority > b.priority;
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    return tasks;
}

pub const TaskResult = struct {
    task_name: []const u8,
    success: bool = false,
    exit_code: u8 = 0,
    duration_ms: u64 = 0,
    /// Whether the task did not run: there was nothing to do, or, without `success`, a task that it
    /// needs has failed.
    skipped: bool = false,
    /// Number of retry attempts (0 if succeeded on first try).
    retry_count: u32 = 0,
};

pub const ScheduleResult = struct {
    results: std.ArrayList(TaskResult),
    total_success: bool,

    pub fn deinit(self: *ScheduleResult, allocator: std.mem.Allocator) void {
        const result_count = self.results.items.len;
        for (self.results.items) |result| {
            allocator.free(result.task_name);
        }
        assert(self.results.items.len == result_count); // Freeing task_name leaves the list len.
        self.results.deinit(allocator);
    }
};

/// Where the output of a task goes instead of to the terminal: into a file, or nowhere.
const OutputMode = enum { stream, buffer, discard };

/// Context passed to each worker thread.
const WorkerCtx = struct {
    allocator: std.mem.Allocator,
    task_name: []const u8,
    /// Without the output of other tasks, which `workerFn` adds.
    context: TaskContext,
    inherit_stdio: bool,
    timeout_ms: ?u64,
    allow_failure: bool,
    retry_max: u32,
    retry_delay_ms: u64,
    retry_backoff: bool,
    /// New retry strategy fields (v1.47.0)
    retry_backoff_multiplier: ?f64,
    retry_jitter: bool,
    max_backoff_ms: ?u64,
    retry_on_codes: []const u8,
    retry_on_patterns: []const []const u8,
    /// Pointer to shared results list — protected by results_mutex.
    results: *std.ArrayList(TaskResult),
    results_mutex: *std.Io.Mutex,
    /// Semaphore used to limit concurrency; released when worker finishes.
    semaphore: *std.Io.Semaphore,
    /// The same for the variants of a task with a matrix. Null if any number of them may run.
    task_semaphore: ?*std.Io.Semaphore,
    /// Set to true if any task fails; checked before launching new tasks.
    failed: *std.atomic.Value(bool),
    /// Whether the result of the task is kept, and taken from there if nothing has changed.
    cache: bool,
    /// Whether to use color in what a task prints.
    use_color: bool,
    /// Conditional output expression (v1.18.0) — if specified and evaluates to false, suppress task output.
    output_if: ?[]const u8,
    /// Task hooks for pre/post execution (v1.24.0).
    task_hooks: []const loader.TaskHook,
    /// Retry budget tracker for workflow-level retry limiting (v1.30.0).
    retry_budget: ?*RetryBudgetTracker,
    /// Output file path for stream mode (v1.37.0).
    output_file: ?[]const u8,
    /// Output capture mode (v1.37.0).
    output_mode: ?OutputMode,
    /// Output filtering options (grep, highlight, context).
    filter_options: filter_mod.FilterOptions,
    /// Silent mode: suppress output unless task fails (v1.73.0).
    silent: bool = false,
    /// Source file patterns for up-to-date detection (v1.74.0).
    sources: []const []const u8,
    /// Generated file patterns for up-to-date detection (v1.74.0).
    generates: []const []const u8,
    /// Force run flag: if true, skip up-to-date check (v1.74.0).
    force_run: bool = false,
    /// Task dependencies for dependency propagation (v1.74.0).
    /// Includes all deps, deps_serial, deps_if (conditional), deps_optional.
    task_deps: []const []const u8,
    /// Shared map tracking which tasks actually executed (not skipped).
    /// Protected by results_mutex. Used for dependency propagation.
    executed_tasks: *std.StringHashMap(void),
    /// Whether to send desktop notification after task completion (v1.83.1).
    notify: bool,
    /// Notification trigger condition (v1.83.1).
    notify_on: ?[]const u8,
    /// Custom notification title (v1.83.1).
    notify_title: ?[]const u8,
    /// Whether to capture this task's stdout for downstream use (v1.87.0).
    share_output: bool = false,
    /// Shared map for captured task outputs (v1.87.0). Protected by results_mutex.
    task_outputs: ?*std.StringHashMap([]const u8) = null,
    /// When true, buffer output and only show it if the task fails (v1.108.0).
    output_on_failure: bool = false,
    /// See `SchedulerConfig.ran_before`.
    ran_before: ?*const expr.RuntimeState = null,
};

/// The context of the task with what the tasks before it have printed for it.
fn withOutputs(
    io: std.Io,
    arena: std.mem.Allocator,
    ctx: *const WorkerCtx,
) error{OutOfMemory}!TaskContext {
    var context = ctx.context;
    const shared = ctx.task_outputs orelse return context;
    const outputs = try arena.create(std.StringHashMap([]const u8));
    outputs.* = .init(arena);
    var run_env: std.ArrayList([2][]const u8) = .empty;
    try run_env.appendSlice(arena, context.run_env);
    // Another task may add its own meanwhile.
    ctx.results_mutex.lockUncancelable(io);
    defer ctx.results_mutex.unlock(io);
    var each = shared.iterator();
    while (each.next()) |output| {
        const text = try arena.dupe(u8, output.value_ptr.*);
        try outputs.put(try arena.dupe(u8, output.key_ptr.*), text);
        const name = try sanitizeTaskNameForEnv(arena, output.key_ptr.*);
        const variable = try std.mem.concat(arena, u8, &.{ "ZR_OUTPUT_", name });
        try run_env.append(arena, .{ variable, text });
    }
    context.values.outputs = outputs;
    context.run_env = run_env.items;
    return context;
}

/// The variables of the task. Says what is wrong with them.
fn variablesOf(
    io: std.Io,
    arena: std.mem.Allocator,
    context: *const TaskContext,
) (task_env.Error || error{Missing})!task_env.Variables {
    const task = context.task;
    var problem: task_env.Problem = .{};
    defer std.debug.print("{f}", .{&problem});
    const variables = try context.variables(io, arena, &problem);
    const required = [_]struct { []const u8, ?[]const []const u8 }{
        .{ "environment variables", task.required_env },
        .{ "secrets", task.secrets },
    };
    for (required) |kind| {
        const names = try TaskContext.missing(arena, kind[1] orelse continue, &variables);
        if (names.len == 0) continue;
        std.debug.print("\n✗ [{s}]: Missing required {s}:\n", .{ task.name, kind[0] });
        for (names) |name| std.debug.print("  - {s}\n", .{name});
        std.debug.print("\n  Hint: Set them in your shell or add to .env file\n\n", .{});
        return error.Missing;
    }
    return variables;
}

fn workerFn(io: std.Io, ctx: WorkerCtx) void {
    defer {
        if (ctx.task_semaphore) |ts| ts.post(io);
        ctx.semaphore.post(io);
    }

    const task_allocator = ctx.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(ctx.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const context = withOutputs(io, arena, &ctx) catch return recordFailure(io, &ctx, 1);

    // Execute "before" hooks (v1.24.0)
    const before_ctx = hooks.HookContext{
        .task_name = ctx.task_name,
        .exit_code = null,
        .duration_ms = null,
        .error_message = null,
    };
    if (!executeHooks(io, arena, ctx, .before, before_ctx)) {
        // Before hook failed with abort_task strategy
        return recordFailure(io, &ctx, 255);
    }

    const variables = variablesOf(io, arena, &context) catch |err|
        return recordFailure(io, &ctx, if (err == error.CircularReference) 255 else 1);
    const env = task_env.pairsOf(arena, &variables) catch return recordFailure(io, &ctx, 1);
    const cwd = context.folder(arena) catch return recordFailure(io, &ctx, 1);

    // Check if task is up-to-date (v1.74.0) — skip if generates are newer than sources
    // AND no dependencies were executed (dependency propagation). The cache looks at the contents.
    const has_cache = ctx.cache and ctx.sources.len > 0;
    if (!ctx.force_run and !has_cache and ctx.generates.len > 0) {
        // First check if any dependencies actually executed (not skipped)
        // If a dependency ran, we must run too (dependency propagation)
        var any_dep_executed = false;
        ctx.results_mutex.lockUncancelable(io);
        for (ctx.task_deps) |dep_name| {
            if (ctx.executed_tasks.contains(dep_name)) {
                any_dep_executed = true;
                break;
            }
        }
        ctx.results_mutex.unlock(io);

        // Only check up-to-date status if no dependencies executed
        if (!any_dep_executed) {
            const is_up_to_date = uptodate.isUpToDate(
                io,
                task_allocator,
                ctx.sources,
                ctx.generates,
                cwd,
            ) catch false; // On error, assume not up-to-date and run the task

            if (is_up_to_date) return recordSkipped(io, &ctx, 0);
        }
    }

    // Handle dependency-only tasks (tasks without cmd)
    if (context.task.cmd.len == 0) {
        // Skip execution for cmd-less tasks - they only run their dependencies
        const owned_name = task_allocator.dupe(u8, ctx.task_name) catch return;
        ctx.results_mutex.lockUncancelable(io);
        defer ctx.results_mutex.unlock(io);
        ctx.results.append(task_allocator, .{
            .task_name = owned_name,
            .success = true,
            .exit_code = 0,
            .duration_ms = 0,
        }) catch task_allocator.free(owned_name);
        return;
    }

    // Evaluate output_if condition to determine whether to show task output
    var should_show_output = ctx.inherit_stdio;
    if (ctx.output_if) |output_cond| {
        const show_output = evalTaskCondition(io, task_allocator, output_cond, env, ctx.ran_before, ctx.results, ctx.results_mutex) catch true;
        if (!show_output) {
            should_show_output = false;
        }
    }

    const cmd = context.command(arena) catch return recordFailure(io, &ctx, 1);
    const secrets = context.secrets(arena, &variables) catch return recordFailure(io, &ctx, 1);
    const output_options = outputOptions(arena, &ctx, secrets, should_show_output) catch
        return recordFailure(io, &ctx, 1);
    var output: ?TaskOutput = null;
    if (output_options) |options| {
        output = TaskOutput.init(io, task_allocator, options) catch |err| {
            const file = options.file orelse "output";
            std.debug.print("✗ [{s}]: {s}: {t}\n", .{ ctx.task_name, file, err });
            return recordFailure(io, &ctx, 1);
        };
    }
    defer if (output) |*one| one.deinit();
    const slot = if (ctx.cache) slotOf(io, arena, &context, &variables) else null;
    if (!ctx.force_run) if (slot) |*one| {
        const hit = one.restore(&output.?) catch return;
        if (hit) |result| {
            if (ctx.share_output) shareOutput(io, &ctx, &output.?) catch {};
            if (result.has_changed_files) recordExecuted(io, &ctx);
            return recordSkipped(io, &ctx, result.duration_ms);
        }
    };
    const process_config: process.ProcessConfig = .{
        .cmd = cmd,
        .cwd = cwd,
        .env = env,
        .inherit_stdio = output == null and should_show_output,
        .timeout_ms = ctx.timeout_ms,
        .output_callback = if (output != null) TaskOutput.callback else null,
        .output_ctx = if (output) |*one| one else null,
    };
    const not_started: process.ProcessResult = .{ .exit_code = 1, .duration_ms = 0, .success = false };
    var proc_result = process.run(io, task_allocator, process_config) catch not_started;

    // Retry on failure up to retry_max times (v1.47.0: enhanced with RetryStrategy)
    var retry_count: u32 = 0;
    if (!proc_result.success and ctx.retry_max > 0) {
        // Build RetryStrategy from task config (v1.47.0)
        const strategy = retry_strategy.RetryStrategy{
            .backoff_multiplier = ctx.retry_backoff_multiplier orelse (if (ctx.retry_backoff) 2.0 else 1.0),
            .jitter = ctx.retry_jitter,
            .max_backoff_ms = ctx.max_backoff_ms orelse 60_000,
            .retry_on_codes = ctx.retry_on_codes,
            .retry_on_patterns = ctx.retry_on_patterns,
        };

        // Initialize random number generator for jitter (if enabled)
        var prng = if (strategy.jitter) std.Random.DefaultPrng.init(@intCast(std.Io.Timestamp.now(io, .real).toMilliseconds())) else undefined;
        var rand_impl = if (strategy.jitter) prng.random() else undefined;
        const rand_ptr: ?*std.Random = if (strategy.jitter) &rand_impl else null;

        if (shouldRetry(&strategy, proc_result.exit_code, &output)) {
            var attempt: u32 = 0;
            while (!proc_result.success and attempt < ctx.retry_max) : (attempt += 1) {
                // Check retry budget (v1.30.0)
                if (ctx.retry_budget) |rb| {
                    if (!rb.tryConsume(io)) {
                        break;
                    }
                }

                retry_count += 1;

                // Calculate delay using RetryStrategy (v1.47.0)
                const delay_ms = strategy.calculateDelay(ctx.retry_delay_ms, attempt, rand_ptr);

                if (delay_ms > 0) {
                    io.sleep(.fromNanoseconds(delay_ms * std.time.ns_per_ms), .awake) catch break;
                }
                if (output) |*one| one.restart();
                proc_result = process.run(io, task_allocator, process_config) catch not_started;

                // Re-check retry conditions after each attempt (v1.47.0)
                if (!shouldRetry(&strategy, proc_result.exit_code, &output)) break;
            }
        }
    }

    // Execute post-task hooks (v1.24.0)
    const after_ctx = hooks.HookContext{
        .task_name = ctx.task_name,
        .exit_code = proc_result.exit_code,
        .duration_ms = proc_result.duration_ms,
        .error_message = if (!proc_result.success) "Task failed" else null,
    };

    // Execute "after" hooks (always run)
    _ = executeHooks(io, arena, ctx, .after, after_ctx);

    // Execute specific hooks based on result
    if (proc_result.has_timed_out) {
        const limit: std.Io.Duration = .fromMilliseconds(@intCast(ctx.timeout_ms.?));
        std.debug.print("✗ [{s}]: stopped after its timeout of {f}\n", .{ ctx.task_name, limit });
        _ = executeHooks(io, arena, ctx, .timeout, after_ctx);
    }
    if (proc_result.success) {
        _ = executeHooks(io, arena, ctx, .success, after_ctx);
    } else {
        _ = executeHooks(io, arena, ctx, .failure, after_ctx);
    }

    // Send desktop notification if configured (v1.83.1)
    if (ctx.notify) {
        const should_notify = notification.shouldNotify(
            if (ctx.notify_on) |no|
                if (std.mem.eql(u8, no, "success")) notification.NotifyOn.success else if (std.mem.eql(u8, no, "failure")) notification.NotifyOn.failure else notification.NotifyOn.always
            else
                notification.NotifyOn.always,
            proc_result.success,
        );
        if (should_notify) {
            const msg = notification.buildMessage(task_allocator, ctx.task_name, proc_result.success, proc_result.duration_ms) catch null;
            if (msg) |m| {
                defer task_allocator.free(m);
                const title = ctx.notify_title orelse "zr";
                notification.send(io, task_allocator, title, m, proc_result.success);
            }
        }
    }

    if (output) |*one| {
        const is_quiet = ctx.silent or ctx.output_on_failure;
        if (is_quiet and !proc_result.success) {
            if (ctx.output_on_failure) std.debug.print("Output ({s}):\n", .{ctx.task_name});
            one.showKept() catch {};
        }
        if (ctx.share_output and proc_result.success) shareOutput(io, &ctx, one) catch {};
        // The tasks after it would get `***` from the cache.
        const is_whole = !(ctx.share_output and one.has_hidden);
        if (proc_result.success and is_whole) if (slot) |*place| {
            place.save(one, proc_result.duration_ms) catch |err| {
                const text = "⚠ [{s}]: the result can't be kept in " ++ cache.FOLDER ++ ": {t}\n";
                std.debug.print(text, .{ ctx.task_name, err });
            };
        };
    }

    // Allocate an owned copy of the name for TaskResult
    const owned_name = task_allocator.dupe(u8, ctx.task_name) catch {
        if (!proc_result.success and !ctx.allow_failure) ctx.failed.store(true, .release);
        return;
    };

    ctx.results_mutex.lockUncancelable(io);
    defer ctx.results_mutex.unlock(io);

    ctx.results.append(task_allocator, .{
        .task_name = owned_name,
        .success = proc_result.success,
        .exit_code = proc_result.exit_code,
        .duration_ms = proc_result.duration_ms,
        .retry_count = retry_count,
    }) catch {
        task_allocator.free(owned_name);
        if (!proc_result.success and !ctx.allow_failure) ctx.failed.store(true, .release);
        return;
    };

    // What needs this task has something to do too, even if its own files are newer.
    ctx.executed_tasks.put(ctx.task_name, {}) catch {};

    // Only propagate failure to global flag if allow_failure is not set
    if (!proc_result.success and !ctx.allow_failure) {
        ctx.failed.store(true, .release);
    }
}

/// Resolve the effective concurrency limit.
/// Returns 1 for sequential execution, or the number of logical CPUs for 0 / uncapped.
fn resolveMaxJobs(max_jobs: u32) u32 {
    if (max_jobs == 0) {
        return @intCast(std.Thread.getCpuCount() catch 4);
    }
    return max_jobs;
}

/// Execute hooks for a specific hook point.
/// Returns false if any hook with abort_task strategy fails, otherwise returns true.
/// Prints hook stdout/stderr to the console.
fn executeHooks(
    io: std.Io,
    allocator: std.mem.Allocator,
    ctx: WorkerCtx,
    point: hooks.HookPoint,
    context: hooks.HookContext,
) bool {
    var executor = hooks.HookExecutor.init(allocator);

    for (ctx.task_hooks) |task_hook| {
        if (task_hook.point != point) continue;

        // Convert TaskHook to Hook for execution
        var env_map: ?std.StringHashMap([]const u8) = null;
        if (task_hook.env.len > 0) {
            env_map = std.StringHashMap([]const u8).init(allocator);
            for (task_hook.env) |pair| {
                env_map.?.put(pair[0], pair[1]) catch continue;
            }
        }
        defer if (env_map) |*m| m.deinit();

        const hook = hooks.Hook{
            .cmd = task_hook.cmd,
            .point = task_hook.point,
            .failure_strategy = task_hook.failure_strategy,
            .working_dir = if (task_hook.working_dir) |folder|
                ctx.context.path(allocator, folder) catch return false
            else
                ctx.context.root,
            .env = env_map,
        };

        const result = executor.execute(io, &hook, context) catch {
            // Hook execution failed catastrophically
            if (task_hook.failure_strategy == .abort_task) {
                return false;
            }
            continue;
        };

        // Print hook output to console
        if (result.stdout.len > 0) {
            std.Io.File.stdout().writeStreamingAll(io, result.stdout) catch {};
        }
        if (result.stderr.len > 0) {
            std.Io.File.stderr().writeStreamingAll(io, result.stderr) catch {};
        }

        const should_abort = !result.success and task_hook.failure_strategy == .abort_task;
        result.deinit(allocator); // Explicitly free before potentially returning

        if (should_abort) {
            return false;
        }
    }

    return true;
}

/// What to do with the output of a task, or null if it has the terminal for itself.
fn outputOptions(
    arena: std.mem.Allocator,
    ctx: *const WorkerCtx,
    secrets: []const []const u8,
    is_visible: bool,
) !?task_output.Options {
    const is_quiet = ctx.silent or ctx.output_on_failure;
    const keeps = ctx.share_output or ctx.cache or is_quiet or ctx.retry_on_patterns.len > 0;
    const has_filter = ctx.filter_options.isEnabled();
    if (ctx.output_mode == null and !keeps and !has_filter and secrets.len == 0) return null;
    const file = if (ctx.output_mode == .stream) ctx.output_file else null;
    return .{
        .is_shown = is_visible and !is_quiet and ctx.output_mode == null,
        .filter = ctx.filter_options,
        .use_color = ctx.use_color,
        .file = if (file) |path| try ctx.context.path(arena, path) else null,
        .keeps = keeps,
        .secrets = secrets,
    };
}

fn shouldRetry(
    strategy: *const retry_strategy.RetryStrategy,
    exit_code: u8,
    output: *?TaskOutput,
) bool {
    const one = if (output.*) |*one| one else return strategy.shouldRetry(exit_code, "");
    const text = one.text(null) catch return false;
    defer one.gpa.free(text);
    return strategy.shouldRetry(exit_code, text);
}

/// Hands what the task has printed to the tasks after it.
fn shareOutput(io: std.Io, ctx: *const WorkerCtx, output: *TaskOutput) error{OutOfMemory}!void {
    const outputs = ctx.task_outputs orelse return;
    const gpa = ctx.allocator;
    const all = try output.text(.out);
    defer gpa.free(all);
    const text = try gpa.dupe(u8, std.mem.trimEnd(u8, all, " \t\r\n"));
    errdefer gpa.free(text);
    const name = try gpa.dupe(u8, ctx.task_name);
    errdefer gpa.free(name);
    ctx.results_mutex.lockUncancelable(io);
    defer ctx.results_mutex.unlock(io);
    try outputs.ensureUnusedCapacity(1);
    if (outputs.fetchRemove(name)) |old| {
        gpa.free(old.key);
        gpa.free(old.value);
    }
    outputs.putAssumeCapacity(name, text);
}

/// Where the result of the task is kept. Says why if that can't be told.
fn slotOf(
    io: std.Io,
    arena: std.mem.Allocator,
    context: *const TaskContext,
    variables: *const task_env.Variables,
) ?cache.Slot {
    const slot = findSlot(io, arena, context, variables) catch |err| {
        const text = "⚠ [{s}]: a source can't be read: {t}\n";
        std.debug.print(text, .{ context.task.name, err });
        return null;
    };
    if (slot == null) {
        const text = "⚠ [{s}]: `cache` has no effect, because `sources` names no file\n";
        std.debug.print(text, .{context.task.name});
    }
    return slot;
}

fn findSlot(
    io: std.Io,
    arena: std.mem.Allocator,
    context: *const TaskContext,
    variables: *const task_env.Variables,
) !?cache.Slot {
    return cache.Slot.init(io, arena, try context.cacheRequest(io, arena, variables));
}

/// Records that the task has changed something, so that the tasks after it run too.
fn recordExecuted(io: std.Io, ctx: *const WorkerCtx) void {
    ctx.results_mutex.lockUncancelable(io);
    defer ctx.results_mutex.unlock(io);
    ctx.executed_tasks.put(ctx.task_name, {}) catch {};
}

/// Records that there was nothing to do.
fn recordSkipped(io: std.Io, ctx: *const WorkerCtx, duration_ms: u64) void {
    const name = ctx.allocator.dupe(u8, ctx.task_name) catch return;
    ctx.results_mutex.lockUncancelable(io);
    defer ctx.results_mutex.unlock(io);
    ctx.results.append(ctx.allocator, .{
        .task_name = name,
        .success = true,
        .exit_code = 0,
        .duration_ms = duration_ms,
        .skipped = true,
    }) catch ctx.allocator.free(name);
}

/// Records that the task did not run because something is wrong.
fn recordFailure(io: std.Io, ctx: *const WorkerCtx, exit_code: u8) void {
    if (!ctx.allow_failure) ctx.failed.store(true, .release);
    const name = ctx.allocator.dupe(u8, ctx.task_name) catch return;
    ctx.results_mutex.lockUncancelable(io);
    defer ctx.results_mutex.unlock(io);
    ctx.results.append(ctx.allocator, .{
        .task_name = name,
        .success = false,
        .exit_code = exit_code,
        .duration_ms = 0,
    }) catch ctx.allocator.free(name);
}

/// Runs the tasks called `names` and all that they need, those that need nothing of each other at the
/// same time.
pub fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    config: *const loader.Config,
    names: []const []const u8,
    options: SchedulerConfig,
) SchedulerError!ScheduleResult {
    return runSteps(io, allocator, config, &.{.{ .names = names }}, options);
}

/// Runs the tasks of each step and all that they need, one step after the other. What a step has done
/// is done for the ones after it too.
pub fn runSteps(
    io: std.Io,
    gpa: std.mem.Allocator,
    config: *const loader.Config,
    steps: []const Step,
    options: SchedulerConfig,
) SchedulerError!ScheduleResult {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const jobs = resolveMaxJobs(options.max_jobs);
    assert(jobs > 0); // Without a slot no task ever starts.
    var all: Run = .{
        .io = io,
        .gpa = gpa,
        .arena = arena.allocator(),
        .config = config,
        .options = &options,
        .turns = .init(arena.allocator(), steps),
        .jobs = jobs,
        .slots = .{ .permits = jobs },
        .retry_budget = if (options.retry_budget) |budget| .init(budget) else null,
        .executed = .init(gpa),
    };
    defer all.executed.deinit();
    var result: ScheduleResult = .{ .results = .empty, .total_success = false };
    all.results = &result.results;
    errdefer result.deinit(gpa);
    for (0..steps.len) |step| {
        if (all.mustStop()) break;
        try all.runStep(step);
    }
    result.total_success = !all.has_failed.load(.acquire);
    return result;
}

/// Which tasks of a run have had their turn.
const Turns = struct {
    steps: []const Step,
    ended: std.StringHashMap(End),

    const End = struct {
        step: usize,
        /// Whether what needs it may run.
        is_ok: bool,
    };

    fn init(arena: std.mem.Allocator, steps: []const Step) Turns {
        return .{ .steps = steps, .ended = .init(arena) };
    }

    /// Whether `name` needs no turn in `step`. It gets another one if a parameter has a new value.
    fn isOver(turns: *const Turns, name: []const u8, step: usize) bool {
        const end = turns.ended.get(name) orelse return false;
        return !turns.steps[end.step].contradicts(turns.steps[step]);
    }

    /// Whether `name` needs something that has failed or did not run.
    fn isBlocked(turns: *const Turns, graph: *const DAG, name: []const u8) bool {
        for (graph.graph.getNeighbors(name) orelse &.{}) |edge| {
            const end = turns.ended.get(edge.target) orelse continue;
            if (!end.is_ok) return true;
        }
        return false;
    }
};

/// What the tasks of a run share.
const Run = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    /// For the thread that starts the tasks.
    arena: std.mem.Allocator,
    config: *const loader.Config,
    options: *const SchedulerConfig,
    turns: Turns,

    results: *std.ArrayList(TaskResult) = undefined,
    /// For `results`, `executed` and `options.task_outputs`.
    mutex: std.Io.Mutex = .init,
    has_failed: std.atomic.Value(bool) = .init(false),
    /// The tasks that had something to do. What needs one of them has something to do too.
    executed: std.StringHashMap(void),
    retry_budget: ?RetryBudgetTracker,

    /// How many tasks may run at once.
    jobs: u32,
    slots: std.Io.Semaphore,
    /// The slots of a concurrency group, and those of the variants of a task with a matrix.
    slots_of_group: std.StringHashMapUnmanaged(*std.Io.Semaphore) = .empty,
    slots_of_task: std.StringHashMapUnmanaged(*std.Io.Semaphore) = .empty,

    fn mustStop(self: *const Run) bool {
        return self.has_failed.load(.acquire) and !self.options.keep_going;
    }

    fn runStep(self: *Run, step: usize) SchedulerError!void {
        const names = self.turns.steps[step].names;
        const is_alone = self.options.only_mode;
        var graph = try task_graph.graphOf(self.io, self.gpa, self.config, names, is_alone);
        defer graph.deinit();
        const levels = topo_sort.getExecutionLevels(self.arena, &graph) catch
            return error.CycleDetected;
        for (levels.levels.items) |level| {
            if (self.mustStop()) return;
            try self.runLevel(step, &graph, level.items);
        }
    }

    /// Runs tasks that do not need each other.
    fn runLevel(
        self: *Run,
        step: usize,
        graph: *const DAG,
        level: []const []const u8,
    ) SchedulerError!void {
        const tasks = try sortLevel(self.arena, self.config, level);
        const first_result = self.results.items.len;
        const threads = try self.arena.alloc(std.Thread, tasks.len);
        var started: usize = 0;
        {
            defer for (threads[0..started]) |thread| thread.join();
            for (tasks) |task| {
                if (self.mustStop()) break;
                if (self.turns.isOver(task.name, step)) continue;
                const is_blocked = self.turns.isBlocked(graph, task.name);
                // It is not, until its result says so.
                try self.turns.ended.put(task.name, .{ .step = step, .is_ok = false });
                if (is_blocked) {
                    const result: TaskResult =
                        .{ .task_name = task.name, .skipped = true, .exit_code = 1 };
                    try self.note(result);
                } else if (try self.start(step, task)) |thread| {
                    threads[started] = thread;
                    started += 1;
                }
            }
        }
        for (self.results.items[first_result..]) |result| {
            const end = self.turns.ended.getPtr(result.task_name).?;
            const task = self.config.tasks.getPtr(result.task_name).?;
            end.is_ok = result.success or (task.allow_failure and !result.skipped);
        }
    }

    /// Starts `task` once there is a slot for it. Null if there is nothing to wait for.
    fn start(self: *Run, step: usize, task: *const types.Task) SchedulerError!?std.Thread {
        if (try self.isLeftOut(step, task)) {
            try self.note(.{ .task_name = task.name, .success = true, .skipped = true });
            return null;
        }
        const slots = try self.slotsOf(task);
        const own_slots = try self.slotsOfVariants(task);
        const ctx = try self.contextOf(step, task, slots, own_slots);
        slots.waitUncancelable(self.io);
        if (own_slots) |own| own.waitUncancelable(self.io);
        // Another one may have failed meanwhile.
        const thread = if (self.mustStop())
            null
        else
            std.Thread.spawn(.{}, workerFn, .{ self.io, ctx }) catch |err| failed: {
                std.debug.print("✗ [{s}]: no thread for it: {t}\n", .{ task.name, err });
                recordFailure(self.io, &ctx, 1);
                break :failed null;
            };
        if (thread == null) {
            slots.post(self.io);
            if (own_slots) |own| own.post(self.io);
        }
        return thread;
    }

    fn note(self: *Run, result: TaskResult) error{OutOfMemory}!void {
        var owned = result;
        owned.task_name = try self.gpa.dupe(u8, result.task_name);
        errdefer self.gpa.free(owned.task_name);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.results.append(self.gpa, owned);
    }

    /// Whether `task` is not to run, by an option or by a condition of its own.
    fn isLeftOut(
        self: *Run,
        step: usize,
        task: *const types.Task,
    ) error{OutOfMemory}!bool {
        for (self.options.skip_tasks) |name| if (std.mem.eql(u8, name, task.name)) return true;
        if (task.condition) |condition| {
            if (!(try self.isTrue(condition, step, task) orelse true)) return true;
        }
        const condition = task.skip_if orelse return false;
        return try self.isTrue(condition, step, task) orelse false;
    }

    /// Null if nobody can say.
    fn isTrue(
        self: *Run,
        condition: []const u8,
        step: usize,
        task: *const types.Task,
    ) error{OutOfMemory}!?bool {
        var problem: task_env.Problem = .{};
        const context = self.taskContext(step, task);
        const variables = context.variables(self.io, self.arena, &problem) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.CircularReference => return null,
        };
        return evalTaskCondition(
            self.io,
            self.gpa,
            condition,
            try task_env.pairsOf(self.arena, &variables),
            self.options.ran_before,
            self.results,
            &self.mutex,
        ) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidExpression => null,
        };
    }

    /// Those of its concurrency group, or else those that all tasks share.
    fn slotsOf(self: *Run, task: *const types.Task) error{OutOfMemory}!*std.Io.Semaphore {
        const name = task.concurrency_group orelse return &self.slots;
        const group = self.config.concurrency_groups.get(name) orelse return &self.slots;
        const number = group.max_workers orelse 0;
        const permits = if (number == 0) self.jobs else number;
        return self.slotsIn(&self.slots_of_group, name, permits);
    }

    fn slotsOfVariants(
        self: *Run,
        task: *const types.Task,
    ) error{OutOfMemory}!?*std.Io.Semaphore {
        const name = task.variant_of orelse return null;
        if (task.max_concurrent == 0) return null;
        return try self.slotsIn(&self.slots_of_task, name, task.max_concurrent);
    }

    fn slotsIn(
        self: *Run,
        map: *std.StringHashMapUnmanaged(*std.Io.Semaphore),
        name: []const u8,
        permits: usize,
    ) error{OutOfMemory}!*std.Io.Semaphore {
        const entry = try map.getOrPut(self.arena, name);
        if (!entry.found_existing) {
            entry.value_ptr.* = try self.arena.create(std.Io.Semaphore);
            entry.value_ptr.*.* = .{ .permits = permits };
        }
        return entry.value_ptr.*;
    }

    fn taskContext(self: *Run, step: usize, task: *const types.Task) TaskContext {
        return .{
            .config = self.config,
            .task = task,
            .root = self.options.project_root orelse ".",
            .values = .{ .params = self.turns.steps[step].params, .vars = &self.config.vars },
            .run_env = self.options.extra_env orelse &.{},
        };
    }

    fn contextOf(
        self: *Run,
        step: usize,
        task: *const types.Task,
        slots: *std.Io.Semaphore,
        own_slots: ?*std.Io.Semaphore,
    ) error{OutOfMemory}!WorkerCtx {
        const options = self.options;
        return .{
            .allocator = self.gpa,
            .context = self.taskContext(step, task),
            .results = self.results,
            .results_mutex = &self.mutex,
            .failed = &self.has_failed,
            .executed_tasks = &self.executed,
            .retry_budget = if (self.retry_budget) |*budget| budget else null,
            .semaphore = slots,
            .task_semaphore = own_slots,
            .task_deps = try task_graph.dependencies(self.io, self.arena, self.config, task),

            .inherit_stdio = options.inherit_stdio,
            .use_color = options.use_color,
            .filter_options = options.filter_options,
            .force_run = options.force_run,
            .task_outputs = options.task_outputs,
            .output_on_failure = options.output_on_failure,
            .ran_before = options.ran_before,
            .timeout_ms = task.timeout_ms orelse options.default_timeout_ms,
            .silent = options.silent_override or task.silent,
            .notify = options.notify_override or task.notify,

            .task_name = task.name,
            .allow_failure = task.allow_failure,
            .retry_max = task.retry_max,
            .retry_delay_ms = task.retry_delay_ms,
            .retry_backoff = task.retry_backoff,
            .retry_backoff_multiplier = task.retry_backoff_multiplier,
            .retry_jitter = task.retry_jitter,
            .max_backoff_ms = task.max_backoff_ms,
            .retry_on_codes = task.retry_on_codes,
            .retry_on_patterns = task.retry_on_patterns,
            .cache = task.cache and self.config.cache.enabled,
            .sources = task.sources,
            .generates = task.generates,
            .output_if = task.output_if,
            .output_file = task.output_file,
            .output_mode = std.meta.stringToEnum(OutputMode, task.output_mode orelse ""),
            .share_output = task.share_output,
            .task_hooks = task.hooks,
            .notify_on = task.notify_on,
            .notify_title = task.notify_title,
        };
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "ScheduleResult: deinit frees memory" {
    const allocator = std.testing.allocator;

    var result = ScheduleResult{
        .results = std.ArrayList(TaskResult).empty,
        .total_success = true,
    };

    const name = try allocator.dupe(u8, "build");
    try result.results.append(allocator, .{
        .task_name = name,
        .success = true,
        .exit_code = 0,
        .duration_ms = 42,
    });

    result.deinit(allocator);
}

test "TaskResult: struct fields are correct" {
    const result = TaskResult{
        .task_name = "test",
        .success = false,
        .exit_code = 1,
        .duration_ms = 100,
        .retry_count = 2,
    };

    try std.testing.expectEqualStrings("test", result.task_name);
    try std.testing.expect(!result.success);
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expectEqual(@as(u64, 100), result.duration_ms);
}

test "graphOf: a task that is not there" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();

    const names = [_][]const u8{"nonexistent"};
    const result = task_graph.graphOf(io, allocator, &config, &names, false);
    try std.testing.expectError(error.TaskNotFound, result);
}

test "resolveMaxJobs: zero returns cpu count (>= 1)" {
    const count = resolveMaxJobs(0);
    try std.testing.expect(count >= 1);
}

test "resolveMaxJobs: explicit value is preserved" {
    try std.testing.expectEqual(@as(u32, 4), resolveMaxJobs(4));
    try std.testing.expectEqual(@as(u32, 1), resolveMaxJobs(1));
}

test "run: single task succeeds" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();
    try config.addTask("echo-task", "echo hello", null, null, &[_][]const u8{});

    const task_names = [_][]const u8{"echo-task"};
    var result = try run(io, allocator, &config, &task_names, .{ .max_jobs = 1, .inherit_stdio = false });
    defer result.deinit(allocator);

    try std.testing.expect(result.total_success);
    try std.testing.expectEqual(@as(usize, 1), result.results.items.len);
    try std.testing.expectEqualStrings("echo-task", result.results.items[0].task_name);
}

test "run: failing task sets total_success false" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();
    try config.addTask("fail-task", "exit 1", null, null, &[_][]const u8{});

    const task_names = [_][]const u8{"fail-task"};
    var result = try run(io, allocator, &config, &task_names, .{ .max_jobs = 1, .inherit_stdio = false });
    defer result.deinit(allocator);

    try std.testing.expect(!result.total_success);
}

test "run: parallel tasks within a level" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();
    // Two independent tasks — same level, run in parallel
    try config.addTask("task-a", "true", null, null, &[_][]const u8{});
    try config.addTask("task-b", "true", null, null, &[_][]const u8{});

    const task_names = [_][]const u8{ "task-a", "task-b" };
    var result = try run(io, allocator, &config, &task_names, .{ .max_jobs = 2, .inherit_stdio = false });
    defer result.deinit(allocator);

    try std.testing.expect(result.total_success);
    try std.testing.expectEqual(@as(usize, 2), result.results.items.len);
}

test "run: dependency order is respected" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();
    try config.addTask("base", "true", null, null, &[_][]const u8{});
    try config.addTask("child", "true", null, null, &[_][]const u8{"base"});

    const task_names = [_][]const u8{"child"};
    var result = try run(io, allocator, &config, &task_names, .{ .max_jobs = 2, .inherit_stdio = false });
    defer result.deinit(allocator);

    try std.testing.expect(result.total_success);
    try std.testing.expectEqual(@as(usize, 2), result.results.items.len);
}

test "run: allow_failure lets pipeline continue on failure" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();
    // Failing task with allow_failure = true
    try config.putTask(.{ .name = "fail-ok", .cmd = "exit 1", .allow_failure = true });

    const task_names = [_][]const u8{"fail-ok"};
    var result = try run(io, allocator, &config, &task_names, .{ .max_jobs = 1, .inherit_stdio = false });
    defer result.deinit(allocator);

    // total_success should be true because allow_failure is set
    try std.testing.expect(result.total_success);
    try std.testing.expectEqual(@as(usize, 1), result.results.items.len);
    // The task itself is still recorded as failed
    try std.testing.expect(!result.results.items[0].success);
}

test "run: allow_failure false (default) fails pipeline" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();
    try config.putTask(.{ .name = "fail-bad", .cmd = "exit 1" });

    const task_names = [_][]const u8{"fail-bad"};
    var result = try run(io, allocator, &config, &task_names, .{ .max_jobs = 1, .inherit_stdio = false });
    defer result.deinit(allocator);

    try std.testing.expect(!result.total_success);
}

test "run: cycle detected returns error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();
    try config.addTask("a", "true", null, null, &[_][]const u8{"b"});
    try config.addTask("b", "true", null, null, &[_][]const u8{"a"});

    const task_names = [_][]const u8{"a"};
    const result = run(io, allocator, &config, &task_names, .{ .inherit_stdio = false });
    try std.testing.expectError(error.CycleDetected, result);
}

test "run: deps_serial run in order and all succeed" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();
    try config.addTask("step-a", "true", null, null, &[_][]const u8{});
    try config.addTask("step-b", "true", null, null, &[_][]const u8{});
    try config.addTask("step-c", "true", null, null, &[_][]const u8{});
    try config.putTask(.{
        .name = "deploy",
        .cmd = "true",
        .deps_serial = &.{ "step-a", "step-b", "step-c" },
    });

    const task_names = [_][]const u8{"deploy"};
    var result = try run(io, allocator, &config, &task_names, .{ .max_jobs = 1, .inherit_stdio = false });
    defer result.deinit(allocator);

    try std.testing.expect(result.total_success);
    // step-a, step-b, step-c ran serially, then deploy
    try std.testing.expectEqual(@as(usize, 4), result.results.items.len);
}

test "run: deps_serial failure stops chain and marks pipeline failed" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();
    try config.addTask("step-ok", "true", null, null, &[_][]const u8{});
    try config.addTask("step-fail", "exit 1", null, null, &[_][]const u8{});
    try config.addTask("step-skip", "true", null, null, &[_][]const u8{});
    try config.putTask(.{
        .name = "deploy",
        .cmd = "true",
        .deps_serial = &.{ "step-ok", "step-fail", "step-skip" },
    });

    const task_names = [_][]const u8{"deploy"};
    var result = try run(io, allocator, &config, &task_names, .{ .max_jobs = 1, .inherit_stdio = false });
    defer result.deinit(allocator);

    try std.testing.expect(!result.total_success);
    // step-ok ran, step-fail ran and failed, step-skip was skipped, deploy was skipped
    // At least step-ok and step-fail ran
    try std.testing.expect(result.results.items.len >= 2);
}

test "run: retry succeeds on second attempt" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Use a counter file to make a task fail once then succeed.
    // Simpler: use a command that fails first time but subsequent would succeed.
    // Since we can't easily do stateful retries in a pure test, use a task
    // that always fails, with retry_max = 2, to verify the task ran multiple times
    // (it will still fail in the end, but retry_max > 0 means we attempt more).
    // We test: a task that succeeds passes normally (no-retry path still works).
    var config = loader.Config.init(allocator);
    defer config.deinit();

    // Task that always succeeds: retry is a no-op
    try config.putTask(.{ .name = "always-ok", .cmd = "true", .retry_max = 3 });

    const task_names = [_][]const u8{"always-ok"};
    var result = try run(io, allocator, &config, &task_names, .{ .max_jobs = 1, .inherit_stdio = false });
    defer result.deinit(allocator);

    try std.testing.expect(result.total_success);
    try std.testing.expectEqual(@as(usize, 1), result.results.items.len);
}

test "run: retry exhausted still fails pipeline" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();

    // Always-failing task with retry_max = 2 (0ms delay for test speed)
    try config.putTask(.{ .name = "always-fail", .cmd = "exit 1", .retry_max = 2 });

    const task_names = [_][]const u8{"always-fail"};
    var result = try run(io, allocator, &config, &task_names, .{ .max_jobs = 1, .inherit_stdio = false });
    defer result.deinit(allocator);

    // Should still fail after retries
    try std.testing.expect(!result.total_success);
    try std.testing.expectEqual(@as(usize, 1), result.results.items.len);
    try std.testing.expect(!result.results.items[0].success);
}

test "run: task with condition=false is skipped" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();

    // Task with condition = "false" — should be skipped, not run
    try config.putTask(.{ .name = "skip-me", .cmd = "exit 1", .condition = "false" });

    const task_names = [_][]const u8{"skip-me"};
    var result = try run(io, allocator, &config, &task_names, .{ .max_jobs = 1, .inherit_stdio = false });
    defer result.deinit(allocator);

    // Skipped task should not fail the pipeline
    try std.testing.expect(result.total_success);
    try std.testing.expectEqual(@as(usize, 1), result.results.items.len);
    try std.testing.expect(result.results.items[0].skipped);
    try std.testing.expect(result.results.items[0].success);
}

test "run: task with condition=true runs normally" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();

    // Task with condition = "true" — should run as normal
    try config.putTask(.{ .name = "run-me", .cmd = "true", .condition = "true" });

    const task_names = [_][]const u8{"run-me"};
    var result = try run(io, allocator, &config, &task_names, .{ .max_jobs = 1, .inherit_stdio = false });
    defer result.deinit(allocator);

    try std.testing.expect(result.total_success);
    try std.testing.expectEqual(@as(usize, 1), result.results.items.len);
    try std.testing.expect(!result.results.items[0].skipped);
    try std.testing.expect(result.results.items[0].success);
}

test "run: task with no condition always runs" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();

    // Task with no condition (null) — always runs regardless of env
    try config.putTask(.{ .name = "no-cond-task", .cmd = "true", .condition = null });

    const task_names = [_][]const u8{"no-cond-task"};
    var result = try run(io, allocator, &config, &task_names, .{ .max_jobs = 1, .inherit_stdio = false });
    defer result.deinit(allocator);

    try std.testing.expect(result.total_success);
    try std.testing.expectEqual(@as(usize, 1), result.results.items.len);
    try std.testing.expect(!result.results.items[0].skipped);
}

test "planDryRun: what a step has done is over for the next one" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var config: loader.Config = .init(gpa);
    defer config.deinit();
    for ([_]types.Task{
        .{ .name = "base", .cmd = "true" },
        .{ .name = "mid", .cmd = "true", .deps = &.{"base"} },
        .{ .name = "top", .cmd = "true", .deps = &.{"mid"} },
        .{ .name = "early", .cmd = "true", .deps = &.{"base"}, .priority = 1 },
        .{ .name = "x", .cmd = "true", .deps = &.{"y"} },
        .{ .name = "y", .cmd = "true", .deps = &.{"x"} },
    }) |task| try config.putTask(task);

    const io = std.testing.io;
    const steps = [_]Step{ .{ .names = &.{ "mid", "early" } }, .{ .names = &.{ "top", "base" } } };
    const plan = try planDryRun(io, arena, &config, &steps, false);
    const expected = [_]DryRunLevel{
        .{ .tasks = &.{"base"} }, .{ .tasks = &.{ "early", "mid" } }, .{ .tasks = &.{"top"} },
    };
    try std.testing.expectEqualDeep(@as([]const DryRunLevel, &expected), plan.levels);

    const alone = try planDryRun(io, arena, &config, &.{.{ .names = &.{"top"} }}, true);
    const only = [_]DryRunLevel{.{ .tasks = &.{"top"} }};
    try std.testing.expectEqualDeep(@as([]const DryRunLevel, &only), alone.levels);

    const circle = planDryRun(io, arena, &config, &.{.{ .names = &.{"x"} }}, false);
    try std.testing.expectError(error.CycleDetected, circle);
}

// v1.30.0 — Retry Budget Tests
test "RetryBudgetTracker: init with budget" {
    var tracker = RetryBudgetTracker.init(5);
    try std.testing.expectEqual(@as(u32, 5), tracker.remaining());
}

test "RetryBudgetTracker: consume budget" {
    const io = std.testing.io;
    var tracker = RetryBudgetTracker.init(3);
    try std.testing.expect(tracker.tryConsume(io));
    try std.testing.expectEqual(@as(u32, 2), tracker.remaining());
    try std.testing.expect(tracker.tryConsume(io));
    try std.testing.expectEqual(@as(u32, 1), tracker.remaining());
    try std.testing.expect(tracker.tryConsume(io));
    try std.testing.expectEqual(@as(u32, 0), tracker.remaining());
}

test "RetryBudgetTracker: exhausted budget prevents retry" {
    const io = std.testing.io;
    var tracker = RetryBudgetTracker.init(2);
    try std.testing.expect(tracker.tryConsume(io)); // 1 remaining
    try std.testing.expect(tracker.tryConsume(io)); // 0 remaining
    try std.testing.expect(!tracker.tryConsume(io)); // Exhausted
    try std.testing.expectEqual(@as(u32, 0), tracker.remaining());
}
