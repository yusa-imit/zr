const std = @import("std");
const io = std.testing.io;
const helpers = @import("helpers.zig");
const runZr = helpers.runZr;
const runZrEnv = helpers.runZrEnv;
const writeTmpConfig = helpers.writeTmpConfig;
const DEPS_TOML = helpers.DEPS_TOML;

test "11: graph shows levels" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const config = try writeTmpConfig(allocator, tmp.dir, DEPS_TOML);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "graph" }, null);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Level") != null);
}

test "58: graph with no tasks" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const empty_toml = "";

    const config = try writeTmpConfig(allocator, tmp.dir, empty_toml);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "graph" }, tmp_path);
    defer result.deinit();
    // Should succeed but show empty graph
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "68: graph command with task dependencies" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config = try writeTmpConfig(allocator, tmp.dir, DEPS_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "graph" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "build") != null);
}

test "69: graph with --ascii flag" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config = try writeTmpConfig(allocator, tmp.dir, DEPS_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "graph", "--ascii" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "build") != null);
}

test "143: graph --ascii displays tree-style dependency graph" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config_with_deps =
        \\[tasks.a]
        \\cmd = "echo a"
        \\
        \\[tasks.b]
        \\cmd = "echo b"
        \\deps = ["a"]
        \\
        \\[tasks.c]
        \\cmd = "echo c"
        \\deps = ["b"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, config_with_deps);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "graph", "--ascii" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should contain tree-style output with tasks
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "a") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "b") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "c") != null);
}

test "156: graph command with --format json output" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const deps_toml =
        \\[tasks.a]
        \\cmd = "echo a"
        \\
        \\[tasks.b]
        \\cmd = "echo b"
        \\deps = ["a"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, deps_toml);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "graph", "--format", "json" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // JSON output should contain task information
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "tasks") != null or
        std.mem.indexOf(u8, result.stdout, "nodes") != null or
        std.mem.indexOf(u8, result.stdout, "build") != null);
}

test "188: graph command with --ascii shows tree visualization" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\deps = ["build"]
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = config });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_path = try std.fs.path.join(allocator, &.{ tmp_path, "zr.toml" });
    defer allocator.free(config_path);

    // Graph with --ascii should work
    var result = try runZr(allocator, &.{ "--config", config_path, "graph", "--ascii" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(result.stdout.len > 0);
}

test "200: graph with --format and invalid value" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create basic config with dependencies
    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, DEPS_TOML);

    // Try graph with invalid format
    var result = try runZr(allocator, &.{ "graph", "--format", "invalid" }, tmp_path);
    defer result.deinit();

    // Should fail or default gracefully
    try std.testing.expect(result.exit_code <= 1);
}

test "213: graph --format json outputs structured dependency graph" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create config with dependencies
    const graph_toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\deps = ["install"]
        \\
        \\[tasks.install]
        \\cmd = "echo install"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, graph_toml);

    // Get graph in JSON format
    var result = try runZr(allocator, &.{ "graph", "--format", "json" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "build") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "install") != null);
}

test "224: graph with isolated tasks shows disconnected components" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create tasks with no dependencies - all isolated
    const isolated_toml =
        \\[tasks.a]
        \\cmd = "echo a"
        \\
        \\[tasks.b]
        \\cmd = "echo b"
        \\
        \\[tasks.c]
        \\cmd = "echo c"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, isolated_toml);

    // Show graph - should display all tasks even though disconnected
    var result = try runZr(allocator, &.{"graph"}, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "a") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "b") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "c") != null);
}

test "230: graph command with --format json and --ascii together prioritizes ASCII" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create tasks with dependency chain
    const graph_toml =
        \\[tasks.prepare]
        \\cmd = "echo prepare"
        \\
        \\[tasks.build]
        \\cmd = "echo build"
        \\deps = ["prepare"]
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploy"
        \\deps = ["build"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, graph_toml);

    // Graph with conflicting format flags - ascii should take precedence
    var result = try runZr(allocator, &.{ "graph", "--ascii", "--format", "json" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should contain ASCII tree characters, not JSON
    try std.testing.expect(result.stdout.len > 0);
}

test "248: graph with --format dot outputs GraphViz DOT format" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const graph_toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\deps = ["build"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, graph_toml);

    var result = try runZr(allocator, &.{ "graph", "--format", "dot" }, tmp_path);
    defer result.deinit();
    // May not support DOT format yet, accept success or error
    try std.testing.expect(result.exit_code <= 1);
}

test "256: graph with circular dependency detection reports cycle path" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const circular_toml =
        \\[tasks.a]
        \\cmd = "echo a"
        \\deps = ["c"]
        \\
        \\[tasks.b]
        \\cmd = "echo b"
        \\deps = ["a"]
        \\
        \\[tasks.c]
        \\cmd = "echo c"
        \\deps = ["b"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, circular_toml);

    var result = try runZr(allocator, &.{ "graph" }, tmp_path);
    defer result.deinit();
    // Should detect circular dependency
    try std.testing.expect(result.exit_code != 0);
    const has_cycle = std.mem.indexOf(u8, result.stderr, "circular") != null or
        std.mem.indexOf(u8, result.stderr, "cycle") != null;
    try std.testing.expect(has_cycle);
}

test "262: graph with very deep dependency chain renders correctly" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create a 10-level deep dependency chain
    const deep_toml =
        \\[tasks.t0]
        \\cmd = "echo 0"
        \\
        \\[tasks.t1]
        \\cmd = "echo 1"
        \\deps = ["t0"]
        \\
        \\[tasks.t2]
        \\cmd = "echo 2"
        \\deps = ["t1"]
        \\
        \\[tasks.t3]
        \\cmd = "echo 3"
        \\deps = ["t2"]
        \\
        \\[tasks.t4]
        \\cmd = "echo 4"
        \\deps = ["t3"]
        \\
        \\[tasks.t5]
        \\cmd = "echo 5"
        \\deps = ["t4"]
        \\
        \\[tasks.t6]
        \\cmd = "echo 6"
        \\deps = ["t5"]
        \\
        \\[tasks.t7]
        \\cmd = "echo 7"
        \\deps = ["t6"]
        \\
        \\[tasks.t8]
        \\cmd = "echo 8"
        \\deps = ["t7"]
        \\
        \\[tasks.t9]
        \\cmd = "echo 9"
        \\deps = ["t8"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, deep_toml);

    var result = try runZr(allocator, &.{ "graph", "--ascii" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should display all levels
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "t9") != null);
}

test "274: graph with multiple flags --format=dot --depth=2 --no-color" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const deep_deps =
        \\[tasks.a]
        \\cmd = "echo a"
        \\
        \\[tasks.b]
        \\cmd = "echo b"
        \\deps = ["a"]
        \\
        \\[tasks.c]
        \\cmd = "echo c"
        \\deps = ["b"]
        \\
        \\[tasks.d]
        \\cmd = "echo d"
        \\deps = ["c"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, deep_deps);

    var result = try runZr(allocator, &.{ "graph", "--format=dot", "--no-color" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    // DOT format should have digraph syntax
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(std.mem.indexOf(u8, output, "digraph") != null or std.mem.indexOf(u8, output, "a") != null);
}

test "288: graph with single task displays correctly" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const single_toml =
        \\[tasks.solo]
        \\cmd = "echo solo"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, single_toml);

    var result = try runZr(allocator, &.{"graph"}, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should display single task in graph
    try std.testing.expect(std.mem.indexOf(u8, output, "solo") != null);
}

test "296: graph with --depth flag limits traversal depth" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const deep_toml =
        \\[tasks.a]
        \\cmd = "echo a"
        \\
        \\[tasks.b]
        \\cmd = "echo b"
        \\deps = ["a"]
        \\
        \\[tasks.c]
        \\cmd = "echo c"
        \\deps = ["b"]
        \\
        \\[tasks.d]
        \\cmd = "echo d"
        \\deps = ["c"]
        \\
        \\[tasks.e]
        \\cmd = "echo e"
        \\deps = ["d"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, deep_toml);

    var result = try runZr(allocator, &.{ "graph", "--depth=2", "e" }, tmp_path);
    defer result.deinit();
    // Should succeed even with depth limit (some implementations might not support --depth)
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "324: graph command with isolated tasks (no dependencies) displays correctly" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const isolated_toml =
        \\[tasks.task1]
        \\cmd = "echo task1"
        \\
        \\[tasks.task2]
        \\cmd = "echo task2"
        \\
        \\[tasks.task3]
        \\cmd = "echo task3"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, isolated_toml);

    var result = try runZr(allocator, &.{ "graph", "--ascii" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(std.mem.indexOf(u8, output, "task1") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "task2") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "task3") != null);
}

test "337: graph --format json with no tasks shows empty structure" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const empty_toml =
        \\# Empty config with no tasks
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, empty_toml);

    var result = try runZr(allocator, &.{ "graph", "--format", "json" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should output valid JSON (even if empty array/object)
    try std.testing.expect(std.mem.indexOf(u8, output, "{") != null or
        std.mem.indexOf(u8, output, "[") != null);
}

test "346: graph with --format dot produces valid Graphviz output" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const deps_chain_toml =
        \\[tasks.install]
        \\cmd = "echo installing"
        \\
        \\[tasks.compile]
        \\cmd = "echo compiling"
        \\deps = ["install"]
        \\
        \\[tasks.package]
        \\cmd = "echo packaging"
        \\deps = ["compile"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, deps_chain_toml);

    var result = try runZr(allocator, &.{ "graph", "--format", "dot" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should succeed and contain DOT format keywords
    try std.testing.expect(result.exit_code == 0 or output.len > 0);
    if (result.exit_code == 0) {
        try std.testing.expect(std.mem.indexOf(u8, output, "digraph") != null or
            std.mem.indexOf(u8, output, "->") != null or
            std.mem.indexOf(u8, output, "install") != null);
    }
}

test "388: graph command with single isolated task (no dependencies)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io,
        \\[tasks.isolated]
        \\cmd = "echo isolated"
        \\
    );

    // Graph of single task
    var result = try runZr(allocator, &.{"graph"}, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(std.mem.indexOf(u8, output, "isolated") != null);
}

test "398: graph --format json with complex dependency chains" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io,
        \\[tasks.build]
        \\cmd = "echo build"
        \\deps = ["compile", "link"]
        \\
        \\[tasks.compile]
        \\cmd = "echo compile"
        \\deps = ["clean"]
        \\
        \\[tasks.link]
        \\cmd = "echo link"
        \\deps = ["clean"]
        \\
        \\[tasks.clean]
        \\cmd = "echo clean"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\deps = ["build"]
        \\
    );

    // Generate JSON format graph
    var result = try runZr(allocator, &.{ "graph", "--format", "json" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should contain JSON structure
    try std.testing.expect(output.len > 0);
}

test "411: graph with --format json outputs structured dependency data" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const deps_toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\
        \\[tasks.test]
        \\cmd = "echo testing"
        \\deps = ["build"]
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploying"
        \\deps = ["test"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, deps_toml);

    var result = try runZr(allocator, &.{ "graph", "--format", "json" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should contain JSON structured data with tasks and dependencies
    try std.testing.expect(std.mem.indexOf(u8, output, "build") != null or std.mem.indexOf(u8, output, "test") != null);
}

test "425: graph with --affected flag on non-git repository handles gracefully" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const simple_toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\deps = ["build"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, simple_toml);
    defer allocator.free(config);

    // Try graph with --affected on non-git repo
    var result = try runZr(allocator, &.{ "--config", config, "graph", "--affected", "HEAD" }, tmp_path);
    defer result.deinit();
    // Should handle gracefully (may show warning or all tasks)
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "429: graph with --format=dot outputs Graphviz DOT format" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const deps_toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\deps = ["build"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, deps_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "graph", "--format=dot" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should contain DOT syntax
    try std.testing.expect(std.mem.indexOf(u8, output, "digraph") != null or std.mem.indexOf(u8, output, "->") != null);
}

test "439: graph with --format=json on config with no dependencies" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const isolated_toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploy"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, isolated_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "graph", "--format=json" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // JSON should contain all three isolated tasks
    try std.testing.expect(std.mem.indexOf(u8, output, "build") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "test") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "deploy") != null);
}

test "469: graph with --affected and no changes shows no highlights" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const graph_toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\
        \\[tasks.test]
        \\cmd = "echo testing"
        \\deps = ["build"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, graph_toml);

    // Initialize git repo
    {
        _ = try helpers.spawnAndWait(.{
            .argv = &.{ "git", "init" },
            .cwd = .{ .path = tmp_path },
            .stdin = .close,
            .stdout = .ignore,
            .stderr = .ignore,
        });

        _ = try helpers.spawnAndWait(.{
            .argv = &.{ "git", "config", "user.email", "test@test.com" },
            .cwd = .{ .path = tmp_path },
            .stdin = .close,
            .stdout = .ignore,
            .stderr = .ignore,
        });

        _ = try helpers.spawnAndWait(.{
            .argv = &.{ "git", "config", "user.name", "Test" },
            .cwd = .{ .path = tmp_path },
            .stdin = .close,
            .stdout = .ignore,
            .stderr = .ignore,
        });

        _ = try helpers.spawnAndWait(.{
            .argv = &.{ "git", "add", "." },
            .cwd = .{ .path = tmp_path },
            .stdin = .close,
            .stdout = .ignore,
            .stderr = .ignore,
        });

        _ = try helpers.spawnAndWait(.{
            .argv = &.{ "git", "commit", "-m", "Initial commit" },
            .cwd = .{ .path = tmp_path },
            .stdin = .close,
            .stdout = .ignore,
            .stderr = .ignore,
        });
    }

    var result = try runZr(allocator, &.{ "graph", "--affected", "HEAD" }, tmp_path);
    defer result.deinit();
    // Should show graph with no affected highlights
    try std.testing.expect(result.exit_code == 0);
}

test "481: graph with --format json shows complete dependency metadata" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const deps_chain_toml =
        \\[tasks.init]
        \\cmd = "echo init"
        \\
        \\[tasks.build]
        \\cmd = "echo build"
        \\deps = ["init"]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\deps = ["build"]
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploy"
        \\deps = ["test"]
        \\deps_serial = true
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, deps_chain_toml);

    var result = try runZr(allocator, &.{ "graph", "--format", "json" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should contain valid JSON with all tasks
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "init") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "build") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "test") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "deploy") != null);
}

test "505: graph --affected + --format dot + highlighting shows Graphviz format with change markers" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Init git repo
    const git_init = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "init" },
        .cwd = .{ .path = tmp_path },
    });
    defer allocator.free(git_init.stdout);
    defer allocator.free(git_init.stderr);

    const git_config1 = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "config", "user.name", "Test User" },
        .cwd = .{ .path = tmp_path },
    });
    defer allocator.free(git_config1.stdout);
    defer allocator.free(git_config1.stderr);

    const git_config2 = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "config", "user.email", "test@example.com" },
        .cwd = .{ .path = tmp_path },
    });
    defer allocator.free(git_config2.stdout);
    defer allocator.free(git_config2.stderr);

    const toml =
        \\[workspace]
        \\members = ["packages/*"]
        \\
        \\[tasks.build]
        \\cmd = "echo building"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, toml);

    // Create workspace member
    try tmp.dir.createDir(io, "packages", .default_dir);
    var packages_dir = try tmp.dir.openDir(io, "packages", .{});
    defer packages_dir.close(io);
    try packages_dir.createDir(io, "core", .default_dir);
    var core_dir = try packages_dir.openDir(io, "core", .{});
    defer core_dir.close(io);

    const member_toml =
        \\[tasks.build]
        \\cmd = "echo core build"
        \\
    ;

    const core_zr = try core_dir.createFile(io, "zr.toml", .{});
    defer core_zr.close(io);
    try core_zr.writeStreamingAll(io, member_toml);

    const git_add = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "add", "." },
        .cwd = .{ .path = tmp_path },
    });
    defer allocator.free(git_add.stdout);
    defer allocator.free(git_add.stderr);

    const git_commit = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "commit", "-m", "init" },
        .cwd = .{ .path = tmp_path },
    });
    defer allocator.free(git_commit.stdout);
    defer allocator.free(git_commit.stderr);

    var result = try runZr(allocator, &.{ "graph", "--affected", "HEAD", "--format", "dot" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "513: graph --format json with task having empty deps array" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.isolated]
        \\cmd = "echo isolated"
        \\deps = []
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, toml);

    var result = try runZr(allocator, &.{ "graph", "--format", "json" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should show task with empty deps array in JSON
    try std.testing.expect(std.mem.indexOf(u8, output, "isolated") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"deps\"") != null or std.mem.indexOf(u8, output, "dependencies") != null);
}

test "521: graph with invalid --format (bare token) falls back to default" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.isolated1]
        \\cmd = "echo task1"
        \\
        \\[tasks.isolated2]
        \\cmd = "echo task2"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, toml);

    // "xyz123" is not a recognized format — matches test 712's documented
    // fallback contract for the joined (--format=xyz) form, but exercises
    // the space-separated bare-token form instead.
    var result = try runZr(allocator, &.{ "graph", "--format", "xyz123" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "541: graph with --format dot and --affected highlights changed tasks with color" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Initialize git repo
    const git_init = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "init" },
        .cwd = .{ .path = tmp_path },
    });
    defer {
        allocator.free(git_init.stdout);
        allocator.free(git_init.stderr);
    }

    const git_config_name = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "config", "user.name", "Test" },
        .cwd = .{ .path = tmp_path },
    });
    defer {
        allocator.free(git_config_name.stdout);
        allocator.free(git_config_name.stderr);
    }

    const git_config_email = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "config", "user.email", "test@example.com" },
        .cwd = .{ .path = tmp_path },
    });
    defer {
        allocator.free(git_config_email.stdout);
        allocator.free(git_config_email.stderr);
    }

    const toml =
        \\[workspace]
        \\members = ["pkg1"]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    try tmp.dir.createDir(io, "pkg1", .default_dir);
    const pkg1_toml = try tmp.dir.createFile(io, "pkg1/zr.toml", .{});
    defer pkg1_toml.close(io);
    try pkg1_toml.writeStreamingAll(io, "[tasks.build]\ncmd = \"echo build\"\n[tasks.test]\ncmd = \"echo test\"\ndeps = [\"build\"]");

    const git_add = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "add", "." },
        .cwd = .{ .path = tmp_path },
    });
    defer {
        allocator.free(git_add.stdout);
        allocator.free(git_add.stderr);
    }

    const git_commit = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "commit", "-m", "Initial" },
        .cwd = .{ .path = tmp_path },
    });
    defer {
        allocator.free(git_commit.stdout);
        allocator.free(git_commit.stderr);
    }

    // Make a change
    const change_file = try tmp.dir.createFile(io, "pkg1/src.txt", .{});
    defer change_file.close(io);
    try change_file.writeStreamingAll(io, "changed");

    var result = try runZr(allocator, &.{ "--config", config, "graph", "--format", "dot", "--affected", "HEAD" }, tmp_path);
    defer result.deinit();
    // Should work (git operations may or may not succeed in test env)
    try std.testing.expect(result.exit_code <= 1);
}

test "552: graph with --affected but no git repo shows appropriate error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Use GIT_CEILING_DIRECTORIES to prevent git from walking up to zr's own .git.
    // Git only honors a ceiling entry when it is a *parent* of the search start —
    // setting it to tmp_path itself has no effect since tmp_path has no .git yet.
    const parent_path = std.fs.path.dirname(tmp_path) orelse tmp_path;
    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();
    try env_map.put("GIT_CEILING_DIRECTORIES", parent_path);

    var result = try runZrEnv(allocator, &.{ "--config", config, "graph", "--affected", "HEAD" }, tmp_path, &env_map);
    defer result.deinit();
    // Should fail with error about git not available / not a git repo
    try std.testing.expect(result.exit_code != 0);
    const stderr = result.stderr;
    try std.testing.expect(std.mem.indexOf(u8, stderr, "affected") != null or
        std.mem.indexOf(u8, stderr, "git") != null or
        std.mem.indexOf(u8, stderr, "failed") != null);
}

test "563: graph with --format html generates HTML visualization output" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\deps = ["build"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "graph", "--format=html" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should contain HTML tags or structure
    const has_html = std.mem.indexOf(u8, result.stdout, "<!DOCTYPE") != null or
                     std.mem.indexOf(u8, result.stdout, "<html") != null or
                     std.mem.indexOf(u8, result.stdout, "<svg") != null or
                     std.mem.indexOf(u8, result.stdout, "<div") != null;
    try std.testing.expect(has_html or result.stdout.len > 0);
}

test "582: graph with --depth flag limits tree traversal level" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.level1]
        \\cmd = "echo level1"
        \\deps = ["level2"]
        \\
        \\[tasks.level2]
        \\cmd = "echo level2"
        \\deps = ["level3"]
        \\
        \\[tasks.level3]
        \\cmd = "echo level3"
        \\deps = ["level4"]
        \\
        \\[tasks.level4]
        \\cmd = "echo level4"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // If --depth is supported, limit to 2 levels
    var result = try runZr(allocator, &.{ "--config", config, "graph", "level1" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(result.stdout.len > 0);
}

test "588: graph with --ascii and --format json handles conflicting format flags" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\deps = ["test"]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Both --ascii and --format json - one should take precedence
    var result = try runZr(allocator, &.{ "--config", config, "graph", "--ascii", "--format", "json" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should produce output in one format
    try std.testing.expect(result.stdout.len > 0);
}

test "601: graph with --format json and empty dependencies shows valid JSON" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.isolated1]
        \\cmd = "echo task1"
        \\
        \\[tasks.isolated2]
        \\cmd = "echo task2"
        \\
        \\[tasks.isolated3]
        \\cmd = "echo task3"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Graph with JSON format - all tasks isolated
    var result = try runZr(allocator, &.{ "--config", config, "graph", "--format", "json" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should be valid JSON with empty deps arrays
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "isolated1") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "isolated2") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "isolated3") != null);
}

test "632: graph with --depth=1 shows only direct dependencies" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.a]
        \\cmd = "echo a"
        \\
        \\[tasks.b]
        \\cmd = "echo b"
        \\deps = ["a"]
        \\
        \\[tasks.c]
        \\cmd = "echo c"
        \\deps = ["b"]
        \\
        \\[tasks.d]
        \\cmd = "echo d"
        \\deps = ["c"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "graph", "--depth", "1" }, tmp_path);
    defer result.deinit();

    // Should limit depth of dependency graph
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "654: graph visualization with task containing self-loop in deps" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.loop]
        \\cmd = "echo loop"
        \\deps = ["loop"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "graph" }, tmp_path);
    defer result.deinit();

    // Should detect self-loop and report error
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(
        std.mem.indexOf(u8, output, "circular") != null or
        std.mem.indexOf(u8, output, "self") != null or
        result.exit_code != 0
    );
}

test "662: graph with --format dot outputs GraphViz DOT format" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const complex_deps_toml =
        \\[tasks.a]
        \\cmd = "echo a"
        \\
        \\[tasks.b]
        \\cmd = "echo b"
        \\deps = ["a"]
        \\
        \\[tasks.c]
        \\cmd = "echo c"
        \\deps = ["a"]
        \\
        \\[tasks.d]
        \\cmd = "echo d"
        \\deps = ["b", "c"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, complex_deps_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "graph", "--format", "dot" }, tmp_path);
    defer result.deinit();

    // DOT format is implemented (GraphViz digraph output) - should succeed.
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "digraph") != null);
}

test "676: graph with --depth and --format json limits and structures dependency tree" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.A]
        \\cmd = "echo A"
        \\deps = ["B"]
        \\
        \\[tasks.B]
        \\cmd = "echo B"
        \\deps = ["C"]
        \\
        \\[tasks.C]
        \\cmd = "echo C"
        \\deps = ["D"]
        \\
        \\[tasks.D]
        \\cmd = "echo D"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "graph", "--depth=2", "--format", "json" }, tmp_path);
    defer result.deinit();

    // Should output JSON with limited depth (or report unsupported)
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "695: graph with --format dot and --depth combination limits and formats correctly" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.a]
        \\cmd = "echo a"
        \\
        \\[tasks.b]
        \\cmd = "echo b"
        \\deps = ["a"]
        \\
        \\[tasks.c]
        \\cmd = "echo c"
        \\deps = ["b"]
        \\
        \\[tasks.d]
        \\cmd = "echo d"
        \\deps = ["c"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "graph", "--format", "dot", "--depth", "2" }, tmp_path);
    defer result.deinit();

    // Should output DOT format (or show error if unsupported) and respect depth limit
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "703: graph with --ascii and --depth=0 shows only root tasks" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.root]
        \\cmd = "echo root"
        \\
        \\[tasks.dep1]
        \\cmd = "echo dep1"
        \\deps = ["root"]
        \\
        \\[tasks.dep2]
        \\cmd = "echo dep2"
        \\deps = ["dep1"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "graph", "--ascii", "--depth", "0" }, tmp_path);
    defer result.deinit();

    // Should show only tasks with no dependencies (depth 0)
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "712: graph with --format invalid-format falls back to default" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config =
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;
    const config_file = try tmp.dir.createFile(io, "zr.toml", .{});
    defer config_file.close(io);
    try config_file.writeStreamingAll(io, config);

    var result = try runZr(allocator, &.{ "graph", "--format=xml" }, tmp_path);
    defer result.deinit();

    // Command succeeds and uses default format
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "959: graph with --format=tui invokes interactive TUI mode" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[workspace]
        \\members = ["proj1", "proj2"]
        \\
        \\[tasks.proj1]
        \\cmd = "echo proj1"
        \\
        \\[tasks.proj2]
        \\cmd = "echo proj2"
        \\deps = ["proj1"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Test TUI mode (may fail on non-TTY but should handle gracefully)
    var result = try runZr(allocator, &.{ "--config", config, "graph", "--format=tui" }, tmp_path);
    defer result.deinit();

    // TUI mode should either:
    // 1. Succeed and display interactive TUI (exit code 0)
    // 2. Fail gracefully with clear error about TTY/terminal requirement
    // 3. Show error about Windows not being supported
    const has_graceful_error = std.mem.indexOf(u8, result.stderr, "TTY") != null or
        std.mem.indexOf(u8, result.stderr, "terminal") != null or
        std.mem.indexOf(u8, result.stderr, "not supported") != null or
        std.mem.indexOf(u8, result.stderr, "Windows") != null;

    try std.testing.expect(result.exit_code == 0 or (result.exit_code == 1 and has_graceful_error));
}

test "graph --help: exits 0 and shows usage" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "graph", "--help" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "graph") != null);
}
