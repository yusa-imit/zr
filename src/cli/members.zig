//! The members of a workspace: where they are, which others they need, and which have changed.

const std = @import("std");
const affected = @import("../util/affected.zig");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const glob = @import("../util/glob.zig");
const loader = @import("../config/loader.zig");
const stdx = @import("../stdx.zig");
const synthetic = @import("../multirepo/synthetic.zig");
const types = @import("../config/types.zig");
const RunOptions = @import("run_options.zig").RunOptions;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Text = []const u8;
const Texts = []const Text;

pub const Member = struct {
    folder: Text,
    /// The folders of the members that it needs.
    needs: Texts = &.{},
};

pub const Workspace = struct {
    /// The settings above the members. Null if `zr workspace sync` has made the workspace.
    config: ?loader.Config,
    /// In the order of their names.
    folders: Texts,

    pub fn deinit(self: *Workspace) void {
        if (self.config) |*config| config.deinit();
    }

    /// What its zr.toml says about it, if it has one.
    pub fn settings(self: *const Workspace) ?*const loader.Workspace {
        const config = if (self.config) |*config| config else return null;
        return if (config.workspace) |*own| own else null;
    }

    /// The members, each after those that it needs, and otherwise in the order of their names.
    pub fn members(self: *const Workspace, io: Io, arena: Allocator) ![]const Member {
        const all = try arena.alloc(Member, self.folders.len);
        for (all, self.folders) |*member, folder| {
            member.* = .{ .folder = folder };
            const path = try std.fs.path.join(arena, &.{ folder, common.CONFIG_FILE });
            const all_given = try loader.dependenciesIn(io, arena, path);
            const needs = try arena.alloc(Text, all_given.len);
            for (needs, all_given) |*need, given| {
                const copy = try arena.dupe(u8, given);
                std.mem.replaceScalar(u8, copy, '/', std.fs.path.sep);
                need.* = copy;
            }
            member.needs = needs;
        }
        return inOrder(arena, all);
    }
};

pub const Project = union(enum) {
    workspace: Workspace,
    /// The settings of a project that is no workspace.
    alone: loader.Config,

    pub fn deinit(self: *Project) void {
        switch (self.*) {
            inline else => |*one| one.deinit(),
        }
    }
};

/// What is in this folder. If there are no settings, or if they are wrong, says so and returns
/// null. The folders of the members live as long as `arena`.
pub fn open(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    settings: *const RunOptions,
    ew: *Io.Writer,
) !?Project {
    if (try synthetic.loadSyntheticWorkspace(io, arena)) |made| {
        return .{ .workspace = .{ .config = null, .folders = made.members } };
    }
    var config = try common.loadConfig(io, gpa, settings, ew) orelse return null;
    errdefer config.deinit();
    const own = config.workspace orelse return .{ .alone = config };
    const folders = try foldersOf(io, arena, own);
    return .{ .workspace = .{ .config = config, .folders = folders } };
}

/// The workspace in this folder. If there is none, says so and returns null.
pub fn load(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    command: Text,
    settings: *const RunOptions,
    ew: *Io.Writer,
) !?Workspace {
    var project = try open(io, gpa, arena, settings, ew) orelse return null;
    switch (project) {
        .workspace => |workspace| return workspace,
        .alone => |*config| config.deinit(),
    }
    const text = "{s}: no [workspace] section in {s}\n\n" ++
        "  Hint: Add [workspace] members = [\"packages/*\"] to your zr.toml\n";
    try color.printError(ew, settings.use_color, text, .{ command, settings.config_path });
    return null;
}

/// The folders with a zr.toml that a pattern in `members` of `settings` names and none in `ignore`,
/// in the order of their names.
pub fn foldersOf(
    io: Io,
    arena: Allocator,
    settings: types.Workspace,
) error{OutOfMemory}!Texts {
    // Two patterns can name one folder.
    var found: std.array_hash_map.String(void) = .empty;
    for (settings.members) |pattern| {
        const folders = glob.findDirs(io, arena, .cwd(), pattern) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => continue,
        };
        for (folders) |folder| {
            const is_ignored = for (settings.ignore) |ignored| {
                if (glob.fits(ignored, folder)) break true;
            } else false;
            if (is_ignored) continue;
            const path = try std.fs.path.join(arena, &.{ folder, common.CONFIG_FILE });
            Io.Dir.cwd().access(io, path, .{}) catch continue;
            try found.put(arena, folder, {});
        }
    }
    std.mem.sort(Text, found.keys(), {}, stdx.isBefore);
    return found.keys();
}

/// `members`, each after those that it needs. Of a circle, the first one comes last.
fn inOrder(arena: Allocator, members: []const Member) error{OutOfMemory}![]const Member {
    var sorted: std.ArrayList(Member) = try .initCapacity(arena, members.len);
    const is_seen = try arena.alloc(bool, members.len);
    @memset(is_seen, false);
    for (0..members.len) |index| visit(members, index, is_seen, &sorted);
    return sorted.items;
}

fn visit(
    members: []const Member,
    index: usize,
    is_seen: []bool,
    sorted: *std.ArrayList(Member),
) void {
    if (is_seen[index]) return;
    is_seen[index] = true;
    for (members[index].needs) |need| {
        if (find(members, need)) |other| visit(members, other, is_seen, sorted);
    }
    sorted.appendAssumeCapacity(members[index]);
}

fn find(members: []const Member, folder: Text) ?usize {
    for (members, 0..) |member, index| if (std.mem.eql(u8, member.folder, folder)) return index;
    return null;
}

/// Marks those of `members` that have a file which is not as in `base`, a commit or a branch. If
/// git can't tell, says so and returns null.
pub fn markChanged(
    io: Io,
    arena: Allocator,
    members: []const Member,
    base: Text,
    command: Text,
    use_color: bool,
    ew: *Io.Writer,
) !?[]bool {
    const marks = try arena.alloc(bool, members.len);
    @memset(marks, false);
    const files = affected.changedFiles(io, arena, base, ".") catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {
            try explainBase(command, base, err, use_color, ew);
            return null;
        },
    };
    for (files) |file| if (ownerOf(members, file)) |index| {
        marks[index] = true;
    };
    return marks;
}

/// Says why `place`, a command or a repository, can't tell what has changed since `base`.
pub fn explainBase(place: Text, base: Text, err: anytype, use_color: bool, ew: *Io.Writer) !void {
    const text = "{s}: can't tell what has changed since {s}";
    try color.printError(ew, use_color, text, .{ place, base });
    switch (err) {
        error.GitDiffFailed => {
            const hint = "Is this a repository of git, and is {s} a commit or a branch in it?";
            try ew.print("\n\n  Hint: " ++ hint ++ "\n", .{base});
        },
        else => try ew.print(": {t}\n", .{err}),
    }
}

/// The member with this file in its folder. If one is in the folder of another, the inner one.
fn ownerOf(members: []const Member, file: Text) ?usize {
    var best: ?usize = null;
    for (members, 0..) |member, index| {
        const folder = std.mem.trimEnd(u8, member.folder, std.fs.path.sep_str);
        const rest = std.mem.cutPrefix(u8, file, folder) orelse continue;
        if (rest.len == 0 or !std.fs.path.isSep(rest[0])) continue;
        const is_better = if (best) |other| folder.len > members[other].folder.len else true;
        if (is_better) best = index;
    }
    return best;
}

/// Marks also those that need a marked one, or need one that does.
pub fn markDependents(members: []const Member, marks: []bool) void {
    var is_done = false;
    while (!is_done) {
        is_done = true;
        for (members, marks) |member, *mark| for (member.needs) |need| {
            const index = find(members, need) orelse continue;
            if (mark.* or !marks[index]) continue;
            mark.* = true;
            is_done = false;
        };
    }
}

/// Marks also those that a marked one needs, and what these need.
pub fn markNeeded(members: []const Member, marks: []bool) void {
    var is_done = false;
    while (!is_done) {
        is_done = true;
        for (members, marks) |member, mark| for (member.needs) |need| {
            const index = find(members, need) orelse continue;
            if (!mark or marks[index]) continue;
            marks[index] = true;
            is_done = false;
        };
    }
}

const sep = std.fs.path.sep_str;

test "inOrder and the marks: what needs what" {
    const T = struct {
        fn expect(members: []const Member, marks: []const bool, folders: Texts) !void {
            var index: usize = 0;
            for (members, marks) |member, mark| if (mark) {
                try std.testing.expect(index < folders.len);
                try std.testing.expectEqualStrings(folders[index], member.folder);
                index += 1;
            };
            try std.testing.expectEqual(folders.len, index);
        }
    };
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const members = try inOrder(arena_state.allocator(), &.{
        .{ .folder = "app", .needs = &.{ "web", "core" } },
        .{ .folder = "core" },
        .{ .folder = "left", .needs = &.{"right"} },
        .{ .folder = "right", .needs = &.{ "left", "nothing" } },
        .{ .folder = "web", .needs = &.{"core"} },
    });
    const all: Texts = &.{ "core", "web", "app", "right", "left" };
    try T.expect(members, &@as([5]bool, @splat(true)), all);

    var marks: [5]bool = .{ true, false, false, false, false };
    markDependents(members, &marks);
    try T.expect(members, &marks, &.{ "core", "web", "app" });
    marks = .{ false, true, false, false, false };
    markNeeded(members, &marks);
    try T.expect(members, &marks, &.{ "core", "web" });
    marks = .{ false, false, false, false, true };
    markNeeded(members, &marks);
    try T.expect(members, &marks, &.{ "right", "left" });
    markDependents(members, &marks);
    try T.expect(members, &marks, &.{ "right", "left" });
}

test ownerOf {
    const members = [_]Member{
        .{ .folder = "a" },
        .{ .folder = "a" ++ sep ++ "b" },
        .{ .folder = "a" ++ sep ++ "b" ++ sep ++ "c" },
    };
    const Case = struct { Text, ?usize };
    for ([_]Case{
        .{ "a" ++ sep ++ "x", 0 },
        .{ "a" ++ sep ++ "bc", 0 },
        .{ "a" ++ sep ++ "b" ++ sep ++ "x", 1 },
        .{ "a" ++ sep ++ "b" ++ sep ++ "c" ++ sep ++ "d" ++ sep ++ "x", 2 },
        .{ "a", null },
        .{ "ab" ++ sep ++ "x", null },
        .{ "x", null },
    }) |case| try std.testing.expectEqual(case[1], ownerOf(&members, case[0]));
}
