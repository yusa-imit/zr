const std = @import("std");
const owned = @import("owned.zig");
const fs_util = @import("../util/fs_util.zig");
const stdx = @import("../stdx.zig");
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
const parser_mod = @import("parser.zig");
pub const parseToml = parser_mod.parseToml;

pub fn loadFromFile(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !Config {
    var visited_files = std.StringHashMap(void).init(allocator);
    defer {
        var it = visited_files.keyIterator();
        while (it.next()) |key| allocator.free(key.*);
        visited_files.deinit();
    }

    return loadFromFileInternal(io, allocator, path, &visited_files);
}

/// Find parent workspace config and apply shared tasks, mixins, and templates (v1.114.0, v1.115.0).
/// Walks up the directory tree from `config_dir` looking for a parent zr.toml
/// with a [workspace] section. If found, inherits shared tasks, mixins, and templates.
/// A missing, unreadable or non-workspace parent is not an error (the member simply inherits
/// nothing); running out of memory is, because it would leave the inheritance half applied.
fn findAndApplyParentWorkspace(
    io: std.Io,
    allocator: std.mem.Allocator,
    member_config: *Config,
    config_path: []const u8,
) error{OutOfMemory}!void {
    const config_dir = std.fs.path.dirname(config_path) orelse return;

    var current = try allocator.dupe(u8, config_dir);
    defer allocator.free(current);

    // Walk up directories. Each pass strictly shortens `current`, so the walk ends within
    // `config_dir.len` passes; the `for` bound makes that limit explicit.
    for (0..config_dir.len + 1) |_| {
        const parent = std.fs.path.dirname(current) orelse break;
        if (std.mem.eql(u8, parent, current)) break; // Reached root

        const parent_owned = try allocator.dupe(u8, parent);
        allocator.free(current);
        current = parent_owned;

        const parent_config_path = try std.fs.path.join(
            allocator,
            &[_][]const u8{ current, "zr.toml" },
        );
        defer allocator.free(parent_config_path);

        // Check if zr.toml exists in parent
        std.Io.Dir.cwd().access(io, parent_config_path, .{}) catch continue;

        // Try to load parent config
        var parent_config = loadFromFile(
            io,
            allocator,
            parent_config_path,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer parent_config.deinit();

        // Only use it if it has a workspace section with shared tasks
        if (parent_config.workspace == null) continue;
        if (parent_config.workspace.?.shared_tasks.count() == 0) break; // Workspace root found but no shared tasks

        // Apply shared tasks
        try inheritWorkspaceSharedTasks(allocator, member_config, &parent_config);
        // Apply workspace mixins and templates (v1.115.0)
        try inheritWorkspaceMixinsAndTemplates(allocator, member_config, &parent_config);
        break; // Only apply from immediate workspace root
    }
}

/// The configuration in the text of a file. Logs what is wrong with it, and where.
fn parseFile(io: std.Io, gpa: std.mem.Allocator, path: []const u8, text: []const u8) !Config {
    var problem: parser_mod.Diagnostics = undefined;
    return parser_mod.parse(io, gpa, text, &problem) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {
            if (problem.line > 0) {
                std.log.err("{s}:{f}", .{ path, problem });
            } else std.log.err("{s}: {s}", .{ path, problem.message() });
            return err;
        },
    };
}

fn loadFromFileInternal(io: std.Io, allocator: std.mem.Allocator, path: []const u8, visited: *std.StringHashMap(void)) !Config {
    // Get absolute path for cycle detection
    const abs_path = try fs_util.realpathAlloc(io, std.Io.Dir.cwd(), allocator, path);
    defer allocator.free(abs_path);

    // Check for circular imports
    if (visited.contains(abs_path)) {
        return error.CircularImport;
    }
    try visited.put(try allocator.dupe(u8, abs_path), {});

    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    const content = try fs_util.readToEndAlloc(io, file, allocator, 1024 * 1024);
    defer allocator.free(content);

    var config = try parseFile(io, allocator, path, content);
    errdefer config.deinit();

    // Process imports first (imported configs are merged before main config)
    if (config.imports.len > 0) {
        var import_error: ?anyerror = null;
        var loaded_imports = std.ArrayList(Config).empty;
        defer {
            for (loaded_imports.items) |*cfg| cfg.deinit();
            loaded_imports.deinit(allocator);
        }

        // Get directory of main config file for resolving relative paths
        const main_dir = std.fs.path.dirname(path) orelse ".";

        // Load each imported file
        for (config.imports) |import_rel_path| {
            // Absolute import paths are used as-is; relative paths are resolved
            // from the main config's directory. std.fs.path.join does not
            // special-case an absolute second component, so joining an
            // already-absolute import path with main_dir would silently
            // produce a bogus, nonexistent double path.
            const import_path = if (std.fs.path.isAbsolute(import_rel_path))
                try allocator.dupe(u8, import_rel_path)
            else
                try std.fs.path.join(allocator, &[_][]const u8{ main_dir, import_rel_path });
            defer allocator.free(import_path);

            // Load imported config recursively
            if (loadFromFileInternal(io, allocator, import_path, visited)) |imported_config| {
                try loaded_imports.append(allocator, imported_config);
            } else |err| {
                import_error = err;
                break;
            }
        }

        if (import_error) |err| {
            return err;
        }

        // Merge all loaded imports into main config (main config takes precedence)
        for (loaded_imports.items, 0..) |*imported_config, idx| {
            // Set source_file on tasks directly from this imported file (not from nested includes)
            const import_rel_path = config.imports[idx];
            const basename = std.fs.path.basename(import_rel_path);
            var task_it = imported_config.tasks.iterator();
            while (task_it.next()) |task_entry| {
                if (task_entry.value_ptr.source_file == null) {
                    task_entry.value_ptr.source_file = try allocator.dupe(u8, basename);
                }
            }
            try mergeConfigs(allocator, &config, imported_config);
        }
    }

    // Record explicit env count for each task before auto-dotenv merge (v1.114.0)
    {
        var count_it = config.tasks.valueIterator();
        while (count_it.next()) |task| {
            task.env_explicit_count = task.env.len;
        }
    }

    // Auto-load .env file if enabled (v1.55.0)
    if (config.load_dotenv) {
        try loadDotenvIntoConfig(io, allocator, &config);
    }

    // Apply variable substitution to all task fields (v1.55.0)
    try applyVariableSubstitution(allocator, &config);

    // Inherit workspace shared tasks, mixins, and templates from parent workspace root (v1.114.0, v1.115.0)
    // Call this BEFORE resolveMixins so that workspace mixins are available when resolving task mixins
    if (config.workspace == null) {
        try findAndApplyParentWorkspace(io, allocator, &config, abs_path);
    }

    // Resolve task mixins (v1.67.0) — apply mixin fields to tasks
    try resolveMixins(allocator, &config);

    // Validate task aliases (v1.72.0) — detect conflicts
    try validateTaskAliases(allocator, &config);

    return config;
}

/// Apply task mixins - compose mixin fields into tasks (v1.67.0).
/// Resolves nested mixins with DAG cycle detection.
/// Call this after parseToml(), before inheritWorkspaceSharedTasks().
pub fn resolveMixins(allocator: std.mem.Allocator, config: *Config) !void {
    // First pass: resolve nested mixins within each mixin (v1.115.0)
    // This ensures that when we apply a mixin to a task, all nested mixin fields are already included
    try resolveNestedMixins(allocator, config);

    // Second pass: apply resolved mixins to tasks
    var task_it = config.tasks.iterator();
    while (task_it.next()) |entry| {
        const task_name = entry.key_ptr.*;
        const task = entry.value_ptr;

        if (task.mixins.len == 0) continue;

        // Resolve mixins left-to-right
        for (task.mixins) |mixin_name| {
            // Validate mixin exists
            var mixin_it = config.mixins.iterator();
            var found_mixin: ?*types.Mixin = null;
            while (mixin_it.next()) |mentry| {
                if (std.mem.eql(u8, mentry.key_ptr.*, mixin_name)) {
                    found_mixin = mentry.value_ptr;
                    break;
                }
            }

            if (found_mixin == null) {
                std.debug.print("error: Mixin '{s}' referenced by task '{s}' not found\n", .{ mixin_name, task_name });
                return error.UndefinedMixin;
            }
            const mixin = found_mixin.?;

            // Check for circular dependencies (cycle detection)
            var visited = std.StringHashMap(void).init(allocator);
            defer {
                var vit = visited.iterator();
                while (vit.next()) |e| allocator.free(e.key_ptr.*);
                visited.deinit();
            }
            if (try detectMixinCycle(allocator, config, mixin_name, &visited)) {
                std.debug.print("error: Cyclic mixin reference detected involving '{s}'\n", .{mixin_name});
                return error.CircularMixin;
            }

            // Apply mixin fields to task
            try applyMixinToTask(allocator, task, mixin);
        }
    }
}

/// Resolve nested mixins within each mixin (v1.115.0).
/// Applies nested mixin fields to parent mixins so that when a mixin is applied to a task,
/// all accumulated fields from nested mixins are already included.
fn resolveNestedMixins(allocator: std.mem.Allocator, config: *Config) !void {
    var mixin_it = config.mixins.iterator();
    while (mixin_it.next()) |entry| {
        const mixin_name = entry.key_ptr.*;
        const mixin = entry.value_ptr;

        if (mixin.mixins.len == 0) continue;

        // Apply nested mixins left-to-right
        for (mixin.mixins) |nested_mixin_name| {
            // Validate nested mixin exists
            var nested_it = config.mixins.iterator();
            var found_nested_mixin: ?*types.Mixin = null;
            while (nested_it.next()) |nentry| {
                if (std.mem.eql(u8, nentry.key_ptr.*, nested_mixin_name)) {
                    found_nested_mixin = nentry.value_ptr;
                    break;
                }
            }

            if (found_nested_mixin == null) {
                std.debug.print("error: Nested mixin '{s}' referenced by mixin '{s}' not found\n", .{ nested_mixin_name, mixin_name });
                return error.UndefinedMixin;
            }

            const nested_mixin = found_nested_mixin.?;

            // Check for circular dependencies
            var visited = std.StringHashMap(void).init(allocator);
            defer {
                var vit = visited.iterator();
                while (vit.next()) |e| allocator.free(e.key_ptr.*);
                visited.deinit();
            }
            if (try detectMixinCycle(allocator, config, nested_mixin_name, &visited)) {
                std.debug.print("error: Cyclic mixin reference detected involving '{s}'\n", .{nested_mixin_name});
                return error.CircularMixin;
            }

            // Apply nested mixin fields to this mixin
            try applyMixinToMixin(allocator, mixin, nested_mixin);
        }
    }
}

/// Detect cyclic mixin dependencies using DFS (v1.67.0).
fn detectMixinCycle(
    allocator: std.mem.Allocator,
    config: *const Config,
    mixin_name: []const u8,
    visited: *std.StringHashMap(void),
) !bool {
    // Check if already visited (cycle detected)
    if (visited.contains(mixin_name)) {
        return true;
    }

    // Mark as visited. Ownership of the duped key belongs to `visited`;
    // the caller (resolveMixins) frees all entries once the DFS completes.
    try visited.put(try allocator.dupe(u8, mixin_name), {});

    // Get the mixin
    const mixin = config.mixins.get(mixin_name) orelse return false;

    // Check nested mixins
    for (mixin.mixins) |nested_name| {
        if (try detectMixinCycle(allocator, config, nested_name, visited)) {
            return true;
        }
    }

    return false;
}

/// Apply a single mixin's fields to a task (v1.67.0).
fn applyMixinToTask(allocator: std.mem.Allocator, task: *Task, mixin: *const types.Mixin) !void {
    // Merge env: task overrides mixin
    if (mixin.env.len > 0) {
        var merged_env = std.StringHashMap([]const u8).init(allocator);
        defer merged_env.deinit();

        // First, add mixin env to map
        for (mixin.env) |pair| {
            try merged_env.put(pair[0], pair[1]);
        }

        // Then overlay task env (overriding mixin values)
        for (task.env) |pair| {
            try merged_env.put(pair[0], pair[1]);
        }

        // Rebuild task.env from merged map
        if (merged_env.count() > task.env.len) {
            const new_env = try allocator.alloc([2][]const u8, merged_env.count());
            var idx: usize = 0;
            var it = merged_env.iterator();
            while (it.next()) |e| {
                new_env[idx][0] = try allocator.dupe(u8, e.key_ptr.*);
                new_env[idx][1] = try allocator.dupe(u8, e.value_ptr.*);
                idx += 1;
            }

            // Free old env
            for (task.env) |pair| {
                allocator.free(pair[0]);
                allocator.free(pair[1]);
            }
            if (task.env.len > 0) allocator.free(task.env);

            task.env = new_env;
        }
    }

    // Concatenate deps: mixin first, then task
    if (mixin.deps.len > 0) {
        const new_deps = try allocator.alloc([]const u8, mixin.deps.len + task.deps.len);
        var idx: usize = 0;

        for (mixin.deps) |dep| {
            new_deps[idx] = try allocator.dupe(u8, dep);
            idx += 1;
        }
        for (task.deps) |dep| {
            new_deps[idx] = try allocator.dupe(u8, dep);
            idx += 1;
        }

        // Free old deps
        for (task.deps) |dep| {
            allocator.free(dep);
        }
        if (task.deps.len > 0) allocator.free(task.deps);

        task.deps = new_deps;
    }

    // Concatenate deps_serial
    if (mixin.deps_serial.len > 0) {
        const new_deps = try allocator.alloc([]const u8, mixin.deps_serial.len + task.deps_serial.len);
        var idx: usize = 0;

        for (mixin.deps_serial) |dep| {
            new_deps[idx] = try allocator.dupe(u8, dep);
            idx += 1;
        }
        for (task.deps_serial) |dep| {
            new_deps[idx] = try allocator.dupe(u8, dep);
            idx += 1;
        }

        // Free old deps_serial
        for (task.deps_serial) |dep| {
            allocator.free(dep);
        }
        if (task.deps_serial.len > 0) allocator.free(task.deps_serial);

        task.deps_serial = new_deps;
    }

    // Concatenate deps_optional
    if (mixin.deps_optional.len > 0) {
        const new_deps = try allocator.alloc([]const u8, mixin.deps_optional.len + task.deps_optional.len);
        var idx: usize = 0;

        for (mixin.deps_optional) |dep| {
            new_deps[idx] = try allocator.dupe(u8, dep);
            idx += 1;
        }
        for (task.deps_optional) |dep| {
            new_deps[idx] = try allocator.dupe(u8, dep);
            idx += 1;
        }

        // Free old deps_optional
        for (task.deps_optional) |dep| {
            allocator.free(dep);
        }
        if (task.deps_optional.len > 0) allocator.free(task.deps_optional);

        task.deps_optional = new_deps;
    }

    // Concatenate deps_if
    if (mixin.deps_if.len > 0) {
        const new_deps_if = try allocator.alloc(types.ConditionalDep, mixin.deps_if.len + task.deps_if.len);
        var idx: usize = 0;

        for (mixin.deps_if) |dep| {
            new_deps_if[idx].task = try allocator.dupe(u8, dep.task);
            new_deps_if[idx].condition = try allocator.dupe(u8, dep.condition);
            idx += 1;
        }
        for (task.deps_if) |dep| {
            new_deps_if[idx].task = try allocator.dupe(u8, dep.task);
            new_deps_if[idx].condition = try allocator.dupe(u8, dep.condition);
            idx += 1;
        }

        // Free old deps_if
        owned.free(allocator, task.deps_if);

        task.deps_if = new_deps_if;
    }

    // Union tags: combine and deduplicate
    if (mixin.tags.len > 0) {
        var tag_map = std.StringHashMap(void).init(allocator);
        defer tag_map.deinit();

        // Add mixin tags
        for (mixin.tags) |tag| {
            try tag_map.put(tag, {});
        }
        // Add task tags
        for (task.tags) |tag| {
            try tag_map.put(tag, {});
        }

        if (tag_map.count() > task.tags.len) {
            const new_tags = try allocator.alloc([]const u8, tag_map.count());
            var idx: usize = 0;
            var it = tag_map.iterator();
            while (it.next()) |e| {
                new_tags[idx] = try allocator.dupe(u8, e.key_ptr.*);
                idx += 1;
            }

            // Free old tags
            for (task.tags) |tag| {
                allocator.free(tag);
            }
            if (task.tags.len > 0) allocator.free(task.tags);

            task.tags = new_tags;
        }
    }

    // Concatenate hooks: mixin first, then task
    if (mixin.hooks.len > 0) {
        const new_hooks = try allocator.alloc(types.TaskHook, mixin.hooks.len + task.hooks.len);
        var idx: usize = 0;

        for (mixin.hooks) |hook| {
            new_hooks[idx] = try owned.copy(allocator, hook);
            idx += 1;
        }
        for (task.hooks) |hook| {
            new_hooks[idx] = try owned.copy(allocator, hook);
            idx += 1;
        }

        // Free old hooks
        owned.free(allocator, task.hooks);

        task.hooks = new_hooks;
    }

    // Override fields: task wins if set
    if (mixin.cmd != null and task.cmd.len == 0) {
        task.cmd = try allocator.dupe(u8, mixin.cmd.?);
    }
    if (mixin.cwd != null and task.cwd == null) {
        task.cwd = try allocator.dupe(u8, mixin.cwd.?);
    }
    if (mixin.description != null and task.description == null) {
        const duped = try allocator.dupe(u8, mixin.description.?);
        errdefer allocator.free(duped);
        task.description = types.TaskDescription{ .string = duped };
    }
    if (mixin.timeout_ms != null and task.timeout_ms == null) {
        task.timeout_ms = mixin.timeout_ms;
    }
    if (mixin.retry_max > 0 and task.retry_max == 0) {
        task.retry_max = mixin.retry_max;
    }
    if (mixin.retry_delay_ms > 0 and task.retry_delay_ms == 0) {
        task.retry_delay_ms = mixin.retry_delay_ms;
    }
    if (mixin.retry_backoff_multiplier != null and task.retry_backoff_multiplier == null) {
        task.retry_backoff_multiplier = mixin.retry_backoff_multiplier;
    }
    if (mixin.retry_jitter and !task.retry_jitter) {
        task.retry_jitter = true;
    }
    if (mixin.max_backoff_ms != null and task.max_backoff_ms == null) {
        task.max_backoff_ms = mixin.max_backoff_ms;
    }
    if (mixin.template != null and task.template == null) {
        task.template = try allocator.dupe(u8, mixin.template.?);
    }
}

/// Apply a nested mixin's fields to a parent mixin (v1.115.0).
/// Similar to applyMixinToTask but for mixin-to-mixin composition.
fn applyMixinToMixin(allocator: std.mem.Allocator, parent_mixin: *types.Mixin, nested_mixin: *const types.Mixin) !void {
    // Merge env: parent mixin overrides nested mixin
    if (nested_mixin.env.len > 0) {
        var merged_env = std.StringHashMap([]const u8).init(allocator);
        defer merged_env.deinit();

        // First, add nested mixin env to map
        for (nested_mixin.env) |pair| {
            try merged_env.put(pair[0], pair[1]);
        }

        // Then overlay parent mixin env (overriding nested values)
        for (parent_mixin.env) |pair| {
            try merged_env.put(pair[0], pair[1]);
        }

        // Rebuild parent_mixin.env from merged map
        if (merged_env.count() > parent_mixin.env.len) {
            const new_env = try allocator.alloc([2][]const u8, merged_env.count());
            var idx: usize = 0;
            var it = merged_env.iterator();
            while (it.next()) |e| {
                new_env[idx][0] = try allocator.dupe(u8, e.key_ptr.*);
                new_env[idx][1] = try allocator.dupe(u8, e.value_ptr.*);
                idx += 1;
            }

            // Free old env
            for (parent_mixin.env) |pair| {
                allocator.free(pair[0]);
                allocator.free(pair[1]);
            }
            if (parent_mixin.env.len > 0) allocator.free(parent_mixin.env);

            parent_mixin.env = new_env;
        }
    }

    // Concatenate deps: nested first, then parent
    if (nested_mixin.deps.len > 0) {
        const new_deps = try allocator.alloc([]const u8, nested_mixin.deps.len + parent_mixin.deps.len);
        var idx: usize = 0;

        for (nested_mixin.deps) |dep| {
            new_deps[idx] = try allocator.dupe(u8, dep);
            idx += 1;
        }
        for (parent_mixin.deps) |dep| {
            new_deps[idx] = try allocator.dupe(u8, dep);
            idx += 1;
        }

        // Free old deps
        for (parent_mixin.deps) |dep| {
            allocator.free(dep);
        }
        if (parent_mixin.deps.len > 0) allocator.free(parent_mixin.deps);

        parent_mixin.deps = new_deps;
    }

    // Concatenate deps_serial
    if (nested_mixin.deps_serial.len > 0) {
        const new_deps = try allocator.alloc([]const u8, nested_mixin.deps_serial.len + parent_mixin.deps_serial.len);
        var idx: usize = 0;

        for (nested_mixin.deps_serial) |dep| {
            new_deps[idx] = try allocator.dupe(u8, dep);
            idx += 1;
        }
        for (parent_mixin.deps_serial) |dep| {
            new_deps[idx] = try allocator.dupe(u8, dep);
            idx += 1;
        }

        // Free old deps_serial
        for (parent_mixin.deps_serial) |dep| {
            allocator.free(dep);
        }
        if (parent_mixin.deps_serial.len > 0) allocator.free(parent_mixin.deps_serial);

        parent_mixin.deps_serial = new_deps;
    }

    // Concatenate deps_optional
    if (nested_mixin.deps_optional.len > 0) {
        const new_deps = try allocator.alloc([]const u8, nested_mixin.deps_optional.len + parent_mixin.deps_optional.len);
        var idx: usize = 0;

        for (nested_mixin.deps_optional) |dep| {
            new_deps[idx] = try allocator.dupe(u8, dep);
            idx += 1;
        }
        for (parent_mixin.deps_optional) |dep| {
            new_deps[idx] = try allocator.dupe(u8, dep);
            idx += 1;
        }

        // Free old deps_optional
        for (parent_mixin.deps_optional) |dep| {
            allocator.free(dep);
        }
        if (parent_mixin.deps_optional.len > 0) allocator.free(parent_mixin.deps_optional);

        parent_mixin.deps_optional = new_deps;
    }

    // Concatenate deps_if
    if (nested_mixin.deps_if.len > 0) {
        const new_deps_if = try allocator.alloc(types.ConditionalDep, nested_mixin.deps_if.len + parent_mixin.deps_if.len);
        var idx: usize = 0;

        for (nested_mixin.deps_if) |dep| {
            new_deps_if[idx].task = try allocator.dupe(u8, dep.task);
            new_deps_if[idx].condition = try allocator.dupe(u8, dep.condition);
            idx += 1;
        }
        for (parent_mixin.deps_if) |dep| {
            new_deps_if[idx].task = try allocator.dupe(u8, dep.task);
            new_deps_if[idx].condition = try allocator.dupe(u8, dep.condition);
            idx += 1;
        }

        // Free old deps_if
        owned.free(allocator, parent_mixin.deps_if);

        parent_mixin.deps_if = new_deps_if;
    }

    // Union tags: combine and deduplicate
    if (nested_mixin.tags.len > 0) {
        var tag_map = std.StringHashMap(void).init(allocator);
        defer tag_map.deinit();

        // Add nested mixin tags
        for (nested_mixin.tags) |tag| {
            try tag_map.put(tag, {});
        }
        // Add parent mixin tags
        for (parent_mixin.tags) |tag| {
            try tag_map.put(tag, {});
        }

        if (tag_map.count() > parent_mixin.tags.len) {
            const new_tags = try allocator.alloc([]const u8, tag_map.count());
            var idx: usize = 0;
            var it = tag_map.iterator();
            while (it.next()) |e| {
                new_tags[idx] = try allocator.dupe(u8, e.key_ptr.*);
                idx += 1;
            }

            // Free old tags
            for (parent_mixin.tags) |tag| {
                allocator.free(tag);
            }
            if (parent_mixin.tags.len > 0) allocator.free(parent_mixin.tags);

            parent_mixin.tags = new_tags;
        }
    }

    // Concatenate hooks: nested first, then parent
    if (nested_mixin.hooks.len > 0) {
        const new_hooks = try allocator.alloc(types.TaskHook, nested_mixin.hooks.len + parent_mixin.hooks.len);
        var idx: usize = 0;

        for (nested_mixin.hooks) |hook| {
            new_hooks[idx] = try owned.copy(allocator, hook);
            idx += 1;
        }
        for (parent_mixin.hooks) |hook| {
            new_hooks[idx] = try owned.copy(allocator, hook);
            idx += 1;
        }

        // Free old hooks
        owned.free(allocator, parent_mixin.hooks);

        parent_mixin.hooks = new_hooks;
    }

    // Override fields: parent mixin wins if set
    if (nested_mixin.cmd != null and parent_mixin.cmd == null) {
        parent_mixin.cmd = try allocator.dupe(u8, nested_mixin.cmd.?);
    }
    if (nested_mixin.cwd != null and parent_mixin.cwd == null) {
        parent_mixin.cwd = try allocator.dupe(u8, nested_mixin.cwd.?);
    }
    if (nested_mixin.description != null and parent_mixin.description == null) {
        parent_mixin.description = try allocator.dupe(u8, nested_mixin.description.?);
    }
    if (nested_mixin.timeout_ms != null and parent_mixin.timeout_ms == null) {
        parent_mixin.timeout_ms = nested_mixin.timeout_ms;
    }
    if (nested_mixin.retry_max > 0 and parent_mixin.retry_max == 0) {
        parent_mixin.retry_max = nested_mixin.retry_max;
    }
    if (nested_mixin.retry_delay_ms > 0 and parent_mixin.retry_delay_ms == 0) {
        parent_mixin.retry_delay_ms = nested_mixin.retry_delay_ms;
    }
    if (nested_mixin.retry_backoff_multiplier != null and parent_mixin.retry_backoff_multiplier == null) {
        parent_mixin.retry_backoff_multiplier = nested_mixin.retry_backoff_multiplier;
    }
    if (nested_mixin.retry_jitter and !parent_mixin.retry_jitter) {
        parent_mixin.retry_jitter = true;
    }
    if (nested_mixin.max_backoff_ms != null and parent_mixin.max_backoff_ms == null) {
        parent_mixin.max_backoff_ms = nested_mixin.max_backoff_ms;
    }
    if (nested_mixin.template != null and parent_mixin.template == null) {
        parent_mixin.template = try allocator.dupe(u8, nested_mixin.template.?);
    }
}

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

/// Inherit workspace mixins and templates into member config (v1.115.0).
/// Workspace mixins and templates are inherited unless the member defines a mixin/template with the same name.
fn inheritWorkspaceMixinsAndTemplates(
    allocator: std.mem.Allocator,
    member_config: *Config,
    workspace_config: *const Config,
) !void {
    if (workspace_config.workspace == null) return;

    // Inherit mixins from workspace
    var mixin_it = workspace_config.mixins.iterator();
    while (mixin_it.next()) |entry| {
        const mixin_name = entry.key_ptr.*;
        const workspace_mixin = entry.value_ptr.*;

        // Skip if member already defines this mixin (member overrides workspace)
        if (member_config.mixins.contains(mixin_name)) {
            continue;
        }

        // Deep copy the workspace mixin into member's mixin map
        var mixin_copy = try owned.copy(allocator, workspace_mixin);
        errdefer mixin_copy.deinit(allocator);

        try member_config.mixins.put(mixin_copy.name, mixin_copy);
    }

    // Inherit templates from workspace
    var template_it = workspace_config.templates.iterator();
    while (template_it.next()) |entry| {
        const template_name = entry.key_ptr.*;
        const workspace_template = entry.value_ptr.*;

        // Skip if member already defines this template (member overrides workspace)
        if (member_config.templates.contains(template_name)) {
            continue;
        }

        // Deep copy the workspace template into member's template map
        var template_copy = try owned.copy(allocator, workspace_template);
        errdefer template_copy.deinit(allocator);

        try member_config.templates.put(template_copy.name, template_copy);
    }
}

/// Load .env file from project root and merge into all task environments.
/// Silently ignores if .env file doesn't exist.
fn loadDotenvIntoConfig(io: std.Io, allocator: std.mem.Allocator, config: *Config) !void {
    const dotenv_mod = @import("dotenv.zig");

    // Try to read .env file (project root)
    const dotenv_file = std.Io.Dir.cwd().openFile(io, ".env", .{}) catch |err| {
        if (err == error.FileNotFound) return; // Silently ignore if .env doesn't exist
        return err;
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

/// Apply variable substitution (${VAR} expansion) to all task fields.
/// Expands cmd, cwd, and env value fields using task's environment + process env.
pub fn applyVariableSubstitution(allocator: std.mem.Allocator, config: *Config) !void {
    const varsubst_mod = @import("varsubst.zig");

    var task_it = config.tasks.valueIterator();
    while (task_it.next()) |task_ptr| {
        // Build environment map from task.env + process env
        var env_map = std.StringHashMap([]const u8).init(allocator);
        defer env_map.deinit();

        // Add task-specific env (takes precedence)
        for (task_ptr.env) |kv| {
            try env_map.put(kv[0], kv[1]);
        }

        // Substitute in cmd
        const new_cmd = try varsubst_mod.substitute(allocator, task_ptr.cmd, &env_map);
        allocator.free(task_ptr.cmd);
        task_ptr.cmd = new_cmd;

        // Substitute in cwd
        if (task_ptr.cwd) |cwd| {
            const new_cwd = try varsubst_mod.substitute(allocator, cwd, &env_map);
            allocator.free(cwd);
            task_ptr.cwd = new_cwd;
        }

        // Substitute in env values (keys stay the same). `env_map` has the old ones until the end.
        const env = try allocator.dupe([2][]const u8, task_ptr.env);
        for (env) |*kv| {
            kv[0] = try allocator.dupe(u8, kv[0]);
            kv[1] = try varsubst_mod.substitute(allocator, kv[1], &env_map);
        }
        owned.free(allocator, task_ptr.env);
        task_ptr.env = env;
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

/// Merge imported config into main config.
/// Main config's definitions override imported ones (no overwriting).
/// Transfers ownership from imported to main (imported will be left empty).
fn mergeConfigs(allocator: std.mem.Allocator, main: *Config, imported: *Config) !void {
    // Merge vars (main takes precedence; copy imported vars main doesn't already have)
    var vars_it = imported.vars.iterator();
    while (vars_it.next()) |entry| {
        if (!main.vars.contains(entry.key_ptr.*)) {
            const key_copy = try allocator.dupe(u8, entry.key_ptr.*);
            const val_copy = try allocator.dupe(u8, entry.value_ptr.*);
            try main.vars.put(key_copy, val_copy);
        }
    }

    // Merge tasks (transfer ownership if not in main)
    var task_it = imported.tasks.iterator();
    while (task_it.next()) |entry| {
        if (!main.tasks.contains(entry.key_ptr.*)) {
            // Transfer ownership: remove from imported, put into main
            const result = imported.tasks.fetchRemove(entry.key_ptr.*);
            if (result) |kv| {
                try main.tasks.put(kv.key, kv.value);
            }
        }
    }

    // Merge workflows (transfer ownership if not in main)
    var workflow_it = imported.workflows.iterator();
    while (workflow_it.next()) |entry| {
        if (!main.workflows.contains(entry.key_ptr.*)) {
            const result = imported.workflows.fetchRemove(entry.key_ptr.*);
            if (result) |kv| {
                try main.workflows.put(kv.key, kv.value);
            }
        }
    }

    // Merge profiles (transfer ownership if not in main)
    var profile_it = imported.profiles.iterator();
    while (profile_it.next()) |entry| {
        if (!main.profiles.contains(entry.key_ptr.*)) {
            const result = imported.profiles.fetchRemove(entry.key_ptr.*);
            if (result) |kv| {
                try main.profiles.put(kv.key, kv.value);
            }
        }
    }

    // Merge templates (transfer ownership if not in main)
    var template_it = imported.templates.iterator();
    while (template_it.next()) |entry| {
        if (!main.templates.contains(entry.key_ptr.*)) {
            const result = imported.templates.fetchRemove(entry.key_ptr.*);
            if (result) |kv| {
                try main.templates.put(kv.key, kv.value);
            }
        }
    }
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

test "findAndApplyParentWorkspace: out of memory is returned, never swallowed" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const workspace_toml =
        \\[workspace]
        \\members = ["member"]
        \\
        \\[workspace.shared_tasks.lint]
        \\cmd = "echo lint"
        \\
    ;
    const member_toml = "[tasks.build]\ncmd = \"echo b\"\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = workspace_toml });
    try tmp.dir.createDir(io, "member", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "member/zr.toml", .data = member_toml });
    const member_path = try tmp.dir.realPathFileAlloc(io, "member/zr.toml", allocator);
    defer allocator.free(member_path);

    // A working allocator inherits the shared task.
    {
        var member = try parseToml(io, allocator, member_toml);
        defer member.deinit();
        try findAndApplyParentWorkspace(io, allocator, &member, member_path);
        try std.testing.expect(member.tasks.get("lint").?.inherited);
    }

    // The first three allocations are the directory walk's own: the copy of the config
    // directory, the copy of its parent, and the parent's `zr.toml` path. Each must surface
    // as OutOfMemory and leave the member without inherited tasks.
    for (0..3) |fail_index| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        var member = try parseToml(io, allocator, member_toml);
        defer member.deinit();
        try std.testing.expectError(
            error.OutOfMemory,
            findAndApplyParentWorkspace(io, failing.allocator(), &member, member_path),
        );
        try std.testing.expect(!member.tasks.contains("lint"));
    }
}
