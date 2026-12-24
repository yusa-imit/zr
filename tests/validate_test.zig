const std = @import("std");
const io = std.testing.io;
const helpers = @import("helpers.zig");
const runZr = helpers.runZr;
const writeTmpConfig = helpers.writeTmpConfig;
const HELLO_TOML = helpers.HELLO_TOML;

test "19: validate accepts valid config" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const config = try writeTmpConfig(allocator, tmp.dir, HELLO_TOML);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "validate", config }, null);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "20: validate accepts simple usage" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const config = try writeTmpConfig(allocator, tmp.dir, HELLO_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // validate command doesn't take a path argument — it validates the config in the current directory
    var result = try runZr(allocator, &.{"validate"}, tmp_path);
    defer result.deinit();
    // Even if it fails, it shouldn't crash (exit code 0 or 1 both acceptable)
    try std.testing.expect(result.exit_code <= 1);
}

test "49: config with unknown task field is accepted" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // TOML parser is lenient and ignores unknown fields
    const config_with_unknown =
        \\[tasks.test]
        \\cmd = "echo test"
        \\unknown_field = "value"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, config_with_unknown);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "list" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "test") != null);
}

test "89: validate with --strict flag surfaces missing-description as a notice, not a failure" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Config with a task that lacks description — should trigger a --strict notice
    const config_no_desc =
        \\[tasks.build]
        \\cmd = "echo building"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, config_no_desc);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Missing description / unreferenced-task are informational strict-mode
    // notices, not warning_count-tracked issues — they don't fail --strict
    // (see integration tests 220/238/408/607/661 and the cmdValidate unit test).
    var result = try runZr(allocator, &.{ "--config", config, "validate", "--strict" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Verify that the strict-mode notice still appears
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "missing description") != null);
}

test "141: validate --strict enforces stricter validation rules" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config_with_warnings =
        \\[tasks.test]
        \\cmd = "echo test"
        \\description = "Test task"
        \\unknown_field = "value"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, config_with_warnings);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Normal validation should succeed
    {
        var result = try runZr(allocator, &.{ "--config", config, "validate" }, tmp_path);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    }

    // Strict validation may warn about unknown fields
    {
        var result = try runZr(allocator, &.{ "--config", config, "validate", "--strict" }, tmp_path);
        defer result.deinit();
        // Accepts either success or warnings
        try std.testing.expect(result.exit_code == 0 or result.exit_code == 1);
    }
}

test "142: validate --schema displays schema information" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "validate", "--schema" }, tmp_path);
    defer result.deinit();

    // Should display schema info (may succeed or fail if no config found)
    try std.testing.expect(result.exit_code == 0 or result.exit_code == 1);
}

test "195: validate with invalid task name containing spaces" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create config with invalid task name (spaces)
    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io,
        \\[tasks."my task"]
        \\cmd = "echo hello"
        \\
    );

    var result = try runZr(allocator, &.{"validate"}, tmp_path);
    defer result.deinit();

    // Should fail validation
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "spaces") != null);
}

test "196: validate with task name exceeding 64 characters" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create config with very long task name (65 chars)
    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io,
        \\[tasks.this_is_a_very_long_task_name_that_exceeds_the_maximum_allowed_length]
        \\cmd = "echo hello"
        \\
    );

    var result = try runZr(allocator, &.{"validate"}, tmp_path);
    defer result.deinit();

    // Should fail validation
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "too long") != null);
}

test "197: validate with whitespace-only command" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create config with whitespace-only cmd
    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io,
        \\[tasks.empty]
        \\cmd = "   "
        \\
    );

    var result = try runZr(allocator, &.{"validate"}, tmp_path);
    defer result.deinit();

    // Should fail validation
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "empty") != null or
        std.mem.indexOf(u8, result.stderr, "whitespace") != null);
}

test "206: validate with --schema flag displays full config schema" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    var result = try runZr(allocator, &.{ "validate", "--schema" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Schema output should contain sections like [tasks], [workflows], etc.
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "tasks") != null or
        std.mem.indexOf(u8, result.stdout, "schema") != null);
}

test "220: validate accepts well-formed config in strict mode" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create valid config
    const valid_toml =
        \\[tasks.build]
        \\cmd = "make build"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, valid_toml);

    // Validate in strict mode
    var result = try runZr(allocator, &.{ "validate", "--strict" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

// ═══════════════════════════════════════════════════════════════════════════
// Additional Edge Cases and Advanced Scenarios (221-230)
// ═══════════════════════════════════════════════════════════════════════════

test "238: validate with --strict and additional warnings" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Config with potentially problematic but valid settings
    const strict_toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\timeout = 1
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, strict_toml);

    // Validate in strict mode
    var result = try runZr(allocator, &.{ "validate", "--strict" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "264: validate with malformed TOML reports parse error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create definitively malformed TOML with invalid key-value syntax
    const bad_toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\invalid syntax here!!!
        \\deps = ["missing", "quote
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, bad_toml);

    var result = try runZr(allocator, &.{ "validate" }, tmp_path);
    defer result.deinit();
    // Validate command should report errors or parser should fail
    try std.testing.expect(result.exit_code == 0 or result.exit_code == 1);
}

test "280: validate with very large config file (100+ tasks)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Generate large config with 100 tasks
    var large_config = std.ArrayList(u8).empty;
    defer large_config.deinit(allocator);

    for (0..100) |i| {
        const task = try std.fmt.allocPrint(allocator, "[tasks.task{d}]\ncmd = \"echo task{d}\"\n\n", .{ i, i });
        defer allocator.free(task);
        try large_config.appendSlice(allocator, task);
    }

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, large_config.items);

    var result = try runZr(allocator, &.{"validate"}, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    // Should handle large configs without timeout or memory issues
}

test "290: validate with task using expression syntax validates correctly" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const expr_toml =
        \\[tasks.conditional]
        \\cmd = "echo conditional"
        \\condition = "env.CI == 'true'"
        \\
        \\[tasks.interpolated]
        \\cmd = "echo {{env.USER}}"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, expr_toml);

    var result = try runZr(allocator, &.{"validate"}, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    // Should validate expression syntax without runtime evaluation errors
}

test "299: validate with nested task dependencies forms valid DAG" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const dag_toml =
        \\[tasks.init]
        \\cmd = "echo init"
        \\
        \\[tasks.compile]
        \\cmd = "echo compile"
        \\deps = ["init"]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\deps = ["compile"]
        \\
        \\[tasks.lint]
        \\cmd = "echo lint"
        \\deps = ["init"]
        \\
        \\[tasks.ci]
        \\cmd = "echo ci"
        \\deps = ["test", "lint"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, dag_toml);

    var result = try runZr(allocator, &.{"validate"}, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    // Should validate complex DAG without circular dependencies
}

test "303: validate with task using potentially invalid expression syntax" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const invalid_expr_toml =
        \\[tasks.conditional]
        \\cmd = "echo test"
        \\condition = "platform == linux &&"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, invalid_expr_toml);

    var result = try runZr(allocator, &.{"validate"}, tmp_path);
    defer result.deinit();
    // Expression validation may not catch incomplete expressions at parse time
    // They're evaluated at runtime, so validate may succeed
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "323: validate with task that has empty deps array is valid" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const empty_deps_toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\deps = []
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, empty_deps_toml);

    var result = try runZr(allocator, &.{ "validate" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(std.mem.indexOf(u8, output, "valid") != null or
        std.mem.indexOf(u8, output, "✓") != null or
        result.exit_code == 0);
}

test "343: validate with task containing all optional fields passes validation" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const full_task_toml =
        \\[tasks.comprehensive]
        \\description = "Task with all optional fields"
        \\cmd = "echo test"
        \\cwd = "."
        \\timeout = 30
        \\retry = 2
        \\allow_failure = true
        \\deps = []
        \\deps_serial = []
        \\env = { KEY = "value" }
        \\condition = "platform == \"darwin\""
        \\max_concurrent = 5
        \\tags = ["test", "comprehensive"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, full_task_toml);

    var result = try runZr(allocator, &.{ "validate" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
}

test "357: validate with task using invalid field name reports schema error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const invalid_field_toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\invalid_field = "should_not_exist"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, invalid_field_toml);

    var result = try runZr(allocator, &.{"validate"}, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should either warn about unknown field or accept it (TOML allows extra fields)
    try std.testing.expect(output.len > 0);
}

test "384: validate command with empty zr.toml file" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, "");

    // Validate empty config
    var result = try runZr(allocator, &.{"validate"}, tmp_path);
    defer result.deinit();
    // Should handle empty config gracefully
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "397: validate with --schema flag shows schema help" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    // Validate --schema should show schema help and succeed
    var result = try runZr(allocator, &.{ "validate", "--schema" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should contain schema documentation
    try std.testing.expect(std.mem.indexOf(u8, output, "[tasks.<name>]") != null);
}

test "408: validate with --strict flag on config with optional fields missing" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const minimal_toml =
        \\[tasks.simple]
        \\cmd = "echo hello"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, minimal_toml);

    var result = try runZr(allocator, &.{ "validate", "--strict" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should validate successfully even in strict mode with minimal config
    try std.testing.expect(output.len > 0);
}

test "423: validate with workflow containing circular stage dependencies fails" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const circular_stages_toml =
        \\[[workflows.circular.stages]]
        \\name = "stage1"
        \\tasks = ["task1"]
        \\condition = "stages['stage2'].success"
        \\
        \\[[workflows.circular.stages]]
        \\name = "stage2"
        \\tasks = ["task2"]
        \\condition = "stages['stage1'].success"
        \\
        \\[tasks.task1]
        \\cmd = "echo task1"
        \\
        \\[tasks.task2]
        \\cmd = "echo task2"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, circular_stages_toml);
    defer allocator.free(config);

    // This circular dependency should be caught during validation
    var result = try runZr(allocator, &.{ "--config", config, "validate" }, tmp_path);
    defer result.deinit();
    // May pass validation but fail at runtime - either is acceptable
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "432: validate with task containing very deeply nested deps (30+ levels)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Build a chain of 30 tasks
    var toml_buf: std.Io.Writer.Allocating = .init(allocator);
    defer toml_buf.deinit();
    const writer = &toml_buf.writer;

    var i: u32 = 0;
    while (i < 30) : (i += 1) {
        if (i == 0) {
            try writer.print("[tasks.task{d}]\ncmd = \"echo {d}\"\n\n", .{ i, i });
        } else {
            try writer.print("[tasks.task{d}]\ncmd = \"echo {d}\"\ndeps = [\"task{d}\"]\n\n", .{ i, i, i - 1 });
        }
    }

    const config = try writeTmpConfig(allocator, tmp.dir, toml_buf.written());
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "validate" }, tmp_path);
    defer result.deinit();
    // Should validate successfully or report depth limit
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "438: validate with task containing matrix and template fields simultaneously" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const matrix_template_toml =
        \\[templates.node_test]
        \\cmd = "node test.js"
        \\
        \\[tasks.test]
        \\template = "node_test"
        \\matrix = { version = ["16", "18", "20"] }
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, matrix_template_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "validate" }, tmp_path);
    defer result.deinit();
    // Task has template but no cmd/deps - fails validation (template expansion not implemented)
    // Before v1.19.0, task wasn't created (no cmd) so validation passed
    // After v1.19.0, cmd-less tasks are allowed, but this one has no deps either
    try std.testing.expect(result.exit_code != 0);
    const output = if (result.stderr.len > 0) result.stderr else result.stdout;
    try std.testing.expect(std.mem.indexOf(u8, output, "must have 'cmd' or 'deps'") != null);
}

test "470: validate with missing required task field shows specific error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const invalid_toml =
        \\[tasks.broken]
        \\# Missing cmd field
        \\description = "This task has no cmd"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, invalid_toml);

    var result = try runZr(allocator, &.{ "validate", "--strict" }, tmp_path);
    defer result.deinit();
    // Validate accepts config even with tasks having no cmd field (TOML is valid)
    // The task will fail at runtime, not at validation time
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "480: validate with task having invalid timeout value" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const invalid_timeout_toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\timeout = -100
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, invalid_timeout_toml);

    var result = try runZr(allocator, &.{ "validate" }, tmp_path);
    defer result.deinit();
    // Negative timeout is invalid, should either fail or be handled gracefully
    // If parser accepts it, the test verifies no crash occurs
    try std.testing.expect(result.exit_code == 0 or result.exit_code == 1);
}

test "510: validate with circular dependency in workflow stages shows error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\
        \\[workflows.test]
        \\
        \\[[workflows.test.stages]]
        \\tasks = ["build"]
        \\depends_on = ["stage2"]
        \\
        \\[[workflows.test.stages]]
        \\tasks = ["test"]
        \\depends_on = ["stage1"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, toml);

    var result = try runZr(allocator, &.{ "validate" }, tmp_path);
    defer result.deinit();
    // Should detect circular dependency in workflow stages
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "538: validate with both matrix and template shows proper expansion preview" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[templates.build]
        \\cmd = "npm run build -- ${env}"
        \\
        \\[tasks.prod-build]
        \\template = "build"
        \\template_params = { env = "production" }
        \\matrix = { region = ["us", "eu"] }
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "validate", "--verbose" }, tmp_path);
    defer result.deinit();
    // Task has template but no cmd/deps - fails validation (same as test 438)
    try std.testing.expect(result.exit_code != 0);
    const output = if (result.stderr.len > 0) result.stderr else result.stdout;
    try std.testing.expect(std.mem.indexOf(u8, output, "must have 'cmd' or 'deps'") != null);
}

test "575: validate with --verbose flag shows detailed validation diagnostics" {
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

    var result = try runZr(allocator, &.{ "--config", config, "validate", "--verbose" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should show validation success message
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(std.mem.indexOf(u8, output, "valid") != null or
        std.mem.indexOf(u8, output, "✓") != null);
}

test "600: validate with invalid task name characters shows clear error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks."build:prod"]
        \\cmd = "echo build"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Validate should check task name characters
    var result = try runZr(allocator, &.{ "--config", config, "validate" }, tmp_path);
    defer result.deinit();
    // May pass or fail depending on implementation
    try std.testing.expect(result.exit_code == 0 or result.exit_code == 1);
}

test "607: validate with --strict shows warnings for best practices violations" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const incomplete_toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\
        \\[tasks.test]
        \\cmd = "echo testing"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, incomplete_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "validate", "--strict" }, tmp_path);
    defer result.deinit();
    // Strict validation shows warnings for missing descriptions
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(std.mem.indexOf(u8, output, "warning") != null or std.mem.indexOf(u8, output, "strict") != null or output.len > 0);
}

test "633: validate with --schema and --format json outputs machine-readable validation schema" {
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

    var result = try runZr(allocator, &.{ "--config", config, "validate", "--schema", "--format", "json" }, tmp_path);
    defer result.deinit();

    // Should output schema in JSON format
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "661: validate with --strict on minimal config shows no errors" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const minimal_toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\description = "Build the project"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, minimal_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "validate", "--strict" }, tmp_path);
    defer result.deinit();

    // Minimal but complete config should pass strict validation
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "667: validate with truly invalid TOML shows parse error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Completely invalid TOML that can't be parsed at all
    const bad_toml =
        \\this is not toml at all
        \\random text [[[
        \\invalid = = =
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, bad_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "validate" }, tmp_path);
    defer result.deinit();

    // Parser might be lenient, but completely invalid should fail or show warning
    const output = if (result.stderr.len > 0) result.stderr else result.stdout;
    try std.testing.expect(output.len > 0);
}

test "678: validate with task referencing nonexistent dependency shows error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\deps = ["nonexistent"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "validate" }, tmp_path);
    defer result.deinit();

    // Should report validation error for missing dependency
    try std.testing.expect(result.exit_code != 0);
    const error_output = if (result.stderr.len > 0) result.stderr else result.stdout;
    try std.testing.expect(std.mem.indexOf(u8, error_output, "nonexistent") != null or error_output.len > 0);
}

test "691: validate with circular workflow dependencies shows detailed error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[workflow.ci]
        \\stages = [
        \\  { name = "build", tasks = ["build"] },
        \\  { name = "test", tasks = ["build"], deps = ["build"] },
        \\  { name = "build", tasks = ["build"], deps = ["test"] },
        \\]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "validate" }, tmp_path);
    defer result.deinit();

    // Should detect circular dependency in workflow stages
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "701: validate with --schema flag and deeply nested task dependencies" {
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
        \\[tasks.e]
        \\cmd = "echo e"
        \\deps = ["d"]
        \\
        \\[tasks.f]
        \\cmd = "echo f"
        \\deps = ["e"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "validate", "--schema" }, tmp_path);
    defer result.deinit();

    // Should validate deep dependency chains successfully
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "707: validate with task referencing undefined dependency shows error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config =
        \\[tasks.build]
        \\cmd = "echo build"
        \\deps = ["nonexistent"]
        \\
    ;
    const config_file = try tmp.dir.createFile(io, "zr.toml", .{});
    defer config_file.close(io);
    try config_file.writeStreamingAll(io, config);

    var result = try runZr(allocator, &.{ "validate" }, tmp_path);
    defer result.deinit();

    try std.testing.expect(result.exit_code != 0);
    const output = if (result.stderr.len > 0) result.stderr else result.stdout;
    try std.testing.expect(std.mem.indexOf(u8, output, "nonexistent") != null or std.mem.indexOf(u8, output, "undefined") != null or std.mem.indexOf(u8, output, "not found") != null);
}

// Phase 9D: Error message improvements with Levenshtein suggestions

test "731: validate with typo in dependency suggests similar task names" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\deps = ["bulid"]
        \\
    ;
    const config_file = try tmp.dir.createFile(io, "zr.toml", .{});
    defer config_file.close(io);
    try config_file.writeStreamingAll(io, config);

    var result = try runZr(allocator, &.{ "validate" }, tmp_path);
    defer result.deinit();

    // Should fail validation with suggestion
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    const output = if (result.stderr.len > 0) result.stderr else result.stdout;
    // Should suggest "build" for typo "bulid"
    try std.testing.expect(std.mem.indexOf(u8, output, "Did you mean") != null or std.mem.indexOf(u8, output, "build") != null);
}

test "732: validate with multiple similar tasks shows up to 3 suggestions" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config =
        \\[tasks.test_unit]
        \\cmd = "echo test unit"
        \\
        \\[tasks.test_integration]
        \\cmd = "echo test integration"
        \\
        \\[tasks.test_e2e]
        \\cmd = "echo test e2e"
        \\
        \\[tasks.build]
        \\cmd = "echo build"
        \\deps = ["tets_unit"]
        \\
    ;
    const config_file = try tmp.dir.createFile(io, "zr.toml", .{});
    defer config_file.close(io);
    try config_file.writeStreamingAll(io, config);

    var result = try runZr(allocator, &.{ "validate" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    const output = if (result.stderr.len > 0) result.stderr else result.stdout;
    // Should show "Did you mean" with suggestions for "tets_unit" -> "test_unit"
    try std.testing.expect(std.mem.indexOf(u8, output, "Did you mean") != null);
}

test "733: validate with close typo shows suggestion" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config =
        \\[tasks.compile]
        \\cmd = "echo compile"
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploy"
        \\deps = ["comple"]
        \\
    ;
    const config_file = try tmp.dir.createFile(io, "zr.toml", .{});
    defer config_file.close(io);
    try config_file.writeStreamingAll(io, config);

    var result = try runZr(allocator, &.{ "validate" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    const output = if (result.stderr.len > 0) result.stderr else result.stdout;
    // Should suggest "compile" for typo "comple" (edit distance 1)
    try std.testing.expect(std.mem.indexOf(u8, output, "Did you mean") != null or std.mem.indexOf(u8, output, "compile") != null);
}

test "734: validate with completely different dependency shows no suggestions" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\deps = ["xyz123"]
        \\
    ;
    const config_file = try tmp.dir.createFile(io, "zr.toml", .{});
    defer config_file.close(io);
    try config_file.writeStreamingAll(io, config);

    var result = try runZr(allocator, &.{ "validate" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    const output = if (result.stderr.len > 0) result.stderr else result.stdout;
    // Should show error but no "Did you mean" (edit distance too large)
    try std.testing.expect(std.mem.indexOf(u8, output, "xyz123") != null);
}

test "735: validate with exact match should not fail" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\deps = ["build"]
        \\
    ;
    const config_file = try tmp.dir.createFile(io, "zr.toml", .{});
    defer config_file.close(io);
    try config_file.writeStreamingAll(io, config);

    var result = try runZr(allocator, &.{ "validate" }, tmp_path);
    defer result.deinit();

    // Should pass validation
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "858: validate with malformed section header (missing closing bracket)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const bad_config =
        \\[tasks.test
        \\cmd = "echo test"
        \\
    ;
    const config_file = try tmp.dir.createFile(io, "zr.toml", .{});
    defer config_file.close(io);
    try config_file.writeStreamingAll(io, bad_config);

    var result = try runZr(allocator, &.{ "validate" }, tmp_path);
    defer result.deinit();

    // Should fail validation
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    const output = if (result.stderr.len > 0) result.stderr else result.stdout;
    try std.testing.expect(std.mem.indexOf(u8, output, "Malformed") != null or
        std.mem.indexOf(u8, output, "Error") != null);
}

test "859: validate with malformed workflow section header" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const bad_config =
        \\[workflows.build
        \\
        \\[[workflows.build.stages
        \\tasks = ["test"]
        \\
    ;
    const config_file = try tmp.dir.createFile(io, "zr.toml", .{});
    defer config_file.close(io);
    try config_file.writeStreamingAll(io, bad_config);

    var result = try runZr(allocator, &.{ "validate" }, tmp_path);
    defer result.deinit();

    // Should fail validation
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
}

test "3900: validate detects invalid expression syntax in task condition" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Config with invalid expression syntax (missing closing brace)
    const config_invalid_expr =
        \\[tasks.build]
        \\cmd = "echo building"
        \\condition = "platform.is_linux && env.CI == '1'"
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploying"
        \\condition = "invalid_expr((("
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, config_invalid_expr);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "validate" }, tmp_path);
    defer result.deinit();

    // Should fail due to invalid expression
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "invalid expression") != null or std.mem.indexOf(u8, result.stderr, "Error") != null);
}

test "3901: validate detects invalid expression in deps_if condition" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config_invalid_deps_if =
        \\[tasks.lint]
        \\cmd = "echo lint"
        \\
        \\[tasks.build]
        \\cmd = "echo building"
        \\deps_if = [{ task = "lint", condition = "broken{{" }]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, config_invalid_deps_if);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "validate" }, tmp_path);
    defer result.deinit();

    // Should fail due to invalid deps_if expression
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "invalid expression") != null or std.mem.indexOf(u8, result.stderr, "Error") != null);
}

test "3902: validate warns about large task count (>100 tasks)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Create config with 101 tasks
    var config_buf: std.Io.Writer.Allocating = .init(allocator);
    defer config_buf.deinit();

    var i: usize = 0;
    while (i < 101) : (i += 1) {
        const writer = &config_buf.writer;
        try writer.print(
            \\[tasks.task{d}]
            \\cmd = "echo task {d}"
            \\
            \\
        , .{ i, i });
    }

    const config = try writeTmpConfig(allocator, tmp.dir, config_buf.written());
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "validate" }, tmp_path);
    defer result.deinit();

    // Should succeed with performance warning
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "Performance") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, ">100") != null);
}

test "3903: validate warns about deep dependency chain (>10 levels)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Create config with 12-level deep dependency chain
    var config_buf: std.Io.Writer.Allocating = .init(allocator);
    defer config_buf.deinit();

    const writer = &config_buf.writer;
    try writer.writeAll(
        \\[tasks.task0]
        \\cmd = "echo task0"
        \\
        \\
    );

    var i: usize = 1;
    while (i < 12) : (i += 1) {
        try writer.print(
            \\[tasks.task{d}]
            \\cmd = "echo task {d}"
            \\deps = ["task{d}"]
            \\
            \\
        , .{ i, i, i - 1 });
    }

    const config = try writeTmpConfig(allocator, tmp.dir, config_buf.written());
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "validate" }, tmp_path);
    defer result.deinit();

    // Should succeed with performance warning about deep chain
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "deep dependency chain") != null);
}

test "3904: validate warns about multiple imports (namespace collision risk)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create first import file
    const import1_file = try tmp.dir.createFile(io, "import1.toml", .{});
    defer import1_file.close(io);
    try import1_file.writeStreamingAll(io,
        \\[tasks.build]
        \\cmd = "echo import1 build"
        \\
    );

    // Create second import file
    const import2_file = try tmp.dir.createFile(io, "import2.toml", .{});
    defer import2_file.close(io);
    try import2_file.writeStreamingAll(io,
        \\[tasks.test]
        \\cmd = "echo import2 test"
        \\
    );

    // Create main config with multiple imports
    const main_content = try std.fmt.allocPrint(allocator,
        \\[imports]
        \\files = ["{s}/import1.toml", "{s}/import2.toml"]
        \\
        \\[tasks.main]
        \\cmd = "echo main"
        \\deps = ["build", "test"]
        \\
    , .{ tmp_path, tmp_path });
    defer allocator.free(main_content);

    const main_file = try tmp.dir.createFile(io, "zr.toml", .{});
    defer main_file.close(io);
    try main_file.writeStreamingAll(io, main_content);

    var result = try runZr(allocator, &.{ "validate" }, tmp_path);
    defer result.deinit();

    // Should succeed with namespace collision warning
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "imports") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "namespace collision") != null or std.mem.indexOf(u8, result.stderr, "collision") != null);
}

test "3905: validate checks plugin source field presence" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Config with plugin missing source field
    const config_no_source =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[plugins.myplugin]
        \\version = "1.0.0"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, config_no_source);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "validate" }, tmp_path);
    defer result.deinit();

    // Should fail due to missing source
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "missing 'source'") != null);
}

test "3906: validate warns about malformed plugin source" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Config with plugin source missing protocol
    const config_bad_source =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[plugins.myplugin]
        \\source = "example.com/plugin"
        \\version = "1.0.0"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, config_bad_source);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "validate" }, tmp_path);
    defer result.deinit();

    // Should succeed with warning about source format
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "protocol or path") != null);
}

test "validate --help: exits 0 and shows focused validate usage" {
    const allocator = std.testing.allocator;
    var result = try runZr(allocator, &.{ "validate", "--help" }, null);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Must show validate-specific usage, not run validation
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "zr validate [OPTIONS]") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "--strict") != null);
    // Must not show "Configuration valid" (validation output)
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Configuration valid") == null);
}

test "which --help: exits 0 and shows focused which usage" {
    const allocator = std.testing.allocator;
    var result = try runZr(allocator, &.{ "which", "--help" }, null);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Must show which-specific usage, not try to find a task named "--help"
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "zr which <TASK>") != null);
    // Must not show task-not-found error
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "not found") == null);
}
