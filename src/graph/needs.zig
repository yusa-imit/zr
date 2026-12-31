//! What needs what: tasks, the members of a workspace or repositories, by their names.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Name = []const u8;
const Names = []const Name;

const Needs = @This();

/// All that it holds is in it. The names stay those of the caller.
arena: Allocator,
/// Each name with those that it needs, in the order in which they were added.
all: std.array_hash_map.String(std.ArrayList(Name)) = .empty,

pub const Set = std.array_hash_map.String(void);

pub fn init(arena: Allocator) Needs {
    return .{ .arena = arena };
}

pub fn add(self: *Needs, name: Name) error{OutOfMemory}!void {
    const entry = try self.all.getOrPut(self.arena, name);
    if (!entry.found_existing) entry.value_ptr.* = .empty;
}

/// Adds the names too, if they are new.
pub fn addNeed(self: *Needs, name: Name, needed: Name) error{OutOfMemory}!void {
    try self.add(name);
    try self.add(needed);
    if (self.has(name, needed)) return;
    try self.all.getPtr(name).?.append(self.arena, needed);
}

/// What `name` needs itself.
pub fn of(self: *const Needs, name: Name) Names {
    return if (self.all.getPtr(name)) |names| names.items else &.{};
}

pub fn has(self: *const Needs, name: Name, needed: Name) bool {
    for (self.of(name)) |other| if (std.mem.eql(u8, other, needed)) return true;
    return false;
}

/// `name` and all that it needs, directly or not, but for those in `without`.
pub fn reach(
    self: *const Needs,
    arena: Allocator,
    name: Name,
    without: *const Set,
) error{OutOfMemory}!Set {
    var found: Set = .empty;
    if (!without.contains(name)) try found.put(arena, name, {});
    var index: usize = 0;
    // Each name is there once, so this ends.
    while (index < found.count()) : (index += 1) {
        for (self.of(found.keys()[index])) |needed| {
            if (!without.contains(needed)) try found.put(arena, needed, {});
        }
    }
    return found;
}

/// Groups of names. Each needs only names in the groups before its own.
pub fn levels(
    self: *const Needs,
    arena: Allocator,
) error{ OutOfMemory, CycleDetected }![]const Names {
    const count = self.all.count();
    // For each name, how many of those that it needs are in no group yet, and who needs it.
    const open = try arena.alloc(usize, count);
    const users = try arena.alloc(std.ArrayList(usize), count);
    @memset(users, .empty);
    for (open, self.all.values(), 0..) |*number, needed, index| {
        number.* = needed.items.len;
        for (needed.items) |name| {
            try users[self.all.getIndex(name).?].append(arena, index);
        }
    }
    var level: std.ArrayList(usize) = .empty;
    for (open, 0..) |number, index| if (number == 0) try level.append(arena, index);
    var result: std.ArrayList(Names) = .empty;
    var done: usize = 0;
    while (level.items.len > 0) {
        const names = try arena.alloc(Name, level.items.len);
        var next: std.ArrayList(usize) = .empty;
        for (names, level.items) |*name, index| {
            name.* = self.all.keys()[index];
            for (users[index].items) |user| {
                open[user] -= 1;
                if (open[user] == 0) try next.append(arena, user);
            }
        }
        try result.append(arena, names);
        done += names.len;
        level = next;
    }
    return if (done < count) error.CycleDetected else result.items;
}

/// Names of which each needs the next one, and the last one the first, among `names` and all that
/// they need. Null if there are none.
pub fn findCircle(self: *const Needs, arena: Allocator, names: Names) error{OutOfMemory}!?Names {
    const State = enum { on_path, done };
    const Step = struct { name: Name, next: usize = 0 };
    var states: std.array_hash_map.String(State) = .empty;
    var path: std.ArrayList(Step) = .empty;
    for (names) |start| {
        if (states.contains(start)) continue;
        try states.put(arena, start, .on_path);
        try path.append(arena, .{ .name = start });
        while (path.items.len > 0) {
            const step = &path.items[path.items.len - 1];
            const needed = self.of(step.name);
            if (step.next == needed.len) {
                try states.put(arena, step.name, .done);
                _ = path.pop();
                continue;
            }
            const name = needed[step.next];
            step.next += 1;
            const state = try states.getOrPut(arena, name);
            if (!state.found_existing) {
                state.value_ptr.* = .on_path;
                try path.append(arena, .{ .name = name });
            } else if (state.value_ptr.* == .on_path) {
                var circle: std.ArrayList(Name) = .empty;
                for (path.items) |on_path| {
                    const is_first = std.mem.eql(u8, on_path.name, name);
                    if (is_first or circle.items.len > 0) try circle.append(arena, on_path.name);
                }
                return circle.items;
            }
        }
    }
    return null;
}

const testing = std.testing;

fn make(arena: Allocator, pairs: []const [2]Name) !Needs {
    var needs: Needs = .init(arena);
    for (pairs) |pair| try needs.addNeed(pair[0], pair[1]);
    return needs;
}

test levels {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var needs = try make(arena, &.{
        .{ "test", "build" }, .{ "lint", "build" },  .{ "deploy", "test" },
        .{ "test", "build" }, .{ "deploy", "lint" }, .{ "deploy", "build" },
    });
    try needs.add("alone");
    const expected: []const Names =
        &.{ &.{ "build", "alone" }, &.{ "test", "lint" }, &.{"deploy"} };
    try testing.expectEqualDeep(expected, try needs.levels(arena));

    // Something that needs a circle, and something that a circle needs.
    try needs.addNeed("lint", "deploy");
    try testing.expectError(error.CycleDetected, needs.levels(arena));
    const own = try make(arena, &.{.{ "a", "a" }});
    try testing.expectError(error.CycleDetected, own.levels(arena));
    const none: Needs = .init(arena);
    try testing.expectEqual(0, (try none.levels(arena)).len);
}

test "levels: many, one after another" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var needs: Needs = .init(arena);
    const count = 10_000;
    for (1..count) |index| {
        const name = try std.fmt.allocPrint(arena, "{d}", .{index});
        try needs.addNeed(name, try std.fmt.allocPrint(arena, "{d}", .{index - 1}));
    }
    const all = try needs.levels(arena);
    try testing.expectEqual(count, all.len);
    try testing.expectEqualStrings("9999", all[count - 1][0]);
}

test reach {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const needs = try make(arena, &.{
        .{ "a", "b" }, .{ "a", "c" }, .{ "b", "d" }, .{ "c", "e" }, .{ "e", "a" }, .{ "f", "a" },
    });
    const all = try needs.reach(arena, "a", &.empty);
    try testing.expectEqualDeep(@as(Names, &.{ "a", "b", "c", "d", "e" }), all.keys());
    var without: Set = .empty;
    try without.put(arena, "c", {});
    const some = try needs.reach(arena, "a", &without);
    try testing.expectEqualDeep(@as(Names, &.{ "a", "b", "d" }), some.keys());
}

test "findCircle: the names in their order, without those that only lead to it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const needs = try make(arena, &.{
        .{ "start", "a" },    .{ "a", "leaf" }, .{ "a", "b" }, .{ "b", "c" }, .{ "c", "a" },
        .{ "other", "leaf" },
    });
    const circle = try needs.findCircle(arena, &.{ "other", "start" });
    try testing.expectEqualDeep(@as(Names, &.{ "a", "b", "c" }), circle.?);
    try testing.expectEqual(null, try needs.findCircle(arena, &.{"other"}));
}
