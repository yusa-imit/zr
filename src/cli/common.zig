const std = @import("std");
const environ = @import("../util/environ.zig");
const expr = @import("../config/expr.zig");
const fs_util = @import("../util/fs_util.zig");
const loader = @import("../config/loader.zig");
const types = @import("../config/types.zig");
const dag_mod = @import("../graph/dag.zig");
const task_graph = @import("../graph/task_graph.zig");
const color = @import("../output/color.zig");

pub const CONFIG_FILE = "zr.toml";

/// The longest answer to a question. What is longer counts as no answer.
pub const ANSWER_BYTES_MAX = 256;

/// The folder of the project: the one of its settings.
pub fn folderOf(config_path: []const u8) []const u8 {
    return std.fs.path.dirname(config_path) orelse ".";
}

/// Shows what zr has written so far, which ends with a question, and reads the line that answers it.
/// It reads no further than that line, because the next question has its own answer. An empty text
/// is no answer. The text is in `buffer`.
pub fn readAnswer(
    io: std.Io,
    w: *std.Io.Writer,
    buffer: *[ANSWER_BYTES_MAX]u8,
) error{WriteFailed}![]const u8 {
    try w.flush();
    const stdin = std.Io.File.stdin();
    // A terminal shows the answer and goes to the next line. An answer from a pipe is not shown.
    defer if (!fs_util.isTty(io, stdin)) w.writeByte('\n') catch {};
    for (0..buffer.len) |at| {
        const n = fs_util.read(io, stdin, buffer[at..][0..1]) catch 0;
        if (n == 0 or buffer[at] == '\n') return std.mem.trim(u8, buffer[0..at], " \t\r");
    }
    return "";
}

/// Shows what zr has written so far, before a task writes to the same terminal or zr waits.
pub fn showSoFar(w: *std.Io.Writer, err_writer: *std.Io.Writer) error{WriteFailed}!void {
    try w.flush();
    try err_writer.flush();
}

/// The profile that this run is for: the one of `--profile`, or else that of `ZR_PROFILE`.
pub fn profileOf(arena: std.mem.Allocator, given: ?[]const u8) ?[]const u8 {
    if (given) |name| return name;
    const from_shell = environ.getOwned(arena, "ZR_PROFILE") catch return null;
    return if (from_shell.len > 0) from_shell else null;
}

/// Load config from file, applying profile overrides if requested.
/// Returns null and prints an error message if loading fails.
pub fn loadConfig(
    io: std.Io,
    allocator: std.mem.Allocator,
    config_path: []const u8,
    profile_name_opt: ?[]const u8,
    err_writer: *std.Io.Writer,
    use_color: bool,
) !?loader.Config {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const given = profileOf(arena_state.allocator(), profile_name_opt);
    const choice: loader.ProfileChoice = if (given) |name| .{ .name = name } else .default;
    return loader.load(io, allocator, config_path, choice) catch |err| {
        switch (err) {
            error.ProfileNotFound => {
                // `load` has read the file, so it can be read.
                var config = try loader.loadFromFile(io, allocator, config_path);
                defer config.deinit();
                const name = given orelse config.settings.default_profile.?;
                try color.printError(
                    err_writer,
                    use_color,
                    "profile: '{s}' not found in {s}\n\n  Hint: Add [profiles.{s}] to your zr.toml\n",
                    .{ name, config_path, name },
                );
            },
            error.FileNotFound => {
                try color.printError(
                    err_writer,
                    use_color,
                    "Config: {s} not found\n\n  Hint: Run 'zr init' to create a new configuration file\n",
                    .{config_path},
                );
            },
            error.CircularImport => {
                try color.printError(
                    err_writer,
                    use_color,
                    "Config: circular import detected while loading {s}\n\n  Hint: Check the [imports] chains for a cycle\n",
                    .{config_path},
                );
            },
            else => {
                try color.printError(
                    err_writer,
                    use_color,
                    "Config: Failed to load {s}: {s}\n",
                    .{ config_path, @errorName(err) },
                );
            },
        }
        return null;
    };
}

/// All tasks, each with an edge to what it needs. A dependency that is no task is in it too.
/// `root` is the folder of the project. Without it, all conditions count as true.
pub fn buildDag(
    io: std.Io,
    allocator: std.mem.Allocator,
    config: *const loader.Config,
    root: ?[]const u8,
) !dag_mod.DAG {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var dag = dag_mod.DAG.init(allocator);
    errdefer dag.deinit();

    const facts: ?expr.Facts = if (root) |folder| .{ .root = folder } else null;
    var tasks = config.tasks.valueIterator();
    while (tasks.next()) |task| {
        try dag.addNode(task.name);
        for (try task_graph.dependencies(io, arena.allocator(), config, task, facts)) |name| {
            try dag.addEdge(task.name, name);
        }
    }
    return dag;
}

/// Says why the tasks called `names` could not run: `err`, which the scheduler has returned. `what`
/// is the command, with more on the place if it has one.
pub fn explainFailure(
    io: std.Io,
    gpa: std.mem.Allocator,
    config: *const loader.Config,
    names: []const []const u8,
    err: anyerror,
    what: []const u8,
    err_writer: *std.Io.Writer,
    use_color: bool,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var dag = try buildDag(io, gpa, config, ".");
    defer dag.deinit();
    switch (err) {
        error.CycleDetected => if (try task_graph.findCircle(arena.allocator(), &dag, names)) |circle| {
            return printCircle(circle, what, err_writer, use_color);
        },
        error.TaskNotFound => {
            const found = try task_graph.findMissing(arena.allocator(), config, &dag, names);
            if (found) |missing| {
                const by = missing.needed_by orelse return color.printError(
                    err_writer,
                    use_color,
                    "{s}: task '{s}' not found\n\n  Hint: Run 'zr list' to see the tasks\n",
                    .{ what, missing.name },
                );
                return color.printError(
                    err_writer,
                    use_color,
                    "{s}: task '{s}' needs '{s}', which was not found\n\n" ++
                        "  Hint: Run 'zr list' to see the tasks\n",
                    .{ what, by, missing.name },
                );
            }
        },
        else => {},
    }
    try color.printError(err_writer, use_color, "{s}: Scheduler error: {t}\n", .{ what, err });
}

/// Whether tasks in `dag`, which `buildDag` has made, need each other. If so, names them.
pub fn findCircle(
    gpa: std.mem.Allocator,
    config: *const loader.Config,
    dag: *const dag_mod.DAG,
    what: []const u8,
    err_writer: *std.Io.Writer,
    use_color: bool,
) !bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var names: std.ArrayList([]const u8) = .empty;
    var tasks = config.tasks.keyIterator();
    while (tasks.next()) |name| try names.append(arena.allocator(), name.*);
    const circle = try task_graph.findCircle(arena.allocator(), dag, names.items) orelse
        return false;
    try printCircle(circle, what, err_writer, use_color);
    return true;
}

/// Names the tasks that need each other, the first one at both ends.
pub fn printCircle(
    circle: []const []const u8,
    what: []const u8,
    err_writer: *std.Io.Writer,
    use_color: bool,
) !void {
    try color.printError(err_writer, use_color, "{s}: circular dependency: ", .{what});
    for (circle) |name| try err_writer.print("{s} → ", .{name});
    try err_writer.print("{s}\n\n  Hint: Take one of these dependencies out\n", .{circle[0]});
}

/// Write a JSON-encoded string (with surrounding quotes and escape sequences).
pub fn writeJsonString(w: anytype, s: []const u8) !void {
    try w.writeAll("\"");
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => try w.print("\\u{x:0>4}", .{c}),
            else => try w.writeByte(c),
        }
    }
    try w.writeAll("\"");
}

test "writeJsonString escapes special characters" {
    var buf: [256]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buf);
    const writer = &stream;

    // Test basic string
    try writeJsonString(writer, "hello world");
    try std.testing.expectEqualStrings("\"hello world\"", stream.buffered());

    // Test quotes
    stream.end = 0;
    try writeJsonString(writer, "with \"quotes\"");
    try std.testing.expectEqualStrings("\"with \\\"quotes\\\"\"", stream.buffered());

    // Test newline
    stream.end = 0;
    try writeJsonString(writer, "with\nnewline");
    try std.testing.expectEqualStrings("\"with\\nnewline\"", stream.buffered());

    // Test backslash
    stream.end = 0;
    try writeJsonString(writer, "with\\backslash");
    try std.testing.expectEqualStrings("\"with\\\\backslash\"", stream.buffered());
}

test "buildDag with conditional dependencies - condition true" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var config = types.Config.init(allocator);
    defer config.deinit();

    // Add tasks
    try config.addTask("lint", "echo lint", null, null, &[_][]const u8{});
    try config.addTask("test", "echo test", null, null, &[_][]const u8{});

    // Add task with conditional dep where condition is true
    const deps_if = [_]types.ConditionalDep{
        .{ .task = "lint", .condition = "true" },
    };
    try config.putTask(.{ .name = "build", .cmd = "echo build", .deps_if = &deps_if });

    var dag = try buildDag(io, allocator, &config, ".");
    defer dag.deinit();

    // build should depend on lint because condition is true
    const lint_node = dag.getNode("lint").?;
    defer {
        lint_node.deinit(allocator);
        allocator.destroy(lint_node);
    }
    try std.testing.expectEqual(@as(usize, 0), lint_node.dependencies.items.len);

    const build_node = dag.getNode("build").?;
    defer {
        build_node.deinit(allocator);
        allocator.destroy(build_node);
    }
    try std.testing.expectEqual(@as(usize, 1), build_node.dependencies.items.len);
    try std.testing.expectEqualStrings("lint", build_node.dependencies.items[0]);
}

test "buildDag with conditional dependencies - condition false" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var config = types.Config.init(allocator);
    defer config.deinit();

    // Add tasks
    try config.addTask("lint", "echo lint", null, null, &[_][]const u8{});
    try config.addTask("test", "echo test", null, null, &[_][]const u8{});

    // Add task with conditional dep where condition is false
    const deps_if = [_]types.ConditionalDep{
        .{ .task = "lint", .condition = "false" },
    };
    try config.putTask(.{ .name = "build", .cmd = "echo build", .deps_if = &deps_if });

    var dag = try buildDag(io, allocator, &config, ".");
    defer dag.deinit();

    // build should NOT depend on lint because condition is false
    const build_node = dag.getNode("build").?;
    defer {
        build_node.deinit(allocator);
        allocator.destroy(build_node);
    }
    try std.testing.expectEqual(@as(usize, 0), build_node.dependencies.items.len);
}

test "buildDag with optional dependencies - task exists" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var config = types.Config.init(allocator);
    defer config.deinit();

    // Add tasks
    try config.addTask("format", "echo format", null, null, &[_][]const u8{});
    try config.addTask("lint", "echo lint", null, null, &[_][]const u8{});

    // Add task with optional deps where tasks exist
    try config.putTask(.{
        .name = "build",
        .cmd = "echo build",
        .deps_optional = &.{ "format", "lint" },
    });

    var dag = try buildDag(io, allocator, &config, ".");
    defer dag.deinit();

    // build should depend on format and lint because they exist
    const build_node = dag.getNode("build").?;
    defer {
        build_node.deinit(allocator);
        allocator.destroy(build_node);
    }
    try std.testing.expectEqual(@as(usize, 2), build_node.dependencies.items.len);
}

test "buildDag with optional dependencies - task missing" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var config = types.Config.init(allocator);
    defer config.deinit();

    // Add only some tasks
    try config.addTask("format", "echo format", null, null, &[_][]const u8{});
    // Note: "lint" does not exist

    // Add task with optional dep where one task doesn't exist
    try config.putTask(.{
        .name = "build",
        .cmd = "echo build",
        .deps_optional = &.{ "format", "missing_task" },
    });

    var dag = try buildDag(io, allocator, &config, ".");
    defer dag.deinit();

    // build should only depend on format (missing_task is ignored)
    const build_node = dag.getNode("build").?;
    defer {
        build_node.deinit(allocator);
        allocator.destroy(build_node);
    }
    try std.testing.expectEqual(@as(usize, 1), build_node.dependencies.items.len);
    try std.testing.expectEqualStrings("format", build_node.dependencies.items[0]);
}

test "buildDag with mixed dependency types" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var config = types.Config.init(allocator);
    defer config.deinit();

    // Add all tasks
    try config.addTask("install", "echo install", null, null, &[_][]const u8{});
    try config.addTask("generate", "echo generate", null, null, &[_][]const u8{});

    try config.addTask("build", "echo build", null, null, &[_][]const u8{ "install", "generate" });

    var dag = try buildDag(io, allocator, &config, ".");
    defer dag.deinit();

    // Verify the regular deps
    const build_node = dag.getNode("build").?;
    defer {
        build_node.deinit(allocator);
        allocator.destroy(build_node);
    }
    try std.testing.expectEqual(@as(usize, 2), build_node.dependencies.items.len); // install + generate
}
