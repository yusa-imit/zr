//! What the tasks of a run have to know before the first one starts: their parameters, the answers
//! to their questions, and a yes for those that ask for one.

const std = @import("std");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const expr = @import("../config/expr.zig");
const command_options = @import("options.zig");
const env_file = @import("../config/env_file.zig");
const loader = @import("../config/loader.zig");
const placeholders = @import("../config/placeholders.zig");
const scheduler = @import("../exec/scheduler.zig");
const stdx = @import("../stdx.zig");
const task_env = @import("../config/task_env.zig");
const task_graph = @import("../graph/task_graph.zig");
const types = @import("../config/types.zig");
const RunOptions = @import("run_options.zig").RunOptions;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Names = []const []const u8;
const Pairs = []const [2][]const u8;
const Tasks = []const *const types.Task;
const Values = std.StringHashMap([]const u8);

/// Tasks that start together, unless they want different values for the same name.
pub const Group = struct {
    names: Names,
    /// Values that only the task of the same place in `names` gets, and what it needs.
    params: []const Pairs = &.{},
    /// Whether each task waits for the one before it.
    is_serial: bool = false,

    fn wanted(group: *const Group, index: usize) Wanted {
        const own = if (group.params.len > 0) group.params[index] else &.{};
        return .{ .name = group.names[index], .own = own };
    }
};

const Wanted = struct { name: []const u8, own: Pairs };

/// Whether each task may run, as far as a yes goes.
const Allowed = std.array_hash_map.String(bool);

/// The options of a command with which someone answers beforehand.
pub const flags = [_]command_options.Flag{
    .{ .name = "yes", .type = .bool },
    .{ .name = "non-interactive", .type = .bool },
    .{ .name = "input", .type = .string },
};

/// Puts what `args` have for `flags`, and for `--param`, into `options`. `given` has read them, but
/// of an option that stands there twice it knows only the last one. If one is wrong, says so and
/// returns false.
pub fn takeFlags(
    arena: Allocator,
    given: anytype,
    args: Names,
    options: *RunOptions,
    command: []const u8,
    ew: *Io.Writer,
) !bool {
    options.yes = given.has("yes");
    options.non_interactive = given.has("non-interactive");
    options.are_inputs_shared = true;
    const places = .{ .{ "--input", &options.inputs }, .{ "--param", &options.params } };
    inline for (places) |place| for (args, 0..) |arg, index| {
        const pair = std.mem.cutPrefix(u8, arg, place[0] ++ "=") orelse pair: {
            if (!std.mem.eql(u8, arg, place[0])) continue;
            break :pair args[index + 1];
        };
        const name, const value = std.mem.cutScalar(u8, pair, '=') orelse {
            const text = "{s}: " ++ place[0] ++ " needs name=value, not '{s}'\n";
            try color.printError(ew, options.use_color, text, .{ command, pair });
            return false;
        };
        try place[1].put(arena, name, value);
    };
    return true;
}

pub const Answers = struct {
    steps: []const scheduler.Step,
    /// All tasks of the steps, with what they need.
    tasks: Tasks,
    /// The values that are no defaults.
    given: Values,
    /// The tasks that need a yes and got none.
    refused: Names,

    /// How to run the steps.
    pub fn schedulerOptions(
        answers: *const Answers,
        arena: Allocator,
        config: *const loader.Config,
        options: *const RunOptions,
    ) error{OutOfMemory}!scheduler.SchedulerConfig {
        const skipped = [_]Names{ options.skip.items, answers.refused };
        var result = optionsForHooks(config, options);
        result.filter_options = options.filter;
        result.silent_override = options.silent;
        result.force_run = options.force;
        result.skip_tasks = try std.mem.concat(arena, []const u8, &skipped);
        return result;
    }
};

/// How to run tasks that nobody has asked for by name.
pub fn optionsForHooks(
    config: *const loader.Config,
    options: *const RunOptions,
) scheduler.SchedulerConfig {
    const settings = &config.settings;
    return .{
        .max_jobs = if (options.max_jobs != 0) options.max_jobs else settings.jobs orelse 0,
        .keeps_stdout_clean = options.as_json,
        .use_color = options.use_color,
        .shows_commands = options.is_verbose,
        .default_timeout_ms = if (settings.default_timeout) |count| count * 1000 else null,
        .project_root = common.folderOf(options.config_path),
    };
}

/// Finds out what the tasks of `groups` need. If something is wrong, says what and returns null.
/// `command` comes before that.
pub fn collect(
    io: Io,
    arena: Allocator,
    config: *const loader.Config,
    groups: []const Group,
    options: *const RunOptions,
    command: []const u8,
    w: *Io.Writer,
    ew: *Io.Writer,
) !?Answers {
    var collector: Collector = .{
        .io = io,
        .arena = arena,
        .config = config,
        .options = options,
        .command = command,
        .w = w,
        .ew = ew,
        .given = .init(arena),
        .env = &.{},
    };
    return collector.collect(groups) catch |err| switch (err) {
        error.Refused => null,
        else => |e| e,
    };
}

const Collector = struct {
    io: Io,
    arena: Allocator,
    config: *const loader.Config,
    options: *const RunOptions,
    command: []const u8,
    w: *Io.Writer,
    ew: *Io.Writer,
    given: Values,
    /// The variables that this run adds to those of each task.
    env: []const [2][]const u8,

    fn collect(self: *Collector, groups: []const Group) !Answers {
        self.env = try self.readEnv();
        var all: std.ArrayList(Wanted) = .empty;
        for (groups) |*group| for (0..group.names.len) |index| {
            try all.append(self.arena, group.wanted(index));
        };
        const names = try self.arena.alloc([]const u8, all.items.len);
        for (names, all.items) |*name, wanted| name.* = wanted.name;
        var params = self.options.params.iterator();
        while (params.next()) |param| {
            try self.refuseUnknown(names, "parameter", param.key_ptr.*);
            try self.given.put(param.key_ptr.*, param.value_ptr.*);
        }
        var inputs = self.options.inputs.keyIterator();
        while (inputs.next()) |name| {
            if (!self.options.are_inputs_shared) try self.refuseUnknown(names, "input", name.*);
        }
        for (all.items) |wanted| {
            for (wanted.own) |pair| try self.refuseUnknown(&.{wanted.name}, "parameter", pair[0]);
        }
        try self.takeWords(names);
        const tasks = try self.askQuestions(all.items);
        var steps: std.ArrayList(scheduler.Step) = .empty;
        for (groups) |*group| try self.addSteps(group, &steps);
        return .{
            .steps = steps.items,
            .tasks = tasks,
            .given = self.given,
            .refused = try self.askForYes(steps.items),
        };
    }

    /// The variables of `--env-file`, and those of `--env`, which come before them.
    fn readEnv(self: *Collector) ![]const [2][]const u8 {
        var from_files: std.ArrayList([2][]const u8) = .empty;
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
            try from_files.appendSlice(self.arena, pairs);
        }
        const names = try stdx.sortedKeys(self.arena, self.options.env);
        const given = try self.arena.alloc([2][]const u8, names.len);
        for (given, names) |*pair, name| pair.* = .{ name, self.options.env.get(name).? };
        var problem: task_env.Problem = .{};
        return task_env.ofRun(self.arena, from_files.items, given, &problem) catch |err|
            switch (err) {
                error.OutOfMemory => |e| return e,
                error.CircularReference => {
                    try self.refuse("the value of {s} needs itself", .{problem.variable});
                },
            };
    }

    fn refuse(self: *Collector, comptime text: []const u8, args: anytype) !noreturn {
        const all = .{self.command} ++ args;
        try color.printError(self.ew, self.options.use_color, "{s}: " ++ text ++ "\n", all);
        return error.Refused;
    }

    /// The tasks called `names`, and what they need if the parameters have the values `params`.
    fn withDependencies(
        self: *Collector,
        names: Names,
        params: *const Values,
    ) error{OutOfMemory}!Tasks {
        if (!self.options.only) {
            const facts = self.factsWith(params);
            return task_graph.withDependencies(self.io, self.arena, self.config, names, facts);
        }
        const tasks = try self.arena.alloc(*const types.Task, names.len);
        for (tasks, names) |*task, name| task.* = self.config.tasks.getPtr(name).?;
        return tasks;
    }

    fn isSkipped(self: *const Collector, task: *const types.Task) bool {
        for (self.options.skip.items) |name| if (std.mem.eql(u8, name, task.name)) return true;
        return false;
    }

    /// One of the tasks that may run or `[vars]` has to know `name`, which stands for a `kind`.
    fn refuseUnknown(self: *Collector, names: Names, kind: []const u8, name: []const u8) !void {
        const tasks =
            try task_graph.withDependencies(self.io, self.arena, self.config, names, null);
        if (knows(tasks, name) or self.config.vars.contains(name)) return;
        const list = try std.mem.join(self.arena, ",", names);
        try self.refuse("Unknown {s} '{s}' for task '{s}'", .{ kind, name, list });
    }

    fn knows(tasks: Tasks, name: []const u8) bool {
        for (tasks) |task| {
            for (task.task_params) |param| if (std.mem.eql(u8, param.name, name)) return true;
            for (task.input_prompts) |input| if (std.mem.eql(u8, input.name, name)) return true;
        }
        return false;
    }

    /// A word that is no name of a parameter goes to the next one of the task that has no value.
    fn takeWords(self: *Collector, names: Names) !void {
        var words = self.options.values.items;
        if (words.len == 0) return;
        if (names.len > 1) {
            const text = "with {d} tasks, '{s}' needs the name of a parameter\n\n" ++
                "  Hint: name=value";
            try self.refuse(text, .{ names.len, words[0] });
        }
        for (self.config.tasks.getPtr(names[0]).?.task_params) |*param| {
            if (words.len == 0) return;
            if (self.given.contains(param.name)) continue;
            try self.checkParam(param, words[0]);
            try self.given.put(param.name, words[0]);
            words = words[1..];
        }
        if (words.len == 0) return;
        const text = "'{s}' takes no value '{s}'";
        if (!self.config.tasks.contains(words[0])) {
            try self.refuse(text, .{ names[0], words[0] });
        }
        const hint = text ++ "\n\n  Hint: to run both: zr run {s},{s}";
        try self.refuse(hint, .{ names[0], words[0], names[0], words[0] });
    }

    fn checkParam(self: *Collector, param: *const types.TaskParam, value: []const u8) !void {
        if (param.type.fits(value)) return;
        const text = "Invalid value for parameter '{s}': expected type '{t}', got '{s}'";
        try self.refuse(text, .{ param.name, param.type, value });
    }

    /// Adds the tasks of `group` to `steps`, each with a value for all that it has a parameter for.
    fn addSteps(
        self: *Collector,
        group: *const Group,
        steps: *std.ArrayList(scheduler.Step),
    ) !void {
        var names: std.ArrayList([]const u8) = .empty;
        var all: Values = .init(self.arena);
        for (group.names, 0..) |name, index| {
            const values = try self.valuesFor(group.wanted(index));
            const step = self.stepOf(names.items, &all);
            const is_other = step.contradicts(.{ .names = &.{}, .params = &values });
            if (names.items.len > 0 and (group.is_serial or is_other)) {
                try steps.append(self.arena, self.stepOf(names.items, try self.keep(all)));
                names = .empty;
                all = .init(self.arena);
            }
            try names.append(self.arena, name);
            var each = values.iterator();
            while (each.next()) |value| try all.put(value.key_ptr.*, value.value_ptr.*);
        }
        try steps.append(self.arena, self.stepOf(names.items, try self.keep(all)));
    }

    fn stepOf(self: *const Collector, names: Names, params: *const Values) scheduler.Step {
        return .{ .names = names, .params = params, .env = self.env };
    }

    /// For what the tasks need if the parameters have the values `params`.
    fn factsWith(self: *const Collector, params: *const Values) expr.Facts {
        return .{ .env = self.env, .values = .{ .params = params }, .root = self.root() };
    }

    fn keep(self: *Collector, values: Values) error{OutOfMemory}!*const Values {
        const kept = try self.arena.create(Values);
        kept.* = values;
        return kept;
    }

    /// The values that are no defaults for a task and what it needs.
    fn givenTo(self: *Collector, wanted: Wanted) error{OutOfMemory}!Values {
        var values = try self.given.clone();
        for (wanted.own) |pair| try values.put(pair[0], pair[1]);
        return values;
    }

    /// The values for a task and what it needs. Its own default comes before the one of something
    /// that it needs.
    fn valuesFor(self: *Collector, wanted: Wanted) !Values {
        const given = try self.givenTo(wanted);
        var values = try given.clone();
        for (try self.withDependencies(&.{wanted.name}, &given)) |task| {
            if (self.isSkipped(task)) continue;
            for (task.task_params) |param| {
                if (values.contains(param.name)) continue;
                const default = param.default orelse {
                    const hint = param.description orelse "Provide value via CLI";
                    const text = "Required parameter '{s}' not provided\n\n  Hint: {s}";
                    try self.refuse(text, .{ param.name, hint });
                };
                try values.put(param.name, default);
            }
        }
        return values;
    }

    /// Asks what the tasks that are wanted and those that they need ask for, and returns these
    /// tasks. An answer can decide on what else they need.
    fn askQuestions(self: *Collector, all: []const Wanted) !Tasks {
        // Ends once no answer is new.
        while (true) {
            const count = self.given.count();
            var tasks: std.array_hash_map.String(*const types.Task) = .empty;
            var questions: std.ArrayList(*const types.InputPrompt) = .empty;
            for (all) |wanted| {
                const given = try self.givenTo(wanted);
                for (try self.withDependencies(&.{wanted.name}, &given)) |task| {
                    for (task.task_params) |*param| {
                        if (given.get(param.name)) |value| try self.checkParam(param, value);
                    }
                    try tasks.put(self.arena, task.name, task);
                    if (self.isSkipped(task)) continue;
                    for (task.input_prompts) |*question| {
                        const is_answered = for (wanted.own) |pair| {
                            if (std.mem.eql(u8, pair[0], question.name)) break true;
                        } else false;
                        if (!is_answered) try questions.append(self.arena, question);
                    }
                }
            }
            for (questions.items) |question| try self.answer(question, tasks.values());
            if (self.given.count() == count) return tasks.values();
        }
    }

    /// Finds the answer to a question of `input_prompt`, and asks it if there is none.
    fn answer(self: *Collector, question: *const types.InputPrompt, tasks: Tasks) !void {
        const name = question.name;
        if (self.options.inputs.get(name) orelse self.given.get(name)) |value| {
            try self.checkInput(question, value);
            return self.given.put(name, value);
        }
        for (tasks) |task| for (task.task_params) |param| {
            // It has a value already.
            if (std.mem.eql(u8, param.name, name)) return;
        };
        if (self.options.is_dry) return;
        if (question.secret) {
            const text = "secret input '{s}' requires explicit --input flag\n\n" ++
                "  Hint: Use --input {s}=VALUE (secret inputs never use defaults automatically)";
            try self.refuse(text, .{ name, name });
        }
        const default = question.default orelse "";
        const value = if (self.options.non_interactive) default else asked: {
            const prompt = std.mem.trimEnd(u8, question.prompt, ": ");
            try self.w.writeAll(prompt);
            if (question.default) |text| try self.w.print(" [{s}]", .{text});
            const is_whole = question.default == null and std.mem.endsWith(u8, prompt, "?");
            try self.w.writeAll(if (is_whole) " " else ": ");
            const buffer = try self.arena.create([common.ANSWER_BYTES_MAX]u8);
            const text = try common.readAnswer(self.io, self.w, buffer);
            break :asked if (text.len > 0) text else default;
        };
        if (value.len == 0) {
            const text = "required input '{s}' not provided\n\n  Hint: Use --input {s}=VALUE";
            try self.refuse(text, .{ name, name });
        }
        try self.checkInput(question, value);
        try self.given.put(name, value);
    }

    fn checkInput(self: *Collector, question: *const types.InputPrompt, value: []const u8) !void {
        const name = question.name;
        if (!question.type.fits(value)) {
            const text = "Input '{s}': expected {t}, got '{s}'\n\n" ++
                "  Hint: Use --input {s}=<value>";
            try self.refuse(text, .{ name, question.type, value, name });
        }
        if (question.choices.len == 0) return;
        for (question.choices) |choice| if (std.mem.eql(u8, value, choice)) return;
        const choices = try std.mem.join(self.arena, " ", question.choices);
        const text = "Input '{s}': invalid choice '{s}'\n\n" ++
            "  Valid choices: {s}\n  Hint: Use --input {s}=<choice>";
        try self.refuse(text, .{ name, value, choices, name });
    }

    /// Asks for a yes for each task that needs one. Returns those that get none, and the ones that
    /// need them.
    fn askForYes(self: *Collector, steps: []const scheduler.Step) !Names {
        if (self.options.yes or self.options.is_dry) return &.{};
        var allowed: Allowed = .empty;
        for (steps) |step| for (step.names) |name| {
            _ = try self.isAllowed(name, step.params.?, &allowed);
        };
        var refused: std.ArrayList([]const u8) = .empty;
        for (allowed.keys(), allowed.values()) |name, is_allowed| {
            if (!is_allowed) try refused.append(self.arena, name);
        }
        return refused.items;
    }

    /// Whether the task called `name` may run. What it needs is asked for first, and no task twice.
    fn isAllowed(self: *Collector, name: []const u8, params: *const Values, all: *Allowed) !bool {
        const task = self.config.tasks.getPtr(name) orelse return true;
        // While its own answer is open, it is no reason against one that it needs.
        const place = try all.getOrPutValue(self.arena, task.name, true);
        if (place.found_existing) return place.value_ptr.*;
        const facts = self.factsWith(params);
        const needed = if (self.options.only)
            &.{}
        else
            try task_graph.dependencies(self.io, self.arena, self.config, task, facts);
        var is_allowed = true;
        for (needed) |other| is_allowed = try self.isAllowed(other, params, all) and is_allowed;
        if (self.isSkipped(task)) return true;
        if (is_allowed and try self.needsYes(task, params)) is_allowed = try self.getsYes(task);
        all.getPtr(task.name).?.* = is_allowed;
        return is_allowed;
    }

    fn getsYes(self: *Collector, task: *const types.Task) !bool {
        if (self.options.non_interactive) {
            const text = "{s}: '{s}' is left out, because it needs a yes\n\n  Hint: --yes\n";
            const names = .{ self.command, task.name };
            try color.printWarning(self.ew, self.options.use_color, text, names);
            return false;
        }
        const own = task.confirm orelse "";
        try self.w.writeAll(own);
        if (own.len == 0) try self.w.print("Run task '{s}'?", .{task.name});
        try self.w.writeAll(" [y/N]: ");
        var buffer: [common.ANSWER_BYTES_MAX]u8 = undefined;
        const text = try common.readAnswer(self.io, self.w, &buffer);
        return std.ascii.eqlIgnoreCase(text, "y") or std.ascii.eqlIgnoreCase(text, "yes");
    }

    fn needsYes(self: *Collector, task: *const types.Task, values: *const Values) !bool {
        const condition = task.confirm_if orelse return task.confirm != null;
        const given = self.factsWith(values);
        const facts =
            try task_graph.factsOf(self.io, self.arena, self.config, task, values, given);
        return expr.holds(self.io, self.arena, condition, &facts);
    }

    /// The folder of the project.
    fn root(self: *const Collector) []const u8 {
        return common.folderOf(self.options.config_path);
    }
};
