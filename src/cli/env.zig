const std = @import("std");
const environ = @import("../util/environ.zig");
const options = @import("options.zig");
const color = @import("../output/color.zig");
const platform = @import("../util/platform.zig");
const loader = @import("../config/loader.zig");
const types = @import("../config/types.zig");
const shell_hook = @import("shell_hook.zig");

pub const SYNTAX: options.Syntax = .{
    .command = "env",
    .help =
    \\Usage: zr env [options]
    \\       zr env --export [bash|zsh|fish]
    \\       zr env --functions [bash|zsh|fish]
    \\
    \\Shows the environment that a task gets.
    \\
    \\Options:
    \\  --task <name>      With the variables of this task
    \\  --layers           Show where each variable comes from, with --task
    \\  --resolve <var>    Show the value of one variable
    \\  --export           Print commands for a shell, which sets the variables with them
    \\  --functions        Print a function zr_<task> for each task
    \\  -h, --help         Show this help
    \\
    \\Without the name of a shell it takes the one of $SHELL.
    \\
    \\Examples:
    \\  zr env --task test --resolve NODE_ENV
    \\  eval "$(zr env --task build --export)"
    \\  eval "$(zr env --functions)"
    \\
    ,
    .flags = &.{
        .{ .name = "task", .type = .string },
        .{ .name = "layers", .type = .bool },
        .{ .name = "resolve", .type = .string },
        .{ .name = "export", .type = .bool },
        .{ .name = "functions", .type = .bool },
    },
    .words = &.{"shell"},
    .optional = 1,
};

/// Display environment variables from the system
pub fn cmdEnv(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    config_path: []const u8,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
    use_color: bool,
) !u8 {
    var given: options.Args(SYNTAX) = .init(allocator);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    const resolve_var = given.text("resolve");
    const task_name = given.text("task");
    const show_layers = given.has("layers");
    const export_mode = given.has("export");
    const functions_mode = given.has("functions");
    const shell_type: ?shell_hook.ShellType = if (given.word(0)) |word| shell: {
        if (!export_mode and !functions_mode) {
            const text = "env: unexpected argument '{s}'\n\n  Hint: zr env --help\n";
            try color.printError(ew, use_color, text, .{word});
            return 1;
        }
        break :shell shell_hook.parseShellType(word) orelse {
            const text = "env: unknown shell '{s}'\n\n  Hint: bash, zsh or fish\n";
            try color.printError(ew, use_color, text, .{word});
            return 1;
        };
    } else null;

    // Handle --functions flag (generate shell functions)
    if (functions_mode) {
        // Auto-detect shell if not specified
        const detected_shell = shell_type orelse try detectShell(allocator);

        return try generateShellFunctions(
            io,
            allocator,
            config_path,
            detected_shell,
            w,
            ew,
            use_color,
        );
    }

    // Handle --export flag (export for shell sourcing)
    if (export_mode) {
        // Auto-detect shell if not specified
        const detected_shell = shell_type orelse try detectShell(allocator);

        return try exportEnv(
            io,
            allocator,
            config_path,
            task_name,
            detected_shell,
            w,
            ew,
            use_color,
        );
    }

    // Get system environment
    var env_map = try environ.createMap(allocator);
    defer env_map.deinit();

    // Handle --task flag (show task-specific environment)
    if (task_name) |task| {
        return try displayTaskEnv(io, allocator, config_path, task, resolve_var, show_layers, w, ew, use_color);
    }

    // Handle --resolve flag (show single variable)
    if (resolve_var) |var_name| {
        if (env_map.get(var_name)) |value| {
            try color.printBold(w, use_color, "{s}", .{var_name});
            try w.writeAll("=");
            try color.printSuccess(w, use_color, "{s}\n", .{value});
        } else {
            try color.printError(ew, use_color, "Variable '{s}' not found in environment\n", .{var_name});
            return 1;
        }
        return 0;
    }

    // Display all environment variables
    try displayEnv(allocator, &env_map, w, use_color);
    return 0;
}

fn displayEnv(
    allocator: std.mem.Allocator,
    env_map: *std.process.Environ.Map,
    w: anytype,
    use_color: bool,
) !void {
    try color.printBold(w, use_color, "Environment:\n\n", .{});

    // Collect and sort keys
    var keys = std.ArrayList([]const u8).empty;
    defer keys.deinit(allocator);

    var it = env_map.iterator();
    while (it.next()) |entry| {
        try keys.append(allocator, entry.key_ptr.*);
    }

    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    // Print variables
    for (keys.items) |key| {
        const value = env_map.get(key).?;
        try color.printSuccess(w, use_color, "  {s}", .{key});
        try w.writeAll("=");
        try color.printDim(w, use_color, "{s}\n", .{value});
    }
}

/// Display task-specific environment with layering
fn displayTaskEnv(
    io: std.Io,
    allocator: std.mem.Allocator,
    config_path: []const u8,
    task_name: []const u8,
    resolve_var: ?[]const u8,
    show_layers: bool,
    w: anytype,
    ew: anytype,
    use_color: bool,
) !u8 {
    // Load configuration
    var config = loader.loadFromFile(io, allocator, config_path) catch |err| {
        try color.printError(ew, use_color, "[Env]: failed to load config: {}\n\n  Hint: ensure zr.toml exists\n", .{err});
        return 1;
    };
    defer config.deinit();

    // Find the task
    const task = config.tasks.get(task_name) orelse {
        try color.printError(ew, use_color, "[Env]: task '{s}' not found\n\n  Hint: use 'zr list' to see available tasks\n", .{task_name});
        return 1;
    };

    // Get system environment
    var system_env = try environ.createMap(allocator);
    defer system_env.deinit();

    // Build merged environment (system + task-specific)
    var merged_env: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    defer merged_env.deinit(allocator);

    // Layer 1: System environment
    var sys_it = system_env.iterator();
    while (sys_it.next()) |entry| {
        try merged_env.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
    }

    // Layer 2: Task-specific overrides
    for (task.env) |pair| {
        try merged_env.put(allocator, pair[0], pair[1]);
    }

    // Handle --resolve flag for specific variable
    if (resolve_var) |var_name| {
        if (merged_env.get(var_name)) |value| {
            try color.printBold(w, use_color, "{s}", .{var_name});
            try w.writeAll("=");
            try color.printSuccess(w, use_color, "{s}\n", .{value});

            // Show source layer if requested
            if (show_layers) {
                const from_task = blk: {
                    for (task.env) |pair| {
                        if (std.mem.eql(u8, pair[0], var_name)) break :blk true;
                    }
                    break :blk false;
                };
                try color.printDim(w, use_color, "  (from: {s})\n", .{if (from_task) "task" else "system"});
            }
        } else {
            try color.printError(ew, use_color, "Variable '{s}' not found in task '{s}' environment\n", .{ var_name, task_name });
            return 1;
        }
        return 0;
    }

    // Display layered environment for task
    if (show_layers) {
        try color.printBold(w, use_color, "Environment for task '{s}' (layered):\n\n", .{task_name});

        // Show system layer
        try color.printDim(w, use_color, "Layer 1: System Environment ({} variables)\n", .{system_env.count()});

        // Show task layer
        if (task.env.len > 0) {
            try color.printDim(w, use_color, "Layer 2: Task Overrides ({} variables)\n\n", .{task.env.len});

            try color.printBold(w, use_color, "Task-specific variables:\n", .{});
            for (task.env) |pair| {
                try w.writeAll("  ");
                try color.printSuccess(w, use_color, "{s}", .{pair[0]});
                try w.writeAll("=");
                try color.printDim(w, use_color, "{s}\n", .{pair[1]});
            }
            try w.writeAll("\n");
        } else {
            try color.printDim(w, use_color, "Layer 2: Task Overrides (none)\n\n", .{});
        }
    } else {
        try color.printBold(w, use_color, "Environment for task '{s}':\n\n", .{task_name});
    }

    // Collect and sort all keys
    var keys = std.ArrayList([]const u8).empty;
    defer keys.deinit(allocator);

    var merged_it = merged_env.iterator();
    while (merged_it.next()) |entry| {
        try keys.append(allocator, entry.key_ptr.*);
    }

    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    // Print merged environment
    if (!show_layers) {
        for (keys.items) |key| {
            const value = merged_env.get(key).?;

            // Highlight task-specific overrides
            const is_override = blk: {
                for (task.env) |pair| {
                    if (std.mem.eql(u8, pair[0], key)) break :blk true;
                }
                break :blk false;
            };

            try w.writeAll("  ");
            if (is_override) {
                try color.printSuccess(w, use_color, "{s}", .{key});
                try w.writeAll("=");
                try color.printBold(w, use_color, "{s}", .{value});
                try color.printDim(w, use_color, " (task)\n", .{});
            } else {
                try color.printDim(w, use_color, "{s}", .{key});
                try w.writeAll("=");
                try color.printDim(w, use_color, "{s}\n", .{value});
            }
        }
    }

    return 0;
}

/// Generate shell functions for all tasks
fn generateShellFunctions(
    io: std.Io,
    allocator: std.mem.Allocator,
    config_path: []const u8,
    shell_type: shell_hook.ShellType,
    w: anytype,
    ew: anytype,
    use_color: bool,
) !u8 {
    // Load configuration
    var config = loader.loadFromFile(io, allocator, config_path) catch |err| {
        try color.printError(ew, use_color, "[Env]: failed to load config: {}\n\n  Hint: ensure zr.toml exists\n", .{err});
        return 1;
    };
    defer config.deinit();

    // Generate function for each task
    var task_it = config.tasks.iterator();
    while (task_it.next()) |entry| {
        const task_name = entry.key_ptr.*;
        try generateTaskFunction(shell_type, task_name, w);
    }

    return 0;
}

/// Generate a shell function for a specific task
fn generateTaskFunction(
    shell_type: shell_hook.ShellType,
    task_name: []const u8,
    w: anytype,
) !void {
    switch (shell_type) {
        .bash, .zsh => {
            // Bash/Zsh function: zr_build() { zr run build "$@"; }
            try w.writeAll("zr_");
            try w.writeAll(task_name);
            try w.writeAll("() { zr run ");
            try w.writeAll(task_name);
            try w.writeAll(" \"$@\"; }\n");
        },
        .fish => {
            // Fish function: function zr_build; zr run build $argv; end
            try w.writeAll("function zr_");
            try w.writeAll(task_name);
            try w.writeAll("; zr run ");
            try w.writeAll(task_name);
            try w.writeAll(" $argv; end\n");
        },
    }
}

/// Detect the current shell from SHELL environment variable
fn detectShell(allocator: std.mem.Allocator) !shell_hook.ShellType {
    var env_map = try environ.createMap(allocator);
    defer env_map.deinit();

    if (env_map.get("SHELL")) |shell_path| {
        // Extract shell name from path (e.g., /bin/bash -> bash)
        if (std.mem.lastIndexOf(u8, shell_path, "/")) |last_slash| {
            const shell_name = shell_path[last_slash + 1 ..];
            if (std.mem.eql(u8, shell_name, "bash")) return .bash;
            if (std.mem.eql(u8, shell_name, "zsh")) return .zsh;
            if (std.mem.eql(u8, shell_name, "fish")) return .fish;
        }
    }

    // Default to bash if detection fails
    return .bash;
}

/// Export environment variables in shell-specific format
fn exportEnv(
    io: std.Io,
    allocator: std.mem.Allocator,
    config_path: []const u8,
    task_name: ?[]const u8,
    shell_type: shell_hook.ShellType,
    w: anytype,
    ew: anytype,
    use_color: bool,
) !u8 {
    // Load configuration if task name specified
    const task_env = if (task_name) |task| blk: {
        var config = loader.loadFromFile(io, allocator, config_path) catch |err| {
            try color.printError(ew, use_color, "[Env]: failed to load config: {}\n\n  Hint: ensure zr.toml exists\n", .{err});
            return 1;
        };
        defer config.deinit();

        const found_task = config.tasks.get(task) orelse {
            try color.printError(ew, use_color, "env: task '{s}' not found\n\n  Hint: use 'zr list' to see available tasks\n", .{task});
            return 1;
        };

        // Copy task environment variables
        var env_list = std.ArrayList([2][]const u8).empty;
        errdefer {
            for (env_list.items) |pair| {
                allocator.free(pair[0]);
                allocator.free(pair[1]);
            }
            env_list.deinit(allocator);
        }

        for (found_task.env) |pair| {
            const key_copy = try allocator.dupe(u8, pair[0]);
            errdefer allocator.free(key_copy);
            const val_copy = try allocator.dupe(u8, pair[1]);
            errdefer allocator.free(val_copy);
            try env_list.append(allocator, .{ key_copy, val_copy });
        }
        break :blk try env_list.toOwnedSlice(allocator);
    } else null;

    defer if (task_env) |env| {
        for (env) |pair| {
            allocator.free(pair[0]);
            allocator.free(pair[1]);
        }
        allocator.free(env);
    };

    // Export variables based on shell type
    if (task_env) |env| {
        for (env) |pair| {
            try formatExport(shell_type, pair[0], pair[1], w);
        }
    }

    return 0;
}

/// Format environment variable export for specific shell
fn formatExport(
    shell_type: shell_hook.ShellType,
    key: []const u8,
    value: []const u8,
    w: anytype,
) !void {
    switch (shell_type) {
        .bash, .zsh => {
            // Bash/Zsh: export KEY="value"
            try w.writeAll("export ");
            try w.writeAll(key);
            try w.writeAll("=\"");
            try writeEscaped(value, w, .bash);
            try w.writeAll("\"\n");
        },
        .fish => {
            // Fish: set -x KEY "value"
            try w.writeAll("set -x ");
            try w.writeAll(key);
            try w.writeAll(" \"");
            try writeEscaped(value, w, .fish);
            try w.writeAll("\"\n");
        },
    }
}

/// Write value with shell-specific escaping
fn writeEscaped(value: []const u8, w: anytype, shell_type: shell_hook.ShellType) !void {
    for (value) |c| {
        switch (shell_type) {
            .bash, .zsh => {
                // Escape double quotes, backslashes, and dollar signs
                if (c == '"' or c == '\\' or c == '$') {
                    try w.writeByte('\\');
                }
                try w.writeByte(c);
            },
            .fish => {
                // Escape double quotes and backslashes
                if (c == '"' or c == '\\') {
                    try w.writeByte('\\');
                }
                try w.writeByte(c);
            },
        }
    }
}

test "env task-specific display" {
    const io = std.testing.io;
    const testing = std.testing;

    // Create a temporary zr.toml with task env
    const tmp_dir = testing.tmpDir(.{});
    var dir = try tmp_dir.dir.createDirPathOpen(io, ".", .{ .open_options = .{} });
    defer dir.close(io);

    const config_content =
        \\[tasks.build]
        \\cmd = "echo build"
        \\env = [["NODE_ENV", "production"], ["DEBUG", "true"]]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\env = [["NODE_ENV", "test"]]
        \\
    ;

    try dir.writeFile(io, .{ .sub_path = "zr.toml", .data = config_content });

    // Get the temp path
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const temp_path = path_buf[0..try tmp_dir.dir.realPathFile(io, ".", &path_buf)];
    const config_path = try std.fmt.allocPrint(testing.allocator, "{s}/zr.toml", .{temp_path});
    defer testing.allocator.free(config_path);

    // Test loading the config
    var config = try loader.loadFromFile(io, testing.allocator, config_path);
    defer config.deinit();

    // Verify task env is loaded
    const build_task = config.tasks.get("build").?;
    try testing.expectEqual(@as(usize, 2), build_task.env.len);
    try testing.expectEqualStrings("NODE_ENV", build_task.env[0][0]);
    try testing.expectEqualStrings("production", build_task.env[0][1]);

    const test_task = config.tasks.get("test").?;
    try testing.expectEqual(@as(usize, 1), test_task.env.len);
    try testing.expectEqualStrings("NODE_ENV", test_task.env[0][0]);
    try testing.expectEqualStrings("test", test_task.env[0][1]);
}

test "env display with task overrides" {
    const testing = std.testing;

    // Create test environment map
    var env_map: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    defer env_map.deinit(testing.allocator);

    try env_map.put(testing.allocator, "PATH", "/usr/bin");
    try env_map.put(testing.allocator, "HOME", "/home/user");
    try env_map.put(testing.allocator, "NODE_ENV", "development");

    // Simulate task overrides
    const task_env = [_][2][]const u8{
        .{ "NODE_ENV", "production" },
        .{ "DEBUG", "true" },
    };

    // Build merged environment
    var merged: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    defer merged.deinit(testing.allocator);

    // Add system vars
    var it = env_map.iterator();
    while (it.next()) |entry| {
        try merged.put(testing.allocator, entry.key_ptr.*, entry.value_ptr.*);
    }

    // Apply task overrides
    for (task_env) |pair| {
        try merged.put(testing.allocator, pair[0], pair[1]);
    }

    // Verify NODE_ENV was overridden
    try testing.expectEqualStrings("production", merged.get("NODE_ENV").?);

    // Verify DEBUG was added
    try testing.expectEqualStrings("true", merged.get("DEBUG").?);

    // Verify system vars still present
    try testing.expectEqualStrings("/usr/bin", merged.get("PATH").?);
    try testing.expectEqualStrings("/home/user", merged.get("HOME").?);
}
