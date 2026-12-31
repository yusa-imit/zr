//! Reads a zr.toml with the files that it includes and the workspace above it, and makes the
//! configuration that the commands work with.

const std = @import("std");
const env_file = @import("env_file.zig");
const owned = @import("owned.zig");
const fs_util = @import("../util/fs_util.zig");
const task_env = @import("task_env.zig");
pub const types = @import("types.zig");
pub const Config = types.Config;
pub const Task = types.Task;
pub const Stage = types.Stage;
pub const Workflow = types.Workflow;
pub const Profile = types.Profile;
pub const ProfileTaskOverride = types.ProfileTaskOverride;
pub const MatrixDim = types.MatrixDim;
pub const Workspace = types.Workspace;
pub const TaskHook = types.TaskHook;
pub const HookPoint = types.HookPoint;
pub const HookFailureStrategy = types.HookFailureStrategy;
pub const parseDurationMs = types.parseDurationMs;
const parser = @import("parser.zig");
pub const parseToml = parser.parseToml;

const file_size_max = 1024 * 1024;

/// Which of the profiles in a file counts.
pub const ProfileChoice = union(enum) {
    none,
    /// The one that `default_profile` in the settings names, if there is one.
    default,
    name: []const u8,
};

/// `load` without a profile.
pub fn loadFromFile(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !Config {
    return load(io, gpa, path, .none);
}

/// The configuration in the file at `path` and in those that it includes, with what the workspace
/// above it shares. Logs what is wrong with a file, and where.
pub fn load(
    io: std.Io,
    gpa: std.mem.Allocator,
    path: []const u8,
    profile: ProfileChoice,
) !Config {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var own: Reader = .{ .io = io, .gpa = gpa, .arena = arena.allocator() };
    defer own.deinit();
    const place = try fs_util.realpathAlloc(io, std.Io.Dir.cwd(), arena.allocator(), path);
    try own.read(path, place, null, null);

    var above: Reader = .{ .io = io, .gpa = gpa, .arena = arena.allocator() };
    defer above.deinit();
    if (!own.hasMembers()) try above.readWorkspaceAbove(place);

    var problem: parser.Diagnostics = undefined;
    const files = own.sources.items;
    var config = parser.build(io, gpa, files, above.sources.items, &problem) catch |err|
        return logged(err, path, &problem);
    errdefer config.deinit();

    // Its variables belong to the tasks as their own ones do.
    switch (profile) {
        .none => {},
        .default => if (config.settings.default_profile) |name| try config.applyProfile(name),
        .name => |name| try config.applyProfile(name),
    }
    if (config.load_dotenv) {
        // What a member does not say, its workspace can.
        const has_workspace = above.sources.items.len > 0;
        const own_folder = std.fs.path.dirname(path) orelse ".";
        const all = [_]?[]const u8{ if (has_workspace) above.folder else null, own_folder };
        try takeDotenv(io, gpa, &config, &all);
    }
    try settleFolders(gpa, &config, path);
    return config;
}

/// The members of its workspace that the one with the settings at `path` needs. It has none if they
/// can't be read, which is said when they have something to do.
pub fn dependenciesIn(
    io: std.Io,
    arena: std.mem.Allocator,
    path: []const u8,
) error{OutOfMemory}![]const []const u8 {
    var own: Reader = .{ .io = io, .gpa = arena, .arena = arena, .is_quiet = true };
    own.read(path, path, null, null) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return &.{},
    };
    for (own.sources.items) |source| {
        if (source.file.workspace) |workspace| return workspace.dependencies;
    }
    return &.{};
}

/// Logs what is wrong with the file at `path`, and returns `err`.
fn logged(err: parser.Error, path: []const u8, problem: *const parser.Diagnostics) parser.Error {
    switch (err) {
        error.OutOfMemory => {},
        else => if (problem.line > 0) {
            std.log.err("{s}:{f}", .{ path, problem.* });
        } else std.log.err("{s}: {s}", .{ path, problem.message() }),
    }
    return err;
}

/// Reads a file and those that it includes.
const Reader = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    /// For the sources and the paths.
    arena: std.mem.Allocator,
    /// Each file once, and before all that it includes. The one that counts more is first.
    sources: std.ArrayList(*parser.Source) = .empty,
    /// The absolute paths of `sources`.
    places: std.StringHashMapUnmanaged(void) = .empty,
    /// Where the workspace is, once `readWorkspaceAbove` has found one.
    folder: []const u8 = "",
    /// Whether to say nothing about what is wrong.
    is_quiet: bool = false,

    /// A file that is being read, and the one that includes it.
    const Step = struct {
        place: []const u8,
        name: ?[]const u8,
        by: ?*const Step,

        fn shown(step: *const Step) []const u8 {
            return step.name orelse std.fs.path.basename(step.place);
        }
    };

    fn deinit(self: *Reader) void {
        for (self.sources.items) |source| source.deinit();
    }

    /// Reads the file at `path`. `place` is its absolute path, and `name` what to call it beside
    /// its tasks.
    fn read(
        self: *Reader,
        path: []const u8,
        place: []const u8,
        name: ?[]const u8,
        by: ?*const Step,
    ) !void {
        var step = by;
        while (step) |at| : (step = at.by) {
            if (!std.mem.eql(u8, at.place, place)) continue;
            if (!self.is_quiet) try logCircle(self.arena, at, by.?);
            return error.CircularImport;
        }
        // Two files may include the same one.
        if (self.places.contains(place)) return;
        try self.places.put(self.arena, place, {});

        const file = try std.Io.Dir.cwd().openFile(self.io, path, .{});
        defer file.close(self.io);
        const text = try fs_util.readToEndAlloc(self.io, file, self.arena, file_size_max);
        const source = try self.arena.create(parser.Source);
        var problem: parser.Diagnostics = undefined;
        source.init(self.gpa, text, &problem) catch |err|
            return if (self.is_quiet) err else logged(err, path, &problem);
        errdefer source.deinit();
        source.name = name;

        // Those that it includes come after it, and the first of them before the others. The last
        // one is read first, so that this is so for each file, also if several include the same.
        const here: Step = .{ .place = place, .name = name, .by = by };
        for ([_][]const []const u8{ source.file.imports.files, source.file.include }) |includes| {
            var rest = includes;
            while (rest.len > 0) : (rest.len -= 1) {
                try self.readIncluded(path, rest[rest.len - 1], &here);
            }
        }
        try self.sources.insert(self.arena, 0, source);
    }

    /// Says that `first` includes itself. `last` is the file that does it, maybe `first` as well.
    fn logCircle(arena: std.mem.Allocator, first: *const Step, last: *const Step) !void {
        var text = first.shown();
        var step = last;
        while (step != first) : (step = step.by.?) {
            text = try std.mem.concat(arena, u8, &.{ step.shown(), " → ", text });
        }
        const name = first.shown();
        std.log.err("{s}: the file includes itself: {s} → {s}", .{ name, name, text });
    }

    /// Reads a file that the one at `path` includes. An `include` begins at the folder of `path`.
    fn readIncluded(
        self: *Reader,
        path: []const u8,
        include: []const u8,
        by: *const Step,
    ) anyerror!void {
        const folder = std.fs.path.dirname(path) orelse "";
        const is_absolute = std.fs.path.isAbsolute(include);
        const parts = [_][]const u8{ folder, include };
        const target = try std.fs.path.join(self.arena, if (is_absolute) parts[1..] else &parts);
        const cwd = std.Io.Dir.cwd();
        const place = fs_util.realpathAlloc(self.io, cwd, self.arena, target) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                const wrong = "{s}: cannot include \"{s}\": {t}";
                if (!self.is_quiet) std.log.err(wrong, .{ path, include, err });
                return error.IncludeNotRead;
            },
        };
        // Its path from the folder of the first file.
        const before = std.fs.path.dirname(by.name orelse "") orelse "";
        const name = try std.fs.path.resolve(self.arena, &.{ before, include });
        try self.read(target, place, name, by);
    }

    /// Whether the files are those of a workspace. A member can have a `workspace` too, for what it
    /// depends on.
    fn hasMembers(self: *const Reader) bool {
        for (self.sources.items) |source| {
            const workspace = source.file.workspace orelse continue;
            if (workspace.members.len > 0) return true;
        }
        return false;
    }

    /// Reads the nearest zr.toml above the one at `place` that has a workspace. A file above that
    /// cannot be read is no error, because it need not have to do with the one at `place`.
    fn readWorkspaceAbove(self: *Reader, place: []const u8) error{OutOfMemory}!void {
        var folder = std.fs.path.dirname(place) orelse return;
        // Each pass makes `folder` shorter.
        for (0..place.len) |_| {
            folder = std.fs.path.dirname(folder) orelse return;
            const path = try std.fs.path.join(self.arena, &.{ folder, "zr.toml" });
            std.Io.Dir.cwd().access(self.io, path, .{}) catch continue;
            const is_read = if (self.read(path, path, null, null)) true else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => false,
            };
            if (is_read and self.hasMembers()) {
                self.folder = folder;
                return;
            }
            self.deinit();
            self.sources.clearRetainingCapacity();
            self.places.clearRetainingCapacity();
        }
    }
};

/// Gives a member the tasks that its workspace shares. `load` has done so if the member is in a
/// folder below it, and not beside it.
pub fn takeSharedTasks(member: *Config, workspace: *const types.Workspace) !void {
    var shared = workspace.shared_tasks.valueIterator();
    while (shared.next()) |task| {
        if (member.tasks.contains(task.name)) continue;
        var own = task.*;
        own.inherited = true;
        try member.putTask(own);
    }
}

/// Gives each task the variables in the `.env` of each of `folders` that has one.
fn takeDotenv(
    io: std.Io,
    gpa: std.mem.Allocator,
    config: *Config,
    folders: []const ?[]const u8,
) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var all: std.ArrayList([2][]const u8) = .empty;
    for (folders) |given| {
        const path = try std.fs.path.join(arena, &.{ given orelse continue, ".env" });
        const pairs = env_file.read(io, arena, path) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            // Python makes a folder with this name.
            error.FileNotFound, error.IsDir => continue,
            else => {
                std.log.warn("{s}: {t}", .{ path, err });
                continue;
            },
        };
        try all.appendSlice(arena, pairs);
    }
    var tasks = config.tasks.valueIterator();
    while (tasks.next()) |task| {
        const own = try owned.copy(gpa, @as([]const [2][]const u8, all.items));
        owned.free(gpa, task.dotenv);
        task.dotenv = own;
    }
}

/// Puts the values of variables in place of `${NAME}` in the `cwd` of each task. In `env` that has
/// to wait for the run, which can add some. The shell does it in `cmd`, where a variable can be one
/// of the command itself.
fn settleFolders(gpa: std.mem.Allocator, config: *Config, path: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var tasks = config.tasks.valueIterator();
    while (tasks.next()) |task| {
        var problem: task_env.Problem = .{};
        const settled = task_env.settleFolder(arena.allocator(), task, &problem) catch |err| {
            const text = "{s}: tasks.{s}: the value of {s} needs itself";
            switch (err) {
                error.OutOfMemory => {},
                error.CircularReference => {
                    std.log.err(text, .{ path, task.name, problem.variable });
                },
            }
            return err;
        };
        const cwd = try owned.copy(gpa, settled);
        owned.free(gpa, task.cwd);
        task.cwd = cwd;
    }
}

test "parseDurationMs: various units" {
    try std.testing.expectEqual(@as(?u64, 500), parseDurationMs("500ms"));
    try std.testing.expectEqual(@as(?u64, 30_000), parseDurationMs("30s"));
    try std.testing.expectEqual(@as(?u64, 5 * 60_000), parseDurationMs("5m"));
    try std.testing.expectEqual(@as(?u64, 2 * 3_600_000), parseDurationMs("2h"));
    try std.testing.expectEqual(@as(?u64, null), parseDurationMs(""));
    try std.testing.expectEqual(@as(?u64, null), parseDurationMs("xyz"));
}

test "resolveMixins: mixin env parsed from array-of-pairs syntax is applied to task" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const toml =
        \\[mixins.parent_env]
        \\env = [["A", "parent_a"]]
        \\
        \\[tasks.test]
        \\cmd = "echo A=$A"
        \\mixins = ["parent_env"]
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = toml });
    const path = try tmp.dir.realPathFileAlloc(io, "zr.toml", allocator);
    defer allocator.free(path);

    var config = try loadFromFile(io, allocator, path);
    defer config.deinit();

    const mixin = config.mixins.get("parent_env").?;
    try std.testing.expectEqual(@as(usize, 1), mixin.env.len);
    try std.testing.expectEqualStrings("A", mixin.env[0][0]);
    try std.testing.expectEqualStrings("parent_a", mixin.env[0][1]);

    const task = config.tasks.get("test").?;
    try std.testing.expectEqual(@as(usize, 1), task.env.len);
    try std.testing.expectEqualStrings("A", task.env[0][0]);
    try std.testing.expectEqualStrings("parent_a", task.env[0][1]);
}
