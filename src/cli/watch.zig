//! `zr watch`: runs a task, and again each time a file changes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const color = @import("../output/color.zig");
const common = @import("common.zig");
const history = @import("../history/store.zig");
const interrupt = @import("../exec/interrupt.zig");
const options = @import("options.zig");
const project = @import("project.zig");
const run_command = @import("run_command.zig");
const RunOptions = @import("run_options.zig").RunOptions;
const task_graph = @import("../graph/task_graph.zig");
const types = @import("../config/types.zig");
const Watcher = @import("../watch/watcher.zig");

const Names = []const []const u8;

pub const SYNTAX: options.Syntax = .{
    .command = "watch",
    .help =
    \\Usage: zr watch <task> [path]... [options]
    \\
    \\Runs a task, and again each time a file changes.
    \\
    \\  path                   What to watch (default: the folder of the project)
    \\
    \\Options:
    \\  -r, --restart          End a task that still runs when a file changes, such as a server
    \\  -j, --jobs <n>         Run at most n tasks at once
    \\  -p, --profile <name>   Use a profile
    \\  -h, --help             Show this help
    \\
    \\Examples:
    \\  zr watch build
    \\  zr watch test src tests
    \\  zr watch --restart dev
    \\
    ,
    .flags = &.{.{ .name = "restart", .short = 'r', .type = .bool }},
    .words = &.{ "task name", "path" },
    .optional = 1,
    .takes_more = true,
};

/// Never counts, wherever it is.
const without = [_][]const u8{ "**/node_modules", "**/zig-out", history.PATH ++ "*" };

pub fn run(
    io: std.Io,
    gpa: Allocator,
    args: Names,
    settings: *const RunOptions,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
) !u8 {
    const use_color = settings.use_color;
    var given: options.Args(SYNTAX) = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var paths: std.ArrayList([]const u8) = .empty;
    for (given.parser.positional.items[1..]) |word| {
        const path = try project.pathOfArgument(arena.allocator(), word);
        std.Io.Dir.cwd().access(io, path, .{}) catch |err| {
            try color.printError(ew, use_color, "watch: {s}: {t}\n", .{ word, err });
            return 1;
        };
        try paths.append(arena.allocator(), path);
    }
    var watch: Watch = .{
        .io = io,
        .gpa = gpa,
        .options = settings,
        .task = given.word(0).?,
        .paths = paths.items,
        .restarts = given.has("restart"),
        .watcher = .init(io, gpa, .cwd()),
        .w = w,
        .ew = ew,
    };
    defer watch.watcher.deinit();
    return watch.run();
}

const Watch = struct {
    io: std.Io,
    gpa: Allocator,
    options: *const RunOptions,
    task: []const u8,
    /// Those that the user has given. If there are none, the settings of the task say what counts.
    paths: Names,
    /// Whether a change ends the task that still runs, whatever its settings say.
    restarts: bool,
    watcher: Watcher,
    /// What has ended the last runs as soon as they had started, or null.
    hasty: ?struct { path: u64, count: u32 } = null,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,

    /// What one run says about the time after it.
    const Rest = struct {
        /// How long nothing may change before the next run.
        quiet: std.Io.Duration = .fromMilliseconds(300),
        /// What has changed already.
        changed: ?[]const u8 = null,
    };

    /// Returns only if there is no task to run at the start.
    fn run(self: *Watch) !u8 {
        const use_color = self.options.use_color;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var is_first = true;
        // top-level loop: ends with Ctrl+C.
        while (true) : (is_first = false) {
            // What the watcher looks for is from it, up to the next run.
            _ = arena.reset(.retain_capacity);
            const rest = try self.runOnce(arena.allocator(), is_first) orelse not_run: {
                if (is_first) return 1;
                break :not_run Rest{};
            };
            const path = if (rest.changed) |path| changed: {
                try self.watcher.waitForQuiet(rest.quiet);
                break :changed path;
            } else try self.waitForChange(arena.allocator(), rest.quiet);
            try color.printInfo(self.w, use_color, "\nChange detected", .{});
            try color.printDim(self.w, use_color, ": {s}\n", .{path});
        }
    }

    fn waitForChange(self: *Watch, arena: Allocator, quiet: std.Io.Duration) ![]const u8 {
        const text = "Watching for changes (Ctrl+C to stop)...\n";
        try color.printDim(self.w, self.options.use_color, text, .{});
        try common.showSoFar(self.w, self.ew);
        var never: std.Io.Event = .unset;
        return (try self.watcher.wait(arena, quiet, &never)).?;
    }

    /// Null if the settings can't be read or have no such task. Has said so then.
    fn runOnce(self: *Watch, arena: Allocator, is_first: bool) !?Rest {
        const io, const gpa = .{ self.io, self.gpa };
        const path = self.options.config_path;
        const config_file = try arena.dupe([]const u8, &.{std.fs.path.basename(path)});
        try self.watcher.start(.{ .any_of = config_file });
        const use_color = self.options.use_color;
        var config = try common.loadConfig(io, arena, self.options, self.ew) orelse return null;
        const found =
            try run_command.findOne(arena, &config, self.task, "watch", use_color, self.ew);
        const name = found orelse return null;

        const settings: types.WatchConfig = config.tasks.getPtr(name).?.watch orelse .{};
        const debounce_ms = std.math.lossyCast(i64, settings.debounce_ms);
        var rest: Rest = .{ .quiet = .fromMilliseconds(debounce_ms) };
        try self.watcher.start(try self.whatCounts(arena, &config, name, config_file));
        if (is_first) {
            try color.printInfo(self.w, use_color, "Watching", .{});
            try self.w.writeAll(" for changes (Ctrl+C to stop)...\n");
        }
        if (self.restarts or settings.restart) {
            if (try self.runUntilChange(arena, &config, name, rest.quiet)) |changed|
                return .{ .quiet = .zero, .changed = changed };
        } else {
            _ = try run_command.runTask(io, gpa, &config, name, self.options, self.w, self.ew);
        }
        const end = try self.watcher.end();
        if (end.changed) |changed| rest.changed = try arena.dupe(u8, changed);
        if (end.given_up) |file| {
            const text = "watch: {s} changes in each run, so it no longer counts\n\n" ++
                "  Hint: Name it in `generates` or in `exclude_patterns`\n";
            try color.printWarning(self.ew, use_color, text, .{file});
        }
        return rest;
    }

    /// Runs the task until a file changes. Returns that, or null if the task has ended before.
    fn runUntilChange(
        self: *Watch,
        arena: Allocator,
        config: *types.Config,
        name: []const u8,
        quiet: std.Io.Duration,
    ) !?[]const u8 {
        const io, const gpa = .{ self.io, self.gpa };
        // The run has its own memory from `arena`.
        var own_arena: std.heap.ArenaAllocator = .init(gpa);
        defer own_arena.deinit();
        var is_over: std.Io.Event = .unset;
        const start: std.Io.Timestamp = .now(io, .awake);
        const guard_args = .{ io, &own_arena, &self.watcher, quiet, &is_over };
        var guard = try io.concurrent(endAtChange, guard_args);
        const code = run_command.runTask(io, gpa, config, name, self.options, self.w, self.ew);
        is_over.set(io);
        const changed = try guard.await(io);
        _ = try code;
        const path = changed orelse return null;
        const time = start.durationTo(.now(io, .awake));
        try self.warnIfHasty(path, time.nanoseconds < hasty_time.nanoseconds);
        return try arena.dupe(u8, path);
    }

    /// Nobody changes the same file each time at once, so that is the task.
    fn warnIfHasty(self: *Watch, path: []const u8, is_hasty: bool) !void {
        const hash = std.hash.Wyhash.hash(0, path);
        const last = self.hasty;
        self.hasty = if (is_hasty) .{ .path = hash, .count = 1 } else null;
        const before = last orelse return;
        if (!is_hasty or before.path != hash) return;
        self.hasty.?.count += before.count;
        if (self.hasty.?.count != hasty_count) return;
        const text = "watch: the task changes {s} each time it starts, and so runs again\n\n" ++
            "  Hint: Name it in `generates` or in `exclude_patterns`\n";
        try color.printWarning(self.ew, self.options.use_color, text, .{path});
    }

    fn whatCounts(
        self: *Watch,
        arena: Allocator,
        config: *const types.Config,
        name: []const u8,
        config_file: Names,
    ) !Watcher.What {
        const here = try std.Io.Dir.cwd().realPathFileAlloc(self.io, ".", arena);
        const settings: types.WatchConfig = config.tasks.getPtr(name).?.watch orelse .{};
        const own = config.tasks.getPtr(name).?.cwd;
        const patterns = try fromProject(arena, here, own, settings.patterns);

        var left_out: std.ArrayList([]const u8) = .empty;
        try left_out.appendSlice(arena, &without);
        const excluded = try fromProject(arena, here, own, settings.exclude_patterns);
        try left_out.appendSlice(arena, excluded);
        // What the tasks make is no reason to run them again.
        const tasks = try task_graph.withDependencies(self.io, arena, config, &.{name}, null);
        for (tasks) |task| {
            const made = try fromProject(arena, here, task.cwd, task.generates);
            try left_out.appendSlice(arena, made);
            const file = task.output_file orelse continue;
            try left_out.appendSlice(arena, try fromProject(arena, here, null, &.{file}));
        }

        const given = try fromProject(arena, here, null, self.paths);
        const all: Names = &.{"**"};
        const wanted = if (given.len > 0) given else if (patterns.len > 0) patterns else all;
        return .{
            .any_of = try std.mem.concat(arena, []const u8, &.{ wanted, config_file }),
            .also_of = if (given.len > 0 and patterns.len > 0)
                try std.mem.concat(arena, []const u8, &.{ patterns, config_file })
            else
                &.{},
            .without = left_out.items,
        };
    }
};

const hasty_time: std.Io.Duration = .fromMilliseconds(2000);
const hasty_count = 3;

/// How long a task may take to end.
const patience: std.Io.Duration = .fromMilliseconds(5000);

/// Ends the run of a task when a file changes, and returns that file. Null if `is_over`, which says
/// that the run has ended, comes first.
fn endAtChange(
    io: std.Io,
    arena: *std.heap.ArenaAllocator,
    watcher: *Watcher,
    quiet: std.Io.Duration,
    is_over: *std.Io.Event,
) !?[]const u8 {
    const path = try watcher.wait(arena.allocator(), quiet, is_over) orelse return null;
    const pause: std.Io.Duration = .fromMilliseconds(10);
    // The run has several parts, and there may be a question before the first one.
    const ended = while (true) {
        if (interrupt.endRun(io, arena.allocator())) |ended| break ended;
        if (try Watcher.sleep(io, pause, is_over)) return path;
    };
    const start: std.Io.Timestamp = .now(io, .awake);
    while (!is_over.isSet() or !ended.isGone(io)) {
        try io.sleep(pause, .awake);
        if (start.durationTo(.now(io, .awake)).nanoseconds < patience.nanoseconds) continue;
        ended.kill(io, arena.child_allocator);
        break;
    }
    return path;
}

/// `patterns`, which count from `folder`, as ones that count from the project, which is in `here`.
fn fromProject(
    arena: Allocator,
    here: []const u8,
    folder: ?[]const u8,
    patterns: Names,
) error{OutOfMemory}!Names {
    const result = try arena.alloc([]const u8, patterns.len);
    for (result, patterns) |*one, pattern| {
        const path = try std.fs.path.resolve(arena, &.{ folder orelse ".", pattern });
        const is_below = std.mem.startsWith(u8, path, here) and path.len > here.len and
            std.fs.path.isSep(path[here.len]);
        one.* = if (is_below) path[here.len + 1 ..] else path;
        if (std.mem.eql(u8, path, here)) one.* = ".";
    }
    return result;
}

test "fromProject" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { ?[]const u8, []const u8, []const u8 }{
        .{ null, "src/**", "src/**" },
        .{ null, "./src/", "src" },
        .{ "a", "../b/*.c", "b/*.c" },
        .{ "/home/me/p/a", "out", "a/out" },
        .{ "/home/me/p/a", "../../other", "/home/me/other" },
        .{ null, "/home/me/p", "." },
        .{ "/tmp", "x", "/tmp/x" },
    };
    for (cases) |case| {
        const found = try fromProject(arena.allocator(), "/home/me/p", case[0], &.{case[1]});
        const wanted = try arena.allocator().dupe(u8, case[2]);
        std.mem.replaceScalar(u8, wanted, '/', std.fs.path.sep);
        try std.testing.expectEqualStrings(wanted, found[0]);
    }
}
