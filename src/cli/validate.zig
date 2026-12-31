//! `zr validate`: says what is wrong with the settings, and runs nothing.

const std = @import("std");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const levenshtein = @import("../util/levenshtein.zig");
const loader = @import("../config/loader.zig");
const schema = @import("../config/schema.zig");
const task_graph = @import("../graph/task_graph.zig");
const types = @import("../config/types.zig");
const Args = @import("options.zig").Args;
const Syntax = @import("options.zig").Syntax;
const RunOptions = @import("run_options.zig").RunOptions;

const Names = []const []const u8;

pub const SYNTAX: Syntax = .{
    .command = "validate",
    .help =
    \\Usage: zr validate [options]
    \\
    \\Checks the settings, and says what is wrong with them.
    \\
    \\Options:
    \\  --strict           Count warnings as errors
    \\  --schema           Show all sections and settings that there are
    \\  --show-includes    Show the files that the tasks come from
    \\  --config <path>    The file with the settings (default: zr.toml)
    \\  -h, --help         Show this help
    \\
    ,
    .flags = &.{
        .{ .name = "strict", .type = .bool },
        .{ .name = "schema", .type = .bool },
        .{ .name = "show-includes", .type = .bool },
    },
};

pub fn run(
    io: std.Io,
    gpa: std.mem.Allocator,
    args: Names,
    settings: *const RunOptions,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
) !u8 {
    const config_path = settings.config_path;
    const use_color = settings.use_color;
    var given: Args(SYNTAX) = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    if (given.has("schema")) {
        try schema.write(w);
        return 0;
    }
    var config = try common.loadConfig(io, gpa, settings, ew) orelse return 1;
    defer config.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    if (given.has("show-includes")) {
        try printFiles(arena.allocator(), &config, std.fs.path.basename(config_path), w);
        return 0;
    }
    var check: Check = .{
        .io = io,
        .arena = arena.allocator(),
        .config = &config,
        .root = common.folderOf(config_path),
        .ew = ew,
        .use_color = use_color,
    };
    try check.all();
    const is_valid = check.error_count == 0 and !(given.has("strict") and check.warning_count > 0);
    if (is_valid) {
        try color.printSuccess(w, use_color, "Configuration valid: ", .{});
        try check.printCounts(w);
    } else {
        try color.printError(ew, use_color, "Configuration not valid: ", .{});
        try check.printProblems(ew);
    }
    return @intFromBool(!is_valid);
}

/// Looks for what the reader of the settings lets pass: names that lead nowhere, and settings that
/// have no effect.
const Check = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    config: *const loader.Config,
    /// The folder of the project.
    root: []const u8,
    ew: *std.Io.Writer,
    use_color: bool,
    error_count: usize = 0,
    warning_count: usize = 0,

    fn all(self: *Check) !void {
        const config = self.config;
        const names = try sorted(self.arena, &config.tasks);
        var last_matrix: []const u8 = "";
        for (names) |name| {
            const task = config.tasks.getPtr(name).?;
            if (task.variant_of) |matrix| {
                // All variants have the same settings.
                if (std.mem.eql(u8, matrix, last_matrix)) continue;
                last_matrix = matrix;
            }
            try self.checkTask(task.variant_of orelse name, task);
        }
        try self.checkCircles(names);
        for (try sorted(self.arena, &config.workflows)) |name| {
            try self.checkWorkflow(config.workflows.getPtr(name).?);
        }
        for (try sorted(self.arena, &config.profiles)) |name| {
            const overrides = &config.profiles.getPtr(name).?.task_overrides;
            for (try sorted(self.arena, overrides)) |task| {
                try self.expectTask(task, "profiles.{s}.tasks", .{name});
            }
        }
        inline for (.{ "before_all", "after_all", "on_success", "on_error" }) |field| {
            for (@field(config.settings, field) orelse &.{}) |name| {
                try self.expectTask(name, "settings." ++ field, .{});
            }
        }
    }

    fn checkTask(self: *Check, name: []const u8, task: *const types.Task) !void {
        inline for (.{ "deps", "deps_serial" }) |field| {
            for (@field(task, field)) |other| {
                try self.expectTask(other, "tasks.{s}." ++ field, .{name});
            }
        }
        for (task.deps_if) |dep| try self.expectTask(dep.task, "tasks.{s}.deps_if", .{name});
        if (task.concurrency_group) |group| {
            if (!self.config.concurrency_groups.contains(group)) {
                const text = "tasks.{s}.concurrency_group: there is no [concurrency_groups.{s}]";
                try self.fail(text, .{ name, group });
            }
        }
        const does_something = task.deps.len > 0 or task.deps_serial.len > 0 or
            task.deps_if.len > 0 or task.deps_optional.len > 0 or
            std.mem.trim(u8, task.cmd, " \t\r\n").len > 0;
        if (!does_something) {
            try self.warn("tasks.{s}: it has neither a command nor a dependency", .{name});
        }
        if (task.cache and task.sources.len == 0) {
            try self.warn("tasks.{s}.cache: it has no effect without `sources`", .{name});
        }
    }

    fn checkCircles(self: *Check, names: Names) !void {
        const circle = try self.findCircle(names, null) orelse return;
        const text = "tasks: circular dependency: {s}";
        if (try self.findCircle(names, self.root)) |real| {
            try self.fail(text, .{real});
        } else {
            try self.warn(text ++ ", if all conditions hold", .{circle});
        }
    }

    /// The first tasks of `names` that need each other. Without `root`, all conditions hold.
    fn findCircle(self: *Check, names: Names, root: ?[]const u8) !?[]const u8 {
        var graph = try common.buildDag(self.io, self.arena, self.config, root);
        defer graph.deinit();
        const circle = try task_graph.findCircle(self.arena, &graph, names) orelse return null;
        const closed = try std.mem.concat(self.arena, []const u8, &.{ circle, circle[0..1] });
        return try std.mem.join(self.arena, " → ", closed);
    }

    fn checkWorkflow(self: *Check, workflow: *const types.Workflow) !void {
        if (workflow.stages.len == 0) {
            try self.warn("workflows.{s}: it has no stage", .{workflow.name});
        }
        for (workflow.stages) |*stage| {
            const format = "workflows.{s}, stage {s}";
            const place = .{ workflow.name, stage.name };
            for (stage.tasks, 0..) |name, index| {
                try self.expectTask(name, format, place);
                for (stage.tasks[0..index], 0..) |other, before| {
                    if (!std.mem.eql(u8, name, other)) continue;
                    // With other parameters it runs again.
                    if (!haveSame(stage.params[before], stage.params[index])) continue;
                    const text = format ++ ": \"{s}\" is there twice, and runs once";
                    try self.warn(text, place ++ .{name});
                }
            }
            if (stage.on_failure) |name| try self.expectTask(name, format, place);
        }
    }

    fn haveSame(a: []const [2][]const u8, b: []const [2][]const u8) bool {
        if (a.len != b.len) return false;
        return for (a, b) |own, other| {
            if (!std.mem.eql(u8, own[0], other[0])) break false;
            if (!std.mem.eql(u8, own[1], other[1])) break false;
        } else true;
    }

    /// `format` and `place` say where the task called `name` is wanted.
    fn expectTask(
        self: *Check,
        name: []const u8,
        comptime format: []const u8,
        place: anytype,
    ) !void {
        if (self.config.tasks.contains(name)) return;
        const text = format ++ ": there is no task \"{s}\"";
        const names = try sorted(self.arena, &self.config.tasks);
        const similar = try levenshtein.findSimilar(self.arena, name, names);
        if (similar.len == 0) return self.fail(text, place ++ .{name});
        const more = ". Did you mean \"{s}\"?";
        try self.fail(text ++ more, place ++ .{ name, similar[0] });
    }

    fn fail(self: *Check, comptime format: []const u8, args: anytype) !void {
        self.error_count += 1;
        try color.printError(self.ew, self.use_color, format ++ "\n", args);
    }

    fn warn(self: *Check, comptime format: []const u8, args: anytype) !void {
        self.warning_count += 1;
        try color.printWarning(self.ew, self.use_color, format ++ "\n", args);
    }

    fn printCounts(self: *const Check, w: *std.Io.Writer) !void {
        var task_count: usize = 0;
        var tasks = self.config.tasks.valueIterator();
        while (tasks.next()) |task| task_count += @intFromBool(task.variant_of == null);
        try printCount(w, task_count, "task");
        const workflow_count = self.config.workflows.count();
        if (workflow_count > 0) {
            try w.writeAll(", ");
            try printCount(w, workflow_count, "workflow");
        }
        if (self.warning_count > 0) try w.writeAll(", ");
        try self.printProblems(w);
    }

    fn printProblems(self: *const Check, w: *std.Io.Writer) !void {
        if (self.error_count > 0) try printCount(w, self.error_count, "error");
        if (self.error_count > 0 and self.warning_count > 0) try w.writeAll(", ");
        if (self.warning_count > 0) try printCount(w, self.warning_count, "warning");
        try w.writeAll("\n");
    }
};

fn printCount(w: *std.Io.Writer, count: usize, what: []const u8) !void {
    try w.print("{d} {s}{s}", .{ count, what, if (count == 1) "" else "s" });
}

/// The keys of `map` in alphabetical order.
fn sorted(arena: std.mem.Allocator, map: anytype) error{OutOfMemory}!Names {
    var names: std.ArrayList([]const u8) = .empty;
    var keys = map.keyIterator();
    while (keys.next()) |key| try names.append(arena, key.*);
    std.mem.sort([]const u8, names.items, {}, isBefore);
    return names.items;
}

fn isBefore(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Each file that has a task, and how many. `own` is the one with the settings.
fn printFiles(
    arena: std.mem.Allocator,
    config: *const loader.Config,
    own: []const u8,
    w: *std.Io.Writer,
) !void {
    var counts: std.StringHashMap(usize) = .init(arena);
    try counts.put(own, 0);
    var tasks = config.tasks.valueIterator();
    while (tasks.next()) |task| {
        if (task.variant_of != null) continue;
        const count = try counts.getOrPutValue(task.source_file orelse own, 0);
        count.value_ptr.* += 1;
    }
    for (try sorted(arena, &counts)) |name| {
        try w.print("{s}: ", .{name});
        try printCount(w, counts.get(name).?, "task");
        try w.writeAll("\n");
    }
}
