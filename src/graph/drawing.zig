//! What needs what, as text and in the formats of other tools.

const std = @import("std");
const color = @import("../output/color.zig");
const task_graph = @import("task_graph.zig");
const topo_sort = @import("topo_sort.zig");
const DAG = @import("dag.zig").DAG;

const Allocator = std.mem.Allocator;
const Text = []const u8;
const Texts = []const Text;
const Writer = std.Io.Writer;

pub const Format = enum { text, ascii, dot, json, mermaid, html };

pub const Need = struct {
    name: Text,
    kind: enum { always, serial, conditional, optional } = .always,
    /// Of a conditional one.
    condition: Text = "",
    /// Whether it has to come first as things are now.
    counts: bool = true,

    /// What is special about it.
    fn label(self: Need, arena: Allocator) error{OutOfMemory}!Text {
        return switch (self.kind) {
            .always => "",
            .conditional => std.fmt.allocPrint(arena, "if: {s}", .{self.condition}),
            .serial, .optional => |kind| @tagName(kind),
        };
    }
};

pub const Node = struct {
    name: Text,
    about: Text = "",
    /// Some of these may not be in the graph.
    needs: []const Need = &.{},
    is_marked: bool = false,
};

pub const Graph = struct {
    name: Text,
    nodes: []const Node,
    /// Whether an arrow goes from what comes first to what needs it.
    is_in_time: bool = false,

    /// Nodes of which each needs the next one, and the last one the first. Null if there are none.
    pub fn findCircle(self: Graph, arena: Allocator) !?[]const Text {
        const names = try arena.alloc(Text, self.nodes.len);
        for (names, self.nodes) |*name, node| name.* = node.name;
        return task_graph.findCircle(arena, &try self.dag(arena), names);
    }

    /// Groups of nodes. Each needs only nodes in the groups before its own. No nodes may need each
    /// other.
    pub fn levels(self: Graph, arena: Allocator) ![]const []const Node {
        const found = try topo_sort.getExecutionLevels(arena, &try self.dag(arena));
        const all = try arena.alloc([]const Node, found.levels.items.len);
        for (all, found.levels.items) |*level, names| {
            const nodes = try arena.alloc(Node, names.items.len);
            for (nodes, names.items) |*node, name| node.* = self.nodes[self.find(name).?];
            std.mem.sort(Node, nodes, {}, isBefore);
            level.* = nodes;
        }
        return all;
    }

    pub fn isBefore(_: void, a: Node, b: Node) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }

    pub fn find(self: Graph, name: Text) ?usize {
        for (self.nodes, 0..) |node, index| if (std.mem.eql(u8, node.name, name)) return index;
        return null;
    }

    /// The node at `index` needs the one at `needed`.
    pub const Edge = struct { index: usize, needed: usize, need: Need };

    pub fn edges(self: Graph, arena: Allocator) error{OutOfMemory}![]const Edge {
        var all: std.ArrayList(Edge) = .empty;
        for (self.nodes, 0..) |node, index| for (node.needs) |need| {
            const needed = self.find(need.name) orelse continue;
            try all.append(arena, .{ .index = index, .needed = needed, .need = need });
        };
        return all.items;
    }

    fn dag(self: Graph, arena: Allocator) !DAG {
        var all: DAG = .init(arena);
        for (self.nodes) |node| try all.addNode(node.name);
        for (try self.edges(arena)) |edge| {
            if (edge.need.counts) try all.addEdge(self.nodes[edge.index].name, edge.need.name);
        }
        return all;
    }

    /// Writes it in any format but JSON, which is not the same for all graphs. No nodes may need
    /// each other in the first two formats.
    pub fn write(
        self: Graph,
        arena: Allocator,
        format: Format,
        w: *Writer,
        use_color: bool,
    ) !void {
        switch (format) {
            .text => try self.writeLevels(arena, w, use_color),
            .ascii => try self.writeTree(arena, w, use_color),
            .dot => try self.writeDot(arena, w),
            .mermaid => try self.writeMermaid(arena, w),
            .html => try self.writePage(arena, w),
            .json => unreachable, // proof: the caller has a document of its own for it
        }
    }

    fn writeLevels(self: Graph, arena: Allocator, w: *Writer, use_color: bool) !void {
        try color.printHeader(w, use_color, "Dependency Graph:\n", .{});
        for (try self.levels(arena), 0..) |nodes, index| {
            try color.printDim(w, use_color, "  Level {d}:\n", .{index});
            for (nodes) |node| {
                try w.writeAll("    ");
                try color.printInfo(w, use_color, "{s}", .{node.name});
                for (node.needs, 0..) |need, place| {
                    const before = if (place == 0) " -> [" else ", ";
                    try color.printDim(w, use_color, "{s}{s}", .{ before, need.name });
                    const label = try need.label(arena);
                    if (label.len > 0) try color.printDim(w, use_color, " ({s})", .{label});
                }
                if (node.needs.len > 0) try color.printDim(w, use_color, "]", .{});
                try writeMark(node, w, use_color);
            }
        }
    }

    fn writeMark(node: Node, w: *Writer, use_color: bool) !void {
        if (node.is_marked) try color.printBold(w, use_color, " (affected)", .{});
        try w.writeByte('\n');
    }

    /// Each node is below one that it needs. One that needs several is there several times.
    fn writeTree(self: Graph, arena: Allocator, w: *Writer, use_color: bool) !void {
        try color.printHeader(w, use_color, "Dependency Graph:\n", .{});
        const dependents = try arena.alloc(std.ArrayList(usize), self.nodes.len);
        @memset(dependents, .empty);
        const is_first = try arena.alloc(bool, self.nodes.len);
        @memset(is_first, true);
        for (try self.edges(arena)) |edge| if (edge.need.counts) {
            try dependents[edge.needed].append(arena, edge.index);
            is_first[edge.index] = false;
        };
        var first: std.ArrayList(usize) = .empty;
        for (is_first, 0..) |is, index| if (is) try first.append(arena, index);
        const is_seen = try arena.alloc(bool, self.nodes.len);
        @memset(is_seen, false);
        const tree: Tree = .{
            .graph = self,
            .below = dependents,
            .is_seen = is_seen,
            .arena = arena,
            .w = w,
            .use_color = use_color,
        };
        try tree.writeBranches(first.items, "");
    }

    /// Each of `names` with what it needs below it, and so on.
    pub fn writeNeeds(
        self: Graph,
        arena: Allocator,
        names: Texts,
        w: *Writer,
        use_color: bool,
    ) !void {
        const needed = try arena.alloc(std.ArrayList(usize), self.nodes.len);
        @memset(needed, .empty);
        for (try self.edges(arena)) |edge| if (edge.need.counts) {
            try needed[edge.index].append(arena, edge.needed);
        };
        const is_seen = try arena.alloc(bool, self.nodes.len);
        @memset(is_seen, false);
        const tree: Tree = .{
            .graph = self,
            .below = needed,
            .is_seen = is_seen,
            .arena = arena,
            .w = w,
            .use_color = use_color,
        };
        for (names) |name| try tree.writeNode(self.find(name).?, "");
    }

    fn writeDot(self: Graph, arena: Allocator, w: *Writer) !void {
        try w.print("digraph {s} {{\n  rankdir=LR;\n", .{self.name});
        try w.writeAll("  node [shape=box, style=rounded];\n\n");
        for (self.nodes) |node| {
            try w.print("  \"{f}\"", .{quoted(node.name)});
            if (node.about.len > 0) {
                try w.print(" [label=\"{f}\\n{f}\"]", .{ quoted(node.name), quoted(node.about) });
            }
            if (node.is_marked) try w.writeAll(" [fillcolor=lightgreen, style=\"rounded,filled\"]");
            try w.writeAll(";\n");
        }
        try w.writeByte('\n');
        for (try self.arrows(arena)) |arrow| {
            const from = quoted(self.nodes[arrow.from].name);
            try w.print("  \"{f}\" -> \"{f}\"", .{ from, quoted(self.nodes[arrow.to].name) });
            const style = switch (arrow.need.kind) {
                .always => "",
                .serial => "bold",
                .conditional => "dashed",
                .optional => "dotted",
            };
            const label = quoted(arrow.label);
            if (style.len > 0) try w.print(" [style={s}, label=\"{f}\"]", .{ style, label });
            try w.writeAll(";\n");
        }
        try w.writeAll("}\n");
    }

    fn writeMermaid(self: Graph, arena: Allocator, w: *Writer) !void {
        try w.writeAll("flowchart LR\n");
        var has_marks = false;
        for (self.nodes, 0..) |node, index| {
            const about: Mermaid = .{ .text = node.about };
            try w.print("    n{d}[\"{f}", .{ index, Mermaid{ .text = node.name } });
            if (node.about.len > 0) try w.print("<br>{f}", .{about});
            try w.print("\"]{s}\n", .{if (node.is_marked) ":::marked" else ""});
            has_marks = has_marks or node.is_marked;
        }
        const all = try self.arrows(arena);
        if (all.len > 0) try w.writeByte('\n');
        for (all) |arrow| {
            const is_solid = arrow.need.kind == .always or arrow.need.kind == .serial;
            try w.print("    n{d} {s}", .{ arrow.from, if (is_solid) "-->" else "-.->" });
            const label: Mermaid = .{ .text = arrow.label };
            if (arrow.label.len > 0) try w.print("|\"{f}\"|", .{label});
            try w.print(" n{d}\n", .{arrow.to});
        }
        if (has_marks) try w.writeAll("\n    classDef marked fill:lightgreen\n");
    }

    /// A page that draws the graph in a browser.
    fn writePage(self: Graph, arena: Allocator, w: *Writer) !void {
        const Point = struct { name: Text, about: Text, is_marked: bool };
        const points = try arena.alloc(Point, self.nodes.len);
        for (points, self.nodes) |*point, node| {
            point.* = .{ .name = node.name, .about = node.about, .is_marked = node.is_marked };
        }
        const Link = struct { source: Text, target: Text, label: Text };
        const all = try self.arrows(arena);
        const links = try arena.alloc(Link, all.len);
        for (links, all) |*link, arrow| link.* = .{
            .source = self.nodes[arrow.from].name,
            .target = self.nodes[arrow.to].name,
            .label = arrow.label,
        };
        const data = .{ .nodes = points, .links = links };
        const json = try std.json.Stringify.valueAlloc(arena, data, .{});
        const parts = comptime std.mem.cut(u8, page, "/* what zr has found */").?;
        // A text with the end of the script in it would end the script.
        const safe = try std.mem.replaceOwned(u8, arena, json, "<", "\\u003c");
        try w.print("{s}{s}{s}", .{ parts[0], safe, parts[1] });
    }

    const page = @embedFile("page.html");

    const Arrow = struct { from: usize, to: usize, need: Need, label: Text };

    fn arrows(self: Graph, arena: Allocator) error{OutOfMemory}![]const Arrow {
        const all = try self.edges(arena);
        const found = try arena.alloc(Arrow, all.len);
        for (found, all) |*arrow, edge| arrow.* = .{
            .from = if (self.is_in_time) edge.needed else edge.index,
            .to = if (self.is_in_time) edge.index else edge.needed,
            .need = edge.need,
            .label = try edge.need.label(arena),
        };
        return found;
    }
};

const Tree = struct {
    graph: Graph,
    /// Of each node, those that stand below it.
    below: []const std.ArrayList(usize),
    is_seen: []bool,
    arena: Allocator,
    w: *Writer,
    use_color: bool,

    const Error = Writer.Error || error{OutOfMemory};

    fn writeBranches(self: Tree, nodes: []const usize, before: Text) Error!void {
        for (nodes, 1..) |index, number| {
            const is_last = number == nodes.len;
            const branch = if (is_last) "└── " else "├── ";
            try color.printDim(self.w, self.use_color, "{s}{s}", .{ before, branch });
            const more: Text = if (is_last) "    " else "│   ";
            try self.writeNode(index, try std.mem.concat(self.arena, u8, &.{ before, more }));
        }
    }

    /// The name of a node, and those below it with `before` in front of each line.
    fn writeNode(self: Tree, index: usize, before: Text) Error!void {
        const node = self.graph.nodes[index];
        try self.w.writeAll(node.name);
        if (self.is_seen[index]) {
            return color.printDim(self.w, self.use_color, " (see above)\n", .{});
        }
        self.is_seen[index] = true;
        try Graph.writeMark(node, self.w, self.use_color);
        try self.writeBranches(self.below[index].items, before);
    }
};

/// A text between two quotes, for Graphviz.
const Quoted = struct {
    text: Text,

    pub fn format(self: Quoted, w: *Writer) Writer.Error!void {
        for (self.text) |c| switch (c) {
            '"', '\\' => try w.writeAll(&.{ '\\', c }),
            '\n' => try w.writeAll("\\n"),
            else => try w.writeByte(c),
        };
    }
};

fn quoted(text: Text) Quoted {
    return .{ .text = text };
}

/// A text between two quotes, for Mermaid.
const Mermaid = struct {
    text: Text,

    pub fn format(self: Mermaid, w: *Writer) Writer.Error!void {
        for (self.text) |c| switch (c) {
            '"' => try w.writeAll("#quot;"),
            '#' => try w.writeAll("#35;"),
            '<' => try w.writeAll("#lt;"),
            '>' => try w.writeAll("#gt;"),
            '\n' => try w.writeAll("<br>"),
            else => try w.writeByte(c),
        };
    }
};

test "a circle, the levels and a tree" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const left: Need = .{ .name = "left", .kind = .conditional, .condition = "x", .counts = false };
    const graph: Graph = .{ .name = "g", .nodes = &.{
        .{ .name = "left", .needs = &.{.{ .name = "right" }} },
        .{ .name = "right", .needs = &.{left} },
    } };
    // A condition that is not met breaks the circle.
    try std.testing.expectEqual(null, try graph.findCircle(arena));
    try std.testing.expectEqual(2, (try graph.levels(arena)).len);
    var circle = graph;
    circle.nodes = &.{ graph.nodes[0], .{ .name = "right", .needs = &.{.{ .name = "left" }} } };
    try std.testing.expectEqual(2, (try circle.findCircle(arena)).?.len);

    var out: Writer.Allocating = .init(arena);
    try graph.write(arena, .ascii, &out.writer, false);
    try std.testing.expectEqualStrings(
        "Dependency Graph:\n\n└── right\n    └── left\n",
        out.written(),
    );
}
