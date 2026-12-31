//! Reads a zr.toml with the files that it includes and the workspace above it, and makes the
//! configuration that the commands work with.

const std = @import("std");
const owned = @import("owned.zig");
const fs_util = @import("../util/fs_util.zig");
pub const types = @import("types.zig");
pub const Config = types.Config;
pub const Task = types.Task;
pub const Stage = types.Stage;
pub const Workflow = types.Workflow;
pub const Profile = types.Profile;
pub const ProfileTaskOverride = types.ProfileTaskOverride;
pub const MatrixDim = types.MatrixDim;
pub const Workspace = types.Workspace;
pub const RemoteCacheConfig = types.RemoteCacheConfig;
pub const TaskHook = types.TaskHook;
pub const HookPoint = types.HookPoint;
pub const HookFailureStrategy = types.HookFailureStrategy;
pub const parseDurationMs = types.parseDurationMs;
const parser = @import("parser.zig");
pub const parseToml = parser.parseToml;

const file_size_max = 1024 * 1024;

/// The configuration in the file at `path` and in those that it includes, with what the workspace
/// above it shares. Logs what is wrong with a file, and where.
pub fn loadFromFile(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !Config {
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

    var tasks = config.tasks.valueIterator();
    while (tasks.next()) |task| task.env_explicit_count = task.env.len;
    if (config.load_dotenv) {
        try loadDotenvIntoConfig(io, gpa, &config, std.fs.path.dirname(path) orelse ".");
        // What a member does not say, its workspace can.
        if (above.sources.items.len > 0) try loadDotenvIntoConfig(io, gpa, &config, above.folder);
    }
    try applyVariableSubstitution(gpa, &config);
    try validateTaskAliases(gpa, &config);
    return config;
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
    /// Each file once, before those that it includes. The one that counts more is first.
    sources: std.ArrayList(*parser.Source) = .empty,
    /// The absolute paths of `sources`.
    places: std.StringHashMapUnmanaged(void) = .empty,
    /// Where the workspace is, once `readWorkspaceAbove` has found one.
    folder: []const u8 = "",

    /// A file that is being read, and the one that includes it.
    const Step = struct { place: []const u8, by: ?*const Step };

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
            if (std.mem.eql(u8, at.place, place)) return error.CircularImport;
        }
        // Two files may include the same one.
        if (self.places.contains(place)) return;
        try self.places.put(self.arena, place, {});

        const file = try std.Io.Dir.cwd().openFile(self.io, path, .{});
        defer file.close(self.io);
        const text = try fs_util.readToEndAlloc(self.io, file, self.arena, file_size_max);
        const source = try self.arena.create(parser.Source);
        try self.sources.ensureUnusedCapacity(self.arena, 1);
        var problem: parser.Diagnostics = undefined;
        source.init(self.gpa, text, &problem) catch |err| return logged(err, path, &problem);
        source.name = name;
        self.sources.appendAssumeCapacity(source);

        const here: Step = .{ .place = place, .by = by };
        for ([_][]const []const u8{ source.file.include, source.file.imports.files }) |includes| {
            for (includes) |include| try self.readIncluded(path, include, &here);
        }
    }

    /// Reads a file that the one at `path` includes. An `include` begins at the folder of `path`.
    fn readIncluded(
        self: *Reader,
        path: []const u8,
        include: []const u8,
        by: *const Step,
    ) anyerror!void {
        const folder = std.fs.path.dirname(path) orelse ".";
        const is_absolute = std.fs.path.isAbsolute(include);
        const parts = [_][]const u8{ folder, include };
        const target = try std.fs.path.join(self.arena, if (is_absolute) parts[1..] else &parts);
        const cwd = std.Io.Dir.cwd();
        const place = fs_util.realpathAlloc(self.io, cwd, self.arena, target) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std.log.err("{s}: cannot include \"{s}\": {t}", .{ path, include, err });
                return error.IncludeNotRead;
            },
        };
        try self.read(target, place, std.fs.path.basename(include), by);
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

/// Merge workspace shared tasks into a member config (v1.114.0).
/// Shared tasks are inherited unless the member defines a task with the same name (override).
/// Call this after loading both workspace root and member configs.
/// Deep-copies all shared tasks and adds them to member config.
/// Uses task_copy.name as the HashMap key (no separate dupe needed).
pub fn inheritWorkspaceSharedTasks(
    allocator: std.mem.Allocator,
    member_config: *Config,
    workspace_config: *const Config,
) !void {
    // If workspace has no shared tasks, nothing to inherit
    if (workspace_config.workspace == null) return;
    const workspace = workspace_config.workspace.?;

    // Iterate over workspace shared tasks
    var shared_it = workspace.shared_tasks.iterator();
    while (shared_it.next()) |entry| {
        const task_name = entry.key_ptr.*;
        const shared_task = entry.value_ptr.*;

        // Skip if member already defines this task (member overrides workspace)
        if (member_config.tasks.contains(task_name)) {
            continue;
        }

        // Deep copy the shared task into member's task map
        // The copy has all fields including name, so we reuse task_copy.name as HashMap key
        var task_copy = try owned.copy(allocator, shared_task);
        errdefer task_copy.deinit(allocator);

        // Mark as inherited for display in `zr list`
        task_copy.inherited = true;

        // Use task_copy.name as the HashMap key (same allocation as task.name)
        // This avoids double-duping the task name and prevents leaks
        try member_config.tasks.put(task_copy.name, task_copy);
    }
}

/// Adds the variables in the `.env` of `folder`, if there is one, to those that a task has already.
fn loadDotenvIntoConfig(
    io: std.Io,
    allocator: std.mem.Allocator,
    config: *Config,
    folder: []const u8,
) !void {
    const dotenv_mod = @import("dotenv.zig");

    const path = try std.fs.path.join(allocator, &.{ folder, ".env" });
    defer allocator.free(path);
    const dotenv_file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dotenv_file.close(io);

    const dotenv_content = fs_util.readToEndAlloc(io, dotenv_file, allocator, 1024 * 1024) catch {
        // If read fails, just skip .env loading
        return;
    };
    defer allocator.free(dotenv_content);

    var env_map = dotenv_mod.parseDotenv(allocator, dotenv_content) catch {
        // If parse fails, skip .env loading (malformed .env)
        return;
    };
    defer dotenv_mod.deinitDotenv(&env_map, allocator);

    // Merge .env variables into all task environments
    var task_it = config.tasks.valueIterator();
    while (task_it.next()) |task_ptr| {
        try mergeEnvIntoTask(allocator, task_ptr, &env_map);
    }
}

/// Puts the values of variables in place of `${VAR}` in the `cmd`, the `cwd` and the values of `env`
/// of each task: those of its own `env` or else of the environment of zr.
pub fn applyVariableSubstitution(gpa: std.mem.Allocator, config: *Config) !void {
    const substitute = @import("varsubst.zig").substitute;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var tasks = config.tasks.valueIterator();
    while (tasks.next()) |task| {
        var variables: std.StringHashMap([]const u8) = .init(arena.allocator());
        for (task.env) |pair| try variables.put(pair[0], pair[1]);

        const cmd = try substitute(gpa, task.cmd, &variables);
        gpa.free(task.cmd);
        task.cmd = cmd;
        if (task.cwd) |old| {
            const cwd = try substitute(gpa, old, &variables);
            gpa.free(old);
            task.cwd = cwd;
        }
        // `variables` has the old values until all are done.
        const pairs = try arena.allocator().dupe([2][]const u8, task.env);
        for (pairs) |*pair| pair[1] = try substitute(arena.allocator(), pair[1], &variables);
        const env = try owned.copy(gpa, @as([]const [2][]const u8, pairs));
        owned.free(gpa, task.env);
        task.env = env;
    }
}

/// Merge environment variables from .env into a task's env.
/// Task-specific env takes precedence over .env values.
fn mergeEnvIntoTask(allocator: std.mem.Allocator, task: *Task, env_map: *std.StringHashMap([]const u8)) !void {
    // Build set of existing keys in task.env
    var existing_keys = std.StringHashMap(void).init(allocator);
    defer existing_keys.deinit();

    for (task.env) |kv| {
        try existing_keys.put(kv[0], {});
    }

    // Count new keys from .env that aren't in task.env
    var new_count: usize = 0;
    var env_it = env_map.iterator();
    while (env_it.next()) |entry| {
        if (!existing_keys.contains(entry.key_ptr.*)) {
            new_count += 1;
        }
    }

    if (new_count == 0) return; // No new keys to add

    // Allocate new env array with space for existing + new
    const new_env = try allocator.alloc([2][]const u8, task.env.len + new_count);

    // Copy existing env
    @memcpy(new_env[0..task.env.len], task.env);

    // Free old env array (but not the strings, they're still referenced)
    if (task.env.len > 0) allocator.free(task.env);

    // Add new keys from .env
    var idx = task.env.len;
    env_it = env_map.iterator();
    while (env_it.next()) |entry| {
        if (!existing_keys.contains(entry.key_ptr.*)) {
            new_env[idx] = .{
                try allocator.dupe(u8, entry.key_ptr.*),
                try allocator.dupe(u8, entry.value_ptr.*),
            };
            idx += 1;
        }
    }

    task.env = new_env;
}

/// Discover workspace members from a glob pattern.
/// Returns owned slice of discovered member paths.
pub fn discoverWorkspaceMembers(
    io: std.Io,
    allocator: std.mem.Allocator,
    pattern: []const u8,
) ![][]const u8 {
    const glob_mod = @import("../util/glob.zig");

    var members = std.ArrayList([]const u8).empty;
    errdefer {
        for (members.items) |m| allocator.free(m);
        members.deinit(allocator);
    }

    // Build pattern for finding zr.toml files in member directories
    var pattern_buf: [std.fs.max_path_bytes]u8 = undefined;
    const toml_pattern = try std.fmt.bufPrint(&pattern_buf, "{s}/zr.toml", .{pattern});

    // Use glob to find matching zr.toml files
    const cwd = std.Io.Dir.cwd();
    const matches = try glob_mod.find(io, allocator, cwd, toml_pattern);
    defer {
        for (matches) |m| allocator.free(m);
        allocator.free(matches);
    }

    // Extract directory paths from zr.toml paths
    for (matches) |match_path| {
        // Remove "/zr.toml" suffix to get member directory
        if (std.mem.endsWith(u8, match_path, "/zr.toml")) {
            const dir_path = match_path[0 .. match_path.len - "/zr.toml".len];
            const owned_path = try allocator.dupe(u8, dir_path);
            try members.append(allocator, owned_path);
        }
    }

    return members.toOwnedSlice(allocator);
}

test "parseDurationMs: various units" {
    try std.testing.expectEqual(@as(?u64, 500), parseDurationMs("500ms"));
    try std.testing.expectEqual(@as(?u64, 30_000), parseDurationMs("30s"));
    try std.testing.expectEqual(@as(?u64, 5 * 60_000), parseDurationMs("5m"));
    try std.testing.expectEqual(@as(?u64, 2 * 3_600_000), parseDurationMs("2h"));
    try std.testing.expectEqual(@as(?u64, null), parseDurationMs(""));
    try std.testing.expectEqual(@as(?u64, null), parseDurationMs("xyz"));
}

test "putTask: environment" {
    const allocator = std.testing.allocator;

    var config = Config.init(allocator);
    defer config.deinit();

    const env_pairs = [_][2][]const u8{
        .{ "MY_VAR", "hello" },
        .{ "OTHER", "world" },
    };
    try config.putTask(.{ .name = "env-task", .cmd = "echo $MY_VAR", .env = &env_pairs });

    const task = config.tasks.get("env-task").?;
    try std.testing.expectEqual(@as(usize, 2), task.env.len);
    try std.testing.expectEqualStrings("MY_VAR", task.env[0][0]);
    try std.testing.expectEqualStrings("hello", task.env[0][1]);
    try std.testing.expectEqualStrings("OTHER", task.env[1][0]);
    try std.testing.expectEqualStrings("world", task.env[1][1]);
}

test "putTask: retries" {
    const allocator = std.testing.allocator;

    var config = Config.init(allocator);
    defer config.deinit();

    try config.putTask(.{
        .name = "retry-task",
        .cmd = "flaky.sh",
        .retry_max = 3,
        .retry_delay_ms = 500,
        .retry_backoff = true,
    });

    const task = config.tasks.get("retry-task").?;
    try std.testing.expectEqual(@as(u32, 3), task.retry_max);
    try std.testing.expectEqual(@as(u64, 500), task.retry_delay_ms);
    try std.testing.expect(task.retry_backoff);
}

test "task defaults: retry fields are zero/false by default" {
    const allocator = std.testing.allocator;

    var config = Config.init(allocator);
    defer config.deinit();

    try config.addTask("plain", "echo hi", null, null, &[_][]const u8{});

    const task = config.tasks.get("plain").?;
    try std.testing.expectEqual(@as(u32, 0), task.retry_max);
    try std.testing.expectEqual(@as(u64, 0), task.retry_delay_ms);
    try std.testing.expect(!task.retry_backoff);
}

test "putTask: condition" {
    const allocator = std.testing.allocator;

    var config = Config.init(allocator);
    defer config.deinit();

    try config.putTask(.{ .name = "cond-task", .cmd = "echo hi", .condition = "true" });
    const task = config.tasks.get("cond-task").?;
    try std.testing.expect(task.condition != null);
    try std.testing.expectEqualStrings("true", task.condition.?);
}

test "task defaults: condition is null by default" {
    const allocator = std.testing.allocator;

    var config = Config.init(allocator);
    defer config.deinit();

    try config.addTask("no-cond", "echo hi", null, null, &[_][]const u8{});
    const task = config.tasks.get("no-cond").?;
    try std.testing.expect(task.condition == null);
}

/// Validate task aliases for conflicts (v1.72.0).
/// Checks that no alias conflicts with:
/// - An existing task name
/// - Another alias in the same task
/// - An alias in a different task
fn validateTaskAliases(allocator: std.mem.Allocator, config: *Config) !void {
    // Build a map of all task names and aliases
    var name_map = std.StringHashMap([]const u8).init(allocator);
    defer name_map.deinit();

    // First pass: register all task names
    var task_it = config.tasks.iterator();
    while (task_it.next()) |entry| {
        const task_name = entry.key_ptr.*;
        try name_map.put(task_name, task_name);
    }

    // Second pass: check aliases for conflicts
    task_it = config.tasks.iterator();
    while (task_it.next()) |entry| {
        const task_name = entry.key_ptr.*;
        const task = entry.value_ptr;

        if (task.aliases.len == 0) continue;

        // Check each alias
        for (task.aliases) |alias| {
            // Check if alias conflicts with a task name
            if (name_map.get(alias)) |conflicting_task| {
                std.debug.print("error: Alias '{s}' in task '{s}' conflicts with existing task '{s}'\n", .{ alias, task_name, conflicting_task });
                return error.AliasConflict;
            }

            // Check if alias already used by this validation pass (duplicate within task or across tasks)
            if (name_map.contains(alias)) {
                const existing_owner = name_map.get(alias).?;
                std.debug.print("error: Alias '{s}' in task '{s}' conflicts with alias in task '{s}'\n", .{ alias, task_name, existing_owner });
                return error.AliasConflict;
            }

            // Register this alias
            try name_map.put(alias, task_name);
        }
    }
}

test "validateTaskAliases: no conflicts with valid aliases" {
    const allocator = std.testing.allocator;

    var config = Config.init(allocator);
    defer config.deinit();

    // Task with aliases that don't conflict
    try config.addTask("build", "zig build", null, null, &[_][]const u8{});
    var build_task = config.tasks.getPtr("build").?;
    var build_aliases = std.ArrayList([]const u8).empty;
    defer build_aliases.deinit(allocator);
    try build_aliases.append(allocator, try allocator.dupe(u8, "b"));
    try build_aliases.append(allocator, try allocator.dupe(u8, "compile"));
    build_task.aliases = try build_aliases.toOwnedSlice(allocator);

    try config.addTask("test", "zig build test", null, null, &[_][]const u8{});
    var test_task = config.tasks.getPtr("test").?;
    var test_aliases = std.ArrayList([]const u8).empty;
    defer test_aliases.deinit(allocator);
    try test_aliases.append(allocator, try allocator.dupe(u8, "t"));
    try test_aliases.append(allocator, try allocator.dupe(u8, "check"));
    test_task.aliases = try test_aliases.toOwnedSlice(allocator);

    // Should not error
    try validateTaskAliases(allocator, &config);
}

test "validateTaskAliases: alias conflicts with task name" {
    const allocator = std.testing.allocator;

    var config = Config.init(allocator);
    defer config.deinit();

    try config.addTask("build", "zig build", null, null, &[_][]const u8{});
    try config.addTask("test", "zig build test", null, null, &[_][]const u8{});

    // Alias "test" conflicts with task name "test"
    var build_task = config.tasks.getPtr("build").?;
    var aliases = std.ArrayList([]const u8).empty;
    defer aliases.deinit(allocator);
    try aliases.append(allocator, try allocator.dupe(u8, "test"));
    build_task.aliases = try aliases.toOwnedSlice(allocator);

    const result = validateTaskAliases(allocator, &config);
    try std.testing.expectError(error.AliasConflict, result);
}

test "validateTaskAliases: duplicate alias across tasks" {
    const allocator = std.testing.allocator;

    var config = Config.init(allocator);
    defer config.deinit();

    try config.addTask("build", "zig build", null, null, &[_][]const u8{});
    var build_task = config.tasks.getPtr("build").?;
    var build_aliases = std.ArrayList([]const u8).empty;
    defer build_aliases.deinit(allocator);
    try build_aliases.append(allocator, try allocator.dupe(u8, "b"));
    build_task.aliases = try build_aliases.toOwnedSlice(allocator);

    try config.addTask("benchmark", "zig build benchmark", null, null, &[_][]const u8{});
    var bench_task = config.tasks.getPtr("benchmark").?;
    var bench_aliases = std.ArrayList([]const u8).empty;
    defer bench_aliases.deinit(allocator);
    try bench_aliases.append(allocator, try allocator.dupe(u8, "b")); // duplicate!
    bench_task.aliases = try bench_aliases.toOwnedSlice(allocator);

    const result = validateTaskAliases(allocator, &config);
    try std.testing.expectError(error.AliasConflict, result);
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

/// Loads the file of a member and frees it.
fn loadMember(gpa: std.mem.Allocator, path: []const u8) !void {
    var config = try loadFromFile(std.testing.io, gpa, path);
    defer config.deinit();
    try std.testing.expect(config.tasks.get("lint").?.inherited);
    try std.testing.expectEqualStrings("tasks.toml", config.tasks.get("test").?.source_file.?);
}

test "loadFromFile: frees everything when there is no memory" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "member/ci");
    for ([_][2][]const u8{
        .{
            "zr.toml",
            \\[workspace]
            \\members = ["member"]
            \\[workspace.shared_tasks.lint]
            \\cmd = "echo lint"
            \\mixins = ["loud"]
            \\[mixins.loud]
            \\env = { LOUD = "1" }
            \\
        },
        .{
            "member/zr.toml",
            \\include = ["ci/tasks.toml"]
            \\[tasks.build]
            \\cmd = "echo ${LOUD}"
            \\mixins = ["loud"]
            \\
        },
        .{ "member/ci/tasks.toml", "[tasks.test]\ncmd = \"echo test\"\ntags = [\"ci\"]\n" },
    }) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    const path = try tmp.dir.realPathFileAlloc(io, "member/zr.toml", gpa);
    defer gpa.free(path);
    try loadMember(gpa, path);
    try std.testing.checkAllAllocationFailures(gpa, loadMember, .{path});
}
