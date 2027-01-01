//! What zr runs for a task: the command, the folder and the variables.

const std = @import("std");
const cache = @import("cache.zig");
const environ = @import("../util/environ.zig");
const expr = @import("../config/expr.zig");
const placeholders = @import("../config/placeholders.zig");
const task_env = @import("../config/task_env.zig");
const task_graph = @import("../graph/task_graph.zig");
const task_output = @import("task_output.zig");
const types = @import("../config/types.zig");
const uptodate = @import("uptodate.zig");
const Skipped = @import("worker.zig").Skipped;

const Allocator = std.mem.Allocator;
const Names = []const []const u8;
const Pair = [2][]const u8;

const TaskContext = @This();

config: *const types.Config,
task: *const types.Task,
/// The folder that all paths in the settings count from.
root: []const u8,
/// For `{{name}}`.
values: placeholders.Values,
/// The variables of this run, such as `--env`, the matrix of a workflow and `ZR_OUTPUT_NAME`.
run_env: []const Pair = &.{},
/// What tasks before this one have hidden, if this one can have it from their output.
secrets_before: Names = &.{},

/// For a task that nobody has given parameters: with their defaults.
pub fn withDefaults(
    arena: Allocator,
    config: *const types.Config,
    task: *const types.Task,
    root: []const u8,
) error{OutOfMemory}!TaskContext {
    const params = try arena.create(placeholders.Map);
    params.* = .init(arena);
    for (task.task_params) |param| if (param.default) |value| try params.put(param.name, value);
    const values: placeholders.Values = .{ .params = params, .vars = &config.vars };
    return .{ .config = config, .task = task, .root = root, .values = values };
}

pub fn command(self: *const TaskContext, arena: Allocator) error{OutOfMemory}![]const u8 {
    return placeholders.fill(arena, self.task.cmd, self.values);
}

/// Where the task runs.
pub fn folder(self: *const TaskContext, arena: Allocator) error{OutOfMemory}![]const u8 {
    return self.folderOf(arena, self.task);
}

fn folderOf(
    self: *const TaskContext,
    arena: Allocator,
    task: *const types.Task,
) error{OutOfMemory}![]const u8 {
    const given = task.cwd orelse return self.root;
    return self.path(arena, try placeholders.fill(arena, given, self.values));
}

/// Whether what the task makes is newer than its sources. False if nobody can say.
pub fn isUpToDate(self: *const TaskContext, io: std.Io, arena: Allocator) bool {
    const task = self.task;
    const place = self.folder(arena) catch return false;
    return uptodate.isUpToDate(io, arena, task.sources, task.generates, place) catch false;
}

pub fn hasCache(self: *const TaskContext) bool {
    return self.task.cache and self.config.cache.enabled;
}

/// Whether the contents of its sources decide if the task runs, and not the times of its files.
pub fn looksIntoCache(self: *const TaskContext) bool {
    return self.hasCache() and self.task.sources.len > 0;
}

/// The condition of the task that keeps it from running, or null.
pub fn whyNot(
    self: *const TaskContext,
    io: std.Io,
    arena: Allocator,
    state: *const expr.RuntimeState,
) error{OutOfMemory}!?Skipped {
    const task = self.task;
    if (task.condition == null and task.skip_if == null) return null;
    var problem: task_env.Problem = .{};
    const env = self.variables(io, arena, &problem) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        // The task fails when it runs, and says why.
        error.CircularReference => return null,
    };
    var known = self.facts(try task_env.pairsOf(arena, &env));
    known.state = state;
    if (task.condition) |text| if (!try expr.holds(io, arena, text, &known)) return .condition;
    if (task.skip_if) |text| if (try expr.holds(io, arena, text, &known)) return .skip_if;
    return null;
}

/// `given`, a path in the settings, as one that can be opened.
pub fn path(
    self: *const TaskContext,
    arena: Allocator,
    given: []const u8,
) error{OutOfMemory}![]const u8 {
    if (std.fs.path.isAbsolute(given)) return given;
    return std.fs.path.join(arena, &.{ self.root, given });
}

/// What the conditions of the task can ask for, if it has the variables `env`.
pub fn facts(self: *const TaskContext, env: []const Pair) expr.Facts {
    return .{
        .env = env,
        .values = self.values,
        .tags = self.task.tags,
        .root = self.root,
    };
}

/// The variable in which the tasks after `task` find what it has printed.
pub fn outputVariable(arena: Allocator, task: []const u8) error{OutOfMemory}![]const u8 {
    const name = try std.mem.concat(arena, u8, &.{ "ZR_OUTPUT_", task });
    for (name) |*c| c.* = if (std.ascii.isAlphanumeric(c.*)) std.ascii.toUpper(c.*) else '_';
    return name;
}

pub fn variables(
    self: *const TaskContext,
    io: std.Io,
    arena: Allocator,
    problem: *task_env.Problem,
) task_env.Error!task_env.Variables {
    const all = try task_env.of(io, arena, .{
        .task = self.task,
        .root = self.root,
        .values = self.values,
        .run = self.run_env,
    }, problem);
    if (all.getPtr("PATH")) |variable| if (variable.source != .run) {
        variable.value = try self.fullPaths(io, arena, variable.value);
    };
    return all;
}

/// `list`, the value of `PATH`, with the whole path of each folder in it. So the task also finds
/// its programs after a `cd`, and these find others.
fn fullPaths(
    self: *const TaskContext,
    io: std.Io,
    arena: Allocator,
    list: []const u8,
) error{OutOfMemory}![]const u8 {
    var place: ?[]const u8 = null;
    var result: std.ArrayList(u8) = .empty;
    var folders = std.mem.splitScalar(u8, list, std.fs.path.delimiter);
    while (folders.next()) |one| {
        if (one.len > 0 and !std.fs.path.isAbsolute(one)) {
            if (place == null) place = try absolute(io, arena, try self.folder(arena));
            // The shell tells the problem with a folder that is not there.
            try result.print(arena, "{s}{c}", .{ place orelse return list, std.fs.path.sep });
        }
        try result.appendSlice(arena, one);
        if (folders.peek() != null) try result.append(arena, std.fs.path.delimiter);
    }
    return result.items;
}

/// `given` from the root of the file system, or null if it is not there.
fn absolute(io: std.Io, arena: Allocator, given: []const u8) error{OutOfMemory}!?[]const u8 {
    if (std.fs.path.isAbsolute(given)) return given;
    return std.Io.Dir.cwd().realPathFileAlloc(io, given, arena) catch |err| switch (err) {
        error.OutOfMemory => |e| e,
        else => null,
    };
}

/// The texts to hide: the values that `secrets` and `redact` name, in the task and in the shell,
/// what tasks before this one have hidden, and the answers to the secret questions of all tasks.
pub fn secrets(
    self: *const TaskContext,
    arena: Allocator,
    env: *const task_env.Variables,
) error{OutOfMemory}![]const []const u8 {
    var values: std.ArrayList([]const u8) = .empty;
    try values.appendSlice(arena, self.secrets_before);
    for ([_]Names{ self.task.secrets orelse &.{}, self.task.redact }) |names| {
        for (names) |name| {
            if (env.get(name)) |variable| try values.append(arena, variable.value);
            if (try valueInShell(arena, name)) |value| try values.append(arena, value);
        }
    }
    if (self.values.params) |params| {
        var iterator = params.iterator();
        while (iterator.next()) |param| {
            const is_secret = self.config.isSecretInput(param.key_ptr.*);
            if (is_secret) try values.append(arena, param.value_ptr.*);
        }
    }
    return task_output.secretsOf(arena, values.items);
}

/// Those of `names` that neither the task nor the shell has.
pub fn missing(
    arena: Allocator,
    names: Names,
    env: *const task_env.Variables,
) error{OutOfMemory}!Names {
    var result: std.ArrayList([]const u8) = .empty;
    for (names) |name| {
        if (env.contains(name) or try valueInShell(arena, name) != null) continue;
        try result.append(arena, name);
    }
    return result.items;
}

fn valueInShell(arena: Allocator, name: []const u8) error{OutOfMemory}!?[]const u8 {
    return environ.getOwned(arena, name) catch |err| switch (err) {
        error.OutOfMemory => |e| e,
        error.EnvironmentVariableNotFound, error.InvalidWtf8 => null,
    };
}

/// What a kept result of the task is for.
pub fn cacheRequest(
    self: *const TaskContext,
    io: std.Io,
    arena: Allocator,
    env: *const task_env.Variables,
) error{OutOfMemory}!cache.Request {
    const task = self.task;
    const cmd = try self.command(arena);
    var pairs: std.ArrayList(Pair) = .empty;
    try pairs.appendSlice(arena, try task_env.pairsOf(arena, env));
    // What the task needs of the shell: the settings say so, or the command names it.
    const required = task.required_env orelse &.{};
    const in_cmd = try cache.variablesIn(arena, cmd);
    for ([_]Names{ required, task.secrets orelse &.{}, task.redact, in_cmd }) |names| {
        for (names) |name| {
            if (env.contains(name)) continue;
            try pairs.append(arena, .{ name, try valueInShell(arena, name) orelse continue });
        }
    }
    const known = self.facts(self.run_env);
    const direct = try task_graph.dependencies(io, arena, self.config, task, known);
    const tasks = try task_graph.withDependencies(io, arena, self.config, direct, known);
    const before = try arena.alloc(cache.Files, tasks.len);
    for (before, tasks) |*files, one| {
        files.* = .{ .folder = try self.folderOf(arena, one), .patterns = one.generates };
    }
    return .{
        .project = self.root,
        .task = task.name,
        .folder = try self.folder(arena),
        .cmd = cmd,
        .env = pairs.items,
        .sources = task.sources,
        .generates = task.generates,
        .before = before,
    };
}
