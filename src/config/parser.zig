//! Reads a zr.toml. sigil makes the structs of `file.zig` from the text, and this file makes the
//! configuration from them. Anything in the text that zr does not know is an error.

const std = @import("std");
const file = @import("file.zig");
const matrix = @import("matrix.zig");
const owned = @import("owned.zig");
const sigil = @import("sigil");
const subprocess = @import("../util/subprocess.zig");
const types = @import("types.zig");
const values = @import("file_values.zig");

const Allocator = std.mem.Allocator;
const Config = types.Config;
/// What is wrong with a file, and where.
pub const Diagnostics = sigil.core.Diagnostics;

const Text = []const u8;

/// What a command for a variable may print.
const output_size_max = 64 * 1024;

const options: sigil.toml.ParseOptions = .{ .depth_max = 32, .bytes_max = 16 << 20 };

pub const Error = sigil.toml.ParseError || error{
    DuplicateTask,
    MissingTemplateParameter,
    TemplateNotFound,
    VarCommandFailed,
};

/// The configuration in `text`. `problem` is set on an error, but for `OutOfMemory`.
pub fn parse(io: std.Io, gpa: Allocator, text: Text, problem: *Diagnostics) Error!Config {
    var tree: sigil.core.ValueTree = undefined; // `init` sets it.
    tree.init(gpa);
    defer tree.deinit();
    const document = try sigil.toml.parse(file.Document, gpa, &tree, text, options, problem);
    var config: Config = .init(gpa);
    errdefer config.deinit();
    const builder: Builder = .{
        .io = io,
        .gpa = gpa,
        .arena = tree.arena.allocator(),
        .config = &config,
        .problem = problem,
    };
    try builder.build(&document.table);
    return config;
}

/// `parse`, where the error is enough.
pub fn parseToml(io: std.Io, gpa: Allocator, text: Text) Error!Config {
    var problem: Diagnostics = undefined;
    return parse(io, gpa, text, &problem);
}

const Builder = struct {
    io: std.Io,
    gpa: Allocator,
    /// For what is copied into the configuration.
    arena: Allocator,
    config: *Config,
    problem: *Diagnostics,

    fn build(self: Builder, source: *const file.File) Error!void {
        const config = self.config;
        config.load_dotenv = source.load_dotenv;
        config.cache = try owned.copy(self.gpa, source.cache.table);
        config.settings = try owned.copy(self.gpa, source.settings);
        // 0 stands for no choice.
        if (config.settings.jobs == 0) config.settings.jobs = null;
        if (config.settings.default_timeout == 0) config.settings.default_timeout = null;
        const imports = [_][]const Text{ source.include, source.imports.files };
        config.imports = try owned.copy(self.gpa, try std.mem.concat(self.arena, Text, &imports));

        for (source.vars.keys(), source.vars.values()) |name, variable| {
            try self.addVar(name, variable);
        }
        for (source.concurrency_groups.keys(), source.concurrency_groups.values()) |name, group| {
            const limit = group.max_workers;
            try config.put("concurrency_groups", types.ConcurrencyGroup{
                .name = name,
                .max_workers = limit,
            });
        }
        for (source.profiles.keys(), source.profiles.values()) |name, *profile| {
            try config.put("profiles", try self.profileOf(name, profile));
        }
        for (source.workflows.keys(), source.workflows.values()) |name, *workflow| {
            try config.put("workflows", try self.workflowOf(name, workflow));
        }
        for (source.mixins.keys(), source.mixins.values()) |name, *mixin| {
            try config.put("mixins", try self.mixinOf(name, mixin));
        }
        // Before the tasks, which take from them.
        for (source.templates.keys(), source.templates.values()) |name, *template| {
            try config.put("templates", templateOf(name, &template.table));
        }
        for (source.tasks.items) |*item| try self.addTask(item.name, &item.table);
        if (source.workspace) |*workspace| try self.addWorkspace(workspace);
        try config.applyGroupDefaults();
    }

    fn fail(self: Builder, err: anytype, comptime format: Text, args: anytype) @TypeOf(err) {
        var buffer: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, format, args) catch &buffer;
        self.problem.* = .init(0, 0, text, null);
        return err;
    }

    fn addVar(self: Builder, name: Text, variable: values.Var) Error!void {
        const text = switch (variable) {
            .text => |text| text,
            .command => |command| self.outputOf(command.cmd) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => if (command.on_error == .empty) "" else return self.fail(
                    error.VarCommandFailed,
                    "vars.{s}: the command failed ({t}): {s}",
                    .{ name, err, command.cmd },
                ),
            },
        };
        const vars = &self.config.vars;
        try vars.ensureUnusedCapacity(1);
        const key = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(key);
        vars.putAssumeCapacityNoClobber(key, try self.gpa.dupe(u8, text));
    }

    /// What a command prints, without the space around it.
    fn outputOf(self: Builder, command: Text) !Text {
        const result = try subprocess.run(self.io, self.arena, .{
            .argv = &.{ "sh", "-c", command },
            .max_output_bytes = output_size_max,
        });
        if (result.term != .exited or result.term.exited != 0) return error.CommandFailed;
        return std.mem.trim(u8, result.stdout, " \t\r\n");
    }

    fn profileOf(self: Builder, name: Text, profile: *const file.Profile) Error!types.Profile {
        var overrides: std.StringHashMap(types.ProfileTaskOverride) = .init(self.arena);
        for (profile.tasks.items) |*item| {
            const task = &item.table;
            const env = task.env.items;
            try overrides.put(item.name, .{ .cmd = task.cmd, .cwd = task.cwd, .env = env });
        }
        return .{
            .name = name,
            .description = profile.description,
            .env = profile.env.items,
            .vars = profile.vars.items,
            .task_overrides = overrides,
        };
    }

    fn workflowOf(self: Builder, name: Text, workflow: *const file.Workflow) Error!types.Workflow {
        const first: []const file.Workflow.Stage = &.{.{ .tasks = workflow.tasks }};
        const sources = try std.mem.concat(self.arena, file.Workflow.Stage, &.{
            if (workflow.tasks.len > 0) first else &.{},
            workflow.stages,
        });
        const stages = try self.arena.alloc(types.Stage, sources.len);
        for (stages, sources, 1..) |*stage, *source, number| {
            const position = try std.fmt.allocPrint(self.arena, "stage-{d}", .{number});
            const tasks = try self.arena.alloc(Text, source.tasks.len);
            var params: std.ArrayList([2]Text) = .empty;
            for (tasks, source.tasks) |*task, *item| {
                task.* = item.name;
                for (item.params.items) |pair| {
                    const setting = try std.mem.concat(self.arena, u8, &.{ pair[0], "=", pair[1] });
                    try params.append(self.arena, .{ item.name, setting });
                }
            }
            stage.* = .{
                .name = source.name orelse position,
                .tasks = tasks,
                .parallel = source.parallel,
                .fail_fast = source.fail_fast,
                .condition = source.condition,
                .approval = source.approval,
                .on_failure = source.on_failure,
                .task_params = params.items,
            };
        }
        return .{
            .name = name,
            .description = workflow.description,
            .stages = stages,
            .retry_budget = workflow.retry_budget,
            .matrix = try self.matrixOf(&workflow.matrix),
        };
    }

    fn matrixOf(self: Builder, source: *const values.Matrix) Error!?types.MatrixConfig {
        if (source.dimensions.len == 0) return null;
        const exclude = try self.arena.alloc(types.MatrixExclusion, source.exclude.len);
        for (exclude, source.exclude) |*exclusion, pairs| {
            exclusion.* = .{ .conditions = try self.mapOf(pairs) };
        }
        return .{ .dimensions = source.dimensions, .exclude = exclude };
    }

    fn mapOf(self: Builder, pairs: values.Pairs) Error!std.StringHashMap(Text) {
        var map: std.StringHashMap(Text) = .init(self.arena);
        for (pairs.items) |pair| try map.put(pair[0], pair[1]);
        return map;
    }

    fn mixinOf(self: Builder, name: Text, mixin: *const file.Mixin) Error!types.Mixin {
        const retry = &mixin.retry;
        const doubling: ?f64 = if (retry.backoff.is_exponential) 2.0 else null;
        return .{
            .name = name,
            .env = mixin.env.items,
            .cmd = mixin.cmd,
            .cwd = mixin.cwd,
            .description = mixin.description,
            .deps = mixin.deps,
            .deps_serial = mixin.deps_serial,
            .deps_optional = mixin.deps_optional,
            .deps_if = mixin.deps_if,
            .tags = mixin.tags,
            .timeout_ms = msOf(mixin.timeout, mixin.timeout_ms),
            .retry_max = retry.max,
            .retry_delay_ms = msOf(retry.delay, retry.delay_ms) orelse 0,
            .retry_backoff_multiplier = retry.backoff_multiplier orelse doubling,
            .retry_jitter = retry.jitter,
            .max_backoff_ms = msOf(retry.max_backoff, retry.max_backoff_ms),
            .hooks = try self.hooksOf(mixin.hooks),
            .template = mixin.template,
            .mixins = mixin.mixins,
        };
    }

    fn hooksOf(self: Builder, hooks: []const file.Hook) Error![]const types.TaskHook {
        const result = try self.arena.alloc(types.TaskHook, hooks.len);
        for (result, hooks) |*hook, source| hook.* = .{
            .cmd = source.cmd,
            .point = source.point,
            .failure_strategy = source.failure_strategy,
            .working_dir = source.working_dir,
            .env = source.env.items,
        };
        return result;
    }

    fn addTask(self: Builder, name: Text, source: *const file.Task) Error!void {
        if (isGroup(name, source)) return self.config.put("group_configs", types.GroupConfig{
            .name = name,
            .env = source.env.items,
            .cwd = source.cwd,
            .timeout_ms = msOf(source.timeout, source.timeout_ms),
        });
        for (try self.tasksOf(name, source)) |task| {
            self.config.putTask(task) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.DuplicateTask => |e| return self.fail(e, "tasks: two are called \"{s}\"", .{
                    task.name,
                }),
            };
        }
    }

    fn addWorkspace(self: Builder, source: *const file.Workspace) Error!void {
        self.config.workspace = .{
            .members = &.{},
            .ignore = &.{},
            .member_dependencies = &.{},
            .shared_tasks = .init(self.gpa),
        };
        const workspace = &self.config.workspace.?;
        workspace.members = try owned.copy(self.gpa, @as([]const Text, source.members));
        workspace.ignore = try owned.copy(self.gpa, @as([]const Text, source.ignore));
        workspace.member_dependencies =
            try owned.copy(self.gpa, @as([]const Text, source.dependencies));
        for (source.shared_tasks.items) |*item| {
            for (try self.tasksOf(item.name, &item.table)) |task| {
                try workspace.shared_tasks.ensureUnusedCapacity(1);
                const own = try owned.copy(self.gpa, task);
                workspace.shared_tasks.putAssumeCapacityNoClobber(own.name, own);
            }
        }
    }

    /// The tasks that one in the file stands for, with what its template has.
    fn tasksOf(self: Builder, name: Text, source: *const file.Task) Error![]const types.Task {
        const template = source.template orelse "";
        const task = self.config.withTemplate(self.arena, try self.taskOf(name, source)) catch |err|
            switch (err) {
                error.OutOfMemory => |e| return e,
                error.TemplateNotFound => |e| return self.fail(
                    e,
                    "tasks.{s}: there is no template \"{s}\"",
                    .{ name, template },
                ),
                error.MissingTemplateParameter => |e| return self.fail(
                    e,
                    "tasks.{s}: a parameter of the template \"{s}\" has no value",
                    .{ name, template },
                ),
            };
        return matrix.variants(self.arena, task, &source.matrix);
    }

    fn taskOf(self: Builder, name: Text, task: *const file.Task) Error!types.Task {
        var result: types.Task = .{
            .name = name,
            .cmd = task.cmd,
            .cwd = task.cwd,
            .description = if (task.description) |description| description.own else null,
            .examples = task.examples,
            .outputs = if (task.outputs.items.len > 0) try self.mapOf(task.outputs) else null,
            .see_also = task.see_also,
            .deps = task.deps,
            .deps_serial = task.deps_serial,
            .deps_if = task.deps_if,
            .deps_optional = task.deps_optional,
            .env = task.env.items,
            .env_file = notEmpty(task.env_file.items),
            .required_env = notEmpty(task.required_env),
            .secrets = notEmpty(task.secrets),
            .redact = task.redact,
            .share_output = task.share_output,
            .timeout_ms = msOf(task.timeout, task.timeout_ms),
            .allow_failure = task.allow_failure,
            .condition = task.condition,
            .skip_if = task.skip_if,
            .output_if = task.output_if,
            .max_concurrent = task.max_concurrent,
            .concurrency_group = task.concurrency_group,
            .priority = task.priority,
            .cache = task.cache,
            .generates = task.generates,
            .tags = task.tags,
            .aliases = task.aliases,
            .silent = task.silent,
            .internal = task.internal,
            .hooks = try self.hooksOf(task.hooks),
            .template = task.template,
            .params = task.params.of_template.items,
            .mixins = task.mixins,
            .output_file = task.output_file,
            .output_mode = task.output_mode,
            .notify = task.notify,
            .notify_on = task.notify_on,
            .notify_title = task.notify_title,
            .confirm = task.confirm.question,
            .confirm_if = task.confirm_if,
        };
        const sources = [_][]const Text{ task.sources, task.inputs };
        result.sources = try std.mem.concat(self.arena, Text, &sources);
        try self.addTables(&result, task);
        return result;
    }

    /// The settings of `task` that are tables of their own.
    fn addTables(self: Builder, result: *types.Task, task: *const file.Task) Error!void {
        const retry = &task.retry;
        result.retry_max = task.retry_max orelse retry.max;
        result.retry_delay_ms = task.retry_delay_ms orelse
            msOf(retry.delay, retry.delay_ms) orelse 0;
        result.retry_backoff = (task.retry_backoff orelse retry.backoff).is_exponential;
        result.retry_backoff_multiplier = task.retry_backoff_multiplier orelse
            retry.backoff_multiplier;
        result.retry_jitter = task.retry_jitter orelse retry.jitter;
        result.max_backoff_ms = task.max_backoff_ms orelse
            msOf(retry.max_backoff, retry.max_backoff_ms);
        result.retry_on_codes = (task.retry_on_codes orelse retry.on_codes).items;
        result.retry_on_patterns = task.retry_on_patterns orelse retry.on_patterns;
        if (task.watch) |watch| result.watch = .{
            .debounce_ms = msOf(watch.debounce, watch.debounce_ms) orelse 300,
            .patterns = watch.patterns,
            .exclude_patterns = watch.exclude_patterns,
            .mode = watch.mode,
        };

        const own = [_][]const values.Params.Param{ task.params.own, task.task_params };
        const sources = try std.mem.concat(self.arena, values.Params.Param, &own);
        const params = try self.arena.alloc(types.TaskParam, sources.len);
        for (params, sources) |*param, source| param.* = .{
            .name = source.name,
            .type = source.type,
            .default = if (source.default) |default| default.text else null,
            .description = source.description,
        };
        result.task_params = params;

        const prompts = try self.arena.alloc(types.InputPrompt, task.input_prompt.len);
        for (prompts, task.input_prompt) |*prompt, source| prompt.* = .{
            .name = source.name,
            .prompt = source.prompt,
            .default = if (source.default) |default| default.text else null,
            .type = source.type,
            .choices = try values.texts(self.arena, source.choices),
            .description = source.description,
            .secret = source.secret or std.mem.eql(u8, source.type, "secret"),
        };
        result.input_prompts = prompts;
    }
};

/// Whether a table says something for the tasks below it, `[tasks.NAME.*]`, and is no task itself.
fn isGroup(name: Text, task: *const file.Task) bool {
    if (std.mem.findScalar(u8, name, '.') != null) return false;
    const has_default = task.env.items.len > 0 or task.cwd != null or
        task.timeout != null or task.timeout_ms != null;
    const does_something = task.cmd.len > 0 or task.template != null or task.mixins.len > 0 or
        task.deps.len > 0 or task.deps_serial.len > 0 or task.deps_if.len > 0 or
        task.deps_optional.len > 0 or task.matrix.dimensions.len > 0;
    return has_default and !does_something;
}

fn templateOf(name: Text, template: *const file.Template) types.TaskTemplate {
    const retry = &template.retry;
    return .{
        .name = name,
        .cmd = template.cmd,
        .cwd = template.cwd,
        .description = template.description,
        .condition = template.condition,
        .timeout_ms = msOf(template.timeout, template.timeout_ms),
        .allow_failure = template.allow_failure,
        .deps = template.deps,
        .deps_serial = template.deps_serial,
        .env = template.env.items,
        .retry_max = retry.max,
        .retry_delay_ms = msOf(retry.delay, retry.delay_ms) orelse 0,
        .retry_backoff = retry.backoff.is_exponential,
        .retry_backoff_multiplier = retry.backoff_multiplier,
        .retry_jitter = retry.jitter,
        .max_backoff_ms = msOf(retry.max_backoff, retry.max_backoff_ms),
        .retry_on_codes = retry.on_codes.items,
        .retry_on_patterns = retry.on_patterns,
        .max_concurrent = template.max_concurrent,
        .cache = template.cache,
        .params = template.params,
    };
}

/// A time that may be written in two ways.
fn msOf(duration: ?values.Duration, ms: ?u64) ?u64 {
    return if (duration) |time| time.ms else ms;
}

fn notEmpty(items: []const Text) ?[]const Text {
    return if (items.len > 0) items else null;
}
