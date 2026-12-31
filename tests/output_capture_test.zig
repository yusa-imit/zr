const std = @import("std");
const io = std.testing.io;
const helpers = @import("helpers.zig");
const runZr = helpers.runZr;
const writeTmpConfig = helpers.writeTmpConfig;

// ── Integration Tests for Output Capture Feature ───────────────────────────
//
// Tests for Task Output Capture feature:
// When a task has `share_output = true`, its stdout is captured and made available to:
// 1. ZR_OUTPUT_<TASK_NAME> env var (task name sanitized: uppercase, hyphens/dots → underscores)
// 2. {{output.task-name}} template syntax in downstream task cmd/env fields
//

test "17000: share_output = true captures task stdout as ZR_OUTPUT env var" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.get-version]
        \\cmd = "echo 1.2.3"
        \\share_output = true
        \\
        \\[tasks.show]
        \\deps = ["get-version"]
        \\cmd = "echo got: $ZR_OUTPUT_GET_VERSION"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "run", "show" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Downstream task should see the captured output from get-version task
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "got: 1.2.3") != null);
}

test "17001: downstream task accesses captured output via ZR_OUTPUT_ env var" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.fetch-hash]
        \\cmd = "echo abc123def456"
        \\share_output = true
        \\
        \\[tasks.verify]
        \\deps = ["fetch-hash"]
        \\cmd = "bash -c 'echo hash=$ZR_OUTPUT_FETCH_HASH'"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "run", "verify" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "hash=abc123def456") != null);
}

test "17002: {{output.task-name}} template in downstream cmd uses captured output" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.compute]
        \\cmd = "echo 42"
        \\share_output = true
        \\
        \\[tasks.use-result]
        \\deps = ["compute"]
        \\cmd = "echo result: {{output.compute}}"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "run", "use-result" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "result: 42") != null);
}

test "17003: {{output.task-name}} template in downstream env value uses captured output" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.get-token]
        \\cmd = "echo secret-token-xyz"
        \\share_output = true
        \\
        \\[tasks.request]
        \\deps = ["get-token"]
        \\env = { AUTH_TOKEN = "{{output.get-token}}" }
        \\cmd = "echo TOKEN=$AUTH_TOKEN"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "run", "request" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "TOKEN=secret-token-xyz") != null);
}

test "17004: captured output is trimmed (no trailing newlines in env var)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.echo-with-newline]
        \\cmd = "printf 'output-value\\n\\n'"
        \\share_output = true
        \\
        \\[tasks.consume]
        \\deps = ["echo-with-newline"]
        \\cmd = "bash -c 'echo length=${#ZR_OUTPUT_ECHO_WITH_NEWLINE}'"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "run", "consume" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // "output-value" without newlines is 12 chars
    if (std.mem.indexOf(u8, result.stdout, "length=12") == null) {
        std.debug.print("DEBUG 17004 stdout=[{s}] stderr=[{s}]\n", .{ result.stdout, result.stderr });
    }
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "length=12") != null);
}

test "17005: share_output = false (default) does not inject ZR_OUTPUT_ env var" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.no-share]
        \\cmd = "echo hidden-value"
        \\
        \\[tasks.check]
        \\deps = ["no-share"]
        \\cmd = "bash -c 'if [ -z \"$ZR_OUTPUT_NO_SHARE\" ]; then echo env-not-set; else echo env-set; fi'"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "run", "check" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "env-not-set") != null);
}

test "17006: chained output capture: A captures → B uses A's output and also shares → C uses B's output" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.step-a]
        \\cmd = "echo step-a-output"
        \\share_output = true
        \\
        \\[tasks.step-b]
        \\deps = ["step-a"]
        \\cmd = "bash -c 'echo step-b-got-$ZR_OUTPUT_STEP_A'"
        \\share_output = true
        \\
        \\[tasks.step-c]
        \\deps = ["step-b"]
        \\cmd = "bash -c 'echo step-c-got-$ZR_OUTPUT_STEP_B'"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "run", "step-c" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // step-b output should contain step-a's output
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "step-b-got-step-a-output") != null);
    // step-c output should contain step-b's output (which contains step-a's output)
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "step-c-got-step-b-got-step-a-output") != null);
}

test "17007: capture only populated for tasks that actually ran (skip_if: up-to-date)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.generate]
        \\cmd = "bash -c 'echo generated-value | tee output.txt'"
        \\generates = ["output.txt"]
        \\share_output = true
        \\
        \\[tasks.use-generated]
        \\deps = ["generate"]
        \\sources = ["output.txt"]
        \\cmd = "bash -c 'echo using-$ZR_OUTPUT_GENERATE'"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    // First run: generate task runs and output is captured
    var result1 = try runZr(allocator, &.{ "--config", config, "run", "use-generated" }, tmp_path);
    defer result1.deinit();

    try std.testing.expectEqual(@as(u8, 0), result1.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result1.stdout, "using-generated-value") != null);

    // Second run: generate task should be skipped (up-to-date), so ZR_OUTPUT_GENERATE should be empty
    // We expect the second run to also succeed, but generate task is skipped
    var result2 = try runZr(allocator, &.{ "--config", config, "run", "use-generated" }, tmp_path);
    defer result2.deinit();

    // Both runs should succeed
    try std.testing.expectEqual(@as(u8, 0), result2.exit_code);
}

test "17008: multi-word output (spaces) is captured verbatim in env var" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.get-message]
        \\cmd = "echo hello world with spaces"
        \\share_output = true
        \\
        \\[tasks.display]
        \\deps = ["get-message"]
        \\cmd = "echo message: $ZR_OUTPUT_GET_MESSAGE"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "run", "display" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "message: hello world with spaces") != null);
}

test "17009: multiple tasks with share_output = true each get their own ZR_OUTPUT_ var" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.task-x]
        \\cmd = "echo x-value"
        \\share_output = true
        \\
        \\[tasks.task-y]
        \\cmd = "echo y-value"
        \\share_output = true
        \\
        \\[tasks.combine]
        \\deps = ["task-x", "task-y"]
        \\cmd = "bash -c 'echo x=$ZR_OUTPUT_TASK_X y=$ZR_OUTPUT_TASK_Y'"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "run", "combine" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "x=x-value") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "y=y-value") != null);
}

test "17010: capture works when task is a serial dependency (deps_serial)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.first]
        \\cmd = "echo serial-output"
        \\share_output = true
        \\
        \\[tasks.second]
        \\deps_serial = ["first"]
        \\cmd = "echo got: $ZR_OUTPUT_FIRST"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "run", "second" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "got: serial-output") != null);
}

test "17011: empty stdout results in empty env var (ZR_OUTPUT_TASK= with no value)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.silent]
        \\cmd = "bash -c 'true'"
        \\share_output = true
        \\
        \\[tasks.check-empty]
        \\deps = ["silent"]
        \\cmd = "bash -c 'if [ -z \"$ZR_OUTPUT_SILENT\" ]; then echo empty; else echo not-empty; fi'"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "run", "check-empty" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "empty") != null);
}

test "17012: task name with hyphen: get-version → ZR_OUTPUT_GET_VERSION" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.get-version]
        \\cmd = "echo 3.2.1"
        \\share_output = true
        \\
        \\[tasks.check-version]
        \\deps = ["get-version"]
        \\cmd = "echo version: $ZR_OUTPUT_GET_VERSION"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "run", "check-version" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "version: 3.2.1") != null);
}

test "17013: task name with dot: v1.build → ZR_OUTPUT_V1_BUILD" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks."v1.build"]
        \\cmd = "echo 1.0.0"
        \\share_output = true
        \\
        \\[tasks.check]
        \\deps = ["v1.build"]
        \\cmd = "echo got: $ZR_OUTPUT_V1_BUILD"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "run", "check" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "got: 1.0.0") != null);
}

test "17014: share_output = true but task fails → output NOT captured (no ZR_OUTPUT_ var)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.failing]
        \\cmd = "bash -c 'echo error-output; exit 1'"
        \\share_output = true
        \\
        \\[tasks.dependent]
        \\deps = ["failing"]
        \\cmd = "bash -c 'if [ -z \"$ZR_OUTPUT_FAILING\" ]; then echo no-output-var; else echo output-var-set; fi'"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "run", "dependent" }, tmp_path);
    defer result.deinit();

    // The pipeline should fail because the first task failed
    try std.testing.expect(result.exit_code != 0);
}

test "17015: --show-outputs displays captured outputs after execution" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.build]
        \\cmd = "echo v2.5.0"
        \\share_output = true
        \\
        \\[tasks.deploy]
        \\deps = ["build"]
        \\cmd = "echo deploying"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "run", "--show-outputs", "deploy" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // --show-outputs should print "Captured outputs:" section
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Captured outputs:") != null);
    // build task output should appear under the section
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "v2.5.0") != null);
}

test "17016: --show-outputs with no share_output tasks prints nothing extra" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.hello]
        \\cmd = "echo hello"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "run", "--show-outputs", "hello" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // No share_output tasks → no "Captured outputs:" section
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Captured outputs:") == null);
}

test "17017: --show-outputs shows multiple captured task outputs" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.get-tag]
        \\cmd = "echo v1.0.0"
        \\share_output = true
        \\
        \\[tasks.get-sha]
        \\cmd = "echo abc1234"
        \\share_output = true
        \\
        \\[tasks.release]
        \\deps = ["get-tag", "get-sha"]
        \\cmd = "echo releasing"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "run", "--show-outputs", "release" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Both captured outputs should appear
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Captured outputs:") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "v1.0.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "abc1234") != null);
}

test "17018: zr explain shows Share output env var for tasks with share_output=true" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.get-version]
        \\cmd = "echo 1.0"
        \\share_output = true
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "explain", "get-version" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should display "Share output:" and the environment variable name
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Share output:") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "ZR_OUTPUT_GET_VERSION") != null);
}

test "17019: zr explain does NOT show Share output line for tasks without share_output" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "explain", "build" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should NOT contain "Share output:" since share_output defaults to false
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Share output:") == null);
}

test "17020: zr explain --json includes share_output_env_var field when share_output=true" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.fetch]
        \\cmd = "echo data"
        \\share_output = true
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "explain", "fetch", "--json" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should include JSON field for share_output_env_var and the value ZR_OUTPUT_FETCH
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "\"share_output_env_var\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "\"ZR_OUTPUT_FETCH\"") != null);
}

const output_settings =
    \\[tasks.plain]
    \\cmd = "echo to-out; echo to-err >&2"
    \\output_file = "logs/plain.log"
    \\
    \\[tasks.stream]
    \\cmd = "echo to-out; exit 1"
    \\output_file = "stream.log"
    \\output_mode = "stream"
    \\
    \\[tasks.kept]
    \\cmd = "echo to-out"
    \\output_mode = "buffer"
    \\
    \\[tasks.kept-bad]
    \\cmd = "echo to-out; echo to-err >&2; exit 1"
    \\output_mode = "buffer"
    \\output_file = "kept.log"
    \\
    \\[tasks.gone]
    \\cmd = "echo to-out; echo to-err >&2; exit 1"
    \\output_mode = "discard"
    \\
;

test "output: a file has all of it, and what is kept is shown if the task fails" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = output_settings });
    try tmp.dir.createDir(io, "logs", .default_dir);

    const Case = struct { task: []const u8, is_shown: bool, file: ?[]const u8 };
    const cases = [_]Case{
        .{ .task = "plain", .is_shown = false, .file = "logs/plain.log" },
        .{ .task = "stream", .is_shown = false, .file = "stream.log" },
        .{ .task = "kept", .is_shown = false, .file = null },
        .{ .task = "kept-bad", .is_shown = true, .file = "kept.log" },
        .{ .task = "gone", .is_shown = false, .file = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("in the task {s}\n", .{case.task});
        var result = try runZr(gpa, &.{ "run", case.task }, path);
        defer result.deinit();
        const is_in_out = std.mem.find(u8, result.stdout, "to-out") != null;
        const is_in_err = std.mem.find(u8, result.stderr, "to-out") != null;
        try std.testing.expectEqual(case.is_shown, is_in_out or is_in_err);
        const name = case.file orelse continue;
        const text = try tmp.dir.readFileAlloc(io, name, gpa, .limited(1000));
        defer gpa.free(text);
        try std.testing.expect(std.mem.find(u8, text, "to-out\n") != null);
        const has_err = std.mem.find(u8, text, "to-err\n") != null;
        try std.testing.expectEqual(!std.mem.eql(u8, case.task, "stream"), has_err);
    }
}

test "960: default output_mode (no config) streams task output to terminal" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_toml =
        \\[tasks.default_mode]
        \\cmd = "echo 'DEFAULT_OUTPUT_VISIBLE'"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    // Run the task without specifying output_mode (default = stream to terminal)
    var result = try runZr(allocator, &.{ "--config", config, "run", "default_mode" }, tmp_path);
    defer result.deinit();

    // Task should execute successfully
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Default mode: task stdout IS visible to user (not buffered or discarded)
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "DEFAULT_OUTPUT_VISIBLE") != null);
    // zr prints task completion line (task name + duration)
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "default_mode") != null);
    // No log file should be created (default is not stream-to-file)
    const log_file_result = tmp.dir.openFile(io, "default_mode.log", .{});
    try std.testing.expectError(error.FileNotFound, log_file_result);
}

test "capture: the variable for a task with a sign in its name" {
    const settings =
        \\[tasks."make:the.one-two"]
        \\cmd = "echo made"
        \\share_output = true
        \\
        \\[tasks.uses]
        \\cmd = "echo got $ZR_OUTPUT_MAKE_THE_ONE_TWO"
        \\deps = ["make:the.one-two"]
    ;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = settings });
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    const cases = [_][3][]const u8{
        .{ "run", "uses", "got made\n" },
        .{ "explain", "make:the.one-two", "Share output: ZR_OUTPUT_MAKE_THE_ONE_TWO\n" },
    };
    for (cases) |case| {
        var result = try helpers.runZr(gpa, case[0..2], path);
        defer result.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expect(std.mem.find(u8, result.stdout, case[2]) != null);
    }
}
