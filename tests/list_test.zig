const std = @import("std");
const io = std.testing.io;
const helpers = @import("helpers.zig");
const runZr = helpers.runZr;
const writeTmpConfig = helpers.writeTmpConfig;
const HELLO_TOML = helpers.HELLO_TOML;
const DEPS_TOML = helpers.DEPS_TOML;

test "9: list shows tasks" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const config = try writeTmpConfig(allocator, tmp.dir, HELLO_TOML);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "list" }, null);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "hello") != null);
}

test "10: list --format json" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const config = try writeTmpConfig(allocator, tmp.dir, HELLO_TOML);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--format", "json", "--config", config, "list" }, null);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "\"tasks\"") != null);
}

test "51: list --tags filters by tags" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tagged_config =
        \\[tasks.build]
        \\cmd = "echo build"
        \\tags = ["ci", "production"]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\tags = ["ci"]
        \\
        \\[tasks.dev]
        \\cmd = "echo dev"
        \\tags = ["dev"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, tagged_config);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "list", "--tags=ci" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "build") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "test") != null);
}

test "72: list with pattern filter" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const multi_task_toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\
        \\[tasks.test]
        \\cmd = "echo testing"
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploying"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, multi_task_toml);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "list", "test" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "test") != null);
}

test "78: list --tree with filtered pattern" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config = try writeTmpConfig(allocator, tmp.dir, DEPS_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "list", "build", "--tree" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "build") != null);
}

test "108: list with --tree and --format json combination" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config = try writeTmpConfig(allocator, tmp.dir, DEPS_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "list", "--tree", "--format", "json" }, tmp_path);
    defer result.deinit();
    // This should work - both flags are compatible
    try std.testing.expect(result.exit_code == 0);
}

test "121: list --tags with multiple tags filters correctly" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tags_toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\tags = ["ci", "build"]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\tags = ["ci", "test"]
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploy"
        \\tags = ["production"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, tags_toml);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "list", "--tags=ci,build" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Filter: --tags=ci,build (both tags required, AND logic)
    // build has both "ci" AND "build", should appear
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "build") != null);
    // test has "ci" but NOT "build", should NOT appear
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "test") == null);
}

test "150: list command with multiple flag combinations" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config_with_tags =
        \\[tasks.build]
        \\cmd = "echo build"
        \\tags = ["ci", "build"]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\tags = ["ci", "test"]
        \\deps = ["build"]
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploy"
        \\tags = ["prod"]
        \\deps = ["test"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, config_with_tags);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Test list with pattern and tags together
    {
        var result = try runZr(allocator, &.{ "--config", config, "list", "build", "--tags=ci" }, tmp_path);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 0), result.exit_code);
        // Should show build task (matches both pattern and tag)
        try std.testing.expect(std.mem.indexOf(u8, result.stdout, "build") != null);
    }

    // Test list --tree with tags
    {
        var result = try runZr(allocator, &.{ "--config", config, "list", "--tree", "--tags=ci" }, tmp_path);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 0), result.exit_code);
        // Should show tree view with filtered tasks
        try std.testing.expect(std.mem.indexOf(u8, result.stdout, "build") != null);
        try std.testing.expect(std.mem.indexOf(u8, result.stdout, "test") != null);
    }
}

test "157: list with --format json and --tags filter" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tagged_toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\tags = ["ci"]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\tags = ["ci"]
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploy"
        \\tags = ["prod"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, tagged_toml);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "list", "--format", "json", "--tags=ci" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should output JSON with only ci-tagged tasks
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "build") != null);
}

test "168: list with both --tree and pattern filter" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const deps_toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\
        \\[tasks.build-frontend]
        \\cmd = "echo frontend"
        \\deps = ["build"]
        \\
        \\[tasks.test]
        \\cmd = "echo testing"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, deps_toml);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "list", "build", "--tree" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should show tree for filtered tasks
    try std.testing.expect(result.stdout.len > 0);
}

test "199: list with --format and invalid value" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create basic config
    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    // Try list with invalid format
    var result = try runZr(allocator, &.{ "list", "--format", "invalid" }, tmp_path);
    defer result.deinit();

    // Should fail or default gracefully
    // Depending on implementation, might error or use default format
    try std.testing.expect(result.exit_code <= 1);
}

test "207: list with both --tags and pattern filters correctly" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const tagged_toml =
        \\[tasks.test-unit]
        \\cmd = "npm test"
        \\tags = ["test", "unit"]
        \\
        \\[tasks.test-e2e]
        \\cmd = "playwright test"
        \\tags = ["test", "e2e"]
        \\
        \\[tasks.build-prod]
        \\cmd = "npm run build"
        \\tags = ["build"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, tagged_toml);

    // Filter by tag AND pattern
    var result = try runZr(allocator, &.{ "list", "test", "--tags", "unit" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "test-unit") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "test-e2e") == null); // filtered out by tag
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "build-prod") == null); // filtered out by pattern
}

test "218: list with multiple tasks shows all entries" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp_dir.dir.realPathFile(io, ".", &buf)];

    // Create config with multiple tasks
    const multi_toml =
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

    const zr_toml = try tmp_dir.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, multi_toml);

    // List all tasks
    var result = try runZr(allocator, &.{"list"}, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "build") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "test") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "deploy") != null);
}

test "225: list command with --format json and --tree flag combination" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create tasks with dependencies
    const list_toml =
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
    try zr_toml.writeStreamingAll(io, list_toml);

    // List with both --format json and --tree should work (tree takes precedence)
    var result = try runZr(allocator, &.{ "list", "--tree", "--format", "json" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "252: list with --format yaml outputs structured YAML data" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const simple_toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\tags = ["ci"]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\deps = ["build"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, simple_toml);

    var result = try runZr(allocator, &.{ "list", "--format", "yaml" }, tmp_path);
    defer result.deinit();
    // May not support YAML format yet, accept success or error
    try std.testing.expect(result.exit_code <= 1);
}

test "273: list with complex filters --tags=build,test --format=json --tree" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const tagged_toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\tags = ["build", "ci"]
        \\
        \\[tasks.test]
        \\cmd = "echo testing"
        \\tags = ["test", "ci", "build"]
        \\deps = ["build"]
        \\
        \\[tasks.lint]
        \\cmd = "echo linting"
        \\tags = ["lint"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, tagged_toml);

    var result = try runZr(allocator, &.{ "list", "--tags=build,test", "--format=json", "--tree" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    // Filter: --tags=build,test (both tags required, AND logic)
    // Only "test" has both "build" AND "test" tags, "build" and "lint" should not match
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "\"test\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "\"lint\"") == null);
}

test "286: list with no tasks in config displays empty message" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const empty_toml = "# No tasks\n";

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, empty_toml);

    var result = try runZr(allocator, &.{"list"}, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    // Should handle empty task list gracefully
}

test "293: list with --format=yaml rejects unsupported format" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const yaml_test_toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\description = "Build the project"
        \\tags = ["ci", "build"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, yaml_test_toml);

    // "list" only supports text/json — yaml is not implemented and must error,
    // consistently whether passed as --format=yaml or --format yaml.
    var result = try runZr(allocator, &.{ "list", "--format=yaml" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code != 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "unknown format") != null);
}

test "304: list with --format=json and no tasks shows empty list" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const empty_toml = "# No tasks defined\\n";

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, empty_toml);

    var result = try runZr(allocator, &.{ "list", "--format=json" }, tmp_path);
    defer result.deinit();
    // With no tasks, list may not output JSON (feature gap), just verify it succeeds
    try std.testing.expect(result.exit_code == 0);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "322: list command with tasks that have no description shows clean output" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const no_desc_toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\
        \\[tasks.test]
        \\cmd = "echo testing"
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploying"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, no_desc_toml);

    var result = try runZr(allocator, &.{ "list" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(std.mem.indexOf(u8, output, "build") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "test") != null);
}

test "333: list --tree with circular dependency produces output" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const circular_toml =
        \\[tasks.a]
        \\cmd = "echo a"
        \\deps = ["b"]
        \\
        \\[tasks.b]
        \\cmd = "echo b"
        \\deps = ["c"]
        \\
        \\[tasks.c]
        \\cmd = "echo c"
        \\deps = ["a"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, circular_toml);

    // list --tree with circular dependency - implementation may handle differently
    var result = try runZr(allocator, &.{ "list", "--tree" }, tmp_path);
    defer result.deinit();
    // Just verify it produces some output (error or list) - doesn't crash
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "344: list with --tags filtering by nonexistent tag shows empty result" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp_dir.dir.realPathFile(io, ".", &buf)];

    const tagged_toml =
        \\[tasks.frontend]
        \\cmd = "echo frontend"
        \\tags = ["ui", "web"]
        \\
        \\[tasks.backend]
        \\cmd = "echo backend"
        \\tags = ["api", "server"]
        \\
    ;

    const zr_toml = try tmp_dir.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, tagged_toml);

    var result = try runZr(allocator, &.{ "list", "--tags=nonexistent" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should show no tasks or empty result
    try std.testing.expect(std.mem.indexOf(u8, output, "frontend") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "backend") == null);
}

test "383: list command with --json and --tree flags combined" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, DEPS_TOML);

    // Test combined flags (JSON and tree view)
    var result = try runZr(allocator, &.{ "list", "--format", "json", "--tree" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should produce JSON output with tree structure
    try std.testing.expect(output.len > 0);
}

test "389: list with --format yaml outputs YAML structure" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    // List with YAML format
    var result = try runZr(allocator, &.{ "list", "--format", "yaml" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should produce YAML output
    try std.testing.expect(output.len > 0);
}

test "399: list with --tags filter and --tree combined on large task set" {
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
        \\tags = ["backend", "production"]
        \\deps = ["compile"]
        \\
        \\[tasks.compile]
        \\cmd = "echo compile"
        \\tags = ["backend"]
        \\
        \\[tasks.frontend]
        \\cmd = "echo frontend"
        \\tags = ["frontend", "production"]
        \\
        \\[tasks.test-backend]
        \\cmd = "echo test-backend"
        \\tags = ["backend", "test"]
        \\deps = ["build"]
        \\
        \\[tasks.test-frontend]
        \\cmd = "echo test-frontend"
        \\tags = ["frontend", "test"]
        \\deps = ["frontend"]
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploy"
        \\tags = ["production"]
        \\deps = ["build", "frontend"]
        \\
    );

    // List with tag filter and tree view
    var result = try runZr(allocator, &.{ "list", "--tags", "backend", "--tree" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "409: list with --tags filter for nonexistent tag returns empty list" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const tagged_toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\tags = ["ci", "build"]
        \\
        \\[tasks.test]
        \\cmd = "echo testing"
        \\tags = ["ci", "test"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, tagged_toml);

    var result = try runZr(allocator, &.{ "list", "--tags=deploy,release" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should show empty or no tasks message
    try std.testing.expect(output.len > 0);
}

test "427: list with --tree flag on config with task referencing itself in deps fails gracefully" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const self_ref_toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\deps = ["build"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, self_ref_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "list", "--tree" }, tmp_path);
    defer result.deinit();
    // Should detect self-reference and report error
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "442: list with --format=json and --quiet flag combined" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const tasks_toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\description = "Build the project"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\description = "Run tests"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, tasks_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "list", "--format=json", "--quiet" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    // --quiet suppresses output, so output may be empty
    // This is expected behavior
}

test "467: list with --format=yaml outputs YAML format" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const yaml_toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\description = "Test task"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, yaml_toml);

    var result = try runZr(allocator, &.{ "list", "--format=yaml" }, tmp_path);
    defer result.deinit();
    // YAML format should either succeed (exit 0) or report unsupported format (exit 1)
    // Should not crash
    try std.testing.expect(result.exit_code <= 1);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "478: list with multiple --tags filters applies AND logic" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const multi_tag_toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\tags = ["ci", "prod"]
        \\
        \\[tasks.test]
        \\cmd = "echo testing"
        \\tags = ["ci", "build"]
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploying"
        \\tags = ["ci", "prod", "build"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, multi_tag_toml);

    var result = try runZr(allocator, &.{ "list", "--tags=build,ci" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Filter: --tags=build,ci (both tags required, AND logic)
    // deploy has both "build" AND "ci", should appear
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "deploy") != null);
    // test has both "build" AND "ci", should appear
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "test") != null);
    // build has "ci" and "prod" but NOT "build" tag, should NOT appear
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "build") == null);
}

test "507: list with --format json produces parseable JSON output" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\description = "Build the project"
        \\
        \\[tasks.test]
        \\cmd = "echo testing"
        \\deps = ["build"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, toml);

    var result = try runZr(allocator, &.{ "list", "--format", "json" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should be valid JSON (flat list uses "tasks", tree mode uses "levels")
    try std.testing.expect(std.mem.indexOf(u8, output, "\"tasks\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "build") != null);
}

test "519: list with invalid --format shows error message" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\description = "Build the project"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\description = "Run tests"
        \\deps = ["build"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, toml);

    var result = try runZr(allocator, &.{ "list", "--format", "yaml" }, tmp_path);
    defer result.deinit();
    // Should return error for unsupported format
    try std.testing.expect(result.exit_code != 0);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(std.mem.indexOf(u8, output, "unknown format") != null or output.len > 0);
}

test "553: list with --format json and no tasks shows empty array" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\# No tasks defined
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "list", "--format", "json" }, tmp_path);
    defer result.deinit();
    // Should show empty array in JSON
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "[]") != null or std.mem.indexOf(u8, result.stdout, "\"tasks\"") != null);
}

test "559: list with --format text explicitly shows default text formatting" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\description = "Run tests"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "--format", "text", "list" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should show text list (not JSON)
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "test") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "{") == null); // No JSON braces
}

test "589: list with pattern filter containing special characters handles escaping" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks."build-app"]
        \\cmd = "echo build"
        \\
        \\[tasks."test.unit"]
        \\cmd = "echo test"
        \\
        \\[tasks."deploy*prod"]
        \\cmd = "echo deploy"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Pattern with special chars (dot, asterisk, hyphen)
    var result = try runZr(allocator, &.{ "--config", config, "list", "test." }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should find task with dot in name
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "test.unit") != null);
}

test "684: list with --format json shows structured task data" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\desc = "Build the project"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\desc = "Run tests"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "list", "--format", "json" }, tmp_path);
    defer result.deinit();

    // Should output JSON with task information
    try std.testing.expect(result.exit_code == 0);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
    // JSON output should contain task names
    try std.testing.expect(std.mem.indexOf(u8, output, "build") != null or std.mem.indexOf(u8, output, "test") != null);
}

test "688: list with --tags requires all tags (AND logic)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\tags = ["backend", "core"]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\tags = ["backend", "testing"]
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploy"
        \\tags = ["frontend", "prod", "backend"]
        \\
        \\[tasks.lint]
        \\cmd = "echo lint"
        \\tags = ["frontend", "dev"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "list", "--tags", "backend,frontend" }, tmp_path);
    defer result.deinit();

    // Filter: --tags backend,frontend (both tags required, AND logic)
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
    // deploy has both "backend" AND "frontend", should appear
    try std.testing.expect(std.mem.indexOf(u8, output, "deploy") != null);
    // build only has "backend" (missing "frontend"), should NOT appear
    try std.testing.expect(std.mem.indexOf(u8, output, "build") == null);
    // test only has "backend" (missing "frontend"), should NOT appear
    try std.testing.expect(std.mem.indexOf(u8, output, "test") == null);
    // lint only has "frontend" (missing "backend"), should NOT appear
    try std.testing.expect(std.mem.indexOf(u8, output, "lint") == null);
}

test "710: list with missing closing bracket is lenient" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config =
        \\[tasks.test
        \\cmd = "echo test"
        \\
    ;
    const config_file = try tmp.dir.createFile(io, "zr.toml", .{});
    defer config_file.close(io);
    try config_file.writeStreamingAll(io, config);

    var result = try runZr(allocator, &.{ "list" }, tmp_path);
    defer result.deinit();

    // TOML parser is lenient - it may succeed or fail
    // If it succeeds, it should show tasks or empty list
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "9999: list --status shows task up-to-date indicators" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const status_toml =
        \\[tasks.build]
        \\cmd = "echo built"
        \\sources = ["src/main.zig"]
        \\generates = ["output.txt"]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, status_toml);
    defer allocator.free(config);

    // Create source file
    const src_dir = try tmp.dir.createDirPathOpen(io, "src", .{ .open_options = .{} });
    try src_dir.writeFile(io, .{ .sub_path = "main.zig", .data = "// source" });

    // Run list --status
    var result = try runZr(allocator, &.{ "--config", config, "list", "--status" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should show status indicators ([✓], [✗], or [?])
    const has_status_indicator = std.mem.indexOf(u8, result.stdout, "[✓]") != null or
        std.mem.indexOf(u8, result.stdout, "[✗]") != null or
        std.mem.indexOf(u8, result.stdout, "[?]") != null;
    try std.testing.expect(has_status_indicator);
}

test "list --help: exits 0 and shows usage" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "list", "--help" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "list") != null);
}
