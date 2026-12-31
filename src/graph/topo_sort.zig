//! The order in which tasks run: groups of them in which none needs another one.

const std = @import("std");
const DAG = @import("dag.zig").DAG;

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
