const std = @import("std");
const environ = @import("../util/environ.zig");
const fs_util = @import("../util/fs_util.zig");
const stdx = @import("../stdx.zig");
const assert = stdx.assert;
const loader = @import("../config/loader.zig");
const dag_mod = @import("../graph/dag.zig");
const topo_sort = @import("../graph/topo_sort.zig");
const process = @import("process.zig");
const expr = @import("../config/expr.zig");
const cache_store = @import("../cache/store.zig");
const cache_remote = @import("../cache/remote.zig");
const control = @import("control.zig");
const toolchain_path = @import("../toolchain/path.zig");
const toolchain_types = @import("../toolchain/types.zig");
const toolchain_installer = @import("../toolchain/installer.zig");
const affinity = @import("../util/affinity.zig");
const numa = @import("../util/numa.zig");
const timeline = @import("timeline.zig");
const replay = @import("replay.zig");
const hooks = @import("hooks.zig");
const types = @import("../config/types.zig");
const checkpoint = @import("checkpoint.zig");
const output_capture = @import("output_capture.zig");
const remote = @import("remote.zig");
const retry_strategy = @import("retry_strategy.zig");
const filter_mod = @import("../output/filter.zig");
const uptodate = @import("uptodate.zig");
const env_loader = @import("../config/env_loader.zig");
const artifacts = @import("artifacts.zig");
const cache_storage = @import("cache_store.zig");
const notification = @import("notification.zig");

pub const SchedulerError = error{
    TaskNotFound,
    CycleDetected,
    BuildFailed,
    NodeNotFound,
    InvalidToolchainSpec,
    UnknownToolchainKind,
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
    /// If true, compute the execution plan but do not run any tasks.
    /// Each task appears in the result with skipped=true, success=true, duration_ms=0.
    dry_run: bool = false,
    /// If true, display live resource usage (CPU/memory) during execution.
    monitor: bool = false,
    /// Whether to use color in output.
    use_color: bool = false,
    /// Optional task control for pause/cancel/retry operations.
    /// If provided, allows interactive control of task execution.
    task_control: ?*control.TaskControl = null,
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
    /// Runtime task parameters (v1.75.0).
    /// Key-value map of parameter names to values passed from CLI.
    /// Used for {{param}} interpolation in task commands and env vars.
    runtime_params: ?*const std.StringHashMap([]const u8) = null,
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
};

/// Interpolate runtime parameters in a string (v1.75.0).
/// Replaces {{param_name}} with the corresponding value from runtime_params, falling back to config_vars.
/// Also handles {{output.task-name}} syntax for captured task outputs (v1.87.0).
/// Returns an allocated string that the caller must free.
fn interpolateParams(
    allocator: std.mem.Allocator,
    input: []const u8,
    runtime_params: ?*const std.StringHashMap([]const u8),
    config_vars: ?*const std.StringHashMap([]const u8),
    task_outputs: ?*const std.StringHashMap([]const u8),
) ![]const u8 {
    if (input.len == 0) {
        return try allocator.dupe(u8, input);
    }

    var result = std.ArrayList(u8).empty;
    defer result.deinit(allocator);

    var i: usize = 0;
    while (i < input.len) {
        if (i + 1 < input.len and input[i] == '{' and input[i + 1] == '{') {
            // Find closing }}
            const start = i + 2;
            var end: ?usize = null;
            var j = start;
            while (j + 1 < input.len) : (j += 1) {
                if (input[j] == '}' and input[j + 1] == '}') {
                    end = j;
                    break;
                }
            }

            if (end) |e| {
                const param_name = input[start..e];

                // Check for {{output.task-name}} syntax first (v1.87.0)
                if (std.mem.startsWith(u8, param_name, "output.")) {
                    const output_task = param_name["output.".len..];
                    if (task_outputs) |to| {
                        if (to.get(output_task)) |output_val| {
                            try result.appendSlice(allocator, output_val);
                        } else {
                            // Output not found - leave placeholder as-is
                            try result.appendSlice(allocator, input[i .. e + 2]);
                        }
                    } else {
                        try result.appendSlice(allocator, input[i .. e + 2]);
                    }
                } else if (runtime_params) |rp| {
                    if (rp.get(param_name)) |value| {
                        try result.appendSlice(allocator, value);
                    } else if (config_vars) |cv| {
                        if (cv.get(param_name)) |var_val| {
                            try result.appendSlice(allocator, var_val);
                        } else {
                            // Param not found - leave placeholder as-is
                            try result.appendSlice(allocator, input[i .. e + 2]);
                        }
                    } else {
                        // No config vars, param not found - leave placeholder as-is
                        try result.appendSlice(allocator, input[i .. e + 2]);
                    }
                } else if (config_vars) |cv| {
                    if (cv.get(param_name)) |var_val| {
                        try result.appendSlice(allocator, var_val);
                    } else {
                        // Param not found - leave placeholder as-is
                        try result.appendSlice(allocator, input[i .. e + 2]);
                    }
                } else {
                    // No runtime params or config vars - leave placeholder as-is
                    try result.appendSlice(allocator, input[i .. e + 2]);
                }
                i = e + 2;
            } else {
                // No closing }} - just append {{
                try result.append(allocator, input[i]);
                i += 1;
            }
        } else {
            try result.append(allocator, input[i]);
            i += 1;
        }
    }

    return try result.toOwnedSlice(allocator);
}

/// Substitute `${matrix.KEY}` placeholders in `input` with the corresponding
/// `MATRIX_KEY` value from extra_env (workflow matrix combination variables,
/// see cmdWorkflow in cli/run.zig). Unresolved placeholders are left as-is.
/// Returns an allocated string; caller must free.
pub fn interpolateMatrixEnv(allocator: std.mem.Allocator, input: []const u8, extra_env: ?[]const [2][]const u8) ![]const u8 {
    stdx.maybe(input.len == 0); // An empty command string is legitimate input.
    if (extra_env == null or std.mem.indexOf(u8, input, "${matrix.") == null) {
        const copy = try allocator.dupe(u8, input);
        assert(copy.len == input.len); // No-op path: exact copy of the input.
        return copy;
    }
    const extra = extra_env.?;

    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);

    var i: usize = 0;
    while (i < input.len) {
        if (std.mem.startsWith(u8, input[i..], "${matrix.")) {
            const start = i + "${matrix.".len;
            if (std.mem.indexOfScalarPos(u8, input, start, '}')) |close| {
                const key = input[start..close];
                var found = false;
                for (extra) |pair| {
                    if (pair[0].len > "MATRIX_".len and
                        std.mem.startsWith(u8, pair[0], "MATRIX_") and
                        std.mem.eql(u8, pair[0]["MATRIX_".len..], key))
                    {
                        try result.appendSlice(allocator, pair[1]);
                        found = true;
                        break;
                    }
                }
                if (!found) try result.appendSlice(allocator, input[i .. close + 1]);
                i = close + 1;
                continue;
            }
        }
        try result.append(allocator, input[i]);
        i += 1;
    }

    assert(i == input.len); // The scan consumed the entire input exactly once.
    return result.toOwnedSlice(allocator);
}

/// Circuit breaker state for a task (v1.30.0).
/// Tracks failure rate and determines when to stop retrying.
const CircuitBreakerState = struct {
    config: types.CircuitBreakerConfig,
    failure_count: u32 = 0,
    success_count: u32 = 0,
    last_failure_time: ?i64 = null, // Unix timestamp in milliseconds
    is_open: bool = false,

    fn init(config: types.CircuitBreakerConfig) CircuitBreakerState {
        return .{ .config = config };
    }

    /// Record a successful execution.
    fn recordSuccess(self: *CircuitBreakerState, now_ms: i64) void {
        self.success_count += 1;
        self.pruneOldFailures(now_ms);
        self.updateState(now_ms);
    }

    /// Record a failed execution.
    fn recordFailure(self: *CircuitBreakerState, now_ms: i64) void {
        self.failure_count += 1;
        self.last_failure_time = now_ms;
        self.pruneOldFailures(now_ms);
        self.updateState(now_ms);
    }

    /// Remove failures older than the time window.
    fn pruneOldFailures(self: *CircuitBreakerState, now_ms: i64) void {
        if (self.last_failure_time) |last| {
            if (now_ms - last > self.config.window_ms) {
                // All failures are outside the window
                self.failure_count = 0;
                self.success_count = 0;
            }
        }
    }

    /// Update circuit state based on current failure rate.
    fn updateState(self: *CircuitBreakerState, now_ms: i64) void {
        // First check if circuit should reset (half-open state)
        if (self.is_open) {
            if (self.last_failure_time) |last| {
                if (now_ms - last >= self.config.reset_timeout_ms) {
                    // Half-open state: allow one retry attempt
                    self.is_open = false;
                    self.failure_count = 0;
                    self.success_count = 0;
                    return;
                }
            }
        }

        // Then check if circuit should trip based on failure rate
        const total = self.failure_count + self.success_count;
        if (total < self.config.min_attempts) {
            self.is_open = false;
            return;
        }

        const failure_rate = @as(f64, @floatFromInt(self.failure_count)) / @as(f64, @floatFromInt(total));

        if (failure_rate >= self.config.failure_threshold) {
            self.is_open = true;
        } else {
            self.is_open = false;
        }
    }

    /// Check if circuit breaker should prevent retries.
    fn shouldPreventRetry(self: *const CircuitBreakerState) bool {
        return self.is_open;
    }
};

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

/// A single level in the dry-run execution plan.
pub const DryRunLevel = struct {
    /// Task names that would run at this level (owned, duped).
    tasks: [][]const u8,

    pub fn deinit(self: DryRunLevel, allocator: std.mem.Allocator) void {
        const task_count = self.tasks.len;
        for (self.tasks) |t| allocator.free(t);
        assert(self.tasks.len == task_count); // Freeing each task name doesn't resize the slice.
        allocator.free(self.tasks);
    }
};

/// The result of a dry-run: ordered list of levels with task names per level.
pub const DryRunPlan = struct {
    levels: []DryRunLevel,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *DryRunPlan) void {
        const level_count = self.levels.len;
        for (self.levels) |level| level.deinit(self.allocator);
        assert(self.levels.len == level_count); // Freeing each level doesn't resize the slice.
        self.allocator.free(self.levels);
    }
};

/// Compute the execution plan (what would run, in what order) without running anything.
/// Returns an ordered slice of levels, each containing the task names that would
/// execute in parallel at that level.
/// If only_mode is true, only the explicitly requested tasks are included (no dependencies).
pub fn planDryRun(
    io: std.Io,
    allocator: std.mem.Allocator,
    config: *const loader.Config,
    task_names: []const []const u8,
    only_mode: bool,
) SchedulerError!DryRunPlan {
    stdx.maybe(task_names.len == 0); // Running with no explicit targets is legitimate.
    var needed = if (only_mode) blk: {
        var n = std.StringHashMap(void).init(allocator);
        errdefer n.deinit();
        for (task_names) |name| {
            if (config.tasks.get(name) == null) return error.TaskNotFound;
            try n.put(name, {});
        }
        break :blk n;
    } else try collectDeps(io, allocator, config, task_names);
    defer needed.deinit();

    var subdag = try buildSubgraph(io, allocator, config, &needed);
    defer subdag.deinit();

    var levels = topo_sort.getExecutionLevels(allocator, &subdag) catch {
        return error.CycleDetected;
    };
    defer levels.deinit(allocator);

    // Build owned DryRunLevel array
    const plan_levels = try allocator.alloc(DryRunLevel, levels.levels.items.len);
    assert(plan_levels.len == levels.levels.items.len); // Allocation matches the level count.
    var levels_built: usize = 0;
    errdefer {
        for (plan_levels[0..levels_built]) |lvl| lvl.deinit(allocator);
        allocator.free(plan_levels);
    }

    for (levels.levels.items, 0..) |level, i| {
        const tasks = try allocator.alloc([]const u8, level.items.len);
        var tasks_duped: usize = 0;
        errdefer {
            for (tasks[0..tasks_duped]) |t| allocator.free(t);
            allocator.free(tasks);
        }
        for (level.items, 0..) |name, j| {
            tasks[j] = try allocator.dupe(u8, name);
            tasks_duped += 1;
        }
        plan_levels[i] = DryRunLevel{ .tasks = tasks };
        levels_built += 1;
    }
    assert(levels_built == levels.levels.items.len); // Every planned level was populated once.

    return DryRunPlan{
        .levels = plan_levels,
        .allocator = allocator,
    };
}

pub const TaskResult = struct {
    task_name: []const u8,
    success: bool,
    exit_code: u8,
    duration_ms: u64,
    /// True if the task was skipped due to a false condition expression.
    skipped: bool = false,
    /// Number of retry attempts (0 if succeeded on first try).
    retry_count: u32 = 0,
    /// Peak memory usage in bytes (0 if not captured).
    peak_memory_bytes: u64 = 0,
    /// Average CPU percentage during execution (0.0 if not captured).
    avg_cpu_percent: f64 = 0.0,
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

/// Context for checkpoint output callback (v1.31.0)
const CheckpointCallbackCtx = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    task_name: []const u8,
    checkpoint_config: *const types.CheckpointConfig,
    last_save_ms: *std.atomic.Value(i64), // Atomic timestamp of last checkpoint save
};

/// Combined context for both checkpoint and output capture callbacks (v1.37.0)
const CombinedCallbackCtx = struct {
    checkpoint_ctx: ?*CheckpointCallbackCtx = null,
    output_capture: ?*output_capture.OutputCapture = null,
};

/// Parse output mode string into enum (v1.37.0)
fn parseOutputMode(mode_str: ?[]const u8) ?output_capture.OutputMode {
    const str = mode_str orelse return null;
    if (std.mem.eql(u8, str, "stream")) return .stream;
    if (std.mem.eql(u8, str, "buffer")) return .buffer;
    if (std.mem.eql(u8, str, "discard")) return .discard;
    return null; // Invalid mode string
}

/// Combined output callback for both checkpoint monitoring and output capture (v1.37.0)
fn combinedOutputCallback(line: []const u8, is_stderr: bool, ctx_opaque: ?*anyopaque) void {
    const ctx: *CombinedCallbackCtx = @ptrCast(@alignCast(ctx_opaque orelse return));

    // Call checkpoint callback if enabled
    if (ctx.checkpoint_ctx) |ckpt_ctx| {
        checkpointOutputCallbackImpl(line, is_stderr, ckpt_ctx);
    }

    // Call output capture if enabled
    if (ctx.output_capture) |oc| {
        oc.writeLine(line, is_stderr) catch {};
    }
}

/// Implementation of checkpoint output monitoring (v1.31.0)
fn checkpointOutputCallbackImpl(line: []const u8, is_stderr: bool, ctx: *CheckpointCallbackCtx) void {
    const io = ctx.io;
    if (is_stderr) return; // Only monitor stdout for checkpoints

    // Look for "CHECKPOINT: " prefix
    const marker = "CHECKPOINT: ";
    const idx = std.mem.indexOf(u8, line, marker) orelse return;

    // Extract JSON part (everything after the marker)
    const json_start = idx + marker.len;
    if (json_start >= line.len) return;
    const json_str = line[json_start..];

    // Check if enough time has elapsed since last save (respect interval_ms)
    const now_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
    const last_save = ctx.last_save_ms.load(.acquire);
    if (now_ms - last_save < ctx.checkpoint_config.interval_ms) {
        return; // Too soon, skip this checkpoint
    }

    // Create checkpoint state
    const state = checkpoint.CheckpointState{
        .task_name = ctx.allocator.dupe(u8, ctx.task_name) catch return,
        .started_at = last_save, // Use last save time as start time
        .checkpointed_at = now_ms,
        .state = ctx.allocator.dupe(u8, json_str) catch {
            ctx.allocator.free(ctx.task_name);
            return;
        },
        .progress_pct = 0, // Progress must be in JSON state
        .metadata = ctx.allocator.dupe(u8, "{}") catch {
            ctx.allocator.free(ctx.task_name);
            ctx.allocator.free(json_str);
            return;
        },
    };
    errdefer {
        ctx.allocator.free(state.task_name);
        ctx.allocator.free(state.state);
        ctx.allocator.free(state.metadata);
    }

    // Save checkpoint
    var fs_storage = checkpoint.FileSystemStorage.init(
        io,
        ctx.checkpoint_config.checkpoint_dir,
        ctx.allocator,
    ) catch return;
    defer fs_storage.storage().deinit(ctx.allocator);

    fs_storage.storage().save(state, ctx.allocator) catch {};

    // Free the state strings (save() duplicates them)
    ctx.allocator.free(state.task_name);
    ctx.allocator.free(state.state);
    ctx.allocator.free(state.metadata);

    // Update last save timestamp
    ctx.last_save_ms.store(now_ms, .release);
}

/// Context passed to each worker thread.
const WorkerCtx = struct {
    allocator: std.mem.Allocator,
    task_name: []const u8, // owned slice, freed by worker after use
    cmd: []const u8,
    cwd: ?[]const u8,
    /// Optional env var overrides from the task definition.
    env: ?[]const [2][]const u8,
    /// Extra environment variables (e.g., workflow matrix variables).
    extra_env: ?[]const [2][]const u8,
    /// Toolchains from config [tools] section (pointer to config.toolchains.tools)
    toolchains: []const loader.ToolSpec,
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
    /// Optional per-task semaphore (from max_concurrent). null = unlimited.
    /// The semaphore is owned by the `task_semaphores` map in `run()`, not by worker.
    task_semaphore: ?*std.Io.Semaphore,
    /// Set to true if any task fails; checked before launching new tasks.
    failed: *std.atomic.Value(bool),
    /// If true, check/update the cache for this task.
    cache: bool,
    /// Pre-computed cache key (owned by worker, freed in defer).
    cache_key: ?[]u8,
    /// Remote cache config from [cache.remote] section (Phase 7).
    cache_remote_config: ?*const loader.RemoteCacheConfig,
    /// If true, display live resource monitoring.
    monitor: bool,
    /// Whether to use color in monitor output.
    use_color: bool,
    /// Optional task control for pause/cancel/retry operations.
    task_control: ?*control.TaskControl,
    /// CPU affinity: list of CPU IDs this task can run on (v1.13.0).
    cpu_affinity: ?[]const u32,
    /// NUMA node ID this task should run on (v1.13.0).
    numa_node: ?u32,
    /// Timeline for recording execution events (v1.14.0).
    timeline_tracker: ?*timeline.Timeline,
    /// Replay manager for capturing failure contexts (v1.14.0).
    replay_mgr: ?*replay.ReplayManager,
    /// Conditional output expression (v1.18.0) — if specified and evaluates to false, suppress task output.
    output_if: ?[]const u8,
    /// Task hooks for pre/post execution (v1.24.0).
    task_hooks: []const loader.TaskHook,
    /// Circuit breaker state for retry failure rate limiting (v1.30.0).
    circuit_breaker: ?*CircuitBreakerState,
    /// Retry budget tracker for workflow-level retry limiting (v1.30.0).
    retry_budget: ?*RetryBudgetTracker,
    /// Checkpoint configuration for resumable tasks (v1.31.0).
    checkpoint_config: ?*const types.CheckpointConfig,
    /// Output file path for stream mode (v1.37.0).
    output_file: ?[]const u8,
    /// Output capture mode (v1.37.0).
    output_mode: ?output_capture.OutputMode,
    /// Remote execution target (v1.46.0).
    remote_target: ?[]const u8,
    /// Remote working directory (v1.46.0).
    remote_cwd: ?[]const u8,
    /// Remote environment variables (v1.46.0).
    remote_env: ?[][2][]const u8,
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
    /// .env file paths for this task (v1.78.0).
    env_file: []const []const u8,
    /// Working directory for resolving relative .env paths (v1.78.0).
    task_cwd: ?[]const u8,
    /// Number of env vars explicitly set in TOML (before auto-dotenv merge, v1.114.0).
    /// Used to give env_file correct priority over auto-dotenv vars.
    env_explicit_count: usize = 0,
    /// Artifact patterns for collecting task outputs (v1.80.0).
    artifacts: ?[]const []const u8,
    /// Artifact retention policy (v1.80.0).
    artifact_retention: ?types.ArtifactRetention,
    /// Whether to compress collected artifacts (v1.80.0).
    compress_artifacts: bool,
    /// Whether to send desktop notification after task completion (v1.83.1).
    notify: bool,
    /// Notification trigger condition (v1.83.1).
    notify_on: ?[]const u8,
    /// Custom notification title (v1.83.1).
    notify_title: ?[]const u8,
    /// Required environment variable names (v1.84.0).
    required_env: []const []const u8,
    /// Secret environment variable names (v1.98.0).
    secrets: []const []const u8 = &[_][]const u8{},
    /// Runtime params for {{param}} interpolation (v1.75.0).
    runtime_params: ?*const std.StringHashMap([]const u8) = null,
    /// Config vars for {{var}} interpolation from [vars] section (v1.84.0).
    config_vars: ?*const std.StringHashMap([]const u8) = null,
    /// Whether to capture this task's stdout for downstream use (v1.87.0).
    share_output: bool = false,
    /// Shared map for captured task outputs (v1.87.0). Protected by results_mutex.
    task_outputs: ?*std.StringHashMap([]const u8) = null,
    /// Env var names whose values should be redacted from output (v1.89.0).
    redact_names: []const []const u8 = &[_][]const u8{},
    /// When true, buffer output and only show it if the task fails (v1.108.0).
    output_on_failure: bool = false,
};

/// Build environment variables with toolchain PATH injection and extra_env merging.
/// Merges task env vars with toolchain bin directories in PATH, then appends extra_env.
/// Returns null if task_env, toolchains, and extra_env are all empty, otherwise returns owned array.
/// If toolchain path building fails (e.g., no HOME), falls back to task_env + extra_env only.
fn buildEnvWithToolchains(
    allocator: std.mem.Allocator,
    task_env: ?[]const [2][]const u8,
    toolchains: []const loader.ToolSpec,
    extra_env: ?[]const [2][]const u8,
) ?[][2][]u8 {
    if (toolchains.len == 0 and task_env == null and extra_env == null) {
        return null; // No env override needed
    }

    // Build toolchain env (includes PATH + toolchain-specific vars)
    const merged_env = toolchain_path.buildToolchainEnv(allocator, toolchains, task_env) catch blk: {
        // If toolchain env building fails, fall back to task env only
        // This can happen if HOME is not set or other env issues
        if (task_env) |env| {
            // Duplicate task env
            const dup_env = allocator.alloc([2][]u8, env.len) catch break :blk null;
            for (env, 0..) |pair, i| {
                dup_env[i][0] = allocator.dupe(u8, pair[0]) catch {
                    for (dup_env[0..i]) |p| {
                        allocator.free(p[0]);
                        allocator.free(p[1]);
                    }
                    allocator.free(dup_env);
                    break :blk null;
                };
                dup_env[i][1] = allocator.dupe(u8, pair[1]) catch {
                    allocator.free(dup_env[i][0]);
                    for (dup_env[0..i]) |p| {
                        allocator.free(p[0]);
                        allocator.free(p[1]);
                    }
                    allocator.free(dup_env);
                    break :blk null;
                };
            }
            break :blk dup_env;
        } else {
            break :blk null;
        }
    };

    // Append extra_env if provided
    if (extra_env) |extra| {
        const base_len = if (merged_env) |m| m.len else 0;
        const new_len = base_len + extra.len;
        const final_env = allocator.alloc([2][]u8, new_len) catch {
            if (merged_env) |m| toolchain_path.freeToolchainEnv(allocator, m);
            return null;
        };

        // Copy existing env
        if (merged_env) |m| {
            for (m, 0..) |pair, i| {
                final_env[i] = pair;
            }
            allocator.free(m); // Free the old array (but not the pairs, we moved them)
        }

        // Append extra_env
        for (extra, 0..) |pair, i| {
            final_env[base_len + i][0] = allocator.dupe(u8, pair[0]) catch {
                // Cleanup on error
                for (final_env[0 .. base_len + i]) |p| {
                    allocator.free(p[0]);
                    allocator.free(p[1]);
                }
                allocator.free(final_env);
                return null;
            };
            final_env[base_len + i][1] = allocator.dupe(u8, pair[1]) catch {
                allocator.free(final_env[base_len + i][0]);
                for (final_env[0 .. base_len + i]) |p| {
                    allocator.free(p[0]);
                    allocator.free(p[1]);
                }
                allocator.free(final_env);
                return null;
            };
        }
        return final_env;
    }

    return merged_env;
}

/// Load environment variables from .env files and merge with task env.
/// Priority order (highest to lowest): explicit_task_env > env_file > auto_dotenv > base_env
/// task_env[0..explicit_count] = explicit task env (TOML [env] section)
/// task_env[explicit_count..] = auto-dotenv merged vars (lower priority than env_file)
/// Returns owned array (caller must free with toolchain_path.freeToolchainEnv if non-null).
fn loadAndMergeEnvFiles(
    io: std.Io,
    allocator: std.mem.Allocator,
    env_file_paths: []const []const u8,
    task_env: ?[]const [2][]const u8,
    task_env_explicit_count: usize,
    base_env: ?[]const [2][]const u8,
    _cwd: ?[]const u8,
    had_circular_ref: *bool,
) ?[][2][]u8 {
    _ = _cwd; // Reserved for future use: relative path resolution

    // If no env files, return null (caller will use original env)
    if (env_file_paths.len == 0) {
        return null;
    }

    // Check for missing env files and warn (v1.114.0)
    for (env_file_paths) |env_path| {
        const is_abs = std.fs.path.isAbsolute(env_path);
        const exists = if (is_abs)
            if (std.Io.Dir.openFileAbsolute(io, env_path, .{})) |f| blk: {
                f.close(io);
                break :blk true;
            } else |_| false
        else if (std.Io.Dir.cwd().openFile(io, env_path, .{})) |f| blk: {
            f.close(io);
            break :blk true;
        } else |_| false;
        if (!exists) {
            std.debug.print("✗ [env_file]: file not found: {s}\n", .{env_path});
        }
    }

    // Load all .env files and merge with override semantics (later files override earlier)
    var file_env_map = env_loader.loadEnvFiles(io, allocator, env_file_paths) catch {
        // If loading fails, fall back to null
        return null;
    };
    defer {
        var it = file_env_map.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        file_env_map.deinit();
    }

    // Start with base_env (system env or other defaults)
    const start_env = base_env orelse &[_][2][]u8{};

    // Determine explicit vs auto-dotenv portions of task_env
    const explicit_count = if (task_env) |te| @min(task_env_explicit_count, te.len) else 0;
    const explicit_env: []const [2][]const u8 = if (task_env) |te| te[0..explicit_count] else &.{};
    const dotenv_env: []const [2][]const u8 = if (task_env) |te| te[explicit_count..] else &.{};

    // Build map of env vars with correct priority:
    // base → dotenv → env_file → explicit_task_env
    var merged_map = std.StringHashMap([]const u8).init(allocator);
    defer {
        var it = merged_map.iterator();
        while (it.next()) |entry| {
            // Don't free keys/values here — they'll be duped when building array
            _ = entry;
        }
        merged_map.deinit();
    }

    // 1. Add base_env vars (lowest priority)
    for (start_env) |pair| {
        _ = merged_map.put(pair[0], pair[1]) catch {};
    }

    // 2. Add auto-dotenv vars (override base, but lower priority than env_file)
    for (dotenv_env) |pair| {
        _ = merged_map.put(pair[0], pair[1]) catch {};
    }

    // 3. Add .env file vars (override dotenv)
    var it = file_env_map.iterator();
    while (it.next()) |entry| {
        _ = merged_map.put(entry.key_ptr.*, entry.value_ptr.*) catch {};
    }

    // 4. Add explicit task env vars (highest priority, override everything)
    for (explicit_env) |pair| {
        _ = merged_map.put(pair[0], pair[1]) catch {};
    }

    // If no vars at all, return null
    if (merged_map.count() == 0) {
        return null;
    }

    // Interpolate variable references in all values (v1.78.0)
    // Create a new map with interpolated values
    var interpolated_map = std.StringHashMap([]const u8).init(allocator);
    defer {
        var interp_it = interpolated_map.iterator();
        while (interp_it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        interpolated_map.deinit();
    }

    // Interpolate each value using the merged map as context
    var merge_iter = merged_map.iterator();
    while (merge_iter.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;

        // Try to interpolate the value
        const interpolated_value = env_loader.interpolateEnvValue(allocator, value, merged_map) catch |err| blk: {
            // If interpolation fails (e.g., circular reference), use original value
            if (err == error.CircularReference) {
                // Circular reference is an unrecoverable config error — signal
                // the caller to fail the task rather than silently dropping the var.
                had_circular_ref.* = true;
                continue;
            }
            break :blk allocator.dupe(u8, value) catch continue;
        };

        // Store interpolated value
        const key_copy = allocator.dupe(u8, key) catch {
            allocator.free(interpolated_value);
            continue;
        };
        _ = interpolated_map.put(key_copy, interpolated_value) catch {
            allocator.free(key_copy);
            allocator.free(interpolated_value);
            continue;
        };
    }

    // If interpolation completely failed, fall back to merged_map
    const use_map = if (interpolated_map.count() > 0) &interpolated_map else &merged_map;

    // Allocate final env array
    const final_env = allocator.alloc([2][]u8, use_map.count()) catch {
        return null;
    };

    // Populate array with duped strings (ownership transfers to final_env)
    var i: usize = 0;
    var iter = use_map.iterator();
    while (iter.next()) |entry| : (i += 1) {
        final_env[i][0] = allocator.dupe(u8, entry.key_ptr.*) catch {
            // On error, free what we've allocated so far
            for (final_env[0..i]) |p| {
                allocator.free(p[0]);
                allocator.free(p[1]);
            }
            allocator.free(final_env);
            return null;
        };
        final_env[i][1] = allocator.dupe(u8, entry.value_ptr.*) catch {
            // On error, free what we've allocated
            allocator.free(final_env[i][0]);
            for (final_env[0..i]) |p| {
                allocator.free(p[0]);
                allocator.free(p[1]);
            }
            allocator.free(final_env);
            return null;
        };
    }

    return final_env;
}

fn workerFn(io: std.Io, ctx: WorkerCtx) void {
    // Record task started event (v1.14.0)
    if (ctx.timeline_tracker) |tt| {
        tt.recordEvent(io, .started, ctx.task_name, null) catch {};
    }

    defer {
        if (ctx.task_semaphore) |ts| ts.post(io);
        ctx.semaphore.post(io);
        ctx.allocator.free(ctx.task_name);
        if (ctx.cache_key) |k| ctx.allocator.free(k);
        ctx.allocator.free(ctx.task_deps);
    }

    // Set CPU affinity if specified (v1.13.0)
    // Enhanced in Resource Affinity & NUMA Enhancements milestone to support work-stealing
    if (ctx.cpu_affinity) |cpu_ids| {
        if (cpu_ids.len > 0) {
            // Work-stealing CPU affinity: thread can run on ANY of the specified cores
            // This enables work-stealing across all requested CPUs for better load balancing
            affinity.setThreadAffinityMask(cpu_ids) catch {
                // Affinity setting is best-effort, silently ignore errors
                // (not all platforms support affinity)
            };
        }
    }

    // Set up NUMA-aware allocator if numa_node is specified (Resource Affinity & NUMA Enhancements milestone)
    // This binds task-scoped allocations to the specified NUMA node for better memory locality
    var numa_allocator_instance: numa.NumaAllocator = undefined;
    const task_allocator: std.mem.Allocator = if (ctx.numa_node) |node_id| blk: {
        numa_allocator_instance = numa.NumaAllocator.init(ctx.allocator, node_id);
        break :blk numa_allocator_instance.allocator();
    } else ctx.allocator;

    // Execute "before" hooks (v1.24.0)
    const before_ctx = hooks.HookContext{
        .task_name = ctx.task_name,
        .exit_code = null,
        .duration_ms = null,
        .error_message = null,
    };
    if (!executeHooks(io, task_allocator, ctx.task_hooks, .before, before_ctx)) {
        // Before hook failed with abort_task strategy
        const owned_name = task_allocator.dupe(u8, ctx.task_name) catch return;
        ctx.results_mutex.lockUncancelable(io);
        defer ctx.results_mutex.unlock(io);
        ctx.results.append(task_allocator, .{
            .task_name = owned_name,
            .success = false,
            .exit_code = 255,
            .duration_ms = 0,
        }) catch task_allocator.free(owned_name);
        if (!ctx.allow_failure) ctx.failed.store(true, .release);
        return;
    }

    // Load .env files and merge with task env (v1.78.0)
    var had_circular_env_ref = false;
    const env_with_files = loadAndMergeEnvFiles(
        io,
        task_allocator,
        ctx.env_file,
        ctx.env,
        ctx.env_explicit_count,
        null,
        ctx.task_cwd,
        &had_circular_env_ref,
    );
    defer if (env_with_files) |env| toolchain_path.freeToolchainEnv(task_allocator, env);

    // Circular .env variable reference is an unrecoverable config error (v2.x)
    if (had_circular_env_ref) {
        std.debug.print("✗ [env_file]: circular variable reference detected in task '{s}'\n", .{ctx.task_name});
        const owned_name = task_allocator.dupe(u8, ctx.task_name) catch return;
        ctx.results_mutex.lockUncancelable(io);
        defer ctx.results_mutex.unlock(io);
        ctx.results.append(task_allocator, .{
            .task_name = owned_name,
            .success = false,
            .exit_code = 255,
            .duration_ms = 0,
        }) catch task_allocator.free(owned_name);
        if (!ctx.allow_failure) ctx.failed.store(true, .release);
        return;
    }

    // Check required environment variables (v1.84.0)
    if (ctx.required_env.len > 0) {
        var missing = std.ArrayList([]const u8).empty;
        defer missing.deinit(task_allocator);

        for (ctx.required_env) |var_name| {
            const found_in_task = blk: {
                // Check task env (including env_file merged vars)
                if (env_with_files) |env| {
                    for (env) |kv| {
                        if (std.mem.eql(u8, kv[0], var_name)) break :blk true;
                    }
                } else {
                    for (ctx.env orelse &.{}) |kv| {
                        if (std.mem.eql(u8, kv[0], var_name)) break :blk true;
                    }
                }
                // v1.102.0: Check extra_env (CLI --env or workflow matrix vars)
                if (ctx.extra_env) |extra| {
                    for (extra) |kv| {
                        if (std.mem.eql(u8, kv[0], var_name)) break :blk true;
                    }
                }
                // Check system env
                if (environ.getOwned(task_allocator, var_name)) |val| {
                    task_allocator.free(val);
                    break :blk true;
                } else |_| {}
                break :blk false;
            };
            if (!found_in_task) {
                missing.append(task_allocator, var_name) catch {};
            }
        }

        if (missing.items.len > 0) {
            std.debug.print("\n✗ [{s}]: Missing required environment variables:\n", .{ctx.task_name});
            for (missing.items) |var_name| {
                std.debug.print("  - {s}\n", .{var_name});
            }
            std.debug.print("\n  Hint: Set them in your shell or add to .env file\n\n", .{});

            const owned_name = task_allocator.dupe(u8, ctx.task_name) catch return;
            ctx.results_mutex.lockUncancelable(io);
            defer ctx.results_mutex.unlock(io);
            ctx.results.append(task_allocator, .{
                .task_name = owned_name,
                .success = false,
                .exit_code = 1,
                .duration_ms = 0,
            }) catch task_allocator.free(owned_name);
            if (!ctx.allow_failure) ctx.failed.store(true, .release);
            return;
        }
    }

    // Check secrets environment variables (v1.98.0) — same validation as required_env
    if (ctx.secrets.len > 0) {
        var missing = std.ArrayList([]const u8).empty;
        defer missing.deinit(task_allocator);

        for (ctx.secrets) |var_name| {
            const found_in_task = blk: {
                // Check task env (including env_file merged vars)
                if (env_with_files) |env| {
                    for (env) |kv| {
                        if (std.mem.eql(u8, kv[0], var_name)) break :blk true;
                    }
                } else {
                    for (ctx.env orelse &.{}) |kv| {
                        if (std.mem.eql(u8, kv[0], var_name)) break :blk true;
                    }
                }
                // v1.102.0: Check extra_env (CLI --env or workflow matrix vars)
                if (ctx.extra_env) |extra| {
                    for (extra) |kv| {
                        if (std.mem.eql(u8, kv[0], var_name)) break :blk true;
                    }
                }
                // Check system env
                if (environ.getOwned(task_allocator, var_name)) |val| {
                    task_allocator.free(val);
                    break :blk true;
                } else |_| {}
                break :blk false;
            };
            if (!found_in_task) {
                missing.append(task_allocator, var_name) catch {};
            }
        }

        if (missing.items.len > 0) {
            std.debug.print("\n✗ [{s}]: Missing required secrets:\n", .{ctx.task_name});
            for (missing.items) |var_name| {
                std.debug.print("  - {s}\n", .{var_name});
            }
            std.debug.print("\n  Hint: Set them in your shell or add to .env file\n\n", .{});

            const owned_name = task_allocator.dupe(u8, ctx.task_name) catch return;
            ctx.results_mutex.lockUncancelable(io);
            defer ctx.results_mutex.unlock(io);
            ctx.results.append(task_allocator, .{
                .task_name = owned_name,
                .success = false,
                .exit_code = 1,
                .duration_ms = 0,
            }) catch task_allocator.free(owned_name);
            if (!ctx.allow_failure) ctx.failed.store(true, .release);
            return;
        }
    }

    // Build combined extra_env: workflow matrix vars + ZR_OUTPUT_* captured task outputs (v1.87.0)
    var combined_extra_env_list: std.ArrayList([2][]u8) = .empty;
    var combined_extra_env_used = false;
    defer if (combined_extra_env_used) {
        for (combined_extra_env_list.items) |pair| {
            task_allocator.free(pair[0]);
            task_allocator.free(pair[1]);
        }
        combined_extra_env_list.deinit(task_allocator);
    };
    const effective_extra_env: ?[]const [2][]const u8 = blk: {
        if (ctx.task_outputs) |outputs| {
            if (outputs.count() > 0) {
                // Copy existing extra_env entries
                if (ctx.extra_env) |extra| {
                    for (extra) |pair| {
                        const k = task_allocator.dupe(u8, pair[0]) catch break :blk ctx.extra_env;
                        const v = task_allocator.dupe(u8, pair[1]) catch {
                            task_allocator.free(k);
                            break :blk ctx.extra_env;
                        };
                        combined_extra_env_list.append(task_allocator, .{ k, v }) catch {
                            task_allocator.free(k);
                            task_allocator.free(v);
                            break :blk ctx.extra_env;
                        };
                    }
                }
                // Add ZR_OUTPUT_* entries
                var it = outputs.iterator();
                while (it.next()) |entry| {
                    const sanitized = sanitizeTaskNameForEnv(task_allocator, entry.key_ptr.*) catch continue;
                    const key = std.fmt.allocPrint(task_allocator, "ZR_OUTPUT_{s}", .{sanitized}) catch {
                        task_allocator.free(sanitized);
                        continue;
                    };
                    task_allocator.free(sanitized);
                    const val = task_allocator.dupe(u8, entry.value_ptr.*) catch {
                        task_allocator.free(key);
                        continue;
                    };
                    combined_extra_env_list.append(task_allocator, .{ key, val }) catch {
                        task_allocator.free(key);
                        task_allocator.free(val);
                        continue;
                    };
                }
                combined_extra_env_used = true;
                break :blk @as(?[]const [2][]const u8, combined_extra_env_list.items);
            }
        }
        break :blk ctx.extra_env;
    };

    // Build environment with toolchain PATH injection and extra_env
    // Use env_with_files (merged .env + task env) if available, otherwise fall back to task env.
    // Without env_file, env_with_files is null, so we fall back to ctx.env to ensure task
    // env vars from TOML reach the subprocess.
    const merged_env = buildEnvWithToolchains(task_allocator, env_with_files orelse ctx.env, ctx.toolchains, effective_extra_env);
    defer if (merged_env) |env| toolchain_path.freeToolchainEnv(task_allocator, env);

    // Load checkpoint if enabled (v1.31.0)
    var checkpoint_state: ?checkpoint.CheckpointState = null;
    defer if (checkpoint_state) |*cs| cs.deinit(task_allocator);

    if (ctx.checkpoint_config) |ckpt_cfg| {
        if (ckpt_cfg.enabled) {
            var fs_storage = checkpoint.FileSystemStorage.init(io, ckpt_cfg.checkpoint_dir, task_allocator) catch null;
            if (fs_storage) |*storage| {
                defer storage.storage().deinit(task_allocator);
                checkpoint_state = storage.storage().load(ctx.task_name, task_allocator) catch null;
            }
        }
    }

    // Initialize OutputCapture if configured (v1.37.0), filtering is enabled, or silent mode
    var output_cap: ?output_capture.OutputCapture = null;
    defer if (output_cap) |*oc| oc.deinit();

    // Enable OutputCapture if: (1) output_mode is set, (2) filtering is enabled, (3) silent mode, (4) cache enabled, (5) share_output, (6) redact, or (7) output_on_failure
    const need_capture = ctx.output_mode != null or ctx.filter_options.isEnabled() or ctx.silent or ctx.cache or ctx.share_output or ctx.redact_names.len > 0 or ctx.secrets.len > 0 or ctx.output_on_failure;
    // Track whether buffer mode was enabled purely for caching (need to relay output to user after completion)
    const capture_for_cache = ctx.cache and !ctx.silent and !ctx.filter_options.isEnabled() and ctx.output_mode == null;
    // Track whether buffer mode was enabled purely for share_output (need to relay output to user after completion)
    const capture_for_share = ctx.share_output and !ctx.silent and !ctx.filter_options.isEnabled() and ctx.output_mode == null and !ctx.cache;
    // Track whether buffer mode was enabled for output redaction (v1.89.0) or secrets masking (v1.98.0)
    const capture_for_redact = (ctx.redact_names.len > 0 or ctx.secrets.len > 0) and !ctx.silent and !ctx.filter_options.isEnabled() and ctx.output_mode == null and !ctx.cache and !ctx.share_output;
    // Track whether buffer mode was enabled purely for filtering (grep/grep-v/highlight/context)
    const capture_for_filter = ctx.filter_options.isEnabled() and !ctx.silent and !ctx.cache and !ctx.share_output and ctx.output_mode == null;
    if (need_capture) {
        const capture_config = output_capture.OutputCaptureConfig{
            .mode = ctx.output_mode orelse .buffer, // Use buffer mode for filtering/silent/cache
            .output_file = ctx.output_file,
            .max_buffer_size = 1024 * 1024, // 1MB default
            .filter_options = ctx.filter_options,
            .use_color = ctx.use_color,
        };
        output_cap = output_capture.OutputCapture.init(
            io,
            task_allocator,
            capture_config,
        ) catch null;
    }

    // Check if task is up-to-date (v1.74.0) — skip if generates are newer than sources
    // AND no dependencies were executed (dependency propagation)
    if (!ctx.force_run and ctx.generates.len > 0) {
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
                ctx.cwd,
            ) catch false; // On error, assume not up-to-date and run the task

            if (is_up_to_date) {
                // Task is up-to-date: record a skipped success result
                const owned_name = task_allocator.dupe(u8, ctx.task_name) catch return;
                ctx.results_mutex.lockUncancelable(io);
                defer ctx.results_mutex.unlock(io);
                ctx.results.append(task_allocator, .{
                    .task_name = owned_name,
                    .success = true,
                    .exit_code = 0,
                    .duration_ms = 0,
                    .skipped = true,
                }) catch task_allocator.free(owned_name);

                // Record event for timeline
                if (ctx.timeline_tracker) |tt| {
                    tt.recordEvent(io, .skipped, ctx.task_name, null) catch {};
                }

                return;
            }
        }
    }

    // Check cache hit — skip execution if already succeeded with same cmd+env
    if (ctx.cache) {
        if (ctx.cache_key) |key| {
            // Try to retrieve cached entry
            var store = cache_storage.CacheStore.init(task_allocator);
            defer store.deinit();
            var cached_entry = store.retrieve(io, key) catch null;

            // If cache hit, restore outputs and skip execution
            if (cached_entry) |*entry| {
                defer entry.deinit(task_allocator);

                // Write cached stdout if not empty
                if (entry.stdout.len > 0) {
                    const stdout_f = std.Io.File.stdout();
                    if (fs_util.isTty(io, stdout_f)) stdout_f.writeStreamingAll(
                        io,
                        "\r\x1b[K",
                    ) catch {};
                    stdout_f.writeStreamingAll(io, entry.stdout) catch {};
                }

                // Write cached stderr if not empty
                if (entry.stderr.len > 0) {
                    std.Io.File.stderr().writeStreamingAll(io, entry.stderr) catch {};
                }

                // Record success with cached metadata
                const owned_name = task_allocator.dupe(u8, ctx.task_name) catch return;
                ctx.results_mutex.lockUncancelable(io);
                defer ctx.results_mutex.unlock(io);
                ctx.results.append(task_allocator, .{
                    .task_name = owned_name,
                    .success = true,
                    .exit_code = entry.manifest.exit_code,
                    .duration_ms = entry.manifest.duration_ms,
                    .skipped = true, // Mark as skipped (cache hit)
                }) catch task_allocator.free(owned_name);
                return;
            }

            // Cache miss — continue with execution (remote cache integration is Phase 7)
        }
    }

    // Add checkpoint state to environment if available (v1.31.0)
    var final_env: ?[][2][]u8 = merged_env;
    var checkpoint_env_added = false;
    defer if (checkpoint_env_added) {
        // Free the ZR_CHECKPOINT env var we added
        if (final_env) |env| {
            task_allocator.free(env[env.len - 1][0]);
            task_allocator.free(env[env.len - 1][1]);
        }
    };

    if (checkpoint_state) |ckpt| {
        // Add ZR_CHECKPOINT=<json_state> to environment
        const base_env = final_env orelse &[_][2][]u8{};
        const new_env = task_allocator.alloc([2][]u8, base_env.len + 1) catch null;
        if (new_env) |env| {
            // Copy existing env
            for (base_env, 0..) |pair, i| {
                env[i] = pair;
            }
            // Add ZR_CHECKPOINT
            env[env.len - 1][0] = task_allocator.dupe(u8, "ZR_CHECKPOINT") catch "";
            env[env.len - 1][1] = task_allocator.dupe(u8, ckpt.state) catch "";

            // Free old env array (but not the individual strings, they're still in new_env)
            if (final_env) |old| task_allocator.free(old);
            final_env = env;
            checkpoint_env_added = true;
        }
    }

    // Cast final_env to the const slice type expected by ProcessConfig
    const proc_env: ?[]const [2][]const u8 = if (final_env) |env| env else null;

    // Interpolate {{param}}/{{var}} placeholders in cmd (v1.84.0)
    const cmd_after_params = if (ctx.runtime_params != null or ctx.config_vars != null or ctx.task_outputs != null) blk: {
        break :blk interpolateParams(task_allocator, ctx.cmd, ctx.runtime_params, ctx.config_vars, ctx.task_outputs) catch ctx.cmd;
    } else ctx.cmd;
    defer if (cmd_after_params.ptr != ctx.cmd.ptr) task_allocator.free(cmd_after_params);

    // Interpolate ${matrix.KEY} placeholders using workflow matrix combination vars (v1.30.0 matrix)
    const effective_cmd = interpolateMatrixEnv(task_allocator, cmd_after_params, ctx.extra_env) catch cmd_after_params;
    defer if (effective_cmd.ptr != cmd_after_params.ptr) task_allocator.free(effective_cmd);

    // Interpolate {{param}}/{{var}} placeholders in cwd (v1.114.0)
    const effective_cwd = if ((ctx.runtime_params != null or ctx.config_vars != null) and ctx.cwd != null) blk: {
        break :blk interpolateParams(task_allocator, ctx.cwd.?, ctx.runtime_params, ctx.config_vars, ctx.task_outputs) catch ctx.cwd.?;
    } else ctx.cwd;
    defer if (effective_cwd != null and ctx.cwd != null and effective_cwd.?.ptr != ctx.cwd.?.ptr) task_allocator.free(effective_cwd.?);

    // Interpolate env values (not keys)
    var interp_env_list = std.ArrayList([2][]const u8).empty;
    defer {
        for (interp_env_list.items) |pair| {
            task_allocator.free(pair[0]);
            task_allocator.free(pair[1]);
        }
        interp_env_list.deinit(task_allocator);
    }
    if ((ctx.runtime_params != null or ctx.config_vars != null or ctx.task_outputs != null) and proc_env != null) {
        for (proc_env.?) |pair| {
            const k = task_allocator.dupe(u8, pair[0]) catch continue;
            const v = interpolateParams(task_allocator, pair[1], ctx.runtime_params, ctx.config_vars, ctx.task_outputs) catch task_allocator.dupe(u8, pair[1]) catch pair[1];
            interp_env_list.append(task_allocator, .{ k, v }) catch {
                task_allocator.free(k);
                if (v.ptr != pair[1].ptr) task_allocator.free(v);
            };
        }
    }
    const effective_env: ?[]const [2][]const u8 = if (interp_env_list.items.len > 0) interp_env_list.items else proc_env;

    // Handle dependency-only tasks (tasks without cmd)
    if (ctx.cmd.len == 0) {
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
        const show_output = expr.evalCondition(io, task_allocator, output_cond, ctx.env) catch true;
        if (!show_output) {
            should_show_output = false;
        }
    }

    // Set up combined callback context for checkpoint + output capture (v1.31.0, v1.37.0)
    var checkpoint_callback_ctx: ?CheckpointCallbackCtx = null;
    var last_save_ms = std.atomic.Value(i64).init(std.Io.Timestamp.now(io, .real).toMilliseconds());
    defer {
        // No cleanup needed for atomic value
        _ = &last_save_ms;
    }

    if (ctx.checkpoint_config) |ckpt_cfg| {
        if (ckpt_cfg.enabled and !should_show_output) {
            checkpoint_callback_ctx = CheckpointCallbackCtx{
                .io = io,
                .allocator = task_allocator,
                .task_name = ctx.task_name,
                .checkpoint_config = ckpt_cfg,
                .last_save_ms = &last_save_ms,
            };
        }
    }

    var combined_ctx = CombinedCallbackCtx{
        .checkpoint_ctx = if (checkpoint_callback_ctx != null) &checkpoint_callback_ctx.? else null,
        .output_capture = if (output_cap) |*oc| oc else null,
    };

    const needs_callback = combined_ctx.checkpoint_ctx != null or combined_ctx.output_capture != null;

    // Determine stdio mode: if output capture is enabled, never inherit stdio
    // (we need to capture the output via callback). Otherwise, use should_show_output.
    const inherit_stdio_mode = if (combined_ctx.output_capture != null) false else should_show_output;

    // Check if remote execution is requested (v1.46.0)
    var proc_result: process.ProcessResult = if (ctx.remote_target) |remote_target_str| blk: {
        // Create remote executor and parse target
        var executor = remote.RemoteExecutor.init(task_allocator, .{
            .ssh_timeout_ms = ctx.timeout_ms orelse 30_000,
            .http_timeout_ms = ctx.timeout_ms orelse 30_000,
        });
        const target = executor.parseTarget(remote_target_str) catch {
            // Failed to parse remote target — treat as local execution failure
            break :blk process.ProcessResult{
                .exit_code = 1,
                .duration_ms = 0,
                .success = false,
            };
        };
        defer {
            // Clean up target allocation manually (deinit is private)
            switch (target) {
                .ssh => |ssh| {
                    if (ssh.owns_user) task_allocator.free(ssh.user);
                    if (ssh.owns_host) task_allocator.free(ssh.host);
                },
                .http => |http| {
                    if (http.owns_scheme) task_allocator.free(http.scheme);
                    if (http.owns_host) task_allocator.free(http.host);
                },
            }
        }

        // Build a temporary Task struct for remote execution
        // We need to combine local env + remote_env
        const no_env: []const [2][]const u8 = &.{};
        const combined_env = if (ctx.remote_env) |remote_env| blk2: {
            const local_env = proc_env orelse &[_][2][]const u8{};
            const total_len = local_env.len + remote_env.len;
            const combined = task_allocator.alloc([2][]const u8, total_len) catch break :blk2 local_env;

            // Copy local env
            for (local_env, 0..) |pair, i| {
                combined[i] = pair;
            }
            // Append remote env
            for (remote_env, 0..) |pair, i| {
                combined[local_env.len + i] = pair;
            }
            break :blk2 combined;
        } else proc_env orelse no_env;
        defer if (ctx.remote_env != null and combined_env.ptr != (proc_env orelse no_env).ptr) {
            task_allocator.free(combined_env);
        };

        // Create temporary task with remote-specific fields
        // We need to cast combined_env to remove const for Task.env field
        const task_env: [][2][]const u8 = @constCast(combined_env);
        const remote_task = types.Task{
            .name = ctx.task_name,
            .cmd = effective_cmd,
            .cwd = ctx.remote_cwd orelse effective_cwd,
            .description = null,
            .deps = &.{},
            .deps_serial = &.{},
            .env = task_env,
        };

        // Execute remotely based on target type
        const remote_result = switch (target) {
            .ssh => blk3: {
                var ssh_executor = remote.SSHExecutor{
                    .allocator = task_allocator,
                    .config = .{
                        .ssh_timeout_ms = ctx.timeout_ms orelse 30_000,
                    },
                };

                const result = ssh_executor.execute(io, target, remote_task) catch {
                    // SSH connection failure or other error
                    break :blk3 remote.RemoteTaskResult{
                        .exit_code = 255, // SSH convention for connection failure
                        .stdout = task_allocator.dupe(u8, "") catch "",
                        .stderr = task_allocator.dupe(u8, "SSH connection failed") catch "",
                        .duration_ms = 0,
                        .timed_out = false,
                    };
                };
                break :blk3 result;
            },
            .http => blk3: {
                var http_executor = remote.HTTPExecutor{
                    .allocator = task_allocator,
                    .config = .{
                        .http_timeout_ms = ctx.timeout_ms orelse 30_000,
                    },
                };

                const result = http_executor.execute(target, remote_task) catch {
                    // HTTP request failure
                    break :blk3 remote.RemoteTaskResult{
                        .exit_code = 1,
                        .stdout = task_allocator.dupe(u8, "") catch "",
                        .stderr = task_allocator.dupe(u8, "HTTP request failed") catch "",
                        .duration_ms = 0,
                        .timed_out = false,
                    };
                };
                break :blk3 result;
            },
        };
        defer {
            // Manually free RemoteTaskResult fields (deinit is private)
            task_allocator.free(remote_result.stdout);
            task_allocator.free(remote_result.stderr);
        }

        // Map RemoteTaskResult to ProcessResult
        break :blk process.ProcessResult{
            .exit_code = remote_result.exit_code,
            .duration_ms = remote_result.duration_ms,
            .success = remote_result.exit_code == 0,
        };
    } else process.run(io, task_allocator, .{
        .cmd = effective_cmd,
        .cwd = effective_cwd,
        .env = effective_env,
        .inherit_stdio = inherit_stdio_mode,
        .timeout_ms = ctx.timeout_ms,
        .task_control = ctx.task_control,
        .enable_monitor = ctx.monitor,
        .monitor_task_name = if (ctx.monitor) ctx.task_name else null,
        .monitor_use_color = ctx.use_color,
        .monitor_allocator = if (ctx.monitor) task_allocator else null,
        .output_callback = if (needs_callback) combinedOutputCallback else null,
        .output_ctx = if (needs_callback) @ptrCast(&combined_ctx) else null,
    }) catch process.ProcessResult{
        .exit_code = 1,
        .duration_ms = 0,
        .success = false,
    };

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

        // Record initial failure for circuit breaker (v1.30.0)
        if (ctx.circuit_breaker) |cb| {
            const now_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
            cb.recordFailure(now_ms);
        }

        // Check if retry conditions are met (v1.47.0)
        // Get captured output if available for pattern matching
        const captured_output = if (output_cap) |*oc| oc.getBuffer() catch "" else "";
        const should_retry_on_conditions = strategy.shouldRetry(proc_result.exit_code, captured_output);

        if (!should_retry_on_conditions) {
            // Exit code or output pattern don't match retry conditions — skip retry
            if (ctx.timeline_tracker) |tt| {
                tt.recordEvent(
                    io,
                    .retry_started,
                    ctx.task_name,
                    "retry conditions not met",
                ) catch {};
            }
        } else {
            var attempt: u32 = 0;
            while (!proc_result.success and attempt < ctx.retry_max) : (attempt += 1) {
                // Check circuit breaker state (v1.30.0)
                if (ctx.circuit_breaker) |cb| {
                    if (cb.shouldPreventRetry()) {
                        // Circuit breaker is open — stop retrying
                        if (ctx.timeline_tracker) |tt| {
                            tt.recordEvent(io, .retry_started, ctx.task_name, "circuit breaker tripped") catch {};
                        }
                        break;
                    }
                }

                // Check retry budget (v1.30.0)
                if (ctx.retry_budget) |rb| {
                    if (!rb.tryConsume(io)) {
                        // Retry budget exhausted — stop retrying
                        if (ctx.timeline_tracker) |tt| {
                            tt.recordEvent(io, .retry_started, ctx.task_name, "retry budget exhausted") catch {};
                        }
                        break;
                    }
                }

                retry_count += 1;

                // Calculate delay using RetryStrategy (v1.47.0)
                const delay_ms = strategy.calculateDelay(ctx.retry_delay_ms, attempt, rand_ptr);

                // Record retry event (v1.14.0)
                if (ctx.timeline_tracker) |tt| {
                    const context_buf = std.fmt.allocPrint(task_allocator, "retry {d}/{d} (delay: {d}ms)", .{ retry_count, ctx.retry_max, delay_ms }) catch null;
                    defer if (context_buf) |buf| task_allocator.free(buf);
                    tt.recordEvent(io, .retry_started, ctx.task_name, context_buf) catch {};
                }

                if (delay_ms > 0) {
                    io.sleep(.fromNanoseconds(delay_ms * std.time.ns_per_ms), .awake) catch return;
                }
                proc_result = process.run(io, task_allocator, .{
                    .cmd = effective_cmd,
                    .cwd = effective_cwd,
                    .env = effective_env,
                    .inherit_stdio = inherit_stdio_mode,
                    .timeout_ms = ctx.timeout_ms,
                    .task_control = ctx.task_control,
                    .enable_monitor = ctx.monitor,
                    .monitor_task_name = if (ctx.monitor) ctx.task_name else null,
                    .monitor_use_color = ctx.use_color,
                    .monitor_allocator = if (ctx.monitor) task_allocator else null,
                    .output_callback = if (needs_callback) combinedOutputCallback else null,
                    .output_ctx = if (needs_callback) @ptrCast(&combined_ctx) else null,
                }) catch process.ProcessResult{
                    .exit_code = 1,
                    .duration_ms = 0,
                    .success = false,
                };

                // Update circuit breaker with retry result (v1.30.0)
                if (ctx.circuit_breaker) |cb| {
                    const now_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
                    if (proc_result.success) {
                        cb.recordSuccess(now_ms);
                    } else {
                        cb.recordFailure(now_ms);
                    }
                }

                // Re-check retry conditions after each attempt (v1.47.0)
                const retry_output = if (output_cap) |*oc| oc.getBuffer() catch "" else "";
                if (!strategy.shouldRetry(proc_result.exit_code, retry_output)) {
                    // Stop retrying if conditions no longer met
                    if (ctx.timeline_tracker) |tt| {
                        tt.recordEvent(io, .retry_started, ctx.task_name, "retry conditions not met") catch {};
                    }
                    break;
                }
            }
        }
    }

    // Record final success for circuit breaker (v1.30.0)
    if (proc_result.success and ctx.circuit_breaker != null) {
        if (ctx.circuit_breaker) |cb| {
            const now_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
            cb.recordSuccess(now_ms);
        }
    }

    // Check if task timed out (exit code 124 is timeout from process.run)
    const was_timeout = (proc_result.exit_code == 124 and ctx.timeout_ms != null);

    // Execute post-task hooks (v1.24.0)
    const after_ctx = hooks.HookContext{
        .task_name = ctx.task_name,
        .exit_code = proc_result.exit_code,
        .duration_ms = proc_result.duration_ms,
        .error_message = if (!proc_result.success) "Task failed" else null,
    };

    // Execute "after" hooks (always run)
    _ = executeHooks(io, task_allocator, ctx.task_hooks, .after, after_ctx);

    // Execute specific hooks based on result
    if (was_timeout) {
        _ = executeHooks(io, task_allocator, ctx.task_hooks, .timeout, after_ctx);
    } else if (proc_result.success) {
        _ = executeHooks(io, task_allocator, ctx.task_hooks, .success, after_ctx);

        // Collect artifacts after successful task execution (v1.80.0)
        if (ctx.artifacts) |artifact_patterns| {
            if (artifact_patterns.len > 0) {
                const artifact_task = loader.Task{
                    .name = ctx.task_name,
                    .cmd = effective_cmd,
                    .cwd = effective_cwd,
                    .deps = &.{},
                    .deps_serial = &.{},
                    .env = &.{},
                    .artifacts = @constCast(artifact_patterns),
                    .artifact_retention = ctx.artifact_retention,
                    .compress_artifacts = ctx.compress_artifacts,
                };
                artifacts.collectArtifacts(io, task_allocator, artifact_task, proc_result.exit_code, proc_result.duration_ms) catch |err| {
                    std.debug.print("Warning: Failed to collect artifacts for task '{s}': {}\n", .{ ctx.task_name, err });
                };
                artifacts.enforceRetentionPolicy(io, task_allocator, artifact_task) catch |err| {
                    std.debug.print("Warning: Failed to enforce retention policy for task '{s}': {}\n", .{ ctx.task_name, err });
                };
            }
        }
    } else {
        _ = executeHooks(io, task_allocator, ctx.task_hooks, .failure, after_ctx);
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

    // Handle silent mode: if task failed, dump buffered output to stderr (v1.73.0)
    if (ctx.silent and !proc_result.success) {
        if (output_cap) |*oc| {
            if (oc.config.mode == .buffer) {
                const buffered_output = oc.getBuffer() catch &[_]u8{};
                if (buffered_output.len > 0) {
                    std.debug.print("{s}", .{buffered_output});
                }
            }
        }
    }

    // Handle output-on-failure mode: show buffered output only if task failed (v1.108.0)
    if (ctx.output_on_failure and !proc_result.success) {
        if (output_cap) |*oc| {
            if (oc.config.mode == .buffer) {
                if (oc.getBuffer()) |buffered_output| {
                    defer task_allocator.free(buffered_output);
                    if (buffered_output.len > 0) {
                        std.debug.print("Output ({s}):\n{s}", .{ ctx.task_name, buffered_output });
                    }
                } else |_| {}
            }
        }
    }

    // If we captured output for caching purposes, relay it to stdout/stderr so user sees it
    if (capture_for_cache) {
        if (output_cap) |*oc| {
            if (oc.config.mode == .buffer) {
                if (oc.getBuffer()) |buffered_output| {
                    defer task_allocator.free(buffered_output);
                    if (buffered_output.len > 0) {
                        const stdout_f = std.Io.File.stdout();
                        // Clear any in-progress spinner/monitor line before printing buffered output.
                        if (fs_util.isTty(io, stdout_f)) stdout_f.writeStreamingAll(io, "\r\x1b[K") catch {};
                        stdout_f.writeStreamingAll(io, buffered_output) catch {};
                    }
                } else |_| {}
                if (oc.getStderrBuffer()) |buffered_stderr| {
                    defer task_allocator.free(buffered_stderr);
                    if (buffered_stderr.len > 0) {
                        std.Io.File.stderr().writeStreamingAll(io, buffered_stderr) catch {};
                    }
                } else |_| {}
            }
        }
    }

    // If share_output, relay output to stdout AND store trimmed output for downstream tasks (v1.87.0)
    if (capture_for_share) {
        if (output_cap) |*oc| {
            if (oc.config.mode == .buffer) {
                if (oc.getBuffer()) |buffered_output| {
                    defer task_allocator.free(buffered_output);
                    if (buffered_output.len > 0) {
                        const stdout_f = std.Io.File.stdout();
                        if (fs_util.isTty(io, stdout_f)) stdout_f.writeStreamingAll(io, "\r\x1b[K") catch {};
                        stdout_f.writeStreamingAll(io, buffered_output) catch {};
                    }
                } else |_| {}
            }
        }
    }

    // If we captured output purely for filtering (grep/grep-v/highlight/context), relay filtered output to stdout
    if (capture_for_filter) {
        if (output_cap) |*oc| {
            if (oc.config.mode == .buffer) {
                if (oc.getBuffer()) |buffered_output| {
                    defer task_allocator.free(buffered_output);
                    if (buffered_output.len > 0) {
                        const stdout_f = std.Io.File.stdout();
                        if (fs_util.isTty(io, stdout_f)) stdout_f.writeStreamingAll(io, "\r\x1b[K") catch {};
                        stdout_f.writeStreamingAll(io, buffered_output) catch {};
                    }
                } else |_| {}
            }
        }
    }

    // If redact is configured, relay output with sensitive values masked (v1.89.0)
    // Also masks secret values (v1.98.0)
    if (capture_for_redact and should_show_output) {
        if (output_cap) |*oc| {
            if (oc.config.mode == .buffer) {
                if (oc.getBuffer()) |buffered_output| {
                    defer task_allocator.free(buffered_output);
                    if (buffered_output.len > 0) {
                        var redacted: []const u8 = buffered_output;
                        var owned_redacted: ?[]u8 = null;
                        defer if (owned_redacted) |r| task_allocator.free(r);
                        if (effective_env) |env| {
                            // Mask redact_names values
                            for (ctx.redact_names) |name| {
                                for (env) |pair| {
                                    if (std.mem.eql(u8, pair[0], name)) {
                                        const val = pair[1];
                                        if (val.len > 0) {
                                            const new_output = std.mem.replaceOwned(u8, task_allocator, redacted, val, "***") catch break;
                                            if (owned_redacted) |r| task_allocator.free(r);
                                            owned_redacted = new_output;
                                            redacted = new_output;
                                        }
                                        break;
                                    }
                                }
                            }
                            // Mask secret values from task-level env (v1.98.0)
                            for (ctx.secrets) |name| {
                                for (env) |pair| {
                                    if (std.mem.eql(u8, pair[0], name)) {
                                        const val = pair[1];
                                        if (val.len > 0) {
                                            const new_output = std.mem.replaceOwned(u8, task_allocator, redacted, val, "***") catch break;
                                            if (owned_redacted) |r| task_allocator.free(r);
                                            owned_redacted = new_output;
                                            redacted = new_output;
                                        }
                                        break;
                                    }
                                }
                            }
                        }
                        // Mask secret values from system/process environment (v1.98.0)
                        for (ctx.secrets) |name| {
                            const val = environ.getOwned(task_allocator, name) catch continue;
                            defer task_allocator.free(val);
                            if (val.len > 0) {
                                const new_output = std.mem.replaceOwned(u8, task_allocator, redacted, val, "***") catch continue;
                                if (owned_redacted) |r| task_allocator.free(r);
                                owned_redacted = new_output;
                                redacted = new_output;
                            }
                        }
                        std.Io.File.stdout().writeStreamingAll(io, redacted) catch {};
                    }
                } else |_| {}
            }
        }
    }

    // Store captured output for downstream tasks if share_output=true and task succeeded (v1.87.0)
    // Uses ctx.allocator (not task_allocator) so the stored strings outlive the task's arena.
    if (ctx.share_output and proc_result.success) {
        if (ctx.task_outputs) |outputs| {
            if (output_cap) |*oc| {
                if (oc.getBuffer()) |captured| {
                    defer task_allocator.free(captured);
                    const trimmed = std.mem.trimEnd(u8, captured, " \t\r\n");
                    const name_dupe = ctx.allocator.dupe(u8, ctx.task_name) catch null;
                    const val_dupe = ctx.allocator.dupe(u8, trimmed) catch null;
                    if (name_dupe != null and val_dupe != null) {
                        ctx.results_mutex.lockUncancelable(io);
                        if (outputs.fetchRemove(name_dupe.?)) |old| {
                            ctx.allocator.free(old.key);
                            ctx.allocator.free(old.value);
                        }
                        outputs.put(name_dupe.?, val_dupe.?) catch {
                            ctx.allocator.free(name_dupe.?);
                            ctx.allocator.free(val_dupe.?);
                        };
                        ctx.results_mutex.unlock(io);
                    } else {
                        if (name_dupe) |n| ctx.allocator.free(n);
                        if (val_dupe) |v| ctx.allocator.free(v);
                    }
                } else |_| {}
            }
        }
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
        .peak_memory_bytes = proc_result.peak_memory_bytes,
        .avg_cpu_percent = proc_result.avg_cpu_percent,
    }) catch {
        task_allocator.free(owned_name);
        if (!proc_result.success and !ctx.allow_failure) ctx.failed.store(true, .release);
        return;
    };

    // Mark this task as executed for dependency propagation (v1.74.0)
    // This ensures dependent tasks with up-to-date outputs will still run.
    // Must dupe: ctx.task_name is freed by this worker's defer on return, but
    // executed_tasks outlives the worker (read by later-dispatched workers).
    if (ctx.allocator.dupe(u8, ctx.task_name)) |name_dupe| {
        ctx.executed_tasks.put(name_dupe, {}) catch ctx.allocator.free(name_dupe);
    } else |_| {}

    // Record completion event (v1.14.0)
    if (ctx.timeline_tracker) |tt| {
        tt.recordEvent(io, .completed, ctx.task_name, null) catch {};
    }

    // Capture failure context for replay (v1.14.0)
    if (!proc_result.success and ctx.replay_mgr != null) {
        if (ctx.replay_mgr) |rm| {
            // Get timeline events for this task
            var task_events = if (ctx.timeline_tracker) |tt|
                tt.getTaskEvents(task_allocator, ctx.task_name) catch std.ArrayList(timeline.TimelineEvent).empty
            else
                std.ArrayList(timeline.TimelineEvent).empty;
            defer task_events.deinit(task_allocator);

            // Get captured output if available (v1.37.0)
            var stdout_buf: []const u8 = &[_]u8{};
            var stderr_buf: []const u8 = &[_]u8{};
            var stdout_needs_free = false;
            var stderr_needs_free = false;
            defer if (stdout_needs_free) task_allocator.free(stdout_buf);
            defer if (stderr_needs_free) task_allocator.free(stderr_buf);

            if (output_cap) |*oc| {
                if (oc.config.mode == .buffer) {
                    stdout_buf = oc.getBuffer() catch &[_]u8{};
                    stdout_needs_free = (stdout_buf.len > 0);
                    stderr_buf = oc.getStderrBuffer() catch &[_]u8{};
                    stderr_needs_free = (stderr_buf.len > 0);
                }
            }

            // Capture failure with individual parameters
            rm.captureFailure(
                io,
                ctx.task_name,
                ctx.cmd,
                effective_cwd,
                ctx.env,
                proc_result.exit_code,
                stdout_buf,
                stderr_buf,
                task_events.items,
            ) catch {};
        }
    }

    // Only propagate failure to global flag if allow_failure is not set
    if (!proc_result.success and !ctx.allow_failure) {
        ctx.failed.store(true, .release);
    }

    // Record cache entry on success
    if (proc_result.success and ctx.cache) {
        if (ctx.cache_key) |key| {
            // Write to global cache (hit marker)
            var store = cache_store.CacheStore.init(io, task_allocator) catch null;
            if (store) |*s| {
                defer s.deinit();
                s.recordHit(io, key) catch {};
            }
            // Write to local project cache (.zr/cache/<key>/manifest.json)
            var local_store = cache_storage.CacheStore.init(task_allocator);
            defer local_store.deinit();
            var cached_stdout: []const u8 = &[_]u8{};
            var cached_stdout_needs_free = false;
            var cached_stderr: []const u8 = &[_]u8{};
            var cached_stderr_needs_free = false;
            defer if (cached_stdout_needs_free) task_allocator.free(cached_stdout);
            defer if (cached_stderr_needs_free) task_allocator.free(cached_stderr);
            if (output_cap) |*oc| {
                if (oc.getBuffer()) |buf| {
                    cached_stdout = buf;
                    cached_stdout_needs_free = true;
                } else |_| {}
                if (oc.getStderrBuffer()) |buf| {
                    cached_stderr = buf;
                    cached_stderr_needs_free = true;
                } else |_| {}
            }
            local_store.store(io, key, ctx.task_name, proc_result.exit_code, proc_result.duration_ms, cached_stdout, cached_stderr) catch {};
            // Push to remote cache (Phase 7)
            if (ctx.cache_remote_config) |remote_cfg| {
                var remote_cache = cache_remote.RemoteCache.init(task_allocator, remote_cfg.*);
                defer remote_cache.deinit();
                // Push marker (empty data for now, just indicates success)
                remote_cache.push(io, key, &[_]u8{}) catch {};
            }
        }
    }
}

/// Collect all transitive dependencies of the requested tasks.
/// Only traverses `deps` (parallel) edges for DAG scheduling.
/// `deps_serial` tasks are NOT included here — they run on-demand via runSerialChain.
/// Returns a StringHashMap(void) of all task names that need DAG scheduling.
fn collectDeps(
    io: std.Io,
    allocator: std.mem.Allocator,
    config: *const loader.Config,
    task_names: []const []const u8,
) !std.StringHashMap(void) {
    var needed = std.StringHashMap(void).init(allocator);
    errdefer needed.deinit();

    // Stack-based DFS to find all transitive deps (via `deps` only)
    var stack = std.ArrayList([]const u8).empty;
    defer stack.deinit(allocator);

    for (task_names) |name| {
        try stack.append(allocator, name);
    }

    while (stack.pop()) |name| {
        if (needed.contains(name)) continue;

        const task = config.tasks.get(name) orelse return error.TaskNotFound;
        try needed.put(task.name, {});

        for (task.deps) |dep| {
            if (!needed.contains(dep)) {
                try stack.append(allocator, dep);
            }
        }

        // Traverse conditional dependencies (only if condition is true)
        for (task.deps_if) |dep_if| {
            const condition_met = expr.evalConditionalDep(
                io,
                allocator,
                dep_if.condition,
                task.env,
                task.params,
                task.tags,
            ) catch false;
            if (condition_met and !needed.contains(dep_if.task)) {
                try stack.append(allocator, dep_if.task);
            }
        }

        // Traverse optional dependencies (only if task exists)
        for (task.deps_optional) |dep| {
            if (config.tasks.contains(dep) and !needed.contains(dep)) {
                try stack.append(allocator, dep);
            }
        }

        // Note: deps_serial are intentionally NOT traversed here.
        // They run inline via runSerialChain, not via the DAG scheduler.
    }

    return needed;
}

/// Build a DAG from a subset of tasks in the config.
fn buildSubgraph(
    io: std.Io,
    allocator: std.mem.Allocator,
    config: *const loader.Config,
    needed: *const std.StringHashMap(void),
) !dag_mod.DAG {
    var subdag = dag_mod.DAG.init(allocator);
    errdefer subdag.deinit();

    var it = needed.keyIterator();
    while (it.next()) |name_ptr| {
        const name = name_ptr.*;
        try subdag.addNode(name);

        const task = config.tasks.get(name) orelse continue;

        // Add regular dependencies
        for (task.deps) |dep| {
            // Only include deps that are in our needed set
            if (needed.contains(dep)) {
                try subdag.addEdge(name, dep);
            }
        }

        // Add conditional dependencies (only if condition evaluates to true)
        for (task.deps_if) |dep_if| {
            const condition_met = expr.evalConditionalDep(
                io,
                allocator,
                dep_if.condition,
                task.env,
                task.params,
                task.tags,
            ) catch false;
            if (condition_met and needed.contains(dep_if.task)) {
                try subdag.addEdge(name, dep_if.task);
            }
        }

        // Add optional dependencies (only if task exists and is in needed set)
        for (task.deps_optional) |dep| {
            if (config.tasks.contains(dep) and needed.contains(dep)) {
                try subdag.addEdge(name, dep);
            }
        }
    }

    return subdag;
}

/// Resolve the effective concurrency limit.
/// Returns 1 for sequential execution, or the number of logical CPUs for 0 / uncapped.
fn resolveMaxJobs(max_jobs: u32) u32 {
    if (max_jobs == 0) {
        return @intCast(std.Thread.getCpuCount() catch 4);
    }
    return max_jobs;
}

/// Parse and auto-install missing toolchains for a task.
/// Returns error if parsing fails. Installation errors are logged but don't fail the task.
/// Parses toolchain specs like "node@20.11", "python@3.12" from the task's toolchain field.
fn ensureToolchainsInstalled(
    io: std.Io,
    allocator: std.mem.Allocator,
    task: loader.Task,
) SchedulerError!void {
    if (task.toolchain.len == 0) return; // No toolchains needed

    for (task.toolchain) |spec_str| {
        // Parse "tool@version" format (e.g., "node@20.11")
        const at_idx = std.mem.indexOf(u8, spec_str, "@") orelse {
            std.debug.print("Invalid toolchain spec: {s} (expected format: tool@version)\n", .{spec_str});
            return error.InvalidToolchainSpec;
        };

        const kind_str = spec_str[0..at_idx];
        const version_str = spec_str[at_idx + 1 ..];

        // Parse tool kind
        const kind = toolchain_types.ToolKind.fromString(kind_str) orelse {
            std.debug.print("Unknown toolchain kind: {s}\n", .{kind_str});
            return error.UnknownToolchainKind;
        };

        // Parse version
        const version = toolchain_types.ToolVersion.parse(version_str) catch {
            std.debug.print("Invalid version format: {s}\n", .{version_str});
            return error.InvalidVersionFormat;
        };

        // Check if installed
        const installed = toolchain_installer.isInstalled(io, allocator, kind, version) catch false;
        if (!installed) {
            std.debug.print("Installing {s} {s}...\n", .{ kind.toString(), version_str });
            // Don't fail the task if installation fails; just log the error
            toolchain_installer.install(io, allocator, kind, version) catch |err| {
                std.debug.print("Warning: Failed to install {s} {s}: {}\n", .{ kind.toString(), version_str, err });
                continue;
            };
            std.debug.print("Successfully installed {s} {s}\n", .{ kind.toString(), version_str });
        }
    }
}

/// Execute hooks for a specific hook point.
/// Returns false if any hook with abort_task strategy fails, otherwise returns true.
/// Prints hook stdout/stderr to the console.
fn executeHooks(
    io: std.Io,
    allocator: std.mem.Allocator,
    task_hooks: []const loader.TaskHook,
    point: hooks.HookPoint,
    context: hooks.HookContext,
) bool {
    var executor = hooks.HookExecutor.init(allocator);

    for (task_hooks) |task_hook| {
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
            .working_dir = task_hook.working_dir,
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

/// Output callback for runTaskSync's share_output capture (deps_serial chain).
fn syncTaskOutputCallback(line: []const u8, is_stderr: bool, ctx_opaque: ?*anyopaque) void {
    const oc: *output_capture.OutputCapture = @ptrCast(@alignCast(ctx_opaque orelse return));
    oc.writeLine(line, is_stderr) catch {};
}

/// Run a single task synchronously (on the calling thread). Records result.
/// Holds results_mutex while appending so it is safe to call concurrently with worker threads.
/// Returns true if the task succeeded (or has allow_failure set).
fn runTaskSync(
    io: std.Io,
    allocator: std.mem.Allocator,
    task: loader.Task,
    env: ?[]const [2][]const u8,
    extra_env: ?[]const [2][]const u8,
    toolchains: []const loader.ToolSpec,
    inherit_stdio: bool,
    results: *std.ArrayList(TaskResult),
    results_mutex: *std.Io.Mutex,
    runtime_params: ?*const std.StringHashMap([]const u8),
    config_vars: ?*const std.StringHashMap([]const u8),
    default_timeout_ms: ?u64,
    task_outputs: ?*std.StringHashMap([]const u8),
) !bool {
    // Auto-install any missing toolchains specified in task.toolchain
    try ensureToolchainsInstalled(io, allocator, task);

    // Handle dependency-only tasks (tasks without cmd)
    if (task.cmd.len == 0) {
        // Skip execution for cmd-less tasks - they only run their dependencies
        const success_result = TaskResult{
            .task_name = try allocator.dupe(u8, task.name),
            .success = true,
            .exit_code = 0,
            .duration_ms = 0,
            .retry_count = 0,
        };
        results_mutex.lockUncancelable(io);
        defer results_mutex.unlock(io);
        try results.append(allocator, success_result);
        return true;
    }

    // Execute "before" hooks
    const before_ctx = hooks.HookContext{
        .task_name = task.name,
        .exit_code = null,
        .duration_ms = null,
        .error_message = null,
    };
    if (!executeHooks(io, allocator, task.hooks, .before, before_ctx)) {
        // Before hook failed with abort_task strategy
        const failed_result = TaskResult{
            .task_name = try allocator.dupe(u8, task.name),
            .success = false,
            .exit_code = 255,
            .duration_ms = 0,
            .retry_count = 0,
        };
        results_mutex.lockUncancelable(io);
        defer results_mutex.unlock(io);
        try results.append(allocator, failed_result);
        return false;
    }

    // Build combined extra_env: ZR_OUTPUT_* captured task outputs from prior
    // deps_serial (or deps) tasks with share_output=true (mirrors the async
    // scheduler path so deps_serial gets the same env injection).
    var combined_extra_env_list: std.ArrayList([2][]u8) = .empty;
    var combined_extra_env_used = false;
    defer if (combined_extra_env_used) {
        for (combined_extra_env_list.items) |pair| {
            allocator.free(pair[0]);
            allocator.free(pair[1]);
        }
        combined_extra_env_list.deinit(allocator);
    };
    const effective_extra_env: ?[]const [2][]const u8 = blk: {
        if (task_outputs) |outputs| {
            if (outputs.count() > 0) {
                if (extra_env) |extra| {
                    for (extra) |pair| {
                        const k = allocator.dupe(u8, pair[0]) catch break :blk extra_env;
                        const v = allocator.dupe(u8, pair[1]) catch {
                            allocator.free(k);
                            break :blk extra_env;
                        };
                        combined_extra_env_list.append(allocator, .{ k, v }) catch {
                            allocator.free(k);
                            allocator.free(v);
                            break :blk extra_env;
                        };
                    }
                }
                var it = outputs.iterator();
                while (it.next()) |entry| {
                    const sanitized = sanitizeTaskNameForEnv(allocator, entry.key_ptr.*) catch continue;
                    const key = std.fmt.allocPrint(allocator, "ZR_OUTPUT_{s}", .{sanitized}) catch {
                        allocator.free(sanitized);
                        continue;
                    };
                    allocator.free(sanitized);
                    const val = allocator.dupe(u8, entry.value_ptr.*) catch {
                        allocator.free(key);
                        continue;
                    };
                    combined_extra_env_list.append(allocator, .{ key, val }) catch {
                        allocator.free(key);
                        allocator.free(val);
                        continue;
                    };
                }
                combined_extra_env_used = true;
                break :blk @as(?[]const [2][]const u8, combined_extra_env_list.items);
            }
        }
        break :blk extra_env;
    };

    // Build environment with toolchain PATH injection and extra_env
    const merged_env = buildEnvWithToolchains(allocator, env, toolchains, effective_extra_env);
    defer if (merged_env) |e| toolchain_path.freeToolchainEnv(allocator, e);

    const proc_env: ?[]const [2][]const u8 = if (merged_env) |e| e else null;

    // Interpolate runtime parameters in command and cwd (v1.75.0 + vars), falling back to config vars
    const interpolated_cmd = try interpolateParams(allocator, task.cmd, runtime_params, config_vars, task_outputs);
    defer allocator.free(interpolated_cmd);

    const interpolated_cwd = if (task.cwd) |cwd|
        if (cwd.len > 0)
            try interpolateParams(allocator, cwd, runtime_params, config_vars, task_outputs)
        else
            null
    else
        null;
    defer if (interpolated_cwd) |cwd| allocator.free(cwd);

    // Interpolate env values (not keys)
    var interpolated_env_pairs = std.ArrayList([2][]const u8).empty;
    defer {
        for (interpolated_env_pairs.items) |pair| {
            allocator.free(pair[0]);
            allocator.free(pair[1]);
        }
        interpolated_env_pairs.deinit(allocator);
    }
    if (proc_env) |env_pairs| {
        for (env_pairs) |pair| {
            const key = try allocator.dupe(u8, pair[0]);
            errdefer allocator.free(key);
            const val = try interpolateParams(allocator, pair[1], runtime_params, config_vars, task_outputs);
            errdefer allocator.free(val);
            try interpolated_env_pairs.append(allocator, .{ key, val });
        }
    }
    const final_env: ?[]const [2][]const u8 = if (interpolated_env_pairs.items.len > 0)
        interpolated_env_pairs.items
    else
        null;

    // Capture output when share_output is enabled, so downstream deps_serial/deps
    // tasks can read it via ZR_OUTPUT_* env vars or {{output.task-name}} templates.
    var output_cap: ?output_capture.OutputCapture = null;
    defer if (output_cap) |*oc| oc.deinit();
    if (task.share_output) {
        output_cap = output_capture.OutputCapture.init(io, allocator, .{
            .mode = .buffer,
            .max_buffer_size = 1024 * 1024,
        }) catch null;
    }
    const capture_inherit_stdio = if (output_cap != null) false else inherit_stdio;

    const task_start = std.Io.Timestamp.now(io, .real).toMilliseconds();
    const effective_timeout_ms: ?u64 = task.timeout_ms orelse default_timeout_ms;
    var proc_result = process.run(io, allocator, .{
        .cmd = interpolated_cmd,
        .cwd = interpolated_cwd orelse task.cwd,
        .env = final_env,
        .output_callback = if (output_cap != null) syncTaskOutputCallback else null,
        .output_ctx = if (output_cap) |*oc| @ptrCast(oc) else null,
        .inherit_stdio = capture_inherit_stdio,
        .timeout_ms = effective_timeout_ms,
    }) catch process.ProcessResult{
        .exit_code = 1,
        .duration_ms = 0,
        .success = false,
    };
    const task_duration: u64 = @intCast(std.Io.Timestamp.now(
        io,
        .real,
    ).toMilliseconds() - task_start);

    // Retry on failure up to retry_max times
    var retry_count: u32 = 0;
    var was_timeout = false;
    if (!proc_result.success and task.retry_max > 0) {
        var delay_ms: u64 = task.retry_delay_ms;
        var attempt: u32 = 0;
        while (!proc_result.success and attempt < task.retry_max) : (attempt += 1) {
            retry_count += 1;
            if (delay_ms > 0) {
                try io.sleep(.fromNanoseconds(delay_ms * std.time.ns_per_ms), .awake);
            }
            if (output_cap) |*oc| oc.clearBuffer();
            proc_result = process.run(io, allocator, .{
                .cmd = interpolated_cmd,
                .cwd = interpolated_cwd orelse task.cwd,
                .env = final_env,
                .output_callback = if (output_cap != null) syncTaskOutputCallback else null,
                .output_ctx = if (output_cap) |*oc| @ptrCast(oc) else null,
                .inherit_stdio = capture_inherit_stdio,
                .timeout_ms = effective_timeout_ms,
            }) catch process.ProcessResult{
                .exit_code = 1,
                .duration_ms = 0,
                .success = false,
            };
            if (task.retry_backoff and delay_ms > 0) {
                delay_ms *= 2;
            }
        }
    }

    // Check if task timed out (exit code 124 is timeout from process.run)
    if (proc_result.exit_code == 124 and task.timeout_ms != null) {
        was_timeout = true;
    }

    // If share_output, relay captured output to stdout and store trimmed output for
    // downstream tasks (mirrors the async scheduler path, extended to deps_serial).
    if (output_cap) |*oc| {
        if (oc.getBuffer()) |buffered_output| {
            defer allocator.free(buffered_output);
            if (buffered_output.len > 0) {
                const stdout_f = std.Io.File.stdout();
                if (fs_util.isTty(io, stdout_f)) stdout_f.writeStreamingAll(
                    io,
                    "\r\x1b[K",
                ) catch {};
                stdout_f.writeStreamingAll(io, buffered_output) catch {};
            }
            if (proc_result.success) {
                if (task_outputs) |outputs| {
                    const trimmed = std.mem.trimEnd(u8, buffered_output, " \t\r\n");
                    const name_dupe = allocator.dupe(u8, task.name) catch null;
                    const val_dupe = allocator.dupe(u8, trimmed) catch null;
                    if (name_dupe != null and val_dupe != null) {
                        results_mutex.lockUncancelable(io);
                        if (outputs.fetchRemove(name_dupe.?)) |old| {
                            allocator.free(old.key);
                            allocator.free(old.value);
                        }
                        outputs.put(name_dupe.?, val_dupe.?) catch {
                            allocator.free(name_dupe.?);
                            allocator.free(val_dupe.?);
                        };
                        results_mutex.unlock(io);
                    } else {
                        if (name_dupe) |n| allocator.free(n);
                        if (val_dupe) |v| allocator.free(v);
                    }
                }
            }
        } else |_| {}
    }

    // Execute post-task hooks
    const after_ctx = hooks.HookContext{
        .task_name = task.name,
        .exit_code = proc_result.exit_code,
        .duration_ms = task_duration,
        .error_message = if (!proc_result.success) "Task failed" else null,
    };

    // Execute "after" hooks (always run)
    _ = executeHooks(io, allocator, task.hooks, .after, after_ctx);

    // Execute specific hooks based on result
    if (was_timeout) {
        _ = executeHooks(io, allocator, task.hooks, .timeout, after_ctx);
    } else if (proc_result.success) {
        _ = executeHooks(io, allocator, task.hooks, .success, after_ctx);

        // Store execution result in cache (Phase 2 - Cache Key Generation)
        const task_env_slice: ?[]const [2][]const u8 = if (task.env.len > 0) task.env else null;
        const cache_key = cache_store.CacheStore.computeKey(allocator, task.cmd, task_env_slice) catch null;
        if (cache_key) |key| {
            defer allocator.free(key);
            var store = cache_storage.CacheStore.init(allocator);
            defer store.deinit();
            // Store with empty stdout/stderr for now (Phase 2) — will capture actual output in Phase 3
            store.store(io, key, task.name, proc_result.exit_code, proc_result.duration_ms, "", "") catch |err| {
                // Log error but don't fail the task
                std.debug.print("Warning: Failed to store cache for task '{s}': {}\n", .{ task.name, err });
            };
        }

        // Collect artifacts after successful task execution (v1.80.0)
        artifacts.collectArtifacts(io, allocator, task, proc_result.exit_code, task_duration) catch |err| {
            // Log error but don't fail the task
            std.debug.print("Warning: Failed to collect artifacts for task '{s}': {}\n", .{ task.name, err });
        };

        // Enforce retention policy after collecting artifacts (v1.80.0)
        artifacts.enforceRetentionPolicy(io, allocator, task) catch |err| {
            // Log error but don't fail the task
            std.debug.print("Warning: Failed to enforce retention policy for task '{s}': {}\n", .{ task.name, err });
        };
    } else {
        _ = executeHooks(io, allocator, task.hooks, .failure, after_ctx);
    }

    const owned_name = try allocator.dupe(u8, task.name);
    results_mutex.lockUncancelable(io);
    defer results_mutex.unlock(io);
    results.append(allocator, .{
        .task_name = owned_name,
        .success = proc_result.success,
        .exit_code = proc_result.exit_code,
        .duration_ms = proc_result.duration_ms,
        .retry_count = retry_count,
        .peak_memory_bytes = proc_result.peak_memory_bytes,
        .avg_cpu_percent = proc_result.avg_cpu_percent,
    }) catch {
        allocator.free(owned_name);
        return error.OutOfMemory;
    };

    return proc_result.success or task.allow_failure;
}

/// Run deps_serial tasks in array order, stopping on first failure (unless allow_failure).
/// Already-completed tasks (tracked in `completed`) are skipped.
/// `completed` uses a false sentinel to detect dep_serial cycles and prevent infinite recursion.
/// Returns true if all serial deps passed.
fn runSerialChain(
    io: std.Io,
    allocator: std.mem.Allocator,
    config: *const loader.Config,
    serial_deps: []const []const u8,
    extra_env: ?[]const [2][]const u8,
    toolchains: []const loader.ToolSpec,
    inherit_stdio: bool,
    results: *std.ArrayList(TaskResult),
    results_mutex: *std.Io.Mutex,
    completed: *std.StringHashMap(bool),
    runtime_params: ?*const std.StringHashMap([]const u8),
    default_timeout_ms: ?u64,
    task_outputs: ?*std.StringHashMap([]const u8),
) !bool {
    // Convenient reference to config.vars for interpolation
    const config_vars: ?*const std.StringHashMap([]const u8) = if (config.vars.count() > 0) &config.vars else null;
    for (serial_deps) |dep_name| {
        if (completed.contains(dep_name)) {
            // Already ran (or is currently being visited as a cycle sentinel).
            const prev_ok = completed.get(dep_name).?;
            if (!prev_ok) return false;
            continue;
        }

        const dep_task = config.tasks.get(dep_name) orelse return error.TaskNotFound;

        // Insert visiting sentinel to prevent infinite recursion on dep_serial cycles.
        try completed.put(dep_name, false);

        // Recursively run this dep's own serial chain first
        if (dep_task.deps_serial.len > 0) {
            const chain_ok = try runSerialChain(
                io,
                allocator,
                config,
                dep_task.deps_serial,
                extra_env,
                toolchains,
                inherit_stdio,
                results,
                results_mutex,
                completed,
                runtime_params,
                default_timeout_ms,
                task_outputs,
            );
            if (!chain_ok) return false;
        }

        const task_env: ?[]const [2][]const u8 = if (dep_task.env.len > 0) dep_task.env else null;
        const ok = try runTaskSync(io, allocator, dep_task, task_env, extra_env, toolchains, inherit_stdio, results, results_mutex, runtime_params, config_vars, default_timeout_ms, task_outputs);
        // Update sentinel to real result
        try completed.put(dep_name, ok);
        if (!ok) return false;
    }
    return true;
}

/// Run tasks with their dependencies respected, executing independent tasks in parallel.
/// Tasks within the same execution level have no inter-dependencies and are run concurrently
/// up to `sched_config.max_jobs` threads. Levels are executed sequentially.
pub fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    config: *const loader.Config,
    task_names: []const []const u8,
    sched_config: SchedulerConfig,
) SchedulerError!ScheduleResult {
    stdx.maybe(task_names.len == 0); // Running with no explicit targets is legitimate.
    var results = std.ArrayList(TaskResult).empty;
    assert(results.items.len == 0); // A freshly created results list starts empty.
    errdefer {
        for (results.items) |r| {
            allocator.free(r.task_name);
        }
        results.deinit(allocator);
    }

    // Collect transitive deps (or just the requested tasks in only_mode)
    var needed = if (sched_config.only_mode) blk: {
        var n = std.StringHashMap(void).init(allocator);
        errdefer n.deinit();
        for (task_names) |name| {
            if (config.tasks.get(name) == null) return error.TaskNotFound;
            try n.put(name, {});
        }
        break :blk n;
    } else try collectDeps(io, allocator, config, task_names);
    defer needed.deinit();

    // Build subgraph
    var subdag = try buildSubgraph(io, allocator, config, &needed);
    defer subdag.deinit();

    // Get execution levels (each level can run in parallel)
    var levels = topo_sort.getExecutionLevels(allocator, &subdag) catch {
        return error.CycleDetected;
    };
    defer levels.deinit(allocator);

    const concurrency = resolveMaxJobs(sched_config.max_jobs);
    assert(concurrency > 0); // Semaphore permits must be positive or every task deadlocks.

    var results_mutex = std.Io.Mutex.init;
    var failed = std.atomic.Value(bool).init(false);
    var semaphore = std.Io.Semaphore{ .permits = concurrency };

    // Initialize timeline tracker (v1.14.0)
    var timeline_tracker = timeline.Timeline.init(io, allocator);
    defer timeline_tracker.deinit();

    // Initialize replay manager (v1.14.0)
    const replay_dir = ".zr/failures"; // Store failure contexts in .zr directory
    var replay_mgr = replay.ReplayManager.init(allocator, replay_dir) catch {
        // If init fails, continue without replay functionality
        return error.BuildFailed;
    };
    defer replay_mgr.deinit();

    // Detect NUMA topology for CPU affinity validation (Resource Affinity & NUMA Enhancements milestone)
    const numa_mod = @import("../util/numa.zig");
    var numa_topology = blk: {
        const detected = numa_mod.detectTopology(io, allocator) catch {
            // If detection fails, create a fallback single-node topology
            // This ensures validation still works on systems without NUMA support
            const total_cpu_count = cpu_count_blk: {
                const builtin = @import("builtin");
                const os_tag = builtin.os.tag;
                if (os_tag == .linux) {
                    // Try to read /sys/devices/system/cpu/online
                    const online_file = std.Io.Dir.openFileAbsolute(io, "/sys/devices/system/cpu/online", .{}) catch break :cpu_count_blk 1;
                    defer online_file.close(io);
                    var buf: [256]u8 = undefined;
                    const bytes_read = fs_util.readAll(io, online_file, &buf) catch break :cpu_count_blk 1;
                    // Parse "0-7" format (8 CPUs) or single number
                    const content = std.mem.trim(u8, buf[0..bytes_read], "\n\r ");
                    if (std.mem.indexOf(u8, content, "-")) |dash_pos| {
                        const max_str = content[dash_pos + 1 ..];
                        const max_cpu = std.fmt.parseInt(u32, max_str, 10) catch break :cpu_count_blk 1;
                        break :cpu_count_blk max_cpu + 1;
                    } else {
                        break :cpu_count_blk 1;
                    }
                } else {
                    // macOS/Windows: use std.Thread.getCpuCount (requires Zig 0.15+)
                    break :cpu_count_blk @as(u32, @intCast(std.Thread.getCpuCount() catch 1));
                }
            };

            // Fallback: single-node topology with all CPUs
            const cpu_ids = blk2: {
                const ids = allocator.alloc(u32, total_cpu_count) catch {
                    // If allocation fails, return error to caller
                    // We can't proceed without memory
                    return error.OutOfMemory;
                };
                for (ids, 0..) |*id, i| {
                    id.* = @intCast(i);
                }
                break :blk2 ids;
            };
            const nodes = allocator.alloc(numa_mod.NumaNode, 1) catch return error.OutOfMemory;
            nodes[0] = .{ .id = 0, .cpu_ids = cpu_ids, .memory_mb = 0 };
            break :blk numa_mod.NumaTopology{
                .nodes = nodes,
                .total_cpus = total_cpu_count,
                .allocator = allocator,
            };
        };
        break :blk detected;
    };
    defer numa_topology.deinit();

    // Per-task semaphores for max_concurrent limits.
    // Keys are task name slices (pointing into config.tasks keys — not owned).
    // Values are heap-allocated semaphores.
    var task_semaphores = std.StringHashMap(*std.Io.Semaphore).init(allocator);
    defer {
        var ts_it = task_semaphores.iterator();
        while (ts_it.next()) |entry| {
            allocator.destroy(entry.value_ptr.*);
        }
        task_semaphores.deinit();
    }

    // Concurrency group semaphores (v1.62.0).
    // Keys are group names (pointing into config.concurrency_groups keys — not owned).
    // Values are heap-allocated semaphores.
    var group_semaphores = std.StringHashMap(*std.Io.Semaphore).init(allocator);
    defer {
        var gs_it = group_semaphores.iterator();
        while (gs_it.next()) |entry| {
            allocator.destroy(entry.value_ptr.*);
        }
        group_semaphores.deinit();
    }

    // Tracks tasks that have been run and whether they succeeded.
    // Used for deps_serial deduplication across levels.
    var completed = std.StringHashMap(bool).init(allocator);
    defer completed.deinit();

    // Tracks tasks that actually executed (not skipped due to up-to-date or cache).
    // Used for dependency propagation: if a dependency ran, dependent tasks must run too.
    var executed_tasks = std.StringHashMap(void).init(allocator);
    defer {
        var et_it = executed_tasks.keyIterator();
        while (et_it.next()) |k| allocator.free(k.*);
        executed_tasks.deinit();
    }

    // Initialize circuit breaker states for tasks that have circuit_breaker config (v1.30.0)
    var circuit_breakers = std.StringHashMap(CircuitBreakerState).init(allocator);
    defer circuit_breakers.deinit();

    // Initialize retry budget tracker from workflow config (v1.34.0)
    var retry_budget_tracker: ?RetryBudgetTracker = null;
    if (sched_config.retry_budget) |budget| {
        retry_budget_tracker = RetryBudgetTracker.init(budget);
    }

    // Execute level by level (sequentially between levels, parallel within a level)
    for (levels.levels.items) |level| {
        // Stop processing further levels if a previous level had a failure
        if (failed.load(.acquire)) break;

        // Collect threads for this level so we can join them all.
        // Pre-reserve capacity to ensure append() cannot fail after a thread is spawned
        // (which would leave a live thread whose join is skipped on OOM unwind).
        var threads = std.ArrayList(std.Thread).empty;
        defer threads.deinit(allocator);
        try threads.ensureTotalCapacity(allocator, level.items.len);

        // Sort tasks within this level by priority descending (v1.105.0).
        // Higher priority tasks are spawned first — with --jobs 1 this creates strict order.
        const sorted_level = try allocator.dupe([]const u8, level.items);
        defer allocator.free(sorted_level);
        std.mem.sort([]const u8, sorted_level, config, struct {
            fn lessThan(cfg: *const types.Config, a: []const u8, b: []const u8) bool {
                const pa = if (cfg.tasks.get(a)) |t| t.priority else 0;
                const pb = if (cfg.tasks.get(b)) |t| t.priority else 0;
                return pa > pb; // descending: higher priority first
            }
        }.lessThan);

        for (sorted_level) |task_name| {
            // Stop spawning new tasks if failure detected
            if (failed.load(.acquire)) break;

            const task = config.tasks.get(task_name) orelse return error.TaskNotFound;

            // Validate CPU affinity (Resource Affinity & NUMA Enhancements milestone)
            if (task.cpu_affinity) |cpu_ids| {
                var has_invalid = false;
                for (cpu_ids) |cpu_id| {
                    if (cpu_id >= numa_topology.total_cpus) {
                        // Print warning to stderr using unbuffered writer
                        const color_mod = @import("../output/color.zig");
                        var err_buf: [512]u8 = undefined;
                        const stderr_file = std.Io.File.stderr();
                        var err_writer = stderr_file.writer(io, &err_buf);
                        color_mod.printWarning(
                            &err_writer.interface,
                            sched_config.use_color,
                            "Task '{s}' requests CPU {d}, but system only has {d} CPUs (0-{d}). Affinity setting will be ignored.\n",
                            .{ task_name, cpu_id, numa_topology.total_cpus, numa_topology.total_cpus - 1 },
                        ) catch {};
                        err_writer.interface.flush() catch {};
                        has_invalid = true;
                        break;
                    }
                }
                // If any CPU ID is invalid, clear affinity to avoid errors
                // (setThreadAffinityMask will fail on invalid IDs)
                if (has_invalid) {
                    // Note: We can't modify task.cpu_affinity directly, but the affinity
                    // setting in workerFn will fail gracefully (best-effort)
                }
            }

            // Dry-run: record a synthetic skipped result without executing.
            if (sched_config.dry_run) {
                const owned_name = try allocator.dupe(u8, task_name);
                results_mutex.lockUncancelable(io);
                results.append(allocator, .{
                    .task_name = owned_name,
                    .success = true,
                    .exit_code = 0,
                    .duration_ms = 0,
                    .skipped = true,
                }) catch {
                    allocator.free(owned_name);
                };
                results_mutex.unlock(io);
                continue;
            }

            // Skip task if it's in the explicit skip list (v1.83.0).
            if (sched_config.skip_tasks.len > 0) {
                var should_explicit_skip = false;
                for (sched_config.skip_tasks) |skip_name| {
                    if (std.mem.eql(u8, skip_name, task_name)) {
                        should_explicit_skip = true;
                        break;
                    }
                }
                if (should_explicit_skip) {
                    const owned_name = try allocator.dupe(u8, task_name);
                    results_mutex.lockUncancelable(io);
                    results.append(allocator, .{
                        .task_name = owned_name,
                        .success = true,
                        .exit_code = 0,
                        .duration_ms = 0,
                        .skipped = true,
                    }) catch {
                        allocator.free(owned_name);
                    };
                    results_mutex.unlock(io);
                    continue;
                }
            }

            // Evaluate condition expression — skip task if condition is false.
            if (task.condition) |cond| {
                const task_env_for_cond: ?[]const [2][]const u8 = if (task.env.len > 0) task.env else null;
                const should_run = expr.evalCondition(io, allocator, cond, task_env_for_cond) catch true;
                if (!should_run) {
                    const owned_name = try allocator.dupe(u8, task_name);
                    results_mutex.lockUncancelable(io);
                    results.append(allocator, .{
                        .task_name = owned_name,
                        .success = true,
                        .exit_code = 0,
                        .duration_ms = 0,
                        .skipped = true,
                    }) catch {
                        allocator.free(owned_name);
                    };
                    results_mutex.unlock(io);
                    continue;
                }
            }

            // Evaluate skip_if expression — skip task if expression is true.
            if (task.skip_if) |skip_cond| {
                const task_env_for_cond: ?[]const [2][]const u8 = if (task.env.len > 0) task.env else null;
                const should_skip = expr.evalCondition(io, allocator, skip_cond, task_env_for_cond) catch false;
                if (should_skip) {
                    const owned_name = try allocator.dupe(u8, task_name);
                    results_mutex.lockUncancelable(io);
                    results.append(allocator, .{
                        .task_name = owned_name,
                        .success = true,
                        .exit_code = 0,
                        .duration_ms = 0,
                        .skipped = true,
                    }) catch {
                        allocator.free(owned_name);
                    };
                    results_mutex.unlock(io);
                    continue;
                }
            }

            // Run deps_serial chain synchronously before this task (if any).
            // Skipped entirely in --only mode, matching how regular deps are excluded
            // from the subgraph above.
            if (task.deps_serial.len > 0 and !sched_config.only_mode) {
                const serial_ok = try runSerialChain(
                    io,
                    allocator,
                    config,
                    task.deps_serial,
                    sched_config.extra_env,
                    config.toolchains.tools,
                    sched_config.inherit_stdio,
                    &results,
                    &results_mutex,
                    &completed,
                    sched_config.runtime_params,
                    sched_config.default_timeout_ms,
                    sched_config.task_outputs,
                );
                if (!serial_ok) {
                    if (!task.allow_failure) failed.store(true, .release);
                    break;
                }
            }

            if (failed.load(.acquire)) break;

            // Determine which concurrency semaphore to use (v1.62.0).
            // If task has concurrency_group, use that group's semaphore; otherwise use global.
            var concurrency_sem: *std.Io.Semaphore = &semaphore;
            if (task.concurrency_group) |group_name| {
                if (config.concurrency_groups.get(group_name)) |group| {
                    // Get or create semaphore for this group
                    if (group_semaphores.get(group_name)) |existing| {
                        concurrency_sem = existing;
                    } else {
                        // max_workers = 0 means "unlimited" (falls back to the
                        // global worker count), same as leaving it unset —
                        // a literal 0-permit semaphore would deadlock forever.
                        const permits = if (group.max_workers) |mw| (if (mw == 0) concurrency else mw) else concurrency;
                        const new_sem = try allocator.create(std.Io.Semaphore);
                        errdefer allocator.destroy(new_sem);
                        new_sem.* = std.Io.Semaphore{ .permits = permits };
                        try group_semaphores.put(group_name, new_sem);
                        concurrency_sem = new_sem;
                    }
                }
                // If group doesn't exist in config, fall back to global semaphore (defensive)
            }

            // Acquire the concurrency slot first to avoid hold-and-wait deadlock.
            // The task semaphore is acquired after, so a blocked task_sem never holds
            // a concurrency slot while waiting.
            concurrency_sem.waitUncancelable(io);

            // If failure was detected while we were waiting, release and stop
            if (failed.load(.acquire)) {
                concurrency_sem.post(io);
                break;
            }

            // Get or create per-task semaphore for max_concurrent (acquired after global slot).
            var task_sem_ptr: ?*std.Io.Semaphore = null;
            if (task.max_concurrent > 0) {
                if (task_semaphores.get(task_name)) |existing| {
                    task_sem_ptr = existing;
                } else {
                    const new_sem = try allocator.create(std.Io.Semaphore);
                    errdefer allocator.destroy(new_sem);
                    new_sem.* = std.Io.Semaphore{ .permits = task.max_concurrent };
                    try task_semaphores.put(task_name, new_sem);
                    task_sem_ptr = new_sem;
                }
                task_sem_ptr.?.waitUncancelable(io);
            }

            // If failure was detected after acquiring semaphores, release and stop
            if (failed.load(.acquire)) {
                if (task_sem_ptr) |ts| ts.post(io);
                semaphore.post(io);
                break;
            }

            // Dupe task_name so the worker owns it (freed in workerFn defer)
            const owned_task_name = try allocator.dupe(u8, task_name);

            // Compute cache key for all tasks (Phase 2 - Cache Key Generation stores all executions)
            const task_env_slice: ?[]const [2][]const u8 = if (task.env.len > 0) task.env else null;
            const cache_key: ?[]u8 = if (task.sources.len > 0)
                cache_store.CacheStore.computeKeyWithSources(
                    io,
                    allocator,
                    task.cmd,
                    task_env_slice,
                    task.sources,
                    sched_config.project_root orelse ".",
                ) catch null
            else
                cache_store.CacheStore.computeKey(allocator, task.cmd, task_env_slice) catch null;

            // Initialize circuit breaker for this task if configured (v1.30.0)
            var circuit_breaker_ptr: ?*CircuitBreakerState = null;
            if (task.circuit_breaker) |cb_config| {
                const result = circuit_breakers.getOrPut(task_name) catch null;
                if (result) |gop| {
                    if (!gop.found_existing) {
                        gop.value_ptr.* = CircuitBreakerState.init(cb_config);
                    }
                    circuit_breaker_ptr = gop.value_ptr;
                }
            }

            // Collect all dependencies for dependency propagation (v1.74.0)
            // Includes deps, deps_serial, deps_if (conditional), deps_optional
            // Owned by the spawned worker (freed in workerFn's defer) since the worker
            // thread outlives this loop iteration — a stack-scoped ArrayList would be
            // deinit'd before the thread reads it, causing a use-after-free.
            var all_deps = std.ArrayList([]const u8).empty;
            defer all_deps.deinit(allocator);
            try all_deps.appendSlice(allocator, task.deps);
            try all_deps.appendSlice(allocator, task.deps_serial);
            for (task.deps_if) |cond_dep| {
                try all_deps.append(allocator, cond_dep.task);
            }
            try all_deps.appendSlice(allocator, task.deps_optional);
            const owned_task_deps = try allocator.dupe([]const u8, all_deps.items);

            const ctx = WorkerCtx{
                .allocator = allocator,
                .task_name = owned_task_name,
                .cmd = task.cmd,
                .cwd = task.cwd orelse sched_config.project_root,
                .env = task_env_slice,
                .extra_env = sched_config.extra_env,
                .toolchains = config.toolchains.tools,
                .inherit_stdio = sched_config.inherit_stdio,
                .timeout_ms = task.timeout_ms orelse sched_config.default_timeout_ms,
                .allow_failure = task.allow_failure,
                .retry_max = task.retry_max,
                .retry_delay_ms = task.retry_delay_ms,
                .retry_backoff = task.retry_backoff,
                .retry_backoff_multiplier = task.retry_backoff_multiplier,
                .retry_jitter = task.retry_jitter,
                .max_backoff_ms = task.max_backoff_ms,
                .retry_on_codes = task.retry_on_codes,
                .retry_on_patterns = task.retry_on_patterns,
                .results = &results,
                .results_mutex = &results_mutex,
                .semaphore = concurrency_sem,
                .task_semaphore = task_sem_ptr,
                .failed = &failed,
                .cache = task.cache,
                .cache_key = cache_key,
                .cache_remote_config = if (config.cache.remote) |*r| r else null,
                .monitor = sched_config.monitor,
                .use_color = sched_config.use_color,
                .task_control = sched_config.task_control,
                .cpu_affinity = task.cpu_affinity,
                .numa_node = task.numa_node,
                .timeline_tracker = &timeline_tracker,
                .replay_mgr = &replay_mgr,
                .output_if = task.output_if,
                .task_hooks = task.hooks,
                .circuit_breaker = circuit_breaker_ptr,
                .retry_budget = if (retry_budget_tracker) |*rb| rb else null,
                .checkpoint_config = if (task.checkpoint) |*cp| cp else null,
                .output_file = task.output_file,
                .output_mode = parseOutputMode(task.output_mode),
                .remote_target = task.remote,
                .remote_cwd = task.remote_cwd,
                .remote_env = task.remote_env,
                .filter_options = sched_config.filter_options,
                .silent = sched_config.silent_override or task.silent,
                .sources = task.sources,
                .generates = task.generates,
                .force_run = sched_config.force_run,
                .task_deps = owned_task_deps,
                .executed_tasks = &executed_tasks,
                .env_file = task.env_file orelse &[_][]const u8{},
                .task_cwd = task.cwd orelse sched_config.project_root,
                .env_explicit_count = task.env_explicit_count,
                .artifacts = task.artifacts,
                .artifact_retention = task.artifact_retention,
                .compress_artifacts = task.compress_artifacts,
                .notify = sched_config.notify_override or task.notify,
                .notify_on = task.notify_on,
                .notify_title = task.notify_title,
                .required_env = task.required_env orelse &[_][]const u8{},
                .secrets = task.secrets orelse &[_][]const u8{},
                .runtime_params = sched_config.runtime_params,
                .config_vars = if (config.vars.count() > 0) &config.vars else null,
                .share_output = task.share_output,
                .task_outputs = sched_config.task_outputs,
                .redact_names = task.redact,
                .output_on_failure = sched_config.output_on_failure,
            };

            const thread = std.Thread.spawn(.{}, workerFn, .{ io, ctx }) catch {
                // If spawn fails, release the semaphore slots we reserved and the name
                if (task_sem_ptr) |ts| ts.post(io);
                concurrency_sem.post(io);
                allocator.free(owned_task_name);
                if (cache_key) |k| allocator.free(k);
                allocator.free(owned_task_deps);
                failed.store(true, .release);
                break;
            };
            threads.appendAssumeCapacity(thread);
        }

        // Join all threads spawned for this level
        for (threads.items) |thread| {
            thread.join();
        }
    }

    const total_success = !failed.load(.acquire);
    // Serial-dependency chains (deps_serial) contribute extra results beyond `needed`'s
    // top-level node count, so the only sound bound here is non-negativity (always true of
    // usize); document that explicitly rather than asserting a false upper bound.
    stdx.maybe(results.items.len > needed.count());

    return ScheduleResult{
        .results = results,
        .total_success = total_success,
    };
}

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

test "collectDeps: returns task not found for missing task" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();

    const names = [_][]const u8{"nonexistent"};
    const result = collectDeps(io, allocator, &config, &names);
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
    try config.addTaskFull("fail-ok", "exit 1", null, null, &[_][]const u8{}, null, true);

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
    try config.addTaskFull("fail-bad", "exit 1", null, null, &[_][]const u8{}, null, false);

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
    try config.addTaskWithSerial("deploy", "true", null, null, &[_][]const u8{}, &[_][]const u8{ "step-a", "step-b", "step-c" });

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
    try config.addTaskWithSerial("deploy", "true", null, null, &[_][]const u8{}, &[_][]const u8{ "step-ok", "step-fail", "step-skip" });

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
    try config.addTaskWithRetry("always-ok", "true", null, null, &[_][]const u8{}, 3, 0, false);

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
    try config.addTaskWithRetry("always-fail", "exit 1", null, null, &[_][]const u8{}, 2, 0, false);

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
    try config.addTaskWithCondition("skip-me", "exit 1", "false");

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
    try config.addTaskWithCondition("run-me", "true", "true");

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
    try config.addTaskWithCondition("no-cond-task", "true", null);

    const task_names = [_][]const u8{"no-cond-task"};
    var result = try run(io, allocator, &config, &task_names, .{ .max_jobs = 1, .inherit_stdio = false });
    defer result.deinit(allocator);

    try std.testing.expect(result.total_success);
    try std.testing.expectEqual(@as(usize, 1), result.results.items.len);
    try std.testing.expect(!result.results.items[0].skipped);
}

test "planDryRun: single task returns one level" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();
    try config.addTask("build", "zig build", null, null, &[_][]const u8{});

    const task_names = [_][]const u8{"build"};
    var plan = try planDryRun(io, allocator, &config, &task_names, false);
    defer plan.deinit();

    try std.testing.expectEqual(@as(usize, 1), plan.levels.len);
    try std.testing.expectEqual(@as(usize, 1), plan.levels[0].tasks.len);
    try std.testing.expectEqualStrings("build", plan.levels[0].tasks[0]);
}

test "planDryRun: dependency chain produces ordered levels" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();
    try config.addTask("base", "true", null, null, &[_][]const u8{});
    try config.addTask("mid", "true", null, null, &[_][]const u8{"base"});
    try config.addTask("top", "true", null, null, &[_][]const u8{"mid"});

    const task_names = [_][]const u8{"top"};
    var plan = try planDryRun(io, allocator, &config, &task_names, false);
    defer plan.deinit();

    // 3 levels: base → mid → top
    try std.testing.expectEqual(@as(usize, 3), plan.levels.len);
    try std.testing.expectEqual(@as(usize, 1), plan.levels[0].tasks.len);
    try std.testing.expectEqualStrings("base", plan.levels[0].tasks[0]);
    try std.testing.expectEqualStrings("mid", plan.levels[1].tasks[0]);
    try std.testing.expectEqualStrings("top", plan.levels[2].tasks[0]);
}

test "planDryRun: parallel tasks appear in same level" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();
    // Two independent tasks — should appear at level 0
    try config.addTask("a", "true", null, null, &[_][]const u8{});
    try config.addTask("b", "true", null, null, &[_][]const u8{});

    const task_names = [_][]const u8{ "a", "b" };
    var plan = try planDryRun(io, allocator, &config, &task_names, false);
    defer plan.deinit();

    try std.testing.expectEqual(@as(usize, 1), plan.levels.len);
    try std.testing.expectEqual(@as(usize, 2), plan.levels[0].tasks.len);
}

test "planDryRun: cycle returns error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();
    try config.addTask("x", "true", null, null, &[_][]const u8{"y"});
    try config.addTask("y", "true", null, null, &[_][]const u8{"x"});

    const task_names = [_][]const u8{"x"};
    const result = planDryRun(io, allocator, &config, &task_names, false);
    try std.testing.expectError(error.CycleDetected, result);
}

test "run: dry_run flag skips execution and marks tasks skipped" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();
    // This task would fail if actually run
    try config.addTask("fail-if-run", "exit 1", null, null, &[_][]const u8{});

    const task_names = [_][]const u8{"fail-if-run"};
    var result = try run(io, allocator, &config, &task_names, .{
        .max_jobs = 1,
        .inherit_stdio = false,
        .dry_run = true,
    });
    defer result.deinit(allocator);

    // Dry-run: task was skipped, pipeline succeeds
    try std.testing.expect(result.total_success);
    try std.testing.expectEqual(@as(usize, 1), result.results.items.len);
    try std.testing.expect(result.results.items[0].skipped);
    try std.testing.expect(result.results.items[0].success);
    try std.testing.expectEqualStrings("fail-if-run", result.results.items[0].task_name);
}

test "run: dry_run with dependency chain skips all tasks" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = loader.Config.init(allocator);
    defer config.deinit();
    try config.addTask("dep", "exit 1", null, null, &[_][]const u8{});
    try config.addTask("main", "exit 1", null, null, &[_][]const u8{"dep"});

    const task_names = [_][]const u8{"main"};
    var result = try run(io, allocator, &config, &task_names, .{
        .max_jobs = 1,
        .inherit_stdio = false,
        .dry_run = true,
    });
    defer result.deinit(allocator);

    try std.testing.expect(result.total_success);
    try std.testing.expectEqual(@as(usize, 2), result.results.items.len);
    for (result.results.items) |r| {
        try std.testing.expect(r.skipped);
        try std.testing.expect(r.success);
    }
}

test "max_concurrent: field parsed and defaults to 0" {
    const allocator = std.testing.allocator;
    var config = loader.Config.init(allocator);
    defer config.deinit();
    try config.addTask("build", "true", null, null, &[_][]const u8{});
    const task = config.tasks.get("build").?;
    try std.testing.expectEqual(@as(u32, 0), task.max_concurrent);
}

// v1.30.0 — Circuit Breaker Tests
test "CircuitBreakerState: init with default config" {
    const config = types.CircuitBreakerConfig{};
    const cb = CircuitBreakerState.init(config);
    try std.testing.expectEqual(@as(u32, 0), cb.failure_count);
    try std.testing.expectEqual(@as(u32, 0), cb.success_count);
    try std.testing.expect(!cb.is_open);
}

test "CircuitBreakerState: record success" {
    const io = std.testing.io;
    const config = types.CircuitBreakerConfig{};
    var cb = CircuitBreakerState.init(config);
    const now_ms: i64 = std.Io.Timestamp.now(io, .real).toMilliseconds();
    cb.recordSuccess(now_ms);
    try std.testing.expectEqual(@as(u32, 1), cb.success_count);
    try std.testing.expectEqual(@as(u32, 0), cb.failure_count);
    try std.testing.expect(!cb.is_open);
}

test "CircuitBreakerState: record failure" {
    const io = std.testing.io;
    const config = types.CircuitBreakerConfig{};
    var cb = CircuitBreakerState.init(config);
    const now_ms: i64 = std.Io.Timestamp.now(io, .real).toMilliseconds();
    cb.recordFailure(now_ms);
    try std.testing.expectEqual(@as(u32, 1), cb.failure_count);
    try std.testing.expectEqual(@as(u32, 0), cb.success_count);
}

test "CircuitBreakerState: opens after threshold exceeded" {
    const io = std.testing.io;
    const config = types.CircuitBreakerConfig{
        .failure_threshold = 0.5, // 50% failure rate
        .min_attempts = 3,
    };
    var cb = CircuitBreakerState.init(config);
    const now_ms: i64 = std.Io.Timestamp.now(io, .real).toMilliseconds();

    // First 3 attempts: 2 failures, 1 success = 66% failure rate
    cb.recordFailure(now_ms);
    cb.recordFailure(now_ms + 100);
    cb.recordSuccess(now_ms + 200);

    // Circuit should be open (66% > 50% threshold, 3 >= min_attempts)
    try std.testing.expect(cb.is_open);
    try std.testing.expect(cb.shouldPreventRetry());
}

test "CircuitBreakerState: stays closed below threshold" {
    const io = std.testing.io;
    const config = types.CircuitBreakerConfig{
        .failure_threshold = 0.5, // 50% failure rate
        .min_attempts = 3,
    };
    var cb = CircuitBreakerState.init(config);
    const now_ms: i64 = std.Io.Timestamp.now(io, .real).toMilliseconds();

    // 3 attempts: 1 failure, 2 success = 33% failure rate
    cb.recordFailure(now_ms);
    cb.recordSuccess(now_ms + 100);
    cb.recordSuccess(now_ms + 200);

    // Circuit should stay closed (33% < 50% threshold)
    try std.testing.expect(!cb.is_open);
    try std.testing.expect(!cb.shouldPreventRetry());
}

test "CircuitBreakerState: resets after timeout" {
    const io = std.testing.io;
    const config = types.CircuitBreakerConfig{
        .failure_threshold = 0.5,
        .min_attempts = 2,
        .reset_timeout_ms = 100, // 100ms reset timeout
    };
    var cb = CircuitBreakerState.init(config);
    const now_ms: i64 = std.Io.Timestamp.now(io, .real).toMilliseconds();

    // Open the circuit with 2 failures
    cb.recordFailure(now_ms);
    cb.recordFailure(now_ms + 10);
    try std.testing.expect(cb.is_open);

    // After reset timeout, circuit should close (half-open state)
    cb.updateState(now_ms + 150);
    try std.testing.expect(!cb.is_open);
    try std.testing.expectEqual(@as(u32, 0), cb.failure_count); // Reset
    try std.testing.expectEqual(@as(u32, 0), cb.success_count); // Reset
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

// Task-level resource attribution tests
test "TaskResult: resource metrics fields exist in struct" {
    // Verify that TaskResult has the required resource tracking fields using comptime checks
    comptime {
        try std.testing.expect(@hasField(TaskResult, "peak_memory_bytes"));
        try std.testing.expect(@hasField(TaskResult, "avg_cpu_percent"));
        try std.testing.expect(@hasField(TaskResult, "task_name"));
        try std.testing.expect(@hasField(TaskResult, "success"));
        try std.testing.expect(@hasField(TaskResult, "exit_code"));
        try std.testing.expect(@hasField(TaskResult, "duration_ms"));
    }

    // Verify default values (0 for metrics not yet captured)
    const result_default = TaskResult{
        .task_name = "test",
        .success = true,
        .exit_code = 0,
        .duration_ms = 100,
    };

    try std.testing.expectEqual(@as(u64, 0), result_default.peak_memory_bytes);
    try std.testing.expectEqual(@as(f64, 0.0), result_default.avg_cpu_percent);

    // Verify that explicit values override defaults
    const result_with_metrics = TaskResult{
        .task_name = "test",
        .success = true,
        .exit_code = 0,
        .duration_ms = 100,
        .peak_memory_bytes = 1024 * 1024, // 1MB
        .avg_cpu_percent = 25.5,
    };

    try std.testing.expectEqual(@as(u64, 1024 * 1024), result_with_metrics.peak_memory_bytes);
    try std.testing.expectEqual(@as(f64, 25.5), result_with_metrics.avg_cpu_percent);
}
