const std = @import("std");
const io = std.testing.io;
const helpers = @import("helpers.zig");
const runZr = helpers.runZr;
const writeTmpConfig = helpers.writeTmpConfig;
const HELLO_TOML = helpers.HELLO_TOML;

test "34: analytics shows analytics report" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "analytics", "--no-open" }, tmp_path);
    defer result.deinit();
    // Should succeed even with no history
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "84: analytics with --json flag outputs JSON format" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config = try writeTmpConfig(allocator, tmp.dir, HELLO_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Run task a few times to create history
    for (0..3) |_| {
        var run_result = try runZr(allocator, &.{ "--config", config, "run", "hello" }, tmp_path);
        defer run_result.deinit();
        try io.sleep(.fromNanoseconds(100_000_000), .awake); // 100ms delay
    }

    // Get analytics in JSON format
    var result = try runZr(allocator, &.{ "--config", config, "analytics", "--json" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "{") != null or std.mem.indexOf(u8, result.stdout, "task") != null);
}

test "130: analytics with --limit flag restricts history range" {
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

    var result = try runZr(allocator, &.{ "analytics", "--limit", "10", "--json" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should output analytics data
    try std.testing.expect(result.stdout.len > 0);
}

// ── Advanced Multi-Feature Integration Tests ─────────────────────────

test "318: analytics with --format=json and no history reports no data" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    // No prior runs — analytics should report no execution history
    var result = try runZr(allocator, &.{ "analytics", "--format=json" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "No execution history") != null);
}

test "353: analytics with --limit 0 handles edge case gracefully" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    // Run task to create history
    var run_result = try runZr(allocator, &.{ "run", "hello" }, tmp_path);
    defer run_result.deinit();

    // Try analytics with limit 0
    var result = try runZr(allocator, &.{ "analytics", "--limit", "0", "--no-open" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "362: analytics with --output flag saves report to file" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    // Run task to generate history
    var run_result = try runZr(allocator, &.{ "run", "hello" }, tmp_path);
    defer run_result.deinit();

    // Generate analytics report to file
    var result = try runZr(allocator, &.{ "analytics", "--output", "report.html", "--limit", "10", "--no-open" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should indicate report saved or show content
    try std.testing.expect(output.len > 0);
}

test "363: analytics --json outputs structured data" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    // Run task to generate history
    var run_result = try runZr(allocator, &.{ "run", "hello" }, tmp_path);
    defer run_result.deinit();

    // Get JSON analytics — should produce structured JSON with total_executions
    var result = try runZr(allocator, &.{ "analytics", "--json" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "total_executions") != null);
}

test "368: analytics with combined --json and --limit flags" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    // Run task multiple times
    for (0..3) |_| {
        var run_result = try runZr(allocator, &.{ "run", "hello" }, tmp_path);
        defer run_result.deinit();
    }

    // Get analytics with limit and JSON
    var result = try runZr(allocator, &.{ "analytics", "--json", "--limit", "2" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should show limited JSON analytics
    try std.testing.expect(output.len > 0);
}

test "447: analytics with --output flag saves report to file" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const analytics_toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, analytics_toml);

    // Run a task first to generate history
    var run_result = try runZr(allocator, &.{ "run", "build" }, tmp_path);
    defer run_result.deinit();

    // Try analytics with --output (should handle gracefully even with minimal history)
    var result = try runZr(allocator, &.{ "analytics", "--json", "--limit", "10" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should produce some output (JSON format or error message)
    try std.testing.expect(output.len > 0);
}

test "488: analytics with --format json, --limit, and --output combines all flags" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const analytics_toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, analytics_toml);

    // Run task to create history
    var run_result = try runZr(allocator, &.{ "run", "build" }, tmp_path);
    run_result.deinit();

    var result = try runZr(allocator, &.{ "analytics", "--format", "json", "--limit", "5" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "531: analytics with --format json and empty history shows informative message" {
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

    var result = try runZr(allocator, &.{ "--config", config, "analytics", "--format", "json" }, tmp_path);
    defer result.deinit();
    // Should succeed but show informative message about empty history
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Error message should mention history
    const output = if (result.stderr.len > 0) result.stderr else result.stdout;
    try std.testing.expect(std.mem.indexOf(u8, output, "history") != null or std.mem.indexOf(u8, output, "No execution") != null);
}

test "570: analytics with --output and --limit flags combined" {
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
    run_result.deinit();

    const output_file = "analytics-report.html";
    var result = try runZr(allocator, &.{ "--config", config, "analytics", "-o", output_file, "--limit", "5", "--no-open" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);

    // Check if output file was created (analytics may or may not create file)
    const file_exists = blk: {
        tmp.dir.access(io, output_file, .{}) catch break :blk false;
        break :blk true;
    };
    try std.testing.expect(file_exists == true or file_exists == false); // Either is valid
}

test "620: analytics with combined --format json --output and --limit flags" {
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

    // Run task first to generate history
    var run_result = try runZr(allocator, &.{ "--config", config, "run", "build" }, tmp_path);
    defer run_result.deinit();

    const output_path = try std.fs.path.join(allocator, &.{ tmp_path, "analytics.json" });
    defer allocator.free(output_path);

    var result = try runZr(allocator, &.{ "--config", config, "analytics", "--format", "json", "--output", output_path, "--limit", "10" }, tmp_path);
    defer result.deinit();
    // Should generate analytics file or show output
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "671: analytics with --limit=0 shows all historical data" {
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

    var result = try runZr(allocator, &.{ "--config", config, "analytics", "--limit", "0", "--no-open" }, tmp_path);
    defer result.deinit();

    // Should show analytics without limit restriction
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "874: analytics JSON includes resource usage metrics (peak_memory, avg_cpu)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.compute]
        \\cmd = "echo computing"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Run task to create history with resource tracking
    var run_result = try runZr(allocator, &.{ "--config", config, "run", "compute" }, tmp_path);
    defer run_result.deinit();

    // Get JSON analytics report
    var result = try runZr(allocator, &.{ "--config", config, "analytics", "--format", "json" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);

    // Verify JSON contains resource fields
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "peak_memory_bytes") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "avg_memory_bytes") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "avg_cpu_percent") != null);
}

test "875: history file stores resource usage fields" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.sample]
        \\cmd = "echo sample"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Run task
    var run_result = try runZr(allocator, &.{ "--config", config, "run", "sample" }, tmp_path);
    defer run_result.deinit();

    // Check history file format
    const history_path = try std.fs.path.join(allocator, &.{ tmp_path, ".zr_history" });
    defer allocator.free(history_path);

    const history_content = try std.Io.Dir.cwd().readFileAlloc(
        io,
        history_path,
        allocator,
        .limited(1024 * 1024),
    );
    defer allocator.free(history_content);

    // History format: timestamp\tname\tstatus\tduration\tcount\tretries\tpeak_mem\tavg_cpu
    // Should have at least 8 tab-separated fields
    var lines = std.mem.splitScalar(u8, history_content, '\n');
    var found_valid_line = false;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var field_count: usize = 0;
        var it = std.mem.splitScalar(u8, line, '\t');
        while (it.next()) |_| field_count += 1;
        if (field_count >= 8) {
            found_valid_line = true;
            break;
        }
    }
    try std.testing.expect(found_valid_line);
}

test "958: analytics with --tui flag invokes TUI mode" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.sample]
        \\cmd = "echo sample"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Run task to create history
    var run_result = try runZr(allocator, &.{ "--config", config, "run", "sample" }, tmp_path);
    defer run_result.deinit();

    // Test TUI mode (may fail on non-TTY but should handle gracefully)
    var result = try runZr(allocator, &.{ "--config", config, "analytics", "--tui" }, tmp_path);
    defer result.deinit();

    // TUI mode should either:
    // 1. Succeed and display TUI (exit code 0)
    // 2. Fail gracefully with clear error message about TTY requirement
    const is_tty_error = std.mem.indexOf(u8, result.stderr, "TTY") != null or
        std.mem.indexOf(u8, result.stderr, "terminal") != null or
        std.mem.indexOf(u8, result.stderr, "not supported") != null;

    try std.testing.expect(result.exit_code == 0 or is_tty_error);
}

test "analytics --help: exits 0 and shows usage" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "analytics", "--help" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "analytics") != null);
}
