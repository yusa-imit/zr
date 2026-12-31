const std = @import("std");
const sailor = @import("sailor");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const loader = @import("../config/loader.zig");
const members = @import("members.zig");
const RunOptions = @import("run_options.zig").RunOptions;
const graph_levels = @import("graph_levels.zig");
const options = @import("options.zig");

/// Output format for graph visualization
pub const GraphFormat = enum {
    ascii,
    dot,
    json,
    mermaid,
    html,
};

/// Graph type to visualize
pub const GraphType = enum {
    workspace, // Workspace dependency graph (multi-repo)
    tasks, // Task dependency graph (workflow visualization)
};

pub const SYNTAX: options.Syntax = .{
    .command = "graph",
    .help =
    \\Usage: zr graph [options]
    \\
    \\Shows how the tasks depend on each other, or the members of a workspace.
    \\
    \\Without options it shows the tasks that can run at the same time, level by level.
    \\
    \\Options:
    \\  --ascii              Show a tree of the tasks
    \\  --type=<type>        workspace, which is the default if there is one, or tasks
    \\  --format=<format>    ascii (default), dot, json, mermaid (tasks) or html (workspace)
    \\  --json               Short for --format=json
    \\  -h, --help           Show this help
    \\
    \\For the members of a workspace:
    \\  --affected <ref>     Mark those that have changed since this commit or branch
    \\
    \\For tasks:
    \\  --group=<name>       Only this group, as `build.debug` is in `build`
    \\  --from=<task>        Only this task and those that depend on it
    \\  --to=<task>          Only this task and its dependencies
    \\  --depth=<n>          Go only n steps away with --from and --to
    \\  --cycles-only        Only look for tasks that depend on themselves
    \\
    \\Examples:
    \\  zr graph --format=html > graph.html
    \\  zr graph --type=tasks --to=deploy --format=mermaid
    \\
    ,
    .flags = &.{
        .{ .name = "ascii", .type = .bool },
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
        .{ .flag = "type", .names = std.meta.fieldNames(GraphType) },
        .{ .flag = "format", .names = std.meta.fieldNames(GraphFormat) },
    },
    .short = &.{.{ "--json", "--format=json" }},
};

/// A member of a workspace.
pub const GraphNode = struct {
    path: []const u8,
    dependencies: []const []const u8,
    is_affected: bool = false,
};

/// The members of `project` in the order of their names. One that is no workspace is alone.
fn membersOf(
    io: std.Io,
    arena: std.mem.Allocator,
    project: *const members.Project,
) ![]GraphNode {
    const all = switch (project.*) {
        .alone => return arena.dupe(GraphNode, &.{.{ .path = ".", .dependencies = &.{} }}),
        .workspace => |*workspace| try workspace.members(io, arena),
    };
    const nodes = try arena.alloc(GraphNode, all.len);
    for (nodes, all) |*node, member| {
        node.* = .{ .path = member.folder, .dependencies = member.needs };
    }
    std.mem.sort(GraphNode, nodes, {}, isBefore);
    return nodes;
}

fn isBefore(_: void, a: GraphNode, b: GraphNode) bool {
    return std.mem.lessThan(u8, a.path, b.path);
}

/// Render graph in ASCII format
pub fn renderAscii(
    w: *std.Io.Writer,
    nodes: []const GraphNode,
    use_color: bool,
) !void {
    if (nodes.len == 0) {
        try w.writeAll("(empty graph)\n");
        return;
    }

    try color.printBold(w, use_color, "Workspace Dependency Graph ({d} projects)\n\n", .{nodes.len});

    for (nodes) |node| {
        // Print node name
        if (node.is_affected) {
            try color.printSuccess(w, use_color, "● {s}", .{node.path});
            try color.printDim(w, use_color, " (affected)\n", .{});
        } else {
            try w.print("○ {s}\n", .{node.path});
        }

        // Print dependencies
        if (node.dependencies.len > 0) {
            for (node.dependencies, 0..) |dep, i| {
                const is_last = (i == node.dependencies.len - 1);
                const prefix = if (is_last) "  └─" else "  ├─";
                try color.printDim(w, use_color, "{s} {s}\n", .{ prefix, dep });
            }
        }
    }
}

/// Render graph in Graphviz DOT format
pub fn renderDot(
    w: *std.Io.Writer,
    nodes: []const GraphNode,
    _: bool,
) !void {
    try w.writeAll("digraph workspace {\n");
    try w.writeAll("  rankdir=LR;\n");
    try w.writeAll("  node [shape=box, style=rounded];\n\n");

    // Define nodes
    for (nodes) |node| {
        const name = try sanitizeDotId(node.path);
        defer std.heap.page_allocator.free(name);

        if (node.is_affected) {
            try w.print("  \"{s}\" [fillcolor=lightgreen, style=\"rounded,filled\"];\n", .{name});
        } else {
            try w.print("  \"{s}\";\n", .{name});
        }
    }

    try w.writeAll("\n");

    // Define edges
    for (nodes) |node| {
        const from = try sanitizeDotId(node.path);
        defer std.heap.page_allocator.free(from);

        for (node.dependencies) |dep| {
            const to = try sanitizeDotId(dep);
            defer std.heap.page_allocator.free(to);
            try w.print("  \"{s}\" -> \"{s}\";\n", .{ from, to });
        }
    }

    try w.writeAll("}\n");
}

/// Render graph in JSON format
pub fn renderJson(
    w: *std.Io.Writer,
    nodes: []const GraphNode,
    _: bool,
) !void {
    const JsonArr = sailor.fmt.JsonArray(*std.Io.Writer);
    try w.writeAll("{\"nodes\":");
    var nodes_arr = try JsonArr.init(w);

    for (nodes) |node| {
        var obj = try nodes_arr.beginObject();
        try obj.addString("path", node.path);
        // dependencies array (nested)
        try obj.writer.writeAll(",\"dependencies\":");
        var deps_arr = try JsonArr.init(w);
        for (node.dependencies) |dep| {
            try deps_arr.addString(dep);
        }
        try deps_arr.end();
        // affected bool - write manually after the nested array
        try obj.writer.writeAll(",\"affected\":");
        try obj.writer.writeAll(if (node.is_affected) "true" else "false");
        try obj.end();
    }

    try nodes_arr.end();
    try w.writeAll("}\n");
}

/// Render graph as interactive HTML
pub fn renderHtml(
    w: *std.Io.Writer,
    nodes: []const GraphNode,
    _: bool,
) !void {

    // HTML template with D3.js force-directed graph
    try w.writeAll(
        \\<!DOCTYPE html>
        \\<html>
        \\<head>
        \\  <meta charset="utf-8">
        \\  <title>zr Workspace Graph</title>
        \\  <script src="https://d3js.org/d3.v7.min.js"></script>
        \\  <style>
        \\    body { margin: 0; font-family: sans-serif; }
        \\    #graph { width: 100vw; height: 100vh; }
        \\    .node { cursor: pointer; }
        \\    .node circle { stroke: #333; stroke-width: 1.5px; }
        \\    .node.affected circle { fill: #90EE90; }
        \\    .node.normal circle { fill: #fff; }
        \\    .node text { font-size: 12px; pointer-events: none; text-anchor: middle; }
        \\    .link { stroke: #999; stroke-opacity: 0.6; stroke-width: 1.5px; }
        \\    .link.highlighted { stroke: #e74c3c; stroke-width: 3px; }
        \\  </style>
        \\</head>
        \\<body>
        \\  <svg id="graph"></svg>
        \\  <script>
        \\    const data =
    );

    // Embed JSON data
    try renderJson(w, nodes, false);

    try w.writeAll(
        \\;
        \\    const width = window.innerWidth;
        \\    const height = window.innerHeight;
        \\
        \\    const svg = d3.select("#graph")
        \\      .attr("width", width)
        \\      .attr("height", height);
        \\
        \\    const nodeMap = new Map(data.nodes.map(n => [n.path, n]));
        \\    const links = [];
        \\    data.nodes.forEach(n => {
        \\      n.dependencies.forEach(dep => {
        \\        if (nodeMap.has(dep)) {
        \\          links.push({ source: n.path, target: dep });
        \\        }
        \\      });
        \\    });
        \\
        \\    const simulation = d3.forceSimulation(data.nodes)
        \\      .force("link", d3.forceLink(links).id(d => d.path).distance(100))
        \\      .force("charge", d3.forceManyBody().strength(-300))
        \\      .force("center", d3.forceCenter(width / 2, height / 2));
        \\
        \\    const link = svg.append("g")
        \\      .selectAll("line")
        \\      .data(links)
        \\      .enter().append("line")
        \\      .attr("class", "link");
        \\
        \\    const node = svg.append("g")
        \\      .selectAll("g")
        \\      .data(data.nodes)
        \\      .enter().append("g")
        \\      .attr("class", d => d.affected ? "node affected" : "node normal")
        \\      .call(d3.drag()
        \\        .on("start", dragstarted)
        \\        .on("drag", dragged)
        \\        .on("end", dragended));
        \\
        \\    node.append("circle").attr("r", 8);
        \\    node.append("text").text(d => d.path.split('/').pop()).attr("dy", -12);
        \\
        \\    simulation.on("tick", () => {
        \\      link
        \\        .attr("x1", d => d.source.x)
        \\        .attr("y1", d => d.source.y)
        \\        .attr("x2", d => d.target.x)
        \\        .attr("y2", d => d.target.y);
        \\      node.attr("transform", d => `translate(${d.x},${d.y})`);
        \\    });
        \\
        \\    function dragstarted(event, d) {
        \\      if (!event.active) simulation.alphaTarget(0.3).restart();
        \\      d.fx = d.x; d.fy = d.y;
        \\    }
        \\    function dragged(event, d) {
        \\      d.fx = event.x; d.fy = event.y;
        \\    }
        \\    function dragended(event, d) {
        \\      if (!event.active) simulation.alphaTarget(0);
        \\      d.fx = null; d.fy = null;
        \\    }
        \\  </script>
        \\</body>
        \\</html>
        \\
    );
}

/// Sanitize a path for use as a DOT identifier
fn sanitizeDotId(path: []const u8) ![]const u8 {
    return std.heap.page_allocator.dupe(u8, path);
}

/// Collect all tasks in the downstream subgraph from `start` (tasks that depend on it, transitively).
/// Returns a StringHashMap of included task names. Caller owns the map.
fn collectDownstream(
    allocator: std.mem.Allocator,
    config: *const loader.Config,
    start: []const u8,
    max_depth_opt: ?usize,
) !std.StringHashMap(void) {
    // Build reverse dependency map: for each task X with dep D, add edge D → X
    var reverse = std.StringHashMap(std.ArrayList([]const u8)).init(allocator);
    defer {
        var it = reverse.iterator();
        while (it.next()) |entry| entry.value_ptr.deinit(allocator);
        reverse.deinit();
    }

    var task_it = config.tasks.iterator();
    while (task_it.next()) |entry| {
        const task = entry.value_ptr;
        const all_deps = [_][]const []const u8{ task.deps, task.deps_serial, task.deps_optional };
        for (all_deps) |deps| {
            for (deps) |dep| {
                const gop = try reverse.getOrPut(dep);
                if (!gop.found_existing) {
                    gop.value_ptr.* = std.ArrayList([]const u8).empty;
                }
                try gop.value_ptr.append(allocator, task.name);
            }
        }
        for (task.deps_if) |dep| {
            const gop = try reverse.getOrPut(dep.task);
            if (!gop.found_existing) {
                gop.value_ptr.* = std.ArrayList([]const u8).empty;
            }
            try gop.value_ptr.append(allocator, task.name);
        }
    }

    // BFS from start following reverse edges
    var included = std.StringHashMap(void).init(allocator);
    var queue = std.ArrayList(struct { name: []const u8, depth: usize }).empty;
    defer queue.deinit(allocator);

    try included.put(start, {});
    try queue.append(allocator, .{ .name = start, .depth = 0 });

    var qi: usize = 0;
    while (qi < queue.items.len) {
        const item = queue.items[qi];
        qi += 1;

        if (max_depth_opt) |md| {
            if (item.depth >= md) continue;
        }

        if (reverse.get(item.name)) |dependents| {
            for (dependents.items) |dep| {
                if (!included.contains(dep)) {
                    try included.put(dep, {});
                    try queue.append(allocator, .{ .name = dep, .depth = item.depth + 1 });
                }
            }
        }
    }

    return included;
}

/// Collect all tasks in the upstream subgraph to `target` (all its transitive dependencies).
fn collectUpstream(
    allocator: std.mem.Allocator,
    config: *const loader.Config,
    target: []const u8,
    max_depth_opt: ?usize,
) !std.StringHashMap(void) {
    var included = std.StringHashMap(void).init(allocator);
    var queue = std.ArrayList(struct { name: []const u8, depth: usize }).empty;
    defer queue.deinit(allocator);

    try included.put(target, {});
    try queue.append(allocator, .{ .name = target, .depth = 0 });

    var qi: usize = 0;
    while (qi < queue.items.len) {
        const item = queue.items[qi];
        qi += 1;

        if (max_depth_opt) |md| {
            if (item.depth >= md) continue;
        }

        const task = config.tasks.get(item.name) orelse continue;
        const all_deps = [_][]const []const u8{ task.deps, task.deps_serial, task.deps_optional };
        for (all_deps) |deps| {
            for (deps) |dep| {
                if (!included.contains(dep)) {
                    try included.put(dep, {});
                    try queue.append(allocator, .{ .name = dep, .depth = item.depth + 1 });
                }
            }
        }
        for (task.deps_if) |dep| {
            if (!included.contains(dep.task)) {
                try included.put(dep.task, {});
                try queue.append(allocator, .{ .name = dep.task, .depth = item.depth + 1 });
            }
        }
    }

    return included;
}

/// Convert a task name to a valid Mermaid flowchart ID
fn mermaidId(name: []const u8) ![]const u8 {
    const result = try std.heap.page_allocator.dupe(u8, name);
    for (result) |*c| {
        if (c.* == '.' or c.* == '-' or c.* == ' ') c.* = '_';
    }
    return result;
}

/// Render task graph in Mermaid flowchart format
fn renderTasksMermaid(
    w: *std.Io.Writer,
    config: *const loader.Config,
    filter: ?*const std.StringHashMap(void),
) !void {
    try w.writeAll("flowchart LR\n");

    // Nodes
    var task_it = config.tasks.iterator();
    while (task_it.next()) |entry| {
        const task = entry.value_ptr;
        if (filter != null and !filter.?.contains(task.name)) continue;
        const safe_id = try mermaidId(task.name);
        defer std.heap.page_allocator.free(safe_id);
        try w.print("    {s}[\"{s}\"]\n", .{ safe_id, task.name });
    }

    try w.writeAll("\n");

    // Edges
    task_it = config.tasks.iterator();
    while (task_it.next()) |entry| {
        const task = entry.value_ptr;
        if (filter != null and !filter.?.contains(task.name)) continue;
        const to_id = try mermaidId(task.name);
        defer std.heap.page_allocator.free(to_id);

        // Parallel dependencies (solid arrow)
        for (task.deps) |dep| {
            if (filter != null and !filter.?.contains(dep)) continue;
            const from_id = try mermaidId(dep);
            defer std.heap.page_allocator.free(from_id);
            try w.print("    {s} --> {s}\n", .{ from_id, to_id });
        }

        // Serial dependencies (bold arrow with label)
        for (task.deps_serial) |dep| {
            if (filter != null and !filter.?.contains(dep)) continue;
            const from_id = try mermaidId(dep);
            defer std.heap.page_allocator.free(from_id);
            try w.print("    {s} -->|serial| {s}\n", .{ from_id, to_id });
        }

        // Conditional dependencies (dashed arrow with label)
        for (task.deps_if) |dep| {
            if (filter != null and !filter.?.contains(dep.task)) continue;
            const from_id = try mermaidId(dep.task);
            defer std.heap.page_allocator.free(from_id);
            try w.print("    {s} -.->|if: {s}| {s}\n", .{ from_id, dep.condition, to_id });
        }

        // Optional dependencies (dotted arrow with label)
        for (task.deps_optional) |dep| {
            if (filter != null and !filter.?.contains(dep)) continue;
            const from_id = try mermaidId(dep);
            defer std.heap.page_allocator.free(from_id);
            try w.print("    {s} -.-> {s}\n", .{ from_id, to_id });
        }
    }
}

/// Render task graph in ASCII tree format
fn renderTasksAscii(
    w: *std.Io.Writer,
    config: *const loader.Config,
    filter: ?*const std.StringHashMap(void),
    use_color: bool,
) !void {
    var task_count: usize = 0;
    if (filter != null) {
        var task_it = config.tasks.iterator();
        while (task_it.next()) |entry| {
            if (filter.?.contains(entry.key_ptr.*)) task_count += 1;
        }
    } else {
        task_count = config.tasks.count();
    }

    if (task_count == 0) {
        try w.writeAll("(no tasks defined)\n");
        return;
    }

    try color.printBold(w, use_color, "Task Dependency Graph ({d} tasks)\n\n", .{task_count});

    // Iterate through all tasks
    var task_it = config.tasks.iterator();
    while (task_it.next()) |entry| {
        const task = entry.value_ptr;
        if (filter != null and !filter.?.contains(task.name)) continue;

        // Print task name
        try w.print("● {s}", .{task.name});

        // Print description if available
        if (task.description) |desc| {
            try color.printDim(w, use_color, " — {s}", .{desc.getShort()});
        }
        try w.writeAll("\n");

        // Print command (indented, dimmed)
        if (task.cmd.len > 0) {
            try color.printDim(w, use_color, "  cmd: {s}\n", .{task.cmd});
        }

        // Count total dependencies
        const total_deps = task.deps.len + task.deps_serial.len + task.deps_if.len + task.deps_optional.len;

        if (total_deps > 0) {
            // Print parallel dependencies
            for (task.deps, 0..) |dep, i| {
                const is_last = (i == task.deps.len - 1) and
                                task.deps_serial.len == 0 and
                                task.deps_if.len == 0 and
                                task.deps_optional.len == 0;
                const prefix = if (is_last) "  └─" else "  ├─";
                try color.printDim(w, use_color, "{s} {s}\n", .{ prefix, dep });
            }

            // Print serial dependencies
            for (task.deps_serial, 0..) |dep, i| {
                const is_last = (i == task.deps_serial.len - 1) and
                                task.deps_if.len == 0 and
                                task.deps_optional.len == 0;
                const prefix = if (is_last) "  └─" else "  ├─";
                try color.printDim(w, use_color, "{s} {s} ", .{ prefix, dep });
                try color.printWarning(w, use_color, "(serial)\n", .{});
            }

            // Print conditional dependencies
            for (task.deps_if, 0..) |dep, i| {
                const is_last = (i == task.deps_if.len - 1) and task.deps_optional.len == 0;
                const prefix = if (is_last) "  └─" else "  ├─";
                try color.printDim(w, use_color, "{s} {s} ", .{ prefix, dep.task });
                try color.printInfo(w, use_color, "(if: {s})\n", .{dep.condition});
            }

            // Print optional dependencies
            for (task.deps_optional, 0..) |dep, i| {
                const is_last = (i == task.deps_optional.len - 1);
                const prefix = if (is_last) "  └─" else "  ├─";
                try color.printDim(w, use_color, "{s} {s} ", .{ prefix, dep });
                try color.printDim(w, use_color, "(optional)\n", .{});
            }
        }

        try w.writeAll("\n");
    }
}

/// Render task graph in Graphviz DOT format
fn renderTasksDot(
    w: *std.Io.Writer,
    config: *const loader.Config,
    filter: ?*const std.StringHashMap(void),
    _: bool,
) !void {
    try w.writeAll("digraph tasks {\n");
    try w.writeAll("  rankdir=LR;\n");
    try w.writeAll("  node [shape=box, style=rounded];\n\n");

    // Define nodes with task metadata
    var task_it = config.tasks.iterator();
    while (task_it.next()) |entry| {
        const task = entry.value_ptr;
        if (filter != null and !filter.?.contains(task.name)) continue;
        const name = try sanitizeDotId(task.name);
        defer std.heap.page_allocator.free(name);

        try w.print("  \"{s}\" [label=\"{s}", .{ name, name });

        // Add description as subtitle if available
        if (task.description) |desc| {
            // Escape quotes in description
            const desc_str = desc.getShort();
            var escaped = std.ArrayList(u8).empty;
            defer escaped.deinit(std.heap.page_allocator);

            for (desc_str) |c| {
                if (c == '"') {
                    try escaped.append(std.heap.page_allocator, '\\');
                }
                try escaped.append(std.heap.page_allocator, c);
            }

            try w.print("\\n{s}", .{escaped.items});
        }

        try w.writeAll("\"];\n");
    }

    try w.writeAll("\n");

    // Define edges (dependencies)
    task_it = config.tasks.iterator();
    while (task_it.next()) |entry| {
        const task = entry.value_ptr;
        if (filter != null and !filter.?.contains(task.name)) continue;
        const from = try sanitizeDotId(task.name);
        defer std.heap.page_allocator.free(from);

        // Parallel dependencies (solid line)
        for (task.deps) |dep| {
            if (filter != null and !filter.?.contains(dep)) continue;
            const to = try sanitizeDotId(dep);
            defer std.heap.page_allocator.free(to);
            try w.print("  \"{s}\" -> \"{s}\";\n", .{ to, from });
        }

        // Serial dependencies (bold line)
        for (task.deps_serial) |dep| {
            if (filter != null and !filter.?.contains(dep)) continue;
            const to = try sanitizeDotId(dep);
            defer std.heap.page_allocator.free(to);
            try w.print("  \"{s}\" -> \"{s}\" [style=bold, label=\"serial\"];\n", .{ to, from });
        }

        // Conditional dependencies (dashed line)
        for (task.deps_if) |dep| {
            if (filter != null and !filter.?.contains(dep.task)) continue;
            const to = try sanitizeDotId(dep.task);
            defer std.heap.page_allocator.free(to);
            try w.print("  \"{s}\" -> \"{s}\" [style=dashed, label=\"{s}\"];\n", .{ to, from, dep.condition });
        }

        // Optional dependencies (dotted line)
        for (task.deps_optional) |dep| {
            if (filter != null and !filter.?.contains(dep)) continue;
            const to = try sanitizeDotId(dep);
            defer std.heap.page_allocator.free(to);
            try w.print("  \"{s}\" -> \"{s}\" [style=dotted, label=\"optional\"];\n", .{ to, from });
        }
    }

    try w.writeAll("}\n");
}

/// Render task graph in JSON format
fn renderTasksJson(
    w: *std.Io.Writer,
    config: *const loader.Config,
    filter: ?*const std.StringHashMap(void),
    _: bool,
) !void {
    const JsonArr = sailor.fmt.JsonArray(*std.Io.Writer);

    try w.writeAll("{\"tasks\":");
    var tasks_arr = try JsonArr.init(w);

    var task_it = config.tasks.iterator();
    while (task_it.next()) |entry| {
        const task = entry.value_ptr;
        if (filter != null and !filter.?.contains(task.name)) continue;
        var obj = try tasks_arr.beginObject();

        // Basic task metadata
        try obj.addString("name", task.name);
        try obj.addString("cmd", task.cmd);

        if (task.description) |desc| {
            try obj.addString("description", desc.getShort());
        }

        if (task.cwd) |cwd| {
            try obj.addString("cwd", cwd);
        }

        // Dependencies arrays
        try obj.writer.writeAll(",\"deps\":");
        var deps_arr = try JsonArr.init(w);
        for (task.deps) |dep| {
            try deps_arr.addString(dep);
        }
        try deps_arr.end();

        try obj.writer.writeAll(",\"deps_serial\":");
        var serial_arr = try JsonArr.init(w);
        for (task.deps_serial) |dep| {
            try serial_arr.addString(dep);
        }
        try serial_arr.end();

        try obj.writer.writeAll(",\"deps_if\":");
        var if_arr = try JsonArr.init(w);
        for (task.deps_if) |dep| {
            var if_obj = try if_arr.beginObject();
            try if_obj.addString("task", dep.task);
            try if_obj.addString("condition", dep.condition);
            try if_obj.end();
        }
        try if_arr.end();

        try obj.writer.writeAll(",\"deps_optional\":");
        var opt_arr = try JsonArr.init(w);
        for (task.deps_optional) |dep| {
            try opt_arr.addString(dep);
        }
        try opt_arr.end();

        // Tags
        if (task.tags.len > 0) {
            try obj.writer.writeAll(",\"tags\":");
            var tags_arr = try JsonArr.init(w);
            for (task.tags) |tag| {
                try tags_arr.addString(tag);
            }
            try tags_arr.end();
        }

        // Environment variables
        if (task.env.len > 0) {
            try obj.writer.writeAll(",\"env\":{");
            for (task.env, 0..) |kv, i| {
                if (i > 0) try obj.writer.writeAll(",");
                try obj.writer.print("\"{s}\":\"{s}\"", .{ kv[0], kv[1] });
            }
            try obj.writer.writeAll("}");
        }

        // Timeout
        if (task.timeout_ms) |timeout| {
            try obj.writer.print(",\"timeout_ms\":{d}", .{timeout});
        }

        try obj.end();
    }

    try tasks_arr.end();
    try w.writeAll("}\n");
}

/// Main entry point for `zr graph` command
pub fn graphCommand(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    config_path: []const u8,
    as_json: bool,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
    use_color: bool,
) !u8 {
    var given: options.Args(SYNTAX) = .init(allocator);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    const is_ascii = given.has("ascii");
    if (given.parser.values.count() == @intFromBool(is_ascii)) {
        const shape: graph_levels.Shape = if (as_json) .json else if (is_ascii) .tree else .text;
        return graph_levels.write(io, allocator, config_path, shape, w, ew, use_color);
    }
    const format = if (is_ascii) .ascii else given.choice(GraphFormat, "format") orelse .ascii;
    const type_explicit = given.has("type");
    var graph_type = given.choice(GraphType, "type") orelse .workspace;
    const affected_base = given.text("affected");
    const group_filter = given.text("group");
    const from_task = given.text("from");
    const to_task = given.text("to");
    const max_depth = given.number("depth");
    const cycles_only = given.has("cycles-only");

    // Backward compatibility: when --type wasn't given explicitly and the
    // config has no [workspace] section, render as a task graph instead of
    // erroring — unless the requested format/flag only makes sense for a
    // workspace graph (html rendering, --affected highlighting).
    if (!type_explicit and graph_type == .workspace and affected_base == null and
        format != .html)
    {
        var peek_config = loader.loadFromFile(io, allocator, config_path) catch null;
        if (peek_config) |*pc| {
            defer pc.deinit();
            if (pc.workspace == null) graph_type = .tasks;
        }
    }

    // Handle tasks graph (new in v1.58.0)
    if (graph_type == .tasks) {
        // Load task configuration
        var config = (try common.loadConfig(io, allocator, config_path, null, ew, use_color)) orelse return 1;
        defer config.deinit();

        // Compute task filter if any filters are requested
        var filter_owned: ?std.StringHashMap(void) = null;
        defer if (filter_owned) |*f| f.deinit();

        if (cycles_only) {
            var dag = try common.buildDag(io, allocator, &config, common.folderOf(config_path));
            defer dag.deinit();
            if (!try common.findCircle(allocator, &config, &dag, "graph", w, false)) {
                try w.writeAll("No cycles detected.\n");
            }
            return 0;
        }

        if (group_filter != null or from_task != null or to_task != null) {
            var filter = std.StringHashMap(void).init(allocator);

            // Start with all tasks
            var it = config.tasks.iterator();
            while (it.next()) |entry| try filter.put(entry.key_ptr.*, {});

            if (group_filter) |gf| {
                const prefix = try std.fmt.allocPrint(allocator, "{s}.", .{gf});
                defer allocator.free(prefix);
                var keys_to_remove = std.ArrayList([]const u8).empty;
                defer keys_to_remove.deinit(allocator);
                var kit = filter.keyIterator();
                while (kit.next()) |key| {
                    if (!std.mem.startsWith(u8, key.*, prefix) and !std.mem.eql(u8, key.*, gf)) {
                        try keys_to_remove.append(allocator, key.*);
                    }
                }
                for (keys_to_remove.items) |key| _ = filter.remove(key);
            }

            if (from_task) |from| {
                var downstream = try collectDownstream(allocator, &config, from, max_depth);
                defer downstream.deinit();
                var kit = filter.keyIterator();
                var to_remove = std.ArrayList([]const u8).empty;
                defer to_remove.deinit(allocator);
                while (kit.next()) |key| {
                    if (!downstream.contains(key.*)) try to_remove.append(allocator, key.*);
                }
                for (to_remove.items) |key| _ = filter.remove(key);
            }

            if (to_task) |to| {
                var upstream = try collectUpstream(allocator, &config, to, max_depth);
                defer upstream.deinit();
                var kit = filter.keyIterator();
                var to_remove = std.ArrayList([]const u8).empty;
                defer to_remove.deinit(allocator);
                while (kit.next()) |key| {
                    if (!upstream.contains(key.*)) try to_remove.append(allocator, key.*);
                }
                for (to_remove.items) |key| _ = filter.remove(key);
            }

            filter_owned = filter;
        }

        const filter_ptr: ?*const std.StringHashMap(void) = if (filter_owned) |*f| f else null;

        // Render task graph in requested format
        switch (format) {
            .ascii => try renderTasksAscii(w, &config, filter_ptr, use_color),
            .dot => try renderTasksDot(w, &config, filter_ptr, use_color),
            .json => try renderTasksJson(w, &config, filter_ptr, use_color),
            .mermaid => try renderTasksMermaid(w, &config, filter_ptr),
            .html => {
                try color.printError(ew, use_color, "✗ [graph]: HTML format is only for workspace graphs\n\n  Hint: Use --format=mermaid for task graphs, or run from a workspace\n", .{});
                return 1;
            },
        }
        return 0;
    }

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const settings: RunOptions = .{ .config_path = config_path, .use_color = use_color };
    var project = try members.open(io, allocator, arena, &settings, ew) orelse return 1;
    defer project.deinit();
    const nodes = try membersOf(io, arena, &project);
    if (affected_base) |base| {
        const all = try arena.alloc(members.Member, nodes.len);
        for (all, nodes) |*member, node| member.* = .{ .folder = node.path };
        const marks = try members.markChanged(io, arena, all, base, "graph", use_color, ew) orelse
            return 1;
        for (nodes, marks) |*node, mark| node.is_affected = mark;
    }

    // Render workspace graph in requested format
    switch (format) {
        .ascii => try renderAscii(w, nodes, use_color),
        .dot => try renderDot(w, nodes, use_color),
        .json => try renderJson(w, nodes, use_color),
        .html => try renderHtml(w, nodes, use_color),
        .mermaid => {
            try color.printError(ew, use_color, "graph: mermaid format is only for task graphs (use --type=tasks)\n", .{});
            return 1;
        },
    }

    return 0;
}
