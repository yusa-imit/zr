//! The configuration that the commands work with. `parser.zig` makes it from the files, and
//! `docs/guides/configuration.md` says what each setting does.

const std = @import("std");
const owned = @import("owned.zig");
const placeholders = @import("placeholders.zig");
pub const Retry = @import("retry.zig");

const Allocator = std.mem.Allocator;
const Text = []const u8;
const Texts = []const Text;
/// A name and its value.
const Pair = [2]Text;

/// `[workspace]`. Only the one above its members has any.
pub const Workspace = struct {
    /// Patterns for the folders of the members, and for those that are none.
    members: Texts,
    ignore: Texts,
    /// The tasks that each member has, unless it has one with the same name.
    shared_tasks: std.StringHashMap(Task),
};

/// `[settings]`: what counts where no option says anything else.
pub const ProjectSettings = struct {
    default_profile: ?Text = null,
    /// How many tasks run at once. As many as there are processors if null.
    jobs: ?u32 = null,
    /// In seconds, for the tasks that have no `timeout`.
    default_timeout: ?u64 = null,
    /// The tasks that run before all others, and after them: always, or only if one of them has
    /// failed, or none.
    before_all: ?Texts = null,
    after_all: ?Texts = null,
    on_error: ?Texts = null,
    on_success: ?Texts = null,
};

/// `[concurrency_groups.NAME]`: how many of its tasks run at once.
pub const ConcurrencyGroup = struct {
    name: Text,
    max_workers: ?u32 = null,
};

/// A `[tasks.NAME]` that does nothing itself: what the tasks called `NAME.…` start from.
pub const GroupConfig = struct {
    name: Text,
    env: []const Pair,
    cwd: ?Text,
    timeout_ms: ?u64,
};

pub const CacheConfig = struct {
    /// Whether `cache = true` in a task has an effect.
    enabled: bool = true,
};

/// A repository in a zr-repos.toml.
pub const RepoConfig = struct {
    name: Text,
    url: Text,
    /// Its folder, from the one of the zr-repos.toml.
    path: Text,
    branch: Text = "main",
    tags: Texts = &.{},
};

/// A zr-repos.toml.
pub const RepoWorkspaceConfig = struct {
    name: ?Text = null,
    repos: []const RepoConfig = &.{},
    /// What each repository needs, by its name.
    dependencies: std.StringHashMap([]Text),

    pub fn find(self: *const RepoWorkspaceConfig, name: Text) ?*const RepoConfig {
        for (self.repos) |*repo| if (std.mem.eql(u8, repo.name, name)) return repo;
        return null;
    }
};

/// `[mixins.NAME]`: what a task takes over if its `mixins` name it. The lists are added to those of
/// the task, and the rest counts where the task says nothing.
pub const Mixin = struct {
    name: Text,
    env: []const Pair = &.{},
    deps: Texts = &.{},
    deps_serial: Texts = &.{},
    deps_if: []const ConditionalDep = &.{},
    deps_optional: Texts = &.{},
    tags: Texts = &.{},
    cmd: ?Text = null,
    cwd: ?Text = null,
    description: ?Text = null,
    timeout_ms: ?u64 = null,
    retry: Retry = .{},
    hooks: []const TaskHook = &.{},
    template: ?Text = null,
    /// Those that come before this one.
    mixins: Texts = &.{},
};

/// The keys of the maps are the names in their values.
pub const Config = struct {
    tasks: std.StringHashMap(Task),
    workflows: std.StringHashMap(Workflow),
    profiles: std.StringHashMap(Profile),
    templates: std.StringHashMap(TaskTemplate),
    mixins: std.StringHashMap(Mixin),
    concurrency_groups: std.StringHashMap(ConcurrencyGroup),
    group_configs: std.StringHashMap(GroupConfig),
    /// For `{{name}}`.
    vars: std.StringHashMap(Text),
    workspace: ?Workspace = null,
    cache: CacheConfig = .{},
    /// Whether the tasks get what is in `.env`.
    load_dotenv: bool = true,
    /// The files that this one includes.
    imports: Texts = &.{},
    settings: ProjectSettings = .{},
    /// All that is in the configuration.
    arena: Allocator,

    pub fn init(arena: Allocator) Config {
        return .{
            .tasks = .init(arena),
            .workflows = .init(arena),
            .profiles = .init(arena),
            .templates = .init(arena),
            .mixins = .init(arena),
            .concurrency_groups = .init(arena),
            .group_configs = .init(arena),
            .vars = .init(arena),
            .arena = arena,
        };
    }

    /// Whether `name` is the one of a secret question. All tasks of a run see its answer.
    pub fn isSecretInput(self: *const Config, name: Text) bool {
        var tasks = self.tasks.valueIterator();
        while (tasks.next()) |task| {
            for (task.input_prompts) |input| {
                if (input.secret and std.mem.eql(u8, input.name, name)) return true;
            }
        }
        return false;
    }

    /// Lets the profile called `name` change variables and tasks.
    pub fn applyProfile(
        self: *Config,
        name: Text,
    ) error{ OutOfMemory, ProfileNotFound }!void {
        const profile = self.profiles.getPtr(name) orelse return error.ProfileNotFound;
        for (profile.vars) |pair| try self.vars.put(pair[0], pair[1]);
        var tasks = self.tasks.valueIterator();
        while (tasks.next()) |task| {
            const own: ProfileTaskOverride =
                profile.task_overrides.get(task.name) orelse .{ .env = &.{} };
            // Of one name, the last value counts, which can name the one before.
            const all = [_][]const Pair{ task.env, profile.env, own.env };
            task.env = try std.mem.concat(self.arena, Pair, &all);
            task.cmd = own.cmd orelse task.cmd;
            task.cwd = own.cwd orelse task.cwd;
        }
    }

    pub fn putTask(self: *Config, task: Task) error{ OutOfMemory, DuplicateTask }!void {
        if (self.tasks.contains(task.name)) return error.DuplicateTask;
        try self.put("tasks", task);
    }

    /// Adds `value` to a map whose keys are the names of its values.
    pub fn put(self: *Config, comptime field: Text, value: anytype) error{OutOfMemory}!void {
        try @field(self, field).putNoClobber(value.name, value);
    }

    /// The name in `params` of its template that `task` has no value for, or null.
    pub fn findGap(self: *const Config, task: *const Task) error{TemplateNotFound}!?Text {
        const found = self.templates.get(task.template orelse return null) orelse
            return error.TemplateNotFound;
        for (found.params) |name| if (!hasKey(task.params, name)) return name;
        return null;
    }

    /// `task`, with what its template has and it has not. What is new in it is in `arena`.
    pub fn withTemplate(
        self: *const Config,
        arena: Allocator,
        task: Task,
    ) error{OutOfMemory}!Task {
        const found = self.templates.get(task.template orelse return task).?;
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
        result.retry.fill(&template.retry);
        result.deps = try std.mem.concat(arena, Text, &.{ task.deps, template.deps });
        const serial = [_]Texts{ task.deps_serial, template.deps_serial };
        result.deps_serial = try std.mem.concat(arena, Text, &serial);
        const env = [_][]const Pair{ template.env, task.env };
        result.env = try std.mem.concat(arena, Pair, &env);
        return result;
    }

    /// Add a task directly (useful for tests and programmatic construction).
    pub fn addTask(
        self: *Config,
        name: Text,
        cmd: Text,
        cwd: ?Text,
        description: ?Text,
        deps: Texts,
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

fn hasKey(pairs: []const Pair, key: Text) bool {
    for (pairs) |pair| {
        if (std.mem.eql(u8, pair[0], key)) return true;
    }
    return false;
}

/// For `owned.copyWith`: the texts of a template with the values of its parameters, for `{{name}}`
/// and `${name}`.
const Parameters = struct {
    values: []const Pair,

    pub fn copyText(
        self: Parameters,
        arena: Allocator,
        text: Text,
    ) error{OutOfMemory}!Text {
        var result: Text = try arena.dupe(u8, text);
        for (self.values) |pair| {
            result = try placeholders.replace(arena, result, "", pair[0], pair[1]);
        }
        return result;
    }
};

/// `[templates.NAME]`: what a task takes over if its `template` names it. In its texts, `{{name}}`
/// and `${name}` stand for the values that the task has for `params`.
pub const TaskTemplate = struct {
    name: Text,
    cmd: Text,
    cwd: ?Text = null,
    description: ?Text = null,
    deps: Texts = &.{},
    deps_serial: Texts = &.{},
    env: []const Pair = &.{},
    timeout_ms: ?u64 = null,
    allow_failure: bool = false,
    retry: Retry = .{},
    condition: ?Text = null,
    max_concurrent: u32 = 0,
    cache: bool = false,
    params: Texts = &.{},
};

/// A task that another one needs if `condition` is true.
pub const ConditionalDep = struct {
    task: Text,
    condition: Text,
};

/// What the value of a parameter or of a question may be.
pub const ValueType = enum {
    string,
    number,
    bool,

    pub fn fits(self: ValueType, value: Text) bool {
        return switch (self) {
            .string => true,
            .number => if (std.fmt.parseFloat(f64, value)) |_| true else |_| false,
            .bool => for ([_]Text{ "true", "false", "1", "0", "yes", "no" }) |word| {
                if (std.mem.eql(u8, value, word)) break true;
            } else false,
        };
    }
};

/// A question that zr asks before the task runs. `{{name}}` stands for the answer.
pub const InputPrompt = struct {
    name: Text,
    prompt: Text,
    /// There has to be an answer if null.
    default: ?Text = null,
    type: ValueType = .string,
    /// Any answer fits if there are none.
    choices: Texts = &.{},
    description: ?Text = null,
    /// Whether nobody may see the answer.
    secret: bool = false,
};

/// A parameter of a task, as in `zr run deploy env=prod`. `{{name}}` stands for its value.
pub const TaskParam = struct {
    name: Text,
    type: ValueType = .string,
    /// It has to be given if null.
    default: ?Text = null,
    description: ?Text = null,
};

/// The section `[tasks.NAME.watch]`.
pub const WatchConfig = struct {
    /// How long nothing may change before the task runs again.
    debounce_ms: u64 = 300,
    /// Which files count, from the folder of the task. All files of the project if there are none.
    patterns: Texts = &.{},
    /// Which of them do not count.
    exclude_patterns: Texts = &.{},
    /// Whether a change ends the task that still runs.
    restart: bool = false,
};

/// When a hook of a task runs. `after` is for every end of the task, and comes first.
pub const HookPoint = enum { before, after, success, failure, timeout };

/// Whether the task goes on when a hook fails.
pub const HookFailureStrategy = enum { continue_task, abort_task };

/// A command for a certain moment of a task.
pub const TaskHook = struct {
    cmd: Text,
    point: HookPoint,
    failure_strategy: HookFailureStrategy = .continue_task,
    /// The folder of the project if null.
    working_dir: ?Text = null,
    /// Added to the variables of the task.
    env: []const Pair = &.{},
};

/// One text, or a short and a long one.
pub const TaskDescription = union(enum) {
    string: Text,
    rich: struct {
        short: Text,
        long: ?Text = null,
    },

    pub fn getShort(self: TaskDescription) Text {
        return switch (self) {
            .string => |text| text,
            .rich => |both| both.short,
        };
    }

    pub fn getLong(self: TaskDescription) ?Text {
        return if (self == .rich) self.rich.long else null;
    }
};

pub const OutputMode = enum {
    /// Goes to the file of the task and is not shown.
    stream,
    /// Is shown only if the task fails.
    buffer,
    /// Is not shown.
    discard,
};

pub const NotifyOn = enum { always, success, failure };

/// `zr show` prints the fields in this order.
/// `zr show` prints the fields in this order.
pub const Task = struct {
    name: Text,
    cmd: Text = "",
    cwd: ?Text = null,
    description: ?TaskDescription = null,
    /// Commands that call it.
    examples: ?Texts = null,
    /// The files that it makes, and what each is.
    outputs: ?std.StringHashMap(Text) = null,
    see_also: ?Texts = null,
    deps: Texts = &.{},
    deps_serial: Texts = &.{},
    deps_if: []const ConditionalDep = &.{},
    deps_optional: Texts = &.{},
    env: []const Pair = &.{},
    env_file: ?Texts = null,
    /// Variables without which it does not start.
    required_env: ?Texts = null,
    /// The same, and nobody may see their values.
    secrets: ?Texts = null,
    /// Whether the tasks after it get what it prints, in `ZR_OUTPUT_NAME`.
    share_output: bool = false,
    timeout_ms: ?u64 = null,
    allow_failure: bool = false,
    retry: Retry = .{},
    condition: ?Text = null,
    skip_if: ?Text = null,
    output_if: ?Text = null,
    /// How many of it may run at once, or 0 for any number.
    max_concurrent: u32 = 0,
    /// The task with a matrix that this one is a variant of.
    variant_of: ?Text = null,
    cache: bool = false,
    tags: Texts = &.{},
    watch: ?WatchConfig = null,
    hooks: []const TaskHook = &.{},
    template: ?Text = null,
    /// The values for the parameters of its template.
    params: []const Pair = &.{},
    /// Where all that it prints goes. It is not shown then.
    output_file: ?Text = null,
    output_mode: ?OutputMode = null,
    concurrency_group: ?Text = null,
    /// Whether its workspace has it, and not the member.
    inherited: bool = false,
    mixins: Texts = &.{},
    /// Other names. Each stands for one task only.
    aliases: Texts = &.{},
    /// Whether what it prints is shown only if it fails.
    silent: bool = false,
    /// What its command reads, and what it makes. If that is newer, the task need not run.
    sources: Texts = &.{},
    generates: Texts = &.{},
    /// The parameters that a run gives it.
    task_params: []const TaskParam = &.{},
    notify: bool = false,
    notify_on: NotifyOn = .always,
    notify_title: ?Text = null,
    input_prompts: []const InputPrompt = &.{},
    /// Variables whose values nobody may see.
    redact: Texts = &.{},
    /// The question before it runs. An empty one stands for zr's own.
    confirm: ?Text = null,
    confirm_if: ?Text = null,
    /// Whether lists leave it out.
    internal: bool = false,
    /// The file that has it, if that is an included one.
    source_file: ?Text = null,
    /// Among the tasks that could start, the one with the highest starts first.
    priority: i32 = 0,
    /// What the `.env` beside the settings says, and before that the one of the workspace.
    dotenv: []const Pair = &.{},

    /// Whether nobody may see the value of the variable called `name`.
    pub fn hides(self: *const Task, name: Text) bool {
        for ([_]Texts{ self.secrets orelse &.{}, self.redact }) |names| {
            for (names) |secret| if (std.mem.eql(u8, secret, name)) return true;
        }
        return false;
    }
};

pub const Stage = struct {
    name: Text,
    tasks: Texts,
    parallel: bool = true,
    fail_fast: bool = false,
    condition: ?Text = null,
    /// Whether zr asks before it starts.
    approval: bool = false,
    /// The task that runs if it fails.
    on_failure: ?Text = null,
    /// The parameters that the stage gives each of `tasks`, in the same order.
    params: []const []const Pair = &.{},
};

pub const Workflow = struct {
    name: Text,
    description: ?Text,
    stages: []const Stage,
    /// How often its tasks may run again, all together.
    retry_budget: ?u32 = null,
    /// The workflow runs once with the variables of each. Without a matrix there is one without
    /// any, and with one that leaves everything out there is none.
    combinations: []const []const Pair = &.{&.{}},
};

/// What a profile changes in one task.
pub const ProfileTaskOverride = struct {
    cmd: ?Text = null,
    cwd: ?Text = null,
    env: []const Pair,
};

/// `[profiles.NAME]`.
pub const Profile = struct {
    name: Text,
    description: ?Text = null,
    /// For all tasks.
    env: []const Pair,
    vars: []const Pair = &.{},
    /// By the name of the task.
    task_overrides: std.StringHashMap(ProfileTaskOverride),
};

/// A variable of a matrix, and the values that it takes.
pub const MatrixDim = struct {
    key: Text,
    values: Texts,
};

/// "500ms", "30s", "5m" or "2h" in milliseconds, or null if it is none of these.
pub fn parseDurationMs(text: Text) ?u64 {
    const units = [_]struct { Text, u64 }{
        .{ "ms", 1 }, .{ "h", 3_600_000 }, .{ "m", 60_000 }, .{ "s", 1_000 },
    };
    for (units) |unit| {
        const digits = std.mem.cutSuffix(u8, text, unit[0]) orelse continue;
        const count = std.fmt.parseInt(u64, digits, 10) catch return null;
        return std.math.mul(u64, count, unit[1]) catch null;
    }
    return null;
}

const testing = std.testing;

/// `task` from a configuration that has only `template`.
fn expectTemplate(arena: Allocator, template: TaskTemplate, task: Task) !Task {
    var config: Config = .init(arena);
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
        .retry = .{ .max = 5, .delay_ms = 10, .on_codes = &.{75} },
    }, .{
        .name = "unit",
        .cmd = "jest",
        .deps = &.{"lint"},
        .env = &.{.{ "LEVEL", "task" }},
        .timeout_ms = 120_000,
        .retry = .{ .delay_ms = 20 },
        .template = "test",
    });
    try testing.expectEqualStrings("jest", task.cmd);
    try testing.expectEqual(120_000, task.timeout_ms);
    try testing.expectEqualDeep(&[_][]const u8{ "lint", "build" }, task.deps);
    // The last value of a name counts, and can name the one before.
    const env = [_][2][]const u8{ .{ "CI", "1" }, .{ "LEVEL", "template" }, .{ "LEVEL", "task" } };
    try testing.expectEqualDeep(&env, task.env);
    const retry: Retry = .{ .max = 5, .delay_ms = 20, .on_codes = &.{75} };
    try testing.expectEqualDeep(retry, task.retry);
}
