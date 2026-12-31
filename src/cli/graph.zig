//! `zr graph`: what needs what, of tasks and of the members of a workspace.

const std = @import("std");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const drawing = @import("../graph/drawing.zig");
const members = @import("members.zig");
const options = @import("options.zig");
const order = @import("../multirepo/order.zig");
const task_graph = @import("../graph/task_graph.zig");
const task_env = @import("../config/task_env.zig");
const types = @import("../config/types.zig");
const RunOptions = @import("run_options.zig").RunOptions;

const Allocator = std.mem.Allocator;
const Graph = drawing.Graph;
const Io = std.Io;
const Text = []const u8;
const Texts = []const Text;

const Type = enum { workspace, tasks };

pub const SYNTAX: options.Syntax = .{
    .command = "graph",
    .help =
    \\Usage: zr graph [options]
    \\
    \\Shows what needs what: members of a workspace, or tasks.
    \\
    \\Without options it shows them level by level. Those of one level can run at the same time.
    \\
    \\Options:
    \\  --type=<type>        workspace, which is the default if there is one, or tasks
    \\  --format=<format>    text (default), ascii, dot, json, mermaid or html
    \\  --ascii              Short for --format=ascii, a tree
    \\  --json               Short for --format=json
    \\  --from=<name>        Only this one and those that need it
    \\  --to=<name>          Only this one and those that it needs
    \\  --depth=<n>          Go only n steps away with --from and --to
    \\  --group=<name>       Only this group, as `build.debug` is in `build`
    \\  --affected <ref>     Mark the members that have changed since this commit or branch
    \\  --cycles-only        Only look for some that need each other
    \\  -h, --help           Show this help
    \\
    \\Examples:
    \\  zr graph --format=html > graph.html
    \\  zr graph --type=tasks --to=deploy --format=mermaid
    \\
    ,
    .flags = &.{
        .{ .name = "type", .type = .string },
        .{ .name = "format", .short = 'f', .type = .string },
        .{ .name = "affected", .type = .string },
        .{ .name = "group", .type = .string },
        .{ .name = "from", .type = .string },
        .{ .name = "to", .type = .string },
        .{ .name = "depth", .type = .int },
        .{ .name = "cycles-only", .type = .bool },
    },
    .choices = &.{
        .{ .flag = "type", .names = std.meta.fieldNames(Type) },
        .{ .flag = "format", .names = std.meta.fieldNames(drawing.Format) },
    },
    .short = &.{ .{ "--json", "--format=json" }, .{ "--ascii", "--format=ascii" } },
};

pub fn run(
    io: Io,
    gpa: Allocator,
    args: Texts,
    settings: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    var given: options.Args(SYNTAX) = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, settings.use_color)) |code| return code;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const default: drawing.Format = if (settings.as_json) .json else .text;
    const command: Command = .{
        .io = io,
        .arena = arena,
        .settings = settings,
        .format = given.choice(drawing.Format, "format") orelse default,
        .only_circles = given.has("cycles-only"),
        .from = given.text("from"),
        .to = given.text("to"),
        .depth = given.number("depth"),
        .group = given.text("group"),
        .base = given.text("affected") orelse settings.affected,
        .w = w,
        .ew = ew,
    };
    if (command.depth != null and command.from == null and command.to == null) {
        const text = "graph: --depth counts from a task\n\n  Hint: Add --from or --to\n";
        try color.printError(ew, settings.use_color, text, .{});
        return 1;
    }
    if (given.choice(Type, "type")) |wanted| switch (wanted) {
        .workspace => {
            var workspace = try members.load(io, gpa, arena, "graph", settings, ew) orelse return 1;
            defer workspace.deinit();
            return command.drawMembers(&workspace);
        },
        .tasks => {
            var config = try common.loadConfig(io, gpa, settings, ew) orelse return 1;
            defer config.deinit();
            return command.drawTasks(&config);
        },
    };
    var project = try members.open(io, gpa, arena, settings, ew) orelse return 1;
    defer project.deinit();
    return switch (project) {
        .workspace => |*workspace| command.drawMembers(workspace),
        .alone => |*config| command.drawTasks(config),
    };
}

/// All tasks. `root` is the folder of the project.
pub fn ofTasks(
    io: Io,
    arena: Allocator,
    config: *const types.Config,
    root: Text,
) error{OutOfMemory}!Graph {
    const nodes = try arena.alloc(drawing.Node, config.tasks.count());
    var tasks = config.tasks.valueIterator();
    for (nodes) |*node| {
        const task = tasks.next().?;
        // These count now: a condition can be wrong, and an optional task can be missing.
        const counting = try task_graph.dependencies(io, arena, config, task, .{ .root = root });
        var needs: std.ArrayList(drawing.Need) = .empty;
        for (task.deps) |name| try needs.append(arena, .{ .name = name });
        for (task.deps_serial) |name| {
            try needs.append(arena, .{ .name = name, .kind = .serial });
        }
        for (task.deps_if) |dep| try needs.append(arena, .{
            .name = dep.task,
            .kind = .conditional,
            .condition = dep.condition,
            .counts = order.contains(counting, dep.task),
        });
        for (task.deps_optional) |name| {
            try needs.append(arena, .{ .name = name, .kind = .optional });
        }
        const about = if (task.description) |text| text.getShort() else "";
        node.* = .{ .name = task.name, .about = about, .needs = needs.items };
    }
    std.mem.sort(drawing.Node, nodes, {}, Graph.isBefore);
    return .{ .name = "tasks", .nodes = nodes, .is_in_time = true };
}

const Command = struct {
    io: Io,
    arena: Allocator,
    settings: *const RunOptions,
    format: drawing.Format,
    only_circles: bool,
    from: ?Text,
    to: ?Text,
    depth: ?usize,
    group: ?Text,
    base: ?Text,
    w: *Io.Writer,
    ew: *Io.Writer,

    fn drawTasks(self: Command, config: *const types.Config) !u8 {
        if (self.base != null) {
            const text = "graph: --affected is for the members of a workspace\n";
            try color.printError(self.ew, self.settings.use_color, text, .{});
            return 1;
        }
        const root = common.folderOf(self.settings.config_path);
        const all = try ofTasks(self.io, self.arena, config, root);
        const graph = try self.choose(all, .task) orelse return 1;
        if (try self.check(graph, self.format == .json)) |code| return code;
        if (self.format != .json) return self.draw(graph);

        const Task = struct { name: Text, deps: Texts };
        const Level = struct { index: usize, tasks: []const Task };
        const found = try graph.levels(self.arena);
        const levels = try self.arena.alloc(Level, found.len);
        for (levels, found, 0..) |*level, nodes, index| {
            const tasks = try self.arena.alloc(Task, nodes.len);
            for (tasks, nodes) |*task, node| {
                task.* = .{ .name = node.name, .deps = config.tasks.get(node.name).?.deps };
            }
            level.* = .{ .index = index, .tasks = tasks };
        }
        const tasks = try self.arena.alloc(TaskJson, graph.nodes.len);
        for (tasks, graph.nodes) |*task, node| {
            task.* = try .init(self.arena, config.tasks.getPtr(node.name).?);
        }
        const document = .{ .tasks = tasks, .levels = levels };
        const style: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
        try self.w.print("{f}\n", .{std.json.fmt(document, style)});
        return 0;
    }

    fn drawMembers(self: Command, workspace: *const members.Workspace) !u8 {
        const all = try workspace.members(self.io, self.arena);
        const marks = if (self.base) |base| try members.markChanged(
            self.io,
            self.arena,
            all,
            base,
            "graph",
            self.settings.use_color,
            self.ew,
        ) orelse return 1 else null;
        const nodes = try self.arena.alloc(drawing.Node, all.len);
        for (nodes, all, 0..) |*node, member, index| {
            const needs = try self.arena.alloc(drawing.Need, member.needs.len);
            for (needs, member.needs) |*need, name| need.* = .{ .name = name };
            const is_marked = if (marks) |given| given[index] else false;
            node.* = .{ .name = member.folder, .needs = needs, .is_marked = is_marked };
        }
        std.mem.sort(drawing.Node, nodes, {}, Graph.isBefore);
        const graph = try self.choose(.{ .name = "workspace", .nodes = nodes }, .member) orelse
            return 1;
        if (try self.check(graph, false)) |code| return code;
        if (self.format != .json) return self.draw(graph);

        const Member = struct { path: Text, dependencies: Texts, affected: bool };
        const found = try self.arena.alloc(Member, graph.nodes.len);
        for (found, graph.nodes) |*member, node| {
            const names = try self.arena.alloc(Text, node.needs.len);
            for (names, node.needs) |*name, need| name.* = need.name;
            member.* = .{ .path = node.name, .dependencies = names, .affected = node.is_marked };
        }
        try self.w.print("{f}\n", .{std.json.fmt(.{ .nodes = found }, .{})});
        return 0;
    }

    fn draw(self: Command, graph: Graph) !u8 {
        try graph.write(self.arena, self.format, self.w, self.settings.use_color);
        return 0;
    }

    /// Returns the exit code if there is nothing to draw: if only a circle was asked for, or if
    /// there is one and what is asked for has levels.
    fn check(self: Command, graph: Graph, has_levels: bool) !?u8 {
        const is_text = self.format == .text or self.format == .ascii;
        if (has_levels or is_text or self.only_circles) {
            if (try graph.findCircle(self.arena)) |circle| {
                try common.printCircle(circle, "graph", self.ew, self.settings.use_color);
                return 1;
            }
        }
        if (!self.only_circles) return null;
        try self.w.writeAll("No cycles detected.\n");
        return 0;
    }

    const Noun = enum { task, member };

    /// The nodes that are asked for. If one of the names is wrong, says so and returns null.
    fn choose(self: Command, all: Graph, noun: Noun) !?Graph {
        const is_in = try self.arena.alloc(bool, all.nodes.len);
        @memset(is_in, true);
        if (self.group) |group| {
            const separator: u8 = if (noun == .task) '.' else std.fs.path.sep;
            for (is_in, all.nodes) |*is, node| {
                const rest = std.mem.cutPrefix(u8, node.name, group);
                is.* = if (rest) |text| text.len == 0 or text[0] == separator else false;
            }
            const has_some = std.mem.findScalar(bool, is_in, true) != null;
            if (!has_some) return self.missing("group", group, noun);
        }
        for ([_]?Text{ self.from, self.to }, [_]bool{ true, false }) |given, is_from| {
            const name = given orelse continue;
            const start = all.find(name) orelse return self.missing(@tagName(noun), name, noun);
            const reached = try self.reach(all, start, is_from);
            for (is_in, reached) |*is, other| is.* = is.* and other;
        }
        var nodes: std.ArrayList(drawing.Node) = .empty;
        for (all.nodes, is_in) |node, is| if (is) try nodes.append(self.arena, node);
        return .{ .name = all.name, .nodes = nodes.items, .is_in_time = all.is_in_time };
    }

    fn missing(self: Command, what: Text, name: Text, noun: Noun) !?Graph {
        const command = if (noun == .task) "list" else "workspace list";
        const text = "graph: {s} '{s}' not found\n\n  Hint: Run 'zr {s}' to see the {t}s\n";
        const words = .{ what, name, command, noun };
        try color.printError(self.ew, self.settings.use_color, text, words);
        return null;
    }

    /// Marks the node at `start` and those that need it, or that it needs, up to `depth` steps
    /// away.
    fn reach(self: Command, graph: Graph, start: usize, is_from: bool) ![]const bool {
        const edges = try graph.edges(self.arena);
        const is_reached = try self.arena.alloc(bool, graph.nodes.len);
        @memset(is_reached, false);
        is_reached[start] = true;
        var newest: std.ArrayList(usize) = .empty;
        try newest.append(self.arena, start);
        // No way is longer than one through all nodes.
        for (0..@min(self.depth orelse graph.nodes.len, graph.nodes.len)) |_| {
            var next: std.ArrayList(usize) = .empty;
            for (edges) |edge| {
                const near = if (is_from) edge.needed else edge.index;
                const far = if (is_from) edge.index else edge.needed;
                if (is_reached[far]) continue;
                if (std.mem.findScalar(usize, newest.items, near) == null) continue;
                is_reached[far] = true;
                try next.append(self.arena, far);
            }
            if (next.items.len == 0) break;
            newest = next;
        }
        return is_reached;
    }
};

const TaskJson = struct {
    name: Text,
    cmd: Text,
    description: ?Text,
    cwd: ?Text,
    deps: Texts,
    deps_serial: Texts,
    deps_if: []const types.ConditionalDep,
    deps_optional: Texts,
    tags: Texts,
    env: Variables,
    timeout_ms: ?u64,

    fn init(arena: std.mem.Allocator, task: *const types.Task) error{OutOfMemory}!TaskJson {
        return .{
            .name = task.name,
            .cmd = task.cmd,
            .description = if (task.description) |text| text.getShort() else null,
            .cwd = task.cwd,
            .deps = task.deps,
            .deps_serial = task.deps_serial,
            .deps_if = task.deps_if,
            .deps_optional = task.deps_optional,
            .tags = task.tags,
            .env = .{ .task = task, .pairs = try task_env.merge(arena, task.env) },
            .timeout_ms = task.timeout_ms,
        };
    }
};

const Variables = struct {
    task: *const types.Task,
    pairs: []const [2]Text,

    pub fn jsonStringify(self: Variables, json: *std.json.Stringify) !void {
        try json.beginObject();
        for (self.pairs) |pair| {
            try json.objectField(pair[0]);
            try json.write(if (self.task.hides(pair[0])) "***" else pair[1]);
        }
        try json.endObject();
    }
};
