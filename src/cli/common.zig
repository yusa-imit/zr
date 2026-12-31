const std = @import("std");
const environ = @import("../util/environ.zig");
const fs_util = @import("../util/fs_util.zig");
const loader = @import("../config/loader.zig");
const task_graph = @import("../graph/task_graph.zig");
const color = @import("../output/color.zig");
const RunOptions = @import("run_options.zig").RunOptions;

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

/// Reads the settings of the project, with those of the profile. If that fails, says why and
/// returns null.
pub fn loadConfig(
    io: std.Io,
    gpa: std.mem.Allocator,
    options: *const RunOptions,
    ew: *std.Io.Writer,
) !?loader.Config {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const path = options.config_path;
    const use_color = options.use_color;
    const given = profileOf(arena_state.allocator(), options.profile);
    const choice: loader.ProfileChoice = if (given) |name| .{ .name = name } else .default;
    return loader.load(io, gpa, path, choice) catch |err| {
        switch (err) {
            error.ProfileNotFound => {
                // `load` has read the file, so it can be read.
                var config = try loader.loadFromFile(io, gpa, path);
                defer config.deinit();
                const name = given orelse config.settings.default_profile.?;
                const text = "profile: '{s}' not found in {s}\n\n" ++
                    "  Hint: Add [profiles.{s}] to your zr.toml\n";
                try color.printError(ew, use_color, text, .{ name, path, name });
            },
            error.FileNotFound => {
                const text = "Config: {s} not found\n\n" ++
                    "  Hint: Run 'zr init' to create a new configuration file\n";
                try color.printError(ew, use_color, text, .{path});
            },
            else => {
                const text = "Config: Failed to load {s}: {t}\n";
                try color.printError(ew, use_color, text, .{ path, err });
            },
        }
        return null;
    };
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
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const graph = try task_graph.ofAll(io, arena, config, .{});
    switch (err) {
        error.CycleDetected => if (try graph.findCircle(arena, names)) |circle| {
            return printCircle(circle, what, err_writer, use_color);
        },
        error.TaskNotFound => {
            const found = try task_graph.findMissing(arena, config, &graph, names);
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
