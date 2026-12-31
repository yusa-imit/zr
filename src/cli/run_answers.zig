//! What the tasks of a run have to know before the first one starts: their parameters, the answers
//! to their questions, and a yes for those that ask for one.

const std = @import("std");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const expr = @import("../config/expr.zig");
const loader = @import("../config/loader.zig");
const scheduler = @import("../exec/scheduler.zig");
const task_graph = @import("../graph/task_graph.zig");
const types = @import("../config/types.zig");
const validateInputValue = @import("input_prompt.zig").validateInputValue;
const RunOptions = @import("run_options.zig").RunOptions;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Names = []const []const u8;
const Tasks = []const *const types.Task;
const Values = std.StringHashMap([]const u8);

pub const Answers = struct {
    steps: []const scheduler.Step,
    /// All tasks of the steps, with what they need.
    tasks: Tasks,
    /// The values that are no defaults.
    given: Values,
    /// The tasks that need a yes and got none.
    refused: Names,
};

/// Finds out what the tasks of `groups` need. Those of a group start together, unless they want
/// different values for the same name. If something is wrong, says what and returns null.
pub fn collect(
    io: Io,
    arena: Allocator,
    config: *const loader.Config,
    groups: []const Names,
    options: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !?Answers {
    var collector: Collector = .{
        .io = io,
        .arena = arena,
        .config = config,
        .options = options,
        .w = w,
        .ew = ew,
        .given = .init(arena),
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
    w: *Io.Writer,
    ew: *Io.Writer,
    given: Values,

    fn collect(self: *Collector, groups: []const Names) !Answers {
        const names = try std.mem.concat(self.arena, []const u8, groups);
        const tasks = try self.withDependencies(names);
        try self.takeParams(names, tasks);
        try self.takeWords(names);
        for (tasks) |task| {
            if (self.isSkipped(task)) continue;
            for (task.input_prompts) |*question| try self.answer(question, tasks);
        }
        var steps: std.ArrayList(scheduler.Step) = .empty;
        for (groups) |group| try self.addSteps(group, &steps);
        return .{
            .steps = steps.items,
            .tasks = tasks,
            .given = self.given,
            .refused = try self.askForYes(steps.items),
        };
    }

    fn refuse(self: *Collector, comptime text: []const u8, args: anytype) !noreturn {
        try color.printError(self.ew, self.options.use_color, "run: " ++ text ++ "\n", args);
        return error.Refused;
    }

    fn withDependencies(self: *Collector, names: Names) error{OutOfMemory}!Tasks {
        if (!self.options.only) {
            return task_graph.withDependencies(self.io, self.arena, self.config, names);
        }
        const tasks = try self.arena.alloc(*const types.Task, names.len);
        for (tasks, names) |*task, name| task.* = self.config.tasks.getPtr(name).?;
        return tasks;
    }

    fn isSkipped(self: *const Collector, task: *const types.Task) bool {
        for (self.options.skip.items) |name| if (std.mem.eql(u8, name, task.name)) return true;
        return false;
    }

    /// The parameters that are given by name. One of `tasks` or `[vars]` has to know them.
    fn takeParams(self: *Collector, names: Names, tasks: Tasks) !void {
        var params = self.options.params.iterator();
        while (params.next()) |param| {
            const name = param.key_ptr.*;
            const value = param.value_ptr.*;
            if (!knows(tasks, name) and !self.config.vars.contains(name)) {
                const list = try std.mem.join(self.arena, ",", names);
                try self.refuse("Unknown parameter '{s}' for task '{s}'", .{ name, list });
            }
            try self.given.put(name, value);
        }
        for (tasks) |task| for (task.task_params) |*param| {
            if (self.given.get(param.name)) |value| try self.checkParam(param, value);
        };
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
        if (isOfType(param.type, value)) return;
        const text = "Invalid value for parameter '{s}': expected type '{s}', got '{s}'";
        try self.refuse(text, .{ param.name, param.type, value });
    }

    /// Adds the tasks of `group` to `steps`, each with a value for all that it has a parameter for.
    fn addSteps(
        self: *Collector,
        group: Names,
        steps: *std.ArrayList(scheduler.Step),
    ) !void {
        var names: std.ArrayList([]const u8) = .empty;
        var all: Values = .init(self.arena);
        for (group) |name| {
            const values = try self.valuesFor(name);
            const step: scheduler.Step = .{ .names = names.items, .params = &all };
            if (step.contradicts(.{ .names = &.{}, .params = &values })) {
                const params = try self.keep(all);
                try steps.append(self.arena, .{ .names = names.items, .params = params });
                names = .empty;
                all = .init(self.arena);
            }
            try names.append(self.arena, name);
            var each = values.iterator();
            while (each.next()) |value| try all.put(value.key_ptr.*, value.value_ptr.*);
        }
        try steps.append(self.arena, .{ .names = names.items, .params = try self.keep(all) });
    }

    fn keep(self: *Collector, values: Values) error{OutOfMemory}!*const Values {
        const kept = try self.arena.create(Values);
        kept.* = values;
        return kept;
    }

    /// The values for the task `name` and what it needs. Its own default comes before the one of
    /// something that it needs.
    fn valuesFor(self: *Collector, name: []const u8) !Values {
        var values = try self.given.clone();
        for (try self.withDependencies(&.{name})) |task| {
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
            try self.w.writeAll(question.prompt);
            if (question.default) |text| try self.w.print(" [{s}]", .{text});
            try self.w.writeAll(": ");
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
        validateInputValue(question.*, value) catch |err| switch (err) {
            error.InvalidInputType => {
                const text = "Input '{s}': expected {s}, got '{s}'\n\n" ++
                    "  Hint: Use --input {s}=<value>";
                try self.refuse(text, .{ name, question.type, value, name });
            },
            error.InvalidInputChoice => {
                const choices = try std.mem.join(self.arena, " ", question.choices);
                const text = "Input '{s}': invalid choice '{s}'\n" ++
                    "  Valid choices: {s}\n  Hint: Use --input {s}=<choice>";
                try self.refuse(text, .{ name, value, choices, name });
            },
            error.RequiredInputMissing, error.InputMissing => {},
        };
    }

    /// Asks for a yes for each task that needs one, and returns those that get none.
    fn askForYes(self: *Collector, steps: []const scheduler.Step) !Names {
        if (self.options.yes) return &.{};
        var seen: std.StringHashMap(void) = .init(self.arena);
        var refused: std.ArrayList([]const u8) = .empty;
        for (steps) |step| for (try self.withDependencies(step.names)) |task| {
            if ((try seen.getOrPut(task.name)).found_existing or self.isSkipped(task)) continue;
            if (!try self.needsYes(task, step.params.?)) continue;
            if (self.options.is_dry or !try self.isAllowed(task)) {
                try refused.append(self.arena, task.name);
            }
        };
        return refused.items;
    }

    fn isAllowed(self: *Collector, task: *const types.Task) !bool {
        if (self.options.non_interactive) {
            const text = "'{s}' is left out, because it needs a yes\n\n  Hint: --yes\n";
            try color.printWarning(self.ew, self.options.use_color, "run: " ++ text, .{task.name});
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
        if (std.mem.find(u8, condition, "{{") != null) {
            return isTrue(try fill(self.arena, condition, values));
        }
        var pairs: std.ArrayList([2][]const u8) = .empty;
        var each = values.iterator();
        while (each.next()) |value| {
            try pairs.append(self.arena, .{ value.key_ptr.*, value.value_ptr.* });
        }
        const params = pairs.items;
        const env = task.env;
        const holds =
            expr.evalConditionalDep(self.io, self.arena, condition, env, params, task.tags);
        return holds catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidExpression => true,
        };
    }
};

fn isOfType(name: []const u8, value: []const u8) bool {
    if (std.mem.eql(u8, name, "number")) {
        _ = std.fmt.parseFloat(f64, value) catch return false;
        return true;
    }
    if (!std.mem.eql(u8, name, "bool")) return true;
    for ([_][]const u8{ "true", "false", "1", "0", "yes", "no" }) |word| {
        if (std.mem.eql(u8, value, word)) return true;
    }
    return false;
}

/// `text` with the value for each `{{name}}` that has one.
fn fill(arena: Allocator, text: []const u8, values: *const Values) error{OutOfMemory}![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.find(u8, rest, "{{")) |start| {
        const length = std.mem.find(u8, rest[start..], "}}") orelse break;
        const end = start + length + 2;
        try result.appendSlice(arena, rest[0..start]);
        const name = rest[start + 2 .. end - 2];
        try result.appendSlice(arena, values.get(name) orelse rest[start..end]);
        rest = rest[end..];
    }
    try result.appendSlice(arena, rest);
    return result.items;
}

/// What a condition says that has only words in it: `live == live`. If it says nothing, true.
fn isTrue(condition: []const u8) bool {
    const text = std.mem.trim(u8, condition, " \t");
    if (std.mem.eql(u8, text, "false")) return false;
    for ([_][]const u8{ " == ", " != " }) |sign| {
        const at = std.mem.find(u8, text, sign) orelse continue;
        const quotes = " \t'\"";
        const left = std.mem.trim(u8, text[0..at], quotes);
        const right = std.mem.trim(u8, text[at + sign.len ..], quotes);
        return std.mem.eql(u8, left, right) == (sign[1] == '=');
    }
    return true;
}
