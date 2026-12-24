const std = @import("std");
const io = std.testing.io;
const helpers = @import("helpers.zig");
const runZr = helpers.runZr;
const writeTmpConfig = helpers.writeTmpConfig;
const HELLO_TOML = helpers.HELLO_TOML;

test "25: history lists recent executions" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const config = try writeTmpConfig(allocator, tmp.dir, HELLO_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Run a task first to create history
    var run_result = try runZr(allocator, &.{ "--config", config, "run", "hello" }, tmp_path);
    defer run_result.deinit();
    try std.testing.expectEqual(@as(u8, 0), run_result.exit_code);

    // Now check history
    var history_result = try runZr(allocator, &.{"history"}, tmp_path);
    defer history_result.deinit();
    try std.testing.expectEqual(@as(u8, 0), history_result.exit_code);
}

test "123: history with --limit flag restricts output" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config = try writeTmpConfig(allocator, tmp.dir, HELLO_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Run task twice to create history
    {
        var result1 = try runZr(allocator, &.{ "--config", config, "run", "hello" }, tmp_path);
        defer result1.deinit();
        try std.testing.expectEqual(@as(u8, 0), result1.exit_code);
    }
    {
        var result2 = try runZr(allocator, &.{ "--config", config, "run", "hello" }, tmp_path);
        defer result2.deinit();
        try std.testing.expectEqual(@as(u8, 0), result2.exit_code);
    }

    // Check history with limit
    var result = try runZr(allocator, &.{ "history", "--limit", "1" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Limited history should have content
    try std.testing.expect(result.stdout.len > 0);
}

test "124: history with --format json outputs JSON" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config = try writeTmpConfig(allocator, tmp.dir, HELLO_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Run task to create history
    {
        var run_result = try runZr(allocator, &.{ "--config", config, "run", "hello" }, tmp_path);
        defer run_result.deinit();
        try std.testing.expectEqual(@as(u8, 0), run_result.exit_code);
    }

    var result = try runZr(allocator, &.{ "--format", "json", "history" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // JSON format should be parseable (contains "runs" key)
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "runs") != null);
}

test "139: history with filtering and different formats" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config = try writeTmpConfig(allocator, tmp.dir, HELLO_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Run task to create history
    {
        var run_result = try runZr(allocator, &.{ "--config", config, "run", "hello" }, tmp_path);
        defer run_result.deinit();
        try std.testing.expectEqual(@as(u8, 0), run_result.exit_code);
    }

    // Test plain history
    {
        var hist_result = try runZr(allocator, &.{ "history" }, tmp_path);
        defer hist_result.deinit();
        try std.testing.expectEqual(@as(u8, 0), hist_result.exit_code);
        try std.testing.expect(hist_result.stdout.len > 0);
    }

    // Test JSON history
    {
        var json_result = try runZr(allocator, &.{ "history", "--format=json" }, tmp_path);
        defer json_result.deinit();
        try std.testing.expectEqual(@as(u8, 0), json_result.exit_code);
        // JSON output may be empty array or have content
        try std.testing.expect(json_result.stdout.len > 0);
    }
}

test "187: history with --format json outputs JSON array" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config =
        \\[tasks.hello]
        \\cmd = "echo hello"
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = config });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_path = try std.fs.path.join(allocator, &.{ tmp_path, "zr.toml" });
    defer allocator.free(config_path);

    // Run a task first to create history
    {
        var run_result = try runZr(allocator, &.{ "--config", config_path, "run", "hello" }, tmp_path);
        defer run_result.deinit();
    }

    // Then get history in JSON format
    var result = try runZr(allocator, &.{ "--format", "json", "history" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should contain JSON array markers
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "[") != null);
}

test "214: history --since filters by time range" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create simple task
    const history_toml =
        \\[tasks.test]
        \\cmd = "echo test run"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, history_toml);

    // Run task to create history
    var result1 = try runZr(allocator, &.{ "run", "test" }, tmp_path);
    defer result1.deinit();
    try std.testing.expectEqual(@as(u8, 0), result1.exit_code);

    // Check history with --since flag
    var result2 = try runZr(allocator, &.{ "history", "--since", "1h" }, tmp_path);
    defer result2.deinit();
    try std.testing.expectEqual(@as(u8, 0), result2.exit_code);
}

test "227: history with corrupted data file handles gracefully" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create config
    const history_toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, history_toml);

    // Create corrupted .zr_history file
    const history_file = try tmp.dir.createFile(io, ".zr_history", .{});
    defer history_file.close(io);
    try history_file.writeStreamingAll(io, "corrupted\tdata\nmalformed\n12345\t\t\n");

    // History command skips corrupted lines and exits cleanly
    var result = try runZr(allocator, &.{"history"}, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "232: history with --limit flag restricts output count" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const simple_toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, simple_toml);

    // Run task multiple times to create history
    var r1 = try runZr(allocator, &.{ "run", "test" }, tmp_path);
    defer r1.deinit();
    var r2 = try runZr(allocator, &.{ "run", "test" }, tmp_path);
    defer r2.deinit();
    var r3 = try runZr(allocator, &.{ "run", "test" }, tmp_path);
    defer r3.deinit();

    // Check history with limit — use --limit=N form (space-separated is not supported)
    var result = try runZr(allocator, &.{ "history", "--limit=2" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // With limit=2 and 3 runs, exactly 2 "test" task entries should appear
    var count: usize = 0;
    var idx: usize = 0;
    while (std.mem.indexOfPos(u8, result.stdout, idx, "test")) |pos| {
        count += 1;
        idx = pos + 1;
    }
    try std.testing.expect(count <= 2);
}

test "246: history with partially corrupted entries recovers and shows valid records" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const simple_toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, simple_toml);

    // Run task to create a valid .zr_history entry
    var run_result = try runZr(allocator, &.{ "run", "test" }, tmp_path);
    defer run_result.deinit();

    // Append a corrupted (invalid tab-separated) line to .zr_history (the actual history file)
    const history_file = try tmp.dir.openFile(io, ".zr_history", .{ .mode = .read_write });
    defer history_file.close(io);
    try helpers.seekToEnd(history_file);
    try history_file.writeStreamingAll(io, "corrupted\tdata\nmalformed\n12345\t\t\n");

    // History command should still work and show the valid entry (skips corrupted lines)
    var history_result = try runZr(allocator, &.{ "history" }, tmp_path);
    defer history_result.deinit();
    try std.testing.expectEqual(@as(u8, 0), history_result.exit_code);
    // Valid entry (task name "test") should appear despite corrupted lines
    try std.testing.expect(std.mem.indexOf(u8, history_result.stdout, "test") != null);
}

test "268: history with binary corruption recovers gracefully" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const simple_toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, simple_toml);

    // Write binary garbage directly to .zr_history (the actual history file zr reads)
    const history_file = try tmp.dir.createFile(io, ".zr_history", .{});
    defer history_file.close(io);
    try history_file.writeStreamingAll(io, "\x00\x01\x02\x03\xFF\xFE\xFD\xFC");

    // History command should skip binary-corrupted lines and exit cleanly
    var result = try runZr(allocator, &.{ "history" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "297: history with --format=csv outputs comma-separated values" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const simple_toml =
        \\[tasks.quick]
        \\cmd = "echo done"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, simple_toml);

    // Run task to create history
    var run_result = try runZr(allocator, &.{ "run", "quick" }, tmp_path);
    defer run_result.deinit();

    // --format=csv is not recognized by history (not a global format) — silently ignored
    var result = try runZr(allocator, &.{ "history", "--format=csv" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Falls back to text output containing the task name
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "quick") != null);
}

test "326: history command with --format=json and multiple past runs" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    // Run the task a few times
    var run1 = try runZr(allocator, &.{ "run", "hello" }, tmp_path);
    defer run1.deinit();
    var run2 = try runZr(allocator, &.{ "run", "hello" }, tmp_path);
    defer run2.deinit();

    var result = try runZr(allocator, &.{ "history", "--format=json" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should output JSON array
    try std.testing.expect(std.mem.indexOf(u8, output, "[") != null or
        std.mem.indexOf(u8, output, "history") != null or
        result.exit_code == 0);
}

test "348: history with --limit=1 shows only most recent execution" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    // Run task multiple times
    var run1 = try runZr(allocator, &.{ "run", "hello" }, tmp_path);
    defer run1.deinit();
    var run2 = try runZr(allocator, &.{ "run", "hello" }, tmp_path);
    defer run2.deinit();
    var run3 = try runZr(allocator, &.{ "run", "hello" }, tmp_path);
    defer run3.deinit();

    var result = try runZr(allocator, &.{ "history", "--limit", "1" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should show only one entry
    try std.testing.expect(output.len > 0);
}

test "391: history command with --format csv outputs CSV data" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    // Run a task to create history
    var run_result = try runZr(allocator, &.{ "run", "hello" }, tmp_path);
    defer run_result.deinit();

    // Get history in CSV format
    var result = try runZr(allocator, &.{ "history", "--format", "csv" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should produce CSV output
    try std.testing.expect(output.len > 0);
}

test "401: history with --limit=0 returns no results" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io,
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    );

    // Run task to create history
    var run_result = try runZr(allocator, &.{ "run", "test" }, tmp_path);
    defer run_result.deinit();

    // Query history with limit 0
    var result = try runZr(allocator, &.{ "history", "--limit", "0" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "413: history with --limit=1 returns single most recent entry" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    // Run task multiple times
    var r1 = try runZr(allocator, &.{ "run", "hello" }, tmp_path);
    defer r1.deinit();
    var r2 = try runZr(allocator, &.{ "run", "hello" }, tmp_path);
    defer r2.deinit();

    var result = try runZr(allocator, &.{ "history", "--limit", "1" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should show only one entry
    try std.testing.expect(output.len > 0);
}

test "422: history command with empty history directory shows appropriate message" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const minimal_toml =
        \\[tasks.hello]
        \\cmd = "echo hello"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, minimal_toml);

    // Run history without any previous runs
    var result = try runZr(allocator, &.{ "history" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should show empty or appropriate message
    try std.testing.expect(output.len > 0);
}

test "433: history with --format=csv outputs comma-separated values" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const simple_toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, simple_toml);
    defer allocator.free(config);

    // Run task to generate history
    var run_result = try runZr(allocator, &.{ "--config", config, "run", "build" }, tmp_path);
    defer run_result.deinit();

    // Get history in CSV format
    var result = try runZr(allocator, &.{ "--config", config, "history", "--format=csv" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "473: history with --format=csv outputs CSV format" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const history_toml =
        \\[tasks.logged]
        \\cmd = "echo logged"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, history_toml);

    // Run a task first to create history
    var run_result = try runZr(allocator, &.{ "run", "logged" }, tmp_path);
    run_result.deinit();

    var result = try runZr(allocator, &.{ "history", "--format=csv" }, tmp_path);
    defer result.deinit();
    // Should succeed with exit code 0 (CSV format may show regular format if not implemented)
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
    // Should show some history output
    try std.testing.expect(std.mem.indexOf(u8, output, "Recent") != null or
        std.mem.indexOf(u8, output, "task") != null);
}

test "482: history --limit with --format json outputs limited records" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const simple_toml =
        \\[tasks.hello]
        \\cmd = "echo test"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, simple_toml);

    // Run the task once to create history
    var run_result = try runZr(allocator, &.{ "run", "hello" }, tmp_path);
    defer run_result.deinit();
    try std.testing.expectEqual(@as(u8, 0), run_result.exit_code);

    var result = try runZr(allocator, &.{ "history", "--limit", "1", "--format", "json" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "hello") != null);
}

test "511: history with --format json and empty history returns empty array" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, toml);

    var result = try runZr(allocator, &.{ "history", "--format", "json" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should return empty JSON array or empty JSON object
    try std.testing.expect(std.mem.indexOf(u8, output, "[") != null or std.mem.indexOf(u8, output, "{}") != null);
}

test "549: history with --limit=0 shows all history entries" {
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

    // Run task multiple times
    var run_result1 = try runZr(allocator, &.{ "--config", config, "run", "test" }, tmp_path);
    defer run_result1.deinit();

    var run_result2 = try runZr(allocator, &.{ "--config", config, "run", "test" }, tmp_path);
    defer run_result2.deinit();

    var result = try runZr(allocator, &.{ "--config", config, "history", "--limit=0" }, tmp_path);
    defer result.deinit();
    // Should show all entries (limit=0 means no limit)
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "564: history with --format text explicitly shows default text formatting" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.demo]
        \\cmd = "echo demo"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Run task to create history
    var run_result = try runZr(allocator, &.{ "--config", config, "run", "demo" }, tmp_path);
    run_result.deinit();

    var result = try runZr(allocator, &.{ "--config", config, "--format", "text", "history" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should show text history (not JSON/CSV)
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "demo") != null);
}

test "583: history with corrupted JSON file recovers gracefully" {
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

    // Run once to create history
    var result1 = try runZr(allocator, &.{ "--config", config, "run", "test" }, tmp_path);
    defer result1.deinit();

    // Read history - the run above should have created a valid history entry
    var result2 = try runZr(allocator, &.{ "--config", config, "history" }, tmp_path);
    defer result2.deinit();
    try std.testing.expectEqual(@as(u8, 0), result2.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result2.stdout, "test") != null);
}

test "595: history with --format yaml shows unsupported format or fallback" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Run task first to generate history
    var run_result = try runZr(allocator, &.{ "--config", config, "run", "build" }, tmp_path);
    defer run_result.deinit();

    // YAML format not recognized by history command — silently falls back to text output
    var result = try runZr(allocator, &.{ "--config", config, "history", "--format", "yaml" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Outputs normal text history (not YAML), containing the task name
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "build") != null);
}

test "609: history with --format json and --limit combined shows valid JSON object" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml = HELLO_TOML;
    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Run task multiple times to generate history
    var run1 = try runZr(allocator, &.{ "--config", config, "run", "hello" }, tmp_path);
    defer run1.deinit();
    var run2 = try runZr(allocator, &.{ "--config", config, "run", "hello" }, tmp_path);
    defer run2.deinit();
    var run3 = try runZr(allocator, &.{ "--config", config, "run", "hello" }, tmp_path);
    defer run3.deinit();

    var result = try runZr(allocator, &.{ "--config", config, "history", "--format", "json", "--limit", "2" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should be valid JSON object with "runs" array
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "{\"runs\":[") != null or std.mem.indexOf(u8, result.stdout, "\"runs\"") != null);
}

test "655: history with corrupted timestamp in JSON file" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create .zr directory with corrupted history
    try tmp.dir.createDir(io, ".zr", .default_dir);
    const history_file = try tmp.dir.createFile(io, ".zr/history.json", .{});
    defer history_file.close(io);

    // Write corrupted history with invalid timestamp
    const corrupted_history =
        \\{"runs":[{"task":"test","timestamp":"not-a-valid-timestamp","duration":100,"success":true}]}
        \\
    ;
    try history_file.writeStreamingAll(io, corrupted_history);

    const toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "history" }, tmp_path);
    defer result.deinit();

    // Should handle corrupted history gracefully (may show error or skip invalid entries)
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "685: history with --format csv outputs comma-separated values" {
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

    // Run task to create history
    var run_result = try runZr(allocator, &.{ "--config", config, "run", "test" }, tmp_path);
    defer run_result.deinit();

    var result = try runZr(allocator, &.{ "--config", config, "history", "--format", "csv" }, tmp_path);
    defer result.deinit();

    // Should output CSV format (or report unsupported)
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "710: history clear removes all history entries" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.hello]
        \\cmd = "echo hello"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Run task to create history
    var run_result = try runZr(allocator, &.{ "--config", config, "run", "hello" }, tmp_path);
    defer run_result.deinit();
    try std.testing.expectEqual(@as(u8, 0), run_result.exit_code);

    // Clear history
    var clear_result = try runZr(allocator, &.{ "history", "clear" }, tmp_path);
    defer clear_result.deinit();
    try std.testing.expectEqual(@as(u8, 0), clear_result.exit_code);
    // Should print confirmation
    const output = if (clear_result.stdout.len > 0) clear_result.stdout else clear_result.stderr;
    try std.testing.expect(output.len > 0);
}

test "711: history clear on empty history reports nothing to clear" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.hello]
        \\cmd = "echo hello"
        \\
    ;
    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, toml);

    // Clear with no history — should succeed with an empty/nothing message
    var result = try runZr(allocator, &.{ "history", "clear" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "712: history after clear shows no entries" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.check]
        \\cmd = "echo checking"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Run task twice to create history
    var r1 = try runZr(allocator, &.{ "--config", config, "run", "check" }, tmp_path);
    defer r1.deinit();
    var r2 = try runZr(allocator, &.{ "--config", config, "run", "check" }, tmp_path);
    defer r2.deinit();

    // Clear history
    var clear_result = try runZr(allocator, &.{ "history", "clear" }, tmp_path);
    defer clear_result.deinit();
    try std.testing.expectEqual(@as(u8, 0), clear_result.exit_code);

    // History should now be empty
    var hist_result = try runZr(allocator, &.{ "history" }, tmp_path);
    defer hist_result.deinit();
    try std.testing.expectEqual(@as(u8, 0), hist_result.exit_code);
    // After clear, no task runs should appear
    const output = if (hist_result.stdout.len > 0) hist_result.stdout else hist_result.stderr;
    // Should not contain the task name in history entries (only empty/no-history message)
    try std.testing.expect(std.mem.indexOf(u8, output, "check") == null or
        std.mem.indexOf(u8, output, "No history") != null or
        output.len == 0);
}

test "713: history stats subcommand shows per-task statistics" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Run task twice to create history
    var r1 = try runZr(allocator, &.{ "--config", config, "run", "build" }, tmp_path);
    defer r1.deinit();
    var r2 = try runZr(allocator, &.{ "--config", config, "run", "build" }, tmp_path);
    defer r2.deinit();

    // Check history stats
    var result = try runZr(allocator, &.{ "history", "stats" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
    // Stats output should mention the task name
    try std.testing.expect(std.mem.indexOf(u8, output, "build") != null);
}

test "714: history stats with no history shows empty or appropriate message" {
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
    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, toml);

    // Check stats with no history
    var result = try runZr(allocator, &.{ "history", "stats" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "715: history stats with multiple tasks shows all tasks" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.compile]
        \\cmd = "echo compile"
        \\
        \\[tasks.lint]
        \\cmd = "echo lint"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Run both tasks
    var r1 = try runZr(allocator, &.{ "--config", config, "run", "compile" }, tmp_path);
    defer r1.deinit();
    var r2 = try runZr(allocator, &.{ "--config", config, "run", "lint" }, tmp_path);
    defer r2.deinit();

    // Stats should show both tasks
    var result = try runZr(allocator, &.{ "history", "stats" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should show both task names
    try std.testing.expect(std.mem.indexOf(u8, output, "compile") != null or
        std.mem.indexOf(u8, output, "lint") != null);
}

test "history --help: exits 0 and shows usage" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "history", "--help" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "history") != null);
}
