// src/graph/topo_sort.zig
//
// Topological sort for task dependency resolution
//
// NOTE: We keep a custom Kahn's algorithm implementation here instead of using
// zuda's topological_sort because of semantic differences in edge direction:
// - zr's DAG: edge A→B means "A depends on B" (dependency relationship)
// - zuda's topo sort: edge A→B means "A before B" (ordering relationship)
// Converting between these semantics would require reversing all edges, which
// defeats the purpose of using a library. The custom impl is simple and correct.

const std = @import("std");
const DAG = @import("dag.zig").DAG;
const cycle_detect = @import("cycle_detect.zig");

/// Result of topological sort
pub const TopoSortResult = struct {
    /// Sorted task names in execution order
    /// If there are multiple valid orders, this is one of them
    order: std.ArrayList([]const u8),

    /// Indicates if the sort was successful
    success: bool,

    /// Error message if sort failed (e.g., due to cycle)
    error_message: ?[]const u8,

    pub fn deinit(self: *TopoSortResult, allocator: std.mem.Allocator) void {
        for (self.order.items) |node| {
            allocator.free(node);
        }
        self.order.deinit(allocator);

        if (self.error_message) |msg| {
            allocator.free(msg);
        }
    }
};

/// Perform topological sort using Kahn's Algorithm
/// Returns the sorted order of tasks for execution
pub fn topoSort(allocator: std.mem.Allocator, dag: *const DAG) !TopoSortResult {
    // First, check for cycles
    var cycle_result = try cycle_detect.detectCycle(allocator, dag);
    defer cycle_result.deinit(allocator);

    if (cycle_result.has_cycle) {
        var error_msg = std.ArrayList(u8).empty;
        defer error_msg.deinit(allocator);

        try error_msg.appendSlice(allocator, "Cycle detected in dependency graph: ");

        if (cycle_result.cycle_path) |path| {
            for (path.items, 0..) |node, i| {
                if (i > 0) try error_msg.appendSlice(allocator, " -> ");
                try error_msg.appendSlice(allocator, node);
            }
        }

        return TopoSortResult{
            .order = std.ArrayList([]const u8).empty,
            .success = false,
            .error_message = try allocator.dupe(u8, error_msg.items),
        };
    }

    // Calculate in-degrees: each node's in-degree = number of its dependencies
    // Nodes with in-degree 0 have no dependencies and can execute first
    var in_degree = std.StringHashMap(usize).init(allocator);
    defer in_degree.deinit();

    var it = dag.nodes().iterator();
    defer it.deinit();
    while (it.next()) |entry| {
        const node = entry.value_ptr;
        try in_degree.put(entry.key_ptr, node.dependencies.items.len);
    }

    // Queue for nodes with in-degree 0 (no dependencies)
    var queue = std.ArrayList([]const u8).empty;
    defer queue.deinit(allocator);

    var degree_it = in_degree.iterator();
    while (degree_it.next()) |entry| {
        if (entry.value_ptr.* == 0) {
            try queue.append(allocator, entry.key_ptr.*);
        }
    }

    // Result list
    var result = std.ArrayList([]const u8).empty;
    errdefer {
        for (result.items) |node| {
            allocator.free(node);
        }
        result.deinit(allocator);
    }

    // Process nodes in topological order.
    // When a node is processed, decrement in-degree of all nodes that depend on it.
    while (queue.items.len > 0) {
        const current = queue.orderedRemove(0);
        try result.append(allocator, try allocator.dupe(u8, current));

        // Find all nodes that have `current` as a dependency and reduce their in-degree
        var it2 = dag.nodes().iterator();
        defer it2.deinit();
        while (it2.next()) |entry| {
            const node = entry.value_ptr;
            for (node.dependencies.items) |dep| {
                if (std.mem.eql(u8, dep, current)) {
                    const degree = in_degree.getPtr(entry.key_ptr) orelse continue;
                    degree.* -= 1;
                    if (degree.* == 0) {
                        try queue.append(allocator, entry.key_ptr);
                    }
                    break;
                }
            }
        }
    }

    return TopoSortResult{
        .order = result,
        .success = true,
        .error_message = null,
    };
}

/// Get execution levels - groups of tasks that can be executed in parallel
/// Level 0 = tasks with no dependencies
/// Level 1 = tasks that depend only on level 0 tasks, etc.
pub const ExecutionLevels = struct {
    levels: std.ArrayList(std.ArrayList([]const u8)),

    pub fn deinit(self: *ExecutionLevels, allocator: std.mem.Allocator) void {
        for (self.levels.items) |*level| {
            for (level.items) |node| {
                allocator.free(node);
            }
            level.deinit(allocator);
        }
        self.levels.deinit(allocator);
    }
};

/// Get execution levels for parallel execution planning
pub fn getExecutionLevels(allocator: std.mem.Allocator, dag: *const DAG) !ExecutionLevels {
    var levels = std.ArrayList(std.ArrayList([]const u8)).empty;
    errdefer {
        for (levels.items) |*level| {
            for (level.items) |node| {
                allocator.free(node);
            }
            level.deinit(allocator);
        }
        levels.deinit(allocator);
    }

    // Track which nodes have been processed
    var processed = std.StringHashMap(bool).init(allocator);
    defer processed.deinit();

    {
        var it = dag.nodes().iterator();
        defer it.deinit();
        while (it.next()) |entry| {
            try processed.put(entry.key_ptr, false);
        }
    }

    // Each productive pass processes >= 1 node, so node_count + 1 passes always suffice.
    for (0..processed.count() + 1) |_| {
        var current_level = std.ArrayList([]const u8).empty;
        errdefer {
            for (current_level.items) |node| {
                allocator.free(node);
            }
            current_level.deinit(allocator);
        }

        // Find nodes whose dependencies are all processed
        var it3 = dag.nodes().iterator();
        defer it3.deinit();
        while (it3.next()) |entry| {
            const node_name = entry.key_ptr;
            const node = entry.value_ptr;

            if (processed.get(node_name).?) {
                continue;
            }

            var all_deps_processed = true;
            for (node.dependencies.items) |dep| {
                if (!processed.get(dep).?) {
                    all_deps_processed = false;
                    break;
                }
            }

            if (all_deps_processed) {
                try current_level.append(allocator, try allocator.dupe(u8, node_name));
            }
        }

        if (current_level.items.len == 0) {
            // Check for cycle before deinit — if unprocessed nodes remain, it's a cycle.
            // We must check first so that errdefer for current_level doesn't double-free.
            var has_unprocessed = false;
            var proc_it = processed.iterator();
            while (proc_it.next()) |entry| {
                if (!entry.value_ptr.*) {
                    has_unprocessed = true;
                    break;
                }
            }
            current_level.deinit(allocator);
            current_level = .empty; // reset so errdefer doesn't double-free
            if (has_unprocessed) {
                return error.CycleDetected;
            }
            break;
        }

        // Mark current level as processed
        for (current_level.items) |node_name| {
            try processed.put(node_name, true);
        }

        try levels.append(allocator, current_level);
    } else unreachable; // Each pass fills one more node, so the empty pass arrives by then.

    return ExecutionLevels{ .levels = levels };
}

test "topo sort: simple linear chain" {
    const allocator = std.testing.allocator;

    var dag = DAG.init(allocator);
    defer dag.deinit();

    try dag.addEdge("c", "b");
    try dag.addEdge("b", "a");

    var result = try topoSort(allocator, &dag);
    defer result.deinit(allocator);

    try std.testing.expect(result.success);
    try std.testing.expect(result.order.items.len == 3);

    // a should come before b, b should come before c
    var a_idx: usize = 0;
    var b_idx: usize = 0;
    var c_idx: usize = 0;

    for (result.order.items, 0..) |node, i| {
        if (std.mem.eql(u8, node, "a")) a_idx = i;
        if (std.mem.eql(u8, node, "b")) b_idx = i;
        if (std.mem.eql(u8, node, "c")) c_idx = i;
    }

    try std.testing.expect(a_idx < b_idx);
    try std.testing.expect(b_idx < c_idx);
}

test "topo sort: parallel branches" {
    const allocator = std.testing.allocator;

    var dag = DAG.init(allocator);
    defer dag.deinit();

    try dag.addEdge("deploy", "build-frontend");
    try dag.addEdge("deploy", "build-backend");
    try dag.addEdge("build-frontend", "install");
    try dag.addEdge("build-backend", "install");

    var result = try topoSort(allocator, &dag);
    defer result.deinit(allocator);

    try std.testing.expect(result.success);
    try std.testing.expect(result.order.items.len == 4);
}

test "topo sort: cycle detection" {
    const allocator = std.testing.allocator;

    var dag = DAG.init(allocator);
    defer dag.deinit();

    try dag.addEdge("a", "b");
    try dag.addEdge("b", "c");
    try dag.addEdge("c", "a");

    var result = try topoSort(allocator, &dag);
    defer result.deinit(allocator);

    try std.testing.expect(!result.success);
    try std.testing.expect(result.error_message != null);
}

test "execution levels: simple case" {
    const allocator = std.testing.allocator;

    var dag = DAG.init(allocator);
    defer dag.deinit();

    try dag.addEdge("test", "build");
    try dag.addEdge("lint", "build");
    try dag.addEdge("deploy", "test");
    try dag.addEdge("deploy", "lint");

    var levels = try getExecutionLevels(allocator, &dag);
    defer levels.deinit(allocator);

    try std.testing.expect(levels.levels.items.len == 3);
    // Level 0: build
    try std.testing.expect(levels.levels.items[0].items.len == 1);
    // Level 1: test, lint (can run in parallel)
    try std.testing.expect(levels.levels.items[1].items.len == 2);
    // Level 2: deploy
    try std.testing.expect(levels.levels.items[2].items.len == 1);
}

test "execution levels: no dependencies" {
    const allocator = std.testing.allocator;

    var dag = DAG.init(allocator);
    defer dag.deinit();

    try dag.addNode("a");
    try dag.addNode("b");
    try dag.addNode("c");

    var levels = try getExecutionLevels(allocator, &dag);
    defer levels.deinit(allocator);

    try std.testing.expect(levels.levels.items.len == 1);
    try std.testing.expect(levels.levels.items[0].items.len == 3);
}

test "execution levels: chain as deep as the loop bound is not truncated" {
    const allocator = std.testing.allocator;

    var dag = DAG.init(allocator);
    defer dag.deinit();

    // A chain of N nodes needs N productive iterations plus one empty terminating iteration,
    // the widest case the loop bound must admit. Names outlive the DAG's edges, so an arena
    // owns them (the graph keeps edge endpoints by slice, not by copy).
    const chain_len: usize = 40;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var prev: []const u8 = try std.fmt.allocPrint(arena, "t{d}", .{0});
    try dag.addNode(prev);
    for (1..chain_len) |i| {
        const name = try std.fmt.allocPrint(arena, "t{d}", .{i});
        try dag.addEdge(name, prev);
        prev = name;
    }

    var levels = try getExecutionLevels(allocator, &dag);
    defer levels.deinit(allocator);

    try std.testing.expectEqual(chain_len, levels.levels.items.len);
    for (levels.levels.items) |level| {
        try std.testing.expectEqual(@as(usize, 1), level.items.len);
    }
}

test "execution levels: acyclic prefix followed by a cycle reports CycleDetected" {
    const allocator = std.testing.allocator;

    var dag = DAG.init(allocator);
    defer dag.deinit();

    try dag.addNode("root");
    try dag.addEdge("a", "root");
    try dag.addEdge("a", "b");
    try dag.addEdge("b", "a");

    try std.testing.expectError(error.CycleDetected, getExecutionLevels(allocator, &dag));
}
