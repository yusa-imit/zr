//! The variables of a task, from all the places that can give it some.

const std = @import("std");
const env_file = @import("env_file.zig");
const environ = @import("../util/environ.zig");
const placeholders = @import("placeholders.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;
const Pair = env_file.Pair;

/// Where a variable comes from. If several have it, the last one of these counts. What none of
/// them has can still be a variable of zr itself, which the task gets too.
pub const Source = enum { dotenv, env_file, task, run };

pub const Variable = struct { value: []const u8, source: Source };

/// By name, and sorted by it.
pub const Variables = std.array_hash_map.String(Variable);

pub const Error = error{ OutOfMemory, CircularReference };

/// What is wrong with the variables of a task.
pub const Problem = struct {
    /// The files of `env_file` that can't be read. The task runs without them.
    files: std.ArrayList(File) = .empty,
    /// For `error.CircularReference`: a variable whose value needs itself.
    variable: []const u8 = "",

    const File = struct { path: []const u8, err: anyerror };

    pub fn format(problem: *const Problem, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (problem.files.items) |file| switch (file.err) {
            error.FileNotFound => try w.print("✗ [env_file]: file not found: {s}\n", .{file.path}),
            else => try w.print("✗ [env_file]: {s}: {t}\n", .{ file.path, file.err }),
        };
        if (problem.variable.len == 0) return;
        try w.print("✗ [env]: the value of {s} needs itself\n", .{problem.variable});
    }
};

pub const Request = struct {
    task: *const types.Task,
    /// The folder that the paths in the settings count from.
    root: []const u8,
    /// For `{{name}}` in a value.
    values: placeholders.Values = .{},
    /// What this run adds, such as `--env`. It is used as it stands.
    run: []const Pair = &.{},
};

/// All variables that the task gets on top of those of zr.
pub fn of(
    io: std.Io,
    arena: Allocator,
    request: Request,
    problem: *Problem,
) Error!Variables {
    const task = request.task;
    var resolver: Resolver = .{ .arena = arena, .values = request.values, .problem = problem };
    try resolver.add(.dotenv, .settings, task.dotenv);
    for (task.env_file orelse &.{}) |given| {
        const path = try std.fs.path.resolve(arena, &.{ request.root, given });
        const pairs = env_file.read(io, arena, path) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => {
                try problem.files.append(arena, .{ .path = path, .err = err });
                continue;
            },
        };
        try resolver.add(.env_file, .file, pairs);
    }
    try resolver.add(.task, .settings, task.env);
    for (request.run) |pair| try resolver.put(.run, .none, pair, .done);

    var variables: Variables = .empty;
    for (resolver.entries.keys(), resolver.entries.values()) |name, entry| {
        const value = try resolver.valueOf(name, entry);
        try variables.put(arena, name, .{ .value = value.?, .source = entry.source });
    }
    const by_name: ByName = .{ .names = variables.keys() };
    variables.sort(by_name);
    return variables;
}

const ByName = struct {
    names: []const []const u8,

    pub fn lessThan(self: ByName, a: usize, b: usize) bool {
        return std.mem.lessThan(u8, self.names[a], self.names[b]);
    }
};

/// The pairs that a process gets.
pub fn pairsOf(arena: Allocator, variables: *const Variables) error{OutOfMemory}![]const Pair {
    const pairs = try arena.alloc(Pair, variables.count());
    for (pairs, variables.keys(), variables.values()) |*pair, name, variable| {
        pair.* = .{ name, variable.value };
    }
    return pairs;
}

/// The same for a condition that counts before the task runs. If the task can't run with its
/// variables it says so when it starts, and there are none here.
pub fn beforeRun(
    io: std.Io,
    arena: Allocator,
    request: Request,
) error{OutOfMemory}![]const Pair {
    var problem: Problem = .{};
    const variables = of(io, arena, request, &problem) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.CircularReference => return &.{},
    };
    return pairsOf(arena, &variables);
}

/// The variables that a run adds: those of the files in `--env-file`, and `given`, which count
/// more. A value in a file can name each of these and the variables of zr.
pub fn ofRun(
    arena: Allocator,
    from_files: []const Pair,
    given: []const Pair,
    problem: *Problem,
) Error![]const Pair {
    var resolver: Resolver = .{ .arena = arena, .problem = problem };
    try resolver.add(.run, .file, from_files);
    for (given) |pair| try resolver.put(.run, .none, pair, .done);
    const pairs = try arena.alloc(Pair, resolver.entries.count());
    for (pairs, resolver.entries.keys(), resolver.entries.values()) |*pair, name, entry| {
        pair.* = .{ name, (try resolver.valueOf(name, entry)).? };
    }
    return pairs;
}

/// The `cwd` of the task with the values of variables in place of `${NAME}`. Also finds values that
/// need each other, unless there is an `env_file`: a task before this one can write that.
pub fn settleFolder(
    arena: Allocator,
    task: *const types.Task,
    problem: *Problem,
) Error!?[]const u8 {
    var resolver: Resolver = .{ .arena = arena, .problem = problem };
    try resolver.add(.dotenv, .settings, task.dotenv);
    try resolver.add(.task, .settings, task.env);
    if (task.env_file == null) {
        for (resolver.entries.keys(), resolver.entries.values()) |name, entry| {
            _ = try resolver.valueOf(name, entry);
        }
    }
    return if (task.cwd) |cwd| try resolver.expand(cwd, .settings, "", null) else null;
}

/// `pairs` of settings with each name once, to show them. Where a value names the one before it
/// with the same name, that one stands there.
pub fn merge(arena: Allocator, pairs: []const Pair) error{OutOfMemory}![]const Pair {
    var all: std.array_hash_map.String([]const u8) = .empty;
    for (pairs) |pair| {
        const below = if (all.fetchOrderedRemove(pair[0])) |one| one.value else null;
        var text: std.ArrayList(u8) = .empty;
        var rest = pair[1];
        while (rest.len > 0) {
            const piece: Piece = .first(rest, .settings);
            const is_own = if (piece.name) |name| std.mem.eql(u8, name, pair[0]) else false;
            const same = rest[0..piece.length];
            try text.appendSlice(arena, if (is_own) below orelse same else same);
            rest = rest[piece.length..];
        }
        try all.put(arena, pair[0], text.items);
    }
    const result = try arena.alloc(Pair, all.count());
    for (result, all.keys(), all.values()) |*pair, name, value| pair.* = .{ name, value };
    return result;
}

/// How a value names other variables.
const Style = enum {
    /// Not at all.
    none,
    /// `${NAME}`, which is nothing if there is no such variable, and `\$` for a `$`.
    settings,
    /// `${NAME}` and `$NAME`, which stay if there is no such variable, and `$$` for a `$`.
    file,
};

const Entry = struct {
    source: Source,
    style: Style,
    value: []const u8,
    state: State,
    /// The one with the same name that would count without this one.
    below: ?*Entry,

    const State = enum { given, open, done };
};

const Resolver = struct {
    arena: Allocator,
    values: placeholders.Values = .{},
    problem: *Problem,
    entries: std.array_hash_map.String(*Entry) = .empty,

    /// Adds variables that count more than the ones before.
    fn add(self: *Resolver, source: Source, style: Style, pairs: []const Pair) !void {
        for (pairs) |pair| try self.put(source, style, pair, .given);
    }

    fn put(self: *Resolver, source: Source, style: Style, pair: Pair, state: Entry.State) !void {
        const top = try self.entries.getOrPut(self.arena, pair[0]);
        const entry = try self.arena.create(Entry);
        entry.* = .{
            .source = source,
            .style = style,
            .value = pair[1],
            .state = state,
            .below = if (top.found_existing) top.value_ptr.* else null,
        };
        top.value_ptr.* = entry;
    }

    /// The value of `name` in `given`, or else in the variables of zr. Null if there is none.
    fn valueOf(self: *Resolver, name: []const u8, given: ?*Entry) Error!?[]const u8 {
        const entry = given orelse {
            return environ.getOwned(self.arena, name) catch |err| switch (err) {
                error.OutOfMemory => |e| e,
                error.EnvironmentVariableNotFound, error.InvalidWtf8 => null,
            };
        };
        switch (entry.state) {
            .done => return entry.value,
            .given => {},
            .open => {
                self.problem.variable = name;
                return error.CircularReference;
            },
        }
        entry.state = .open;
        entry.value = try self.expand(entry.value, entry.style, name, entry.below);
        entry.state = .done;
        return entry.value;
    }

    /// `text` with the values that it names. In the value of `own`, that name stands for `below`.
    fn expand(
        self: *Resolver,
        text: []const u8,
        style: Style,
        own: []const u8,
        below: ?*Entry,
    ) Error![]const u8 {
        var result: std.ArrayList(u8) = .empty;
        // What a variable holds is not looked at again, so only this can have a `{{name}}`.
        var literal: std.ArrayList(u8) = .empty;
        var rest = text;
        while (rest.len > 0) {
            const piece: Piece = .first(rest, style);
            rest = rest[piece.length..];
            const value = if (piece.name) |name| value: {
                const is_own = std.mem.eql(u8, name, own);
                break :value try self.valueOf(name, if (is_own) below else self.entries.get(name));
            } else null;
            if (value == null) {
                try literal.appendSlice(self.arena, piece.text);
                continue;
            }
            try result.appendSlice(self.arena, try self.fill(literal.items));
            literal.clearRetainingCapacity();
            try result.appendSlice(self.arena, value.?);
        }
        try result.appendSlice(self.arena, try self.fill(literal.items));
        return result.items;
    }

    fn fill(self: *Resolver, text: []const u8) error{OutOfMemory}![]const u8 {
        return placeholders.fill(self.arena, text, self.values);
    }
};

/// A part of a value: some text, or the name of a variable.
const Piece = struct {
    length: usize,
    name: ?[]const u8 = null,
    /// What stands there if there is no variable `name`.
    text: []const u8,

    fn first(rest: []const u8, style: Style) Piece {
        const marks = switch (style) {
            .none => return plain(rest),
            .settings => "$\\",
            .file => "$",
        };
        const start = std.mem.findAny(u8, rest, marks) orelse return plain(rest);
        if (start > 0) return plain(rest[0..start]);
        const escape = if (style == .settings) "\\$" else "$$";
        if (std.mem.startsWith(u8, rest, escape)) return .{ .length = 2, .text = "$" };
        if (std.mem.startsWith(u8, rest, "${")) {
            const end = std.mem.findScalar(u8, rest, '}') orelse return plain(rest[0..1]);
            const all = rest[0 .. end + 1];
            const name = rest[2..end];
            // The others are for a shell, such as `${NAME:-default}`, or for a matrix.
            if (nameLength(name) != name.len or name.len == 0) return plain(all);
            const text = if (style == .settings) "" else all;
            return .{ .length = all.len, .name = name, .text = text };
        }
        const length = nameLength(rest[1..]);
        if (style == .settings or length == 0) return plain(rest[0..1]);
        const all = rest[0 .. 1 + length];
        return .{ .length = all.len, .name = all[1..], .text = all };
    }

    fn plain(text: []const u8) Piece {
        return .{ .length = text.len, .text = text };
    }
};

/// How much of the start of `text` can be the name of a variable.
fn nameLength(text: []const u8) usize {
    if (text.len > 0 and std.ascii.isDigit(text[0])) return 0;
    for (text, 0..) |byte, index| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return index;
    }
    return text.len;
}

test "Piece: how a value names a variable" {
    const Case = struct { []const u8, []const u8, []const u8 };
    // With the value of A as 1 and of _B2 as 2.
    for ([_]Case{
        .{ "", "", "" },
        .{ "text", "text", "text" },
        .{ "${A}${_B2} ${A}", "12 1", "12 1" },
        .{ "$A.$_B2", "$A.$_B2", "1.2" },
        .{ "\\${A} \\$A \\n \\", "${A} $A \\n \\", "\\1 \\1 \\n \\" },
        .{ "$$A $$$A $", "$$A $$$A $", "$A $1 $" },
        .{ "[${NONE}] [$NONE]", "[] [$NONE]", "[${NONE}] [$NONE]" },
        .{ "${} ${A:-x} ${#A} ${1} $1", "${} ${A:-x} ${#A} ${1} $1", "${} ${A:-x} ${#A} ${1} $1" },
        .{ "${A", "${A", "${A" },
        .{ "{{A}}${A}{{A}}", "a1a", "a1a" },
    }) |case| {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var params: placeholders.Map = .init(arena);
        try params.put("A", "a");
        var problem: Problem = .{};
        var resolver: Resolver =
            .{ .arena = arena, .problem = &problem, .values = .{ .params = &params } };
        try resolver.add(.task, .none, &.{ .{ "A", "1" }, .{ "_B2", "2" } });
        const settings = try resolver.expand(case[0], .settings, "", null);
        try std.testing.expectEqualStrings(case[1], settings);
        const file = try resolver.expand(case[0], .file, "", null);
        try std.testing.expectEqualStrings(case[2], file);
        const none = try resolver.expand("$A ${A}", .none, "", null);
        try std.testing.expectEqualStrings("$A ${A}", none);
    }
}

test "Resolver: the last value counts, and in itself the one before" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: Problem = .{};
    var resolver: Resolver = .{ .arena = arena, .problem = &problem };
    try resolver.add(.dotenv, .settings, &.{ .{ "A", "1" }, .{ "B", "${C}" } });
    try resolver.add(.env_file, .file, &.{ .{ "A", "2$A" }, .{ "A", "3$A" } });
    try resolver.add(.task, .settings, &.{ .{ "A", "4${A}" }, .{ "C", "${A}c${B}" } });
    const path = try environ.getOwned(arena, "PATH");
    try resolver.add(.task, .settings, &.{ .{ "PATH", "/x:${PATH}" }, .{ "B", "b${B}" } });
    const a = (try resolver.valueOf("A", resolver.entries.get("A"))).?;
    try std.testing.expectEqualStrings("4321", a);
    const own_path = (try resolver.valueOf("PATH", resolver.entries.get("PATH"))).?;
    try std.testing.expectEqualStrings("/x:", own_path[0..3]);
    try std.testing.expectEqualStrings(path, own_path[3..]);
    // B needs the B below, which needs C, which needs B.
    const circle = resolver.valueOf("B", resolver.entries.get("B"));
    try std.testing.expectError(error.CircularReference, circle);
    try std.testing.expectEqualStrings("B", problem.variable);
}
