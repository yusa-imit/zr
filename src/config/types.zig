const std = @import("std");
const owned = @import("owned.zig");
const stdx = @import("../stdx.zig");
const assert = stdx.assert;
const hooks_mod = @import("../exec/hooks.zig");
pub const HookPoint = hooks_mod.HookPoint;
pub const HookFailureStrategy = hooks_mod.HookFailureStrategy;

/// Workspace (monorepo) configuration from [workspace] section.
pub const Workspace = struct {
    /// Glob patterns for member directories (e.g. "packages/*", "apps/*").
    /// Only present in root workspace config.
    members: []const []const u8,
    /// Patterns to ignore when discovering members.
    /// Only present in root workspace config.
    ignore: []const []const u8,
    /// Optional: list of workspace member paths this member depends on.
    /// Only present in member configs (e.g., ["packages/core", "packages/utils"]).
    member_dependencies: []const []const u8,
    /// Shared tasks defined at workspace level (v1.63.0).
    /// Only present in root workspace config. Members inherit these unless overridden.
    shared_tasks: std.StringHashMap(Task),

    pub fn deinit(self: *Workspace, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.members);
        owned.free(allocator, self.ignore);
        owned.free(allocator, self.member_dependencies);
        // The key is the name in the task.
        var tasks = self.shared_tasks.valueIterator();
        while (tasks.next()) |task| task.deinit(allocator);
        self.shared_tasks.deinit();
    }
};

/// Project-level settings from [settings] section (v1.92.0+).
pub const ProjectSettings = struct {
    /// Default profile to activate when no --profile flag or ZR_PROFILE env var is set.
    default_profile: ?[]const u8 = null,
    /// Default max parallel jobs. Overridden by --jobs CLI flag. 0 = auto (CPU count).
    jobs: ?u32 = null,
    /// Default task timeout in seconds. Applied when a task has no explicit `timeout` field.
    default_timeout: ?u64 = null,
    /// Tasks to run before any other task. If any fail, abort the run. (v2.0.0)
    before_all: ?[]const []const u8 = null,
    /// Tasks always run after everything else, even if main tasks failed. (v2.0.0)
    after_all: ?[]const []const u8 = null,
    /// Tasks run only when the main run had failures. (v2.0.0)
    on_error: ?[]const []const u8 = null,
    /// Tasks run only when all main tasks succeeded. (v2.0.0)
    on_success: ?[]const []const u8 = null,

    pub fn deinit(self: *ProjectSettings, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

/// Named concurrency group with worker limit (v1.62.0).
/// Allows fine-grained control over parallel execution for heterogeneous workloads.
/// Example: GPU tasks limited to 2, network tasks limited to 10, rest use default pool.
pub const ConcurrencyGroup = struct {
    /// Group name (e.g., "gpu", "memory_intensive", "network").
    name: []const u8,
    /// Maximum concurrent tasks in this group (null = use default max_workers).
    max_workers: ?u32 = null,

    pub fn deinit(self: *ConcurrencyGroup, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

/// Group config from [tasks.NAME] sections with no cmd and no deps (v1.95.0).
/// Provides default env/cwd/timeout inherited by all NAME.* tasks.
pub const GroupConfig = struct {
    name: []const u8,
    env: []const [2][]const u8,
    cwd: ?[]const u8,
    timeout_ms: ?u64,

    pub fn deinit(self: *GroupConfig, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

/// Cache configuration from [cache] section.
pub const CacheConfig = struct {
    /// Enable caching (default: false).
    enabled: bool = false,
    /// Local cache directory (default: "$HOME/.zr/cache", owned).
    local_dir: ?[]const u8 = null,

    pub fn deinit(self: *CacheConfig, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

/// Repository configuration from [repos.NAME] section (PRD §5.9 Phase 7).
pub const RepoConfig = struct {
    /// Repository name (section key).
    name: []const u8,
    /// Git URL for cloning.
    url: []const u8,
    /// Local checkout path (relative or absolute).
    path: []const u8,
    /// Target branch for operations.
    branch: []const u8 = "main",
    /// Repository tags for filtering.
    tags: []const []const u8 = &.{},

    pub fn deinit(self: *RepoConfig, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

/// Multi-repo workspace configuration (PRD §5.9 Phase 7).
pub const RepoWorkspaceConfig = struct {
    /// Workspace name from [workspace] section.
    name: ?[]const u8 = null,
    /// Repository configurations from [repos.NAME] sections.
    repos: []const RepoConfig = &.{},
    /// Cross-repo dependencies from [deps] section (repo_name -> [dependencies]).
    dependencies: std.StringHashMap([][]const u8),

    pub fn init(allocator: std.mem.Allocator) RepoWorkspaceConfig {
        return .{
            .name = null,
            .repos = &.{},
            .dependencies = std.StringHashMap([][]const u8).init(allocator),
        };
    }

    pub fn deinit(self: *RepoWorkspaceConfig, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

/// Task mixin for composition and reusability (v1.67.0).
/// Defines a set of task fields that can be applied to multiple tasks via the `mixins` field.
/// Mixin sections are defined as [mixins.NAME] in TOML and applied left-to-right to tasks.
pub const Mixin = struct {
    /// Mixin name (from [mixins.NAME] section).
    name: []const u8,
    /// Environment variable overrides inherited by tasks (owned, duped).
    env: []const [2][]const u8 = &.{},
    /// Task dependencies inherited by tasks (owned, duped).
    deps: []const []const u8 = &.{},
    /// Sequential dependencies inherited by tasks (owned, duped).
    deps_serial: []const []const u8 = &.{},
    /// Conditional dependencies inherited by tasks (owned).
    deps_if: []const ConditionalDep = &.{},
    /// Optional dependencies inherited by tasks (owned, duped).
    deps_optional: []const []const u8 = &.{},
    /// Tags inherited by tasks (owned, duped).
    tags: []const []const u8 = &.{},
    /// Command inherited by tasks if task doesn't define one (owned).
    cmd: ?[]const u8 = null,
    /// Working directory inherited by tasks (owned).
    cwd: ?[]const u8 = null,
    /// Description inherited by tasks (owned).
    description: ?[]const u8 = null,
    /// Timeout inherited by tasks (milliseconds).
    timeout_ms: ?u64 = null,
    /// Maximum retry attempts inherited by tasks.
    retry_max: u32 = 0,
    /// Retry delay inherited by tasks (milliseconds).
    retry_delay_ms: u64 = 0,
    /// Retry backoff multiplier inherited by tasks (v1.47.0).
    retry_backoff_multiplier: ?f64 = null,
    /// Retry jitter inherited by tasks (v1.47.0).
    retry_jitter: bool = false,
    /// Maximum backoff inherited by tasks (v1.47.0).
    max_backoff_ms: ?u64 = null,
    /// Hooks inherited by tasks (owned).
    hooks: []const TaskHook = &.{},
    /// Template inherited by tasks (owned).
    template: ?[]const u8 = null,
    /// Nested mixins: list of other mixin names to apply before this mixin's fields (owned, duped).
    mixins: []const []const u8 = &.{},

    pub fn deinit(self: *Mixin, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

pub const Config = struct {
    tasks: std.StringHashMap(Task),
    workflows: std.StringHashMap(Workflow),
    profiles: std.StringHashMap(Profile),
    /// Task templates from [templates.NAME] sections.
    templates: std.StringHashMap(TaskTemplate),
    /// Task mixins from [mixins.NAME] sections (v1.67.0).
    mixins: std.StringHashMap(Mixin) = undefined,
    /// Task variables from [vars] section for substitution in task fields.
    vars: std.StringHashMap([]const u8) = undefined,
    /// Workspace config from [workspace] section, or null if not present.
    workspace: ?Workspace = null,
    /// Concurrency groups from [concurrency_groups.NAME] sections (v1.62.0).
    concurrency_groups: std.StringHashMap(ConcurrencyGroup) = undefined,
    /// Cache configuration from [cache] section.
    cache: CacheConfig = .{},
    /// Auto-load .env file from project root (default: true, v1.55.0).
    load_dotenv: bool = true,
    /// Import files from [imports] section (v1.55.0).
    imports: []const []const u8 = &.{},
    /// Project-level settings from [settings] section (v1.92.0).
    settings: ProjectSettings = .{},
    /// Group configs from [tasks.NAME] sections with no cmd/deps (v1.95.0).
    group_configs: std.StringHashMap(GroupConfig) = undefined,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Config {
        return .{
            .tasks = std.StringHashMap(Task).init(allocator),
            .workflows = std.StringHashMap(Workflow).init(allocator),
            .profiles = std.StringHashMap(Profile).init(allocator),
            .templates = std.StringHashMap(TaskTemplate).init(allocator),
            .mixins = std.StringHashMap(Mixin).init(allocator),
            .vars = std.StringHashMap([]const u8).init(allocator),
            .concurrency_groups = std.StringHashMap(ConcurrencyGroup).init(allocator),
            .group_configs = std.StringHashMap(GroupConfig).init(allocator),
            .workspace = null,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Config) void {
        const gpa = self.allocator;
        // The key of each of these is the name in its value.
        inline for (.{
            &self.tasks,  &self.workflows,     &self.profiles,           &self.templates,
            &self.mixins, &self.group_configs, &self.concurrency_groups,
        }) |map| {
            var values = map.valueIterator();
            while (values.next()) |value| value.deinit(gpa);
            map.deinit();
        }
        owned.free(gpa, self.vars);
        if (self.workspace) |*workspace| workspace.deinit(gpa);
        self.cache.deinit(gpa);
        self.settings.deinit(gpa);
        owned.free(gpa, self.imports);
    }

    /// Apply a named profile to this config. Merges profile env vars into all tasks
    /// and applies any task-level overrides (cmd, cwd, env additions).
    /// Returns error.ProfileNotFound if the profile doesn't exist.
    pub fn applyProfile(self: *Config, profile_name: []const u8) !void {
        const profile = self.profiles.get(profile_name) orelse return error.ProfileNotFound;

        // Override config vars with profile vars (partial merge)
        for (profile.vars) |pair| {
            const new_val = try self.allocator.dupe(u8, pair[1]);
            errdefer self.allocator.free(new_val);
            if (self.vars.getPtr(pair[0])) |old_val_ptr| {
                // Key exists: free old value, replace with new
                self.allocator.free(old_val_ptr.*);
                old_val_ptr.* = new_val;
            } else {
                // Key doesn't exist: add key+value
                const new_key = try self.allocator.dupe(u8, pair[0]);
                errdefer self.allocator.free(new_key);
                try self.vars.put(new_key, new_val);
            }
        }

        var task_it = self.tasks.iterator();
        while (task_it.next()) |entry| {
            const task = entry.value_ptr;

            // Build merged env: existing task env + profile global env (profile wins)
            // First find if there's a task-level override in the profile
            const task_override: ?ProfileTaskOverride = if (profile.task_overrides.get(task.name)) |ov| ov else null;

            // Count extra env entries: profile global + task-override env
            const extra_global = profile.env.len;
            const extra_task = if (task_override) |ov| ov.env.len else 0;
            const total_env = task.env.len + extra_global + extra_task;

            if (total_env > task.env.len) {
                // Allocate new env slice
                const new_env = try self.allocator.alloc([2][]const u8, total_env);
                var env_duped: usize = 0;
                errdefer {
                    for (new_env[0..env_duped]) |pair| {
                        self.allocator.free(pair[0]);
                        self.allocator.free(pair[1]);
                    }
                    self.allocator.free(new_env);
                }

                // Copy existing task env
                for (task.env, 0..) |pair, i| {
                    new_env[i][0] = try self.allocator.dupe(u8, pair[0]);
                    errdefer self.allocator.free(new_env[i][0]);
                    new_env[i][1] = try self.allocator.dupe(u8, pair[1]);
                    env_duped += 1;
                }

                // Append profile global env
                for (profile.env, 0..) |pair, i| {
                    const idx = task.env.len + i;
                    new_env[idx][0] = try self.allocator.dupe(u8, pair[0]);
                    errdefer self.allocator.free(new_env[idx][0]);
                    new_env[idx][1] = try self.allocator.dupe(u8, pair[1]);
                    env_duped += 1;
                }

                // Append profile task-level env overrides
                if (task_override) |ov| {
                    for (ov.env, 0..) |pair, i| {
                        const idx = task.env.len + extra_global + i;
                        new_env[idx][0] = try self.allocator.dupe(u8, pair[0]);
                        errdefer self.allocator.free(new_env[idx][0]);
                        new_env[idx][1] = try self.allocator.dupe(u8, pair[1]);
                        env_duped += 1;
                    }
                }

                // Free old env and replace
                for (task.env) |pair| {
                    self.allocator.free(pair[0]);
                    self.allocator.free(pair[1]);
                }
                self.allocator.free(task.env);
                task.env = new_env;
            }

            // Apply task-level cmd/cwd overrides
            if (task_override) |ov| {
                if (ov.cmd) |new_cmd| {
                    self.allocator.free(task.cmd);
                    task.cmd = try self.allocator.dupe(u8, new_cmd);
                }
                if (ov.cwd) |new_cwd| {
                    if (task.cwd) |old_cwd| self.allocator.free(old_cwd);
                    task.cwd = try self.allocator.dupe(u8, new_cwd);
                }
            }
        }
    }

    /// Apply group config defaults to tasks (v1.95.0).
    /// For each task with name "group.subtask", look up "group" in group_configs
    /// and apply env (merge, task wins), cwd (fallback), timeout_ms (fallback).
    pub fn applyGroupDefaults(self: *Config) !void {
        var it = self.tasks.iterator();
        while (it.next()) |entry| {
            const task = entry.value_ptr;
            const dot_idx = std.mem.indexOf(u8, task.name, ".") orelse continue;
            const group_name = task.name[0..dot_idx];
            const gc = self.group_configs.get(group_name) orelse continue;

            // Env: add group env vars not already in task env (task wins on collision)
            if (gc.env.len > 0) {
                var extra_count: usize = 0;
                for (gc.env) |gpair| {
                    const found = for (task.env) |tpair| {
                        if (std.mem.eql(u8, tpair[0], gpair[0])) break true;
                    } else false;
                    if (!found) extra_count += 1;
                }
                if (extra_count > 0) {
                    const new_env = try self.allocator.alloc([2][]const u8, extra_count + task.env.len);
                    var idx: usize = 0;
                    errdefer {
                        for (new_env[0..idx]) |pair| {
                            self.allocator.free(pair[0]);
                            self.allocator.free(pair[1]);
                        }
                        self.allocator.free(new_env);
                    }
                    for (gc.env) |gpair| {
                        const found = for (task.env) |tpair| {
                            if (std.mem.eql(u8, tpair[0], gpair[0])) break true;
                        } else false;
                        if (!found) {
                            const k = try self.allocator.dupe(u8, gpair[0]);
                            errdefer self.allocator.free(k);
                            const v = try self.allocator.dupe(u8, gpair[1]);
                            new_env[idx] = .{ k, v };
                            idx += 1;
                        }
                    }
                    @memcpy(new_env[idx..], task.env);
                    if (task.env.len > 0) self.allocator.free(task.env);
                    task.env = new_env;
                }
            }

            // Cwd: use group cwd if task has none
            if (task.cwd == null) {
                if (gc.cwd) |gcwd| {
                    task.cwd = try self.allocator.dupe(u8, gcwd);
                }
            }

            // Timeout: use group timeout if task has none
            if (task.timeout_ms == null) {
                task.timeout_ms = gc.timeout_ms;
            }
        }
    }

    /// Adds a copy of `task`.
    pub fn putTask(self: *Config, task: Task) error{ OutOfMemory, DuplicateTask }!void {
        if (self.tasks.contains(task.name)) return error.DuplicateTask;
        try self.put("tasks", task);
    }

    /// Adds a copy of `value` to a map whose keys are the names of its values.
    pub fn put(self: *Config, comptime field: []const u8, value: anytype) error{OutOfMemory}!void {
        const own = try owned.copy(self.allocator, value);
        errdefer owned.free(self.allocator, own);
        try @field(self, field).putNoClobber(own.name, own);
    }

    /// `task`, with what its template has and it has not. What is new in it is in `arena`.
    pub fn withTemplate(
        self: *const Config,
        arena: std.mem.Allocator,
        task: Task,
    ) error{ OutOfMemory, TemplateNotFound, MissingTemplateParameter }!Task {
        const found = self.templates.get(task.template orelse return task) orelse
            return error.TemplateNotFound;
        for (found.params) |name| {
            if (!hasKey(task.params, name)) return error.MissingTemplateParameter;
        }
        const template = try owned.copyWith(arena, found, Parameters{ .values = task.params });
        var result = task;
        if (task.cmd.len == 0) result.cmd = template.cmd;
        result.cwd = task.cwd orelse template.cwd;
        if (task.description == null) {
            if (template.description) |text| result.description = .{ .string = text };
        }
        result.condition = task.condition orelse template.condition;
        result.timeout_ms = task.timeout_ms orelse template.timeout_ms;
        result.allow_failure = task.allow_failure or template.allow_failure;
        if (task.max_concurrent == 0) result.max_concurrent = template.max_concurrent;
        result.cache = task.cache or template.cache;
        takeRetries(&result, &template);
        result.deps = try std.mem.concat(arena, []const u8, &.{ task.deps, template.deps });
        const serial = [_][]const []const u8{ task.deps_serial, template.deps_serial };
        result.deps_serial = try std.mem.concat(arena, []const u8, &serial);
        var env: std.ArrayList([2][]const u8) = .empty;
        for (template.env) |pair| {
            if (!hasKey(task.env, pair[0])) try env.append(arena, pair);
        }
        try env.appendSlice(arena, task.env);
        result.env = env.items;
        return result;
    }

    /// Add a task directly (useful for tests and programmatic construction).
    pub fn addTask(
        self: *Config,
        name: []const u8,
        cmd: []const u8,
        cwd: ?[]const u8,
        description: ?[]const u8,
        deps: []const []const u8,
    ) !void {
        return self.putTask(.{
            .name = name,
            .cmd = cmd,
            .cwd = cwd,
            .description = if (description) |text| .{ .string = text } else null,
            .deps = deps,
        });
    }
};

/// The retries of `template` where `task` says nothing of its own. The first three belong together.
fn takeRetries(task: *Task, template: *const TaskTemplate) void {
    if (task.retry_max == 0) {
        task.retry_max = template.retry_max;
        task.retry_delay_ms = template.retry_delay_ms;
        task.retry_backoff = template.retry_backoff;
    }
    task.retry_backoff_multiplier = task.retry_backoff_multiplier orelse
        template.retry_backoff_multiplier;
    task.retry_jitter = task.retry_jitter or template.retry_jitter;
    task.max_backoff_ms = task.max_backoff_ms orelse template.max_backoff_ms;
    if (task.retry_on_codes.len == 0) task.retry_on_codes = template.retry_on_codes;
    if (task.retry_on_patterns.len == 0) task.retry_on_patterns = template.retry_on_patterns;
}

fn hasKey(pairs: []const [2][]const u8, key: []const u8) bool {
    for (pairs) |pair| {
        if (std.mem.eql(u8, pair[0], key)) return true;
    }
    return false;
}

/// For `owned.copyWith`: the texts of a template with the values of its parameters, for `{{name}}`
/// and `${name}`.
const Parameters = struct {
    values: []const [2][]const u8,

    pub fn copyText(
        self: Parameters,
        arena: std.mem.Allocator,
        text: []const u8,
    ) error{OutOfMemory}![]const u8 {
        var result = try arena.dupe(u8, text);
        for (self.values) |pair| {
            inline for (.{ "{{{{{s}}}}}", "${{{s}}}" }) |format| {
                const mark = try std.fmt.allocPrint(arena, format, .{pair[0]});
                result = try std.mem.replaceOwned(u8, arena, result, mark, pair[1]);
            }
        }
        return result;
    }
};

/// Settings for tasks that are alike, but for the values of its parameters.
pub const TaskTemplate = struct {
    /// Template name (unique identifier).
    name: []const u8,
    /// Command template with parameter placeholders.
    cmd: []const u8,
    /// Optional working directory template.
    cwd: ?[]const u8 = null,
    /// Optional description template.
    description: ?[]const u8 = null,
    /// Default dependencies (can be overridden).
    deps: []const []const u8 = &.{},
    /// Default sequential dependencies.
    deps_serial: []const []const u8 = &.{},
    /// Default environment variables.
    env: []const [2][]const u8 = &.{},
    /// Default timeout.
    timeout_ms: ?u64 = null,
    /// Default allow_failure flag.
    allow_failure: bool = false,
    /// Default retry configuration.
    retry_max: u32 = 0,
    retry_delay_ms: u64 = 0,
    retry_backoff: bool = false,
    /// Default retry backoff multiplier (v1.47.0). Null means the task-level default applies.
    retry_backoff_multiplier: ?f64 = null,
    /// Default retry jitter flag (v1.47.0).
    retry_jitter: bool = false,
    /// Default maximum backoff in milliseconds (v1.47.0). Null means no cap.
    max_backoff_ms: ?u64 = null,
    /// Default HTTP-style exit codes that trigger a retry (v1.47.0, owned, duped).
    retry_on_codes: []const u8 = &[_]u8{},
    /// Default output substrings that trigger a retry (v1.47.0, owned, duped strings).
    retry_on_patterns: []const []const u8 = &[_][]const u8{},
    /// Default condition expression.
    condition: ?[]const u8 = null,
    /// Default max_concurrent.
    max_concurrent: u32 = 0,
    /// Default cache flag.
    cache: bool = false,
    /// Required template parameters (parameter names to be substituted).
    params: []const []const u8 = &.{},

    pub fn deinit(self: *TaskTemplate, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

/// Conditional dependency: a dependency that only runs if a condition is met.
pub const ConditionalDep = struct {
    /// Task name to depend on.
    task: []const u8,
    /// Condition expression (evaluates to boolean).
    condition: []const u8,

    pub fn deinit(self: *ConditionalDep, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

/// Interactive input prompt for runtime user input (v1.88.0).
/// When a task has input_prompts, each prompt is collected before execution.
/// Values are fed into the template system as {{name}} variables.
pub const InputPrompt = struct {
    /// Template variable name (e.g., "ENV", "TAG").
    name: []const u8,
    /// User-facing prompt message.
    prompt: []const u8,
    /// Optional default value (null = required input).
    default: ?[]const u8 = null,
    /// Value type: "string" (default), "bool", "number", "secret".
    type: []const u8 = "string",
    /// Constrained choices (empty = no constraint).
    choices: []const []const u8 = &.{},
    /// Optional description.
    description: ?[]const u8 = null,
    /// If true, value is treated as sensitive: [HIDDEN] in explain/dry-run, default cannot be used in --non-interactive mode (v1.89.0).
    secret: bool = false,

    pub fn deinit(self: *InputPrompt, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

/// Task parameter definition for runtime parameterized tasks.
/// v1.75.0 feature for task parameters & dynamic task generation.
pub const TaskParam = struct {
    /// Parameter name (e.g., "env", "region", "port").
    name: []const u8,
    /// Parameter type: "string" (default), "bool", "number".
    type: []const u8 = "string",
    /// Default value (null = required parameter).
    default: ?[]const u8 = null,
    /// Human-readable description shown in --help output.
    description: ?[]const u8 = null,

    pub fn deinit(self: *TaskParam, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

/// Watch mode configuration for a task ([tasks.*.watch] section).
/// v1.17.0 feature for advanced watch mode.
/// Circuit breaker configuration for task retries.
/// Automatically stops retrying if failure rate exceeds threshold.
/// v1.30.0 feature for enhanced error recovery.
pub const CircuitBreakerConfig = struct {
    /// Failure threshold: if failure_count / (failure_count + success_count) > threshold, circuit opens.
    /// Range: 0.0 to 1.0 (e.g., 0.5 = 50% failure rate trips the breaker).
    failure_threshold: f64 = 0.5,
    /// Time window in milliseconds to track failures (default: 60 seconds).
    /// Failures older than this are not counted toward the threshold.
    window_ms: u64 = 60_000,
    /// Minimum number of attempts before circuit breaker can trip (prevents tripping on first failure).
    /// Default: 3 attempts.
    min_attempts: u32 = 3,
    /// How long the circuit stays open before attempting to retry again (half-open state).
    /// Default: 30 seconds.
    reset_timeout_ms: u64 = 30_000,
};

pub const WatchConfig = struct {
    /// Debounce delay in milliseconds before triggering task execution.
    /// Multiple rapid changes within this window are coalesced into one execution.
    /// Default: 300ms (ignored if adaptive_debounce is true)
    debounce_ms: u64 = 300,
    /// Glob patterns for file inclusion (e.g., ["**/*.zig", "*.toml"]).
    /// Empty list means watch all files in the paths.
    patterns: []const []const u8 = &.{},
    /// Glob patterns for file exclusion (e.g., ["**/*.test.zig", "node_modules/**"]).
    /// Takes precedence over include patterns.
    exclude_patterns: []const []const u8 = &.{},
    /// Watch mode: "native" (inotify/kqueue/ReadDirectoryChangesW) or "polling"
    /// If null, auto-selects native if available, fallback to polling.
    mode: ?[]const u8 = null,
    /// Enable adaptive debouncing (automatically adjusts delay based on change frequency).
    /// Default: false (uses fixed debounce_ms)
    adaptive_debounce: bool = false,

    pub fn deinit(self: *WatchConfig, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

/// Task hook definition for setup/teardown operations.
/// v1.24.0 feature for execution hooks.
pub const TaskHook = struct {
    /// Command to execute (shell command).
    cmd: []const u8,
    /// Hook execution point (before, after, success, failure, timeout).
    point: HookPoint,
    /// Failure handling strategy (continue_task or abort_task).
    failure_strategy: HookFailureStrategy = .continue_task,
    /// Optional working directory override (null = use task cwd).
    working_dir: ?[]const u8 = null,
    /// Optional environment variables for the hook.
    env: []const [2][]const u8 = &.{},

    pub fn deinit(self: *TaskHook, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

/// Task description supporting both simple string and rich format (v1.79.0).
/// Can be either:
/// - `description = "Simple string"` → TaskDescription{ .string = ... }
/// - `[tasks.NAME.description]` with `short` and optional `long` fields → TaskDescription{ .rich = ... }
pub const TaskDescription = union(enum) {
    /// Simple string description (backward compatible)
    string: []const u8,
    /// Rich description with short and optional long form
    rich: struct {
        /// Short one-line description (displayed in list, help summary)
        short: []const u8,
        /// Optional long description (displayed in full help)
        long: ?[]const u8 = null,
    },

    pub fn deinit(self: *TaskDescription, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }

    /// Get the short description regardless of format
    pub fn getShort(self: TaskDescription) []const u8 {
        return switch (self) {
            .string => |s| s,
            .rich => |r| r.short,
        };
    }

    /// Get the long description if available
    pub fn getLong(self: TaskDescription) ?[]const u8 {
        return switch (self) {
            .string => null,
            .rich => |r| r.long,
        };
    }
};

pub const Task = struct {
    name: []const u8,
    cmd: []const u8 = "",
    cwd: ?[]const u8 = null,
    /// Rich or simple description (v1.79.0)
    description: ?TaskDescription = null,
    /// Example usage commands for this task (v1.79.0)
    examples: ?[]const []const u8 = null,
    /// Documentation of outputs generated by this task (v1.79.0)
    outputs: ?std.StringHashMap([]const u8) = null,
    /// Related task names to suggest to users (v1.79.0)
    see_also: ?[]const []const u8 = null,
    deps: []const []const u8 = &.{},
    /// Sequential dependencies: run in array order before this task, one at a time.
    deps_serial: []const []const u8 = &.{},
    /// Conditional dependencies: run only if condition evaluates to true.
    deps_if: []const ConditionalDep = &.{},
    /// Optional dependencies: ignore if task doesn't exist, but respect if it does.
    deps_optional: []const []const u8 = &.{},
    /// Environment variable overrides. Each entry is [key, value] (owned, duped).
    env: []const [2][]const u8 = &.{},
    /// .env file(s) to load environment variables from (v1.78.0).
    /// Can be a single file path or array of paths. Later files override earlier ones.
    /// Examples: env_file = ".env" or env_file = [".env", ".env.local"]
    /// Supports relative paths (resolved from task cwd or config directory).
    env_file: ?[]const []const u8 = null,
    /// Required environment variable names (v1.84.0).
    /// Task fails before execution if any listed var is not set.
    /// Checks task env, env_file vars, and system env.
    required_env: ?[]const []const u8 = null,
    /// Secret environment variable names (v1.98.0).
    /// Task fails before execution if any listed var is not set.
    /// Secret values are automatically masked (***) in task output.
    secrets: ?[]const []const u8 = null,
    /// When true, stdout is captured after successful execution and stored in
    /// shared_task_outputs map for downstream tasks to use via ZR_OUTPUT_<NAME>
    /// env var or {{output.task-name}} template syntax (v1.87.0).
    share_output: bool = false,
    /// Timeout in milliseconds. null means no timeout.
    timeout_ms: ?u64 = null,
    /// If true, a non-zero exit code is treated as success for dependency purposes.
    allow_failure: bool = false,
    /// Maximum number of retry attempts after the first failure (0 = no retry).
    retry_max: u32 = 0,
    /// Delay between retry attempts in milliseconds.
    retry_delay_ms: u64 = 0,
    /// If true, delay doubles on each retry attempt (exponential backoff).
    /// DEPRECATED in v1.47.0: use retry_backoff_multiplier instead.
    retry_backoff: bool = false,
    /// Backoff multiplier for retry delays (v1.47.0).
    /// 1.0 = linear (constant delay), 2.0 = exponential (double each time), 1.5 = moderate growth.
    /// If null, uses legacy retry_backoff behavior (multiplier = 2.0 if true, 1.0 if false).
    retry_backoff_multiplier: ?f64 = null,
    /// If true, add random jitter (±25%) to retry delays to prevent thundering herd (v1.47.0).
    retry_jitter: bool = false,
    /// Maximum delay between retries in milliseconds (ceiling for backoff calculation) (v1.47.0).
    max_backoff_ms: ?u64 = null,
    /// If non-empty, only retry when exit code matches one of these codes (v1.47.0).
    retry_on_codes: []const u8 = &[_]u8{},
    /// If non-empty, only retry when stdout/stderr contains one of these patterns (v1.47.0).
    retry_on_patterns: []const []const u8 = &[_][]const u8{},
    /// Optional condition expression. If null, task always runs.
    /// If set, evaluated before the task runs; task is skipped if false.
    condition: ?[]const u8 = null,
    /// Optional skip condition expression (inverse of condition).
    /// If set, task is skipped if the expression evaluates to true.
    /// More intuitive than negating a condition (e.g., skip_if = "git.dirty" vs condition = "!git.dirty").
    /// v1.18.0 feature.
    skip_if: ?[]const u8 = null,
    /// Optional output condition expression.
    /// If set, task output is only shown if the expression evaluates to true.
    /// Useful for hiding verbose output in certain conditions (e.g., output_if = "env.DEBUG == 'true'").
    /// v1.18.0 feature.
    output_if: ?[]const u8 = null,
    /// Maximum number of concurrent instances of this task (0 = unlimited).
    max_concurrent: u32 = 0,
    /// If true, cache successful runs and skip on subsequent runs with same cmd+env.
    cache: bool = false,
    /// Task categorization tags (e.g., ["build", "test", "ci"]).
    /// Used for filtering and grouping tasks.
    tags: []const []const u8 = &.{},
    /// Watch mode configuration for this task (null = use default watch behavior).
    /// v1.17.0 feature for advanced watch mode.
    watch: ?WatchConfig = null,
    /// Hooks for task lifecycle events (before, after, success, failure, timeout).
    /// v1.24.0 feature for execution hooks.
    hooks: []const TaskHook = &.{},
    /// Template to use for this task (references a [templates.NAME] section).
    /// If set, the task inherits all fields from the template, with task-specific
    /// fields overriding template defaults.
    /// v1.29.0 feature for task templates.
    template: ?[]const u8 = null,
    /// Parameters to substitute in the template command and fields.
    /// Each entry is [param_name, param_value] (e.g., [["port", "3000"], ["host", "localhost"]]).
    /// Template placeholders use ${param_name} syntax.
    /// v1.29.0 feature for task templates.
    params: []const [2][]const u8 = &.{},
    /// Circuit breaker configuration for automatic retry failure rate limiting.
    /// If null, circuit breaker is disabled (retries will continue up to retry_max).
    /// v1.30.0 feature for enhanced error recovery.
    circuit_breaker: ?CircuitBreakerConfig = null,
    /// Output file path for streaming task stdout/stderr to a file.
    /// If null, output is inherited (displayed in terminal or captured by TUI).
    /// v1.37.0 feature for enhanced task output capture.
    output_file: ?[]const u8 = null,
    /// Output mode: "stream" (file), "buffer" (memory), "discard" (drop output).
    /// Default is null (use inherit mode based on context).
    /// v1.37.0 feature for enhanced task output capture.
    output_mode: ?[]const u8 = null,
    /// Concurrency group name for this task (null = use default worker pool).
    /// If specified, the task will use the worker limit from [concurrency_groups.NAME].
    /// v1.62.0 feature for heterogeneous workload management.
    concurrency_group: ?[]const u8 = null,
    /// True if this task was inherited from workspace.shared_tasks (v1.63.0).
    /// Used by `zr list` to display "(inherited)" marker.
    inherited: bool = false,
    /// Mixin names to apply to this task (v1.67.0).
    /// Each mixin is a reference to a [mixins.NAME] section.
    /// Fields are merged left-to-right, with task fields overriding mixin fields.
    mixins: []const []const u8 = &.{},
    /// Alternative names for this task (v1.73.0).
    /// All aliases resolve to the same task. Aliases must be unique across all tasks and aliases.
    /// Example: aliases = ["b", "compile"] allows `zr run b` or `zr run compile` to invoke this task.
    aliases: []const []const u8 = &.{},
    /// If true, suppress stdout/stderr unless task fails (exit code != 0) (v1.73.0).
    /// Silent tasks show full output on failure for debugging.
    /// Automatically disabled for interactive tasks.
    silent: bool = false,
    /// Source file patterns for up-to-date detection (v1.74.0).
    /// Supports glob patterns (e.g., "src/**/*.ts"). Task runs if any source is newer than generates.
    sources: []const []const u8 = &.{},
    /// Generated file patterns for up-to-date detection (v1.74.0).
    /// Supports glob patterns. Task is up-to-date if all generates exist and are newer than all sources.
    generates: []const []const u8 = &.{},
    /// Runtime task parameters (v1.75.0).
    /// Defines parameters that can be passed at CLI invocation (e.g., `zr run deploy env=prod`).
    /// Use {{param_name}} syntax in cmd/env fields for interpolation.
    task_params: []const TaskParam = &.{},
    /// Enable desktop notification after task completion (v1.83.1).
    notify: bool = false,
    /// Condition for notification: "always", "success", "failure" (v1.83.1).
    notify_on: ?[]const u8 = null,
    /// Custom notification title (v1.83.1). Defaults to "zr" if not set.
    notify_title: ?[]const u8 = null,
    /// Interactive input prompts for runtime user input (v1.88.0).
    /// Values collected via --input KEY=VAL flags or interactive terminal prompt.
    input_prompts: []const InputPrompt = &.{},
    /// List of env var names whose resolved values should be masked (***) in task output (v1.89.0).
    redact: []const []const u8 = &.{},
    /// Confirmation requirement for this task (v1.90.0).
    /// null = no confirmation required; "" = use default message "Run task '<name>'?"; "msg" = custom message.
    confirm: ?[]const u8 = null,
    /// Conditional confirmation: only require confirmation if this expression evaluates to true (v1.90.0).
    /// If null, confirmation is always required (when confirm is set).
    /// Expression can reference {{env}}, {{param}}, etc. via template engine.
    confirm_if: ?[]const u8 = null,
    /// If true, this task is hidden from `zr list` by default (v1.91.0).
    /// Internal tasks are typically helper tasks not meant for direct invocation.
    /// Use `zr list --all` to show internal tasks. `zr run <internal-task>` still works.
    internal: bool = false,
    /// Source file this task was loaded from (null = root config file) (v1.99.0).
    /// Set to the include path when the task came from an included file.
    source_file: ?[]const u8 = null,
    /// Scheduling priority for this task (v1.105.0).
    /// Higher values run sooner when multiple tasks are ready at the same topological level.
    /// Default 0. Positive = higher priority (runs first), negative = lower priority (runs last).
    /// With --jobs 1, determines strict execution order within a level.
    priority: i32 = 0,
    /// Number of env vars explicitly set in TOML (before auto-dotenv merge, v1.114.0).
    /// Used to separate explicit task env from auto-dotenv vars when resolving env priority.
    env_explicit_count: usize = 0,

    pub fn deinit(self: *Task, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

pub const Stage = struct {
    name: []const u8,
    tasks: []const []const u8,
    parallel: bool = true,
    fail_fast: bool = false,
    condition: ?[]const u8 = null,
    /// Require manual approval before executing this stage (interactive mode).
    approval: bool = false,
    /// Task to run on stage failure (e.g., "notify-slack").
    on_failure: ?[]const u8 = null,
    /// Per-task param overrides, aggregated across all task entries in this stage.
    /// Each pair is [task_name, param_key=param_value] format.
    /// Populated from inline-table `{ name = "...", params = {...} }` syntax in `tasks = [...]`.
    task_params: []const [2][]const u8 = &.{},

    pub fn deinit(self: *Stage, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

pub const Workflow = struct {
    name: []const u8,
    description: ?[]const u8,
    stages: []const Stage,
    /// Maximum total retry attempts allowed across all tasks in this workflow (null = unlimited).
    /// This prevents retry storms where many tasks fail and retry simultaneously.
    /// v1.30.0 feature for enhanced error recovery.
    retry_budget: ?u32 = null,
    /// Matrix execution strategy: generate N×M task combinations from matrix dimensions.
    /// Each combination runs in parallel with matrix variables accessible via {{ matrix.var }}.
    matrix: ?MatrixConfig = null,

    pub fn deinit(self: *Workflow, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

/// Per-task overrides within a profile.
pub const ProfileTaskOverride = struct {
    /// Optional command override (replaces task cmd).
    cmd: ?[]const u8 = null,
    /// Optional working directory override.
    cwd: ?[]const u8 = null,
    /// Additional env vars merged into task env (profile wins over task defaults).
    env: []const [2][]const u8,

    pub fn deinit(self: *ProfileTaskOverride, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

/// A named profile that overrides config at runtime.
pub const Profile = struct {
    name: []const u8,
    /// Global env vars added to all tasks when this profile is active.
    env: []const [2][]const u8,
    /// Per-task overrides keyed by task name.
    task_overrides: std.StringHashMap(ProfileTaskOverride),
    /// Optional human-readable description of the profile (v1.86.0).
    description: ?[]const u8 = null,
    /// Variables that override [vars] when this profile is active (v1.86.0).
    vars: []const [2][]const u8 = &.{},

    pub fn deinit(self: *Profile, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

/// One dimension of a matrix definition: a named variable and its possible values.
pub const MatrixDim = struct {
    key: []const u8,
    values: []const []const u8,

    pub fn deinit(self: *MatrixDim, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

/// Matrix exclusion rule: specify variable combinations to skip during expansion.
/// Example: {os = "macos", version = "1.0"} excludes macos+1.0 combination.
pub const MatrixExclusion = struct {
    /// Key-value pairs that must ALL match for exclusion to apply.
    conditions: std.StringHashMap([]const u8),

    pub fn deinit(self: *MatrixExclusion, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

/// Matrix configuration for workflow execution strategy.
/// Generates N×M task combinations from matrix dimensions.
pub const MatrixConfig = struct {
    /// Matrix dimensions: each dimension is a variable with multiple values.
    dimensions: []const MatrixDim,
    /// Exclusion rules: combinations to skip during expansion.
    exclude: []const MatrixExclusion,

    pub fn deinit(self: *MatrixConfig, allocator: std.mem.Allocator) void {
        owned.free(allocator, self.*);
    }
};

/// Parse a duration string like "5m", "30s", "1h", "500ms" into milliseconds.
/// Returns null if the format is unrecognized.
pub fn parseDurationMs(s: []const u8) ?u64 {
    const units = [_]struct { []const u8, u64 }{
        .{ "ms", 1 }, .{ "h", 3_600_000 }, .{ "m", 60_000 }, .{ "s", 1_000 },
    };
    for (units) |unit| {
        const digits = std.mem.cutSuffix(u8, s, unit[0]) orelse continue;
        const count = std.fmt.parseInt(u64, digits, 10) catch return null;
        return std.math.mul(u64, count, unit[1]) catch null;
    }
    return null;
}

test "applyProfile: unknown profile returns ProfileNotFound" {
    const allocator = std.testing.allocator;

    var config = Config.init(allocator);
    defer config.deinit();

    try config.addTask("build", "zig build", null, null, &[_][]const u8{});

    const result = config.applyProfile("nonexistent");
    try std.testing.expectError(error.ProfileNotFound, result);
}

test "applyProfile: profile global env is merged into tasks" {
    const allocator = std.testing.allocator;

    var config = Config.init(allocator);
    defer config.deinit();

    // Add a task with no env vars.
    try config.addTask("build", "zig build", null, null, &[_][]const u8{});

    // Build a Profile with global env [["NODE_ENV", "production"]] and no task overrides.
    const p_name = try allocator.dupe(u8, "staging");
    errdefer allocator.free(p_name);

    const p_env = try allocator.alloc([2][]const u8, 1);
    p_env[0][0] = try allocator.dupe(u8, "NODE_ENV");
    p_env[0][1] = try allocator.dupe(u8, "production");

    const profile = Profile{
        .name = p_name,
        .env = p_env,
        .task_overrides = std.StringHashMap(ProfileTaskOverride).init(allocator),
    };

    try config.profiles.put(p_name, profile);

    try config.applyProfile("staging");

    const task = config.tasks.get("build").?;
    try std.testing.expectEqual(@as(usize, 1), task.env.len);
    try std.testing.expectEqualStrings("NODE_ENV", task.env[0][0]);
    try std.testing.expectEqualStrings("production", task.env[0][1]);
}

test "applyProfile: task-level cmd override" {
    const allocator = std.testing.allocator;

    var config = Config.init(allocator);
    defer config.deinit();

    // Add a task with cmd = "original".
    try config.addTask("deploy", "original", null, null, &[_][]const u8{});

    // Build a Profile with a task_override for "deploy" that overrides cmd.
    const p_name = try allocator.dupe(u8, "release");
    errdefer allocator.free(p_name);

    const p_env = try allocator.alloc([2][]const u8, 0);

    var task_overrides = std.StringHashMap(ProfileTaskOverride).init(allocator);
    errdefer {
        var it = task_overrides.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(allocator);
        }
        task_overrides.deinit();
    }

    const ov_key = try allocator.dupe(u8, "deploy");
    const ov_cmd = try allocator.dupe(u8, "overridden");
    const ov_env = try allocator.alloc([2][]const u8, 0);

    const ov = ProfileTaskOverride{
        .cmd = ov_cmd,
        .cwd = null,
        .env = ov_env,
    };
    try task_overrides.put(ov_key, ov);

    const profile = Profile{
        .name = p_name,
        .env = p_env,
        .task_overrides = task_overrides,
    };
    try config.profiles.put(p_name, profile);

    try config.applyProfile("release");

    const task = config.tasks.get("deploy").?;
    try std.testing.expectEqualStrings("overridden", task.cmd);
}

test "applyProfile: task-level env override merges with global" {
    const allocator = std.testing.allocator;

    var config = Config.init(allocator);
    defer config.deinit();

    // Add a task with no env vars.
    try config.addTask("build", "zig build", null, null, &[_][]const u8{});

    // Build a Profile with global env [["A", "1"]] and a task override with env [["B", "2"]].
    const p_name = try allocator.dupe(u8, "mixed");
    errdefer allocator.free(p_name);

    const p_env = try allocator.alloc([2][]const u8, 1);
    p_env[0][0] = try allocator.dupe(u8, "A");
    p_env[0][1] = try allocator.dupe(u8, "1");

    var task_overrides = std.StringHashMap(ProfileTaskOverride).init(allocator);
    errdefer {
        var it = task_overrides.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(allocator);
        }
        task_overrides.deinit();
    }

    const ov_key = try allocator.dupe(u8, "build");
    const ov_env = try allocator.alloc([2][]const u8, 1);
    ov_env[0][0] = try allocator.dupe(u8, "B");
    ov_env[0][1] = try allocator.dupe(u8, "2");

    const ov = ProfileTaskOverride{
        .cmd = null,
        .cwd = null,
        .env = ov_env,
    };
    try task_overrides.put(ov_key, ov);

    const profile = Profile{
        .name = p_name,
        .env = p_env,
        .task_overrides = task_overrides,
    };
    try config.profiles.put(p_name, profile);

    try config.applyProfile("mixed");

    const task = config.tasks.get("build").?;
    try std.testing.expectEqual(@as(usize, 2), task.env.len);

    var found_a = false;
    var found_b = false;
    for (task.env) |pair| {
        if (std.mem.eql(u8, pair[0], "A") and std.mem.eql(u8, pair[1], "1")) found_a = true;
        if (std.mem.eql(u8, pair[0], "B") and std.mem.eql(u8, pair[1], "2")) found_b = true;
    }
    try std.testing.expect(found_a);
    try std.testing.expect(found_b);
}

test "applyProfile: vars override replaces config vars" {
    const allocator = std.testing.allocator;

    var config = Config.init(allocator);
    defer config.deinit();

    // Add a task that uses vars in its cmd
    try config.addTask("deploy", "deploy.sh --version {{VERSION}}", null, null, &[_][]const u8{});

    // Add base vars
    const version_key = try allocator.dupe(u8, "VERSION");
    const version_val = try allocator.dupe(u8, "1.0.0");
    try config.vars.put(version_key, version_val);

    // Build a Profile with vars override [["VERSION", "2.0.0"]]
    const p_name = try allocator.dupe(u8, "staging");
    errdefer allocator.free(p_name);

    const p_env = try allocator.alloc([2][]const u8, 0);

    // Create vars array with VERSION override
    const p_vars = try allocator.alloc([2][]const u8, 1);
    p_vars[0][0] = try allocator.dupe(u8, "VERSION");
    p_vars[0][1] = try allocator.dupe(u8, "2.0.0");

    const task_overrides = std.StringHashMap(ProfileTaskOverride).init(allocator);

    const profile = Profile{
        .name = p_name,
        .env = p_env,
        .task_overrides = task_overrides,
        .vars = p_vars,
    };

    try config.profiles.put(p_name, profile);
    try config.applyProfile("staging");

    // Verify the override worked: VERSION should be 2.0.0
    const new_version = config.vars.get("VERSION").?;
    try std.testing.expectEqualStrings("2.0.0", new_version);
}

test "applyProfile: vars override is partial — unmatched keys unchanged" {
    const allocator = std.testing.allocator;

    var config = Config.init(allocator);
    defer config.deinit();

    // Add a task
    try config.addTask("print-vars", "echo {{A}} {{B}}", null, null, &[_][]const u8{});

    // Add base vars A, B, C
    const a_key = try allocator.dupe(u8, "A");
    const a_val = try allocator.dupe(u8, "original-a");
    try config.vars.put(a_key, a_val);

    const b_key = try allocator.dupe(u8, "B");
    const b_val = try allocator.dupe(u8, "original-b");
    try config.vars.put(b_key, b_val);

    const c_key = try allocator.dupe(u8, "C");
    const c_val = try allocator.dupe(u8, "original-c");
    try config.vars.put(c_key, c_val);

    // Build a Profile with only A override
    const p_name = try allocator.dupe(u8, "partial");
    errdefer allocator.free(p_name);

    const p_env = try allocator.alloc([2][]const u8, 0);

    // Create vars array with only A override
    const p_vars = try allocator.alloc([2][]const u8, 1);
    p_vars[0][0] = try allocator.dupe(u8, "A");
    p_vars[0][1] = try allocator.dupe(u8, "overridden-a");

    const task_overrides = std.StringHashMap(ProfileTaskOverride).init(allocator);

    const profile = Profile{
        .name = p_name,
        .env = p_env,
        .task_overrides = task_overrides,
        .vars = p_vars,
    };

    try config.profiles.put(p_name, profile);
    try config.applyProfile("partial");

    // Verify partial override: A is overridden, B and C are unchanged
    try std.testing.expectEqualStrings("overridden-a", config.vars.get("A").?);
    try std.testing.expectEqualStrings("original-b", config.vars.get("B").?);
    try std.testing.expectEqualStrings("original-c", config.vars.get("C").?);
}

test "applyProfile: profile with description field stores description" {
    const allocator = std.testing.allocator;

    var config = Config.init(allocator);
    defer config.deinit();

    // Add a task
    try config.addTask("build", "zig build", null, null, &[_][]const u8{});

    // Build a Profile with a description
    const p_name = try allocator.dupe(u8, "prod");
    errdefer allocator.free(p_name);

    const p_env = try allocator.alloc([2][]const u8, 0);

    const task_overrides = std.StringHashMap(ProfileTaskOverride).init(allocator);

    const desc = try allocator.dupe(u8, "Production environment with strict settings");

    const profile = Profile{
        .name = p_name,
        .env = p_env,
        .task_overrides = task_overrides,
        .description = desc,
    };

    try config.profiles.put(p_name, profile);

    // Verify the profile was stored correctly
    const stored = config.profiles.get("prod").?;
    try std.testing.expectEqualStrings("prod", stored.name);
    try std.testing.expectEqualStrings("Production environment with strict settings", stored.description.?);
}

const testing = std.testing;

/// `task` from a configuration that has only `template`.
fn expectTemplate(arena: std.mem.Allocator, template: TaskTemplate, task: Task) !Task {
    var config: Config = .init(testing.allocator);
    defer config.deinit();
    try config.put("templates", template);
    return config.withTemplate(arena, task);
}

test "withTemplate: the values of the parameters" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const task = try expectTemplate(arena_state.allocator(), .{
        .name = "server",
        .cmd = "node ${script} --port={{port}} $HOME ${HOME}",
        .cwd = "./{{script}}.d",
        .description = "Serves ${script}",
        .env = &.{.{ "PORT", "{{port}}" }},
        .params = &.{ "script", "port" },
        .timeout_ms = 5000,
        .allow_failure = true,
        .cache = true,
    }, .{
        .name = "serve",
        .template = "server",
        .params = &.{ .{ "script", "api.js" }, .{ "port", "8080" } },
    });
    try testing.expectEqualStrings("node api.js --port=8080 $HOME ${HOME}", task.cmd);
    try testing.expectEqualStrings("./api.js.d", task.cwd.?);
    try testing.expectEqualStrings("Serves api.js", task.description.?.getShort());
    try testing.expectEqualDeep(&[_][2][]const u8{.{ "PORT", "8080" }}, task.env);
    try testing.expectEqual(5000, task.timeout_ms);
    try testing.expect(task.allow_failure);
    try testing.expect(task.cache);
}

test "withTemplate: what the task says itself counts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const task = try expectTemplate(arena_state.allocator(), .{
        .name = "test",
        .cmd = "npm test",
        .deps = &.{"build"},
        .env = &.{ .{ "CI", "1" }, .{ "LEVEL", "template" } },
        .timeout_ms = 30_000,
        .retry_max = 5,
        .retry_on_codes = &.{75},
    }, .{
        .name = "unit",
        .cmd = "jest",
        .deps = &.{"lint"},
        .env = &.{.{ "LEVEL", "task" }},
        .timeout_ms = 120_000,
        .template = "test",
    });
    try testing.expectEqualStrings("jest", task.cmd);
    try testing.expectEqual(120_000, task.timeout_ms);
    try testing.expectEqualDeep(&[_][]const u8{ "lint", "build" }, task.deps);
    const env = [_][2][]const u8{ .{ "CI", "1" }, .{ "LEVEL", "task" } };
    try testing.expectEqualDeep(&env, task.env);
    try testing.expectEqual(5, task.retry_max);
    try testing.expectEqualSlices(u8, &.{75}, task.retry_on_codes);
}

test "withTemplate: errors" {
    const arena = testing.failing_allocator; // Nothing is made.
    const template: TaskTemplate = .{ .name = "say", .cmd = "echo ${text}", .params = &.{"text"} };
    const other: Task = .{ .name = "a", .template = "other" };
    try testing.expectError(error.TemplateNotFound, expectTemplate(arena, template, other));
    const without: Task = .{ .name = "a", .template = "say" };
    const missing = error.MissingTemplateParameter;
    try testing.expectError(missing, expectTemplate(arena, template, without));
}
