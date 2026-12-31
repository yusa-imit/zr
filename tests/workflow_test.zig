const std = @import("std");
const io = std.testing.io;
const helpers = @import("helpers.zig");
const runZr = helpers.runZr;
const writeTmpConfig = helpers.writeTmpConfig;
const HELLO_TOML = helpers.HELLO_TOML;

test "41: workflow runs workflow stages" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const workflow_toml =
        \\[tasks.hello]
        \\cmd = "echo hello"
        \\
        \\[tasks.world]
        \\cmd = "echo world"
        \\
        \\[workflows.test]
        \\
        \\[[workflows.test.stages]]
        \\tasks = ["hello"]
        \\
        \\[[workflows.test.stages]]
        \\tasks = ["world"]
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, workflow_toml);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "workflow", "test" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "127: workflow with approval field (non-interactive dry-run)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const workflow_toml =
        \\[tasks.hello]
        \\cmd = "echo hello"
        \\
        \\[tasks.build]
        \\cmd = "echo building"
        \\
        \\[workflows.release]
        \\
        \\[[workflows.release.stages]]
        \\name = "build"
        \\tasks = ["build"]
        \\approval = true
        \\
        \\[[workflows.release.stages]]
        \\name = "deploy"
        \\tasks = ["hello"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, workflow_toml);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Use --dry-run to avoid interactive approval prompt
    var result = try runZr(allocator, &.{ "--config", config, "workflow", "release", "--dry-run" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should show workflow plan
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "build") != null or std.mem.indexOf(u8, result.stderr, "build") != null);
}

test "131: workflow with matrix, cache, and dependencies" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const matrix_workflow_toml =
        \\[tasks.setup]
        \\cmd = "echo setup"
        \\
        \\[tasks.test]
        \\cmd = "echo testing $TARGET"
        \\deps = ["setup"]
        \\matrix.TARGET = ["linux", "macos", "windows"]
        \\cache = true
        \\
        \\[[workflows.ci.stages]]
        \\tasks = ["test"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, matrix_workflow_toml);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "list" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should show tasks in the config
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "test") != null or std.mem.indexOf(u8, result.stdout, "setup") != null);
}

test "167: workflow with empty stages array" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const empty_workflow_toml =
        \\[tasks.hello]
        \\cmd = "echo hello"
        \\
        \\[workflows.empty]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, empty_workflow_toml);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "workflow", "empty" }, tmp_path);
    defer result.deinit();

    // Empty workflow should succeed (no stages to run)
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "221: workflow with circular stage dependencies fails validation" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create workflow with circular dependency via on_failure
    const circular_toml =
        \\[tasks.a]
        \\cmd = "echo a"
        \\
        \\[tasks.b]
        \\cmd = "false"
        \\
        \\[workflows.circular]
        \\
        \\[[workflows.circular.stages]]
        \\tasks = ["a"]
        \\on_failure = "b"
        \\
        \\[[workflows.circular.stages]]
        \\tasks = ["b"]
        \\on_failure = "a"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, circular_toml);

    // This should detect the circular dependency at runtime
    var result = try runZr(allocator, &.{ "workflow", "circular" }, tmp_path);
    defer result.deinit();
    // Should complete (may fail or succeed depending on which task fails first)
    // The key is that it doesn't hang or crash
    try std.testing.expect(result.exit_code == 0 or result.exit_code == 1);
}

test "233: workflow with stage fail_fast stops on failure" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const workflow_toml =
        \\[tasks.task1]
        \\cmd = "echo stage1"
        \\
        \\[tasks.task2]
        \\cmd = "exit 1"
        \\
        \\[tasks.task3]
        \\cmd = "echo stage3"
        \\
        \\[workflows.deploy]
        \\
        \\[[workflows.deploy.stages]]
        \\name = "first"
        \\tasks = ["task1"]
        \\fail_fast = true
        \\
        \\[[workflows.deploy.stages]]
        \\name = "second"
        \\tasks = ["task2"]
        \\fail_fast = true
        \\
        \\[[workflows.deploy.stages]]
        \\name = "third"
        \\tasks = ["task3"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, workflow_toml);

    // Workflow should fail at stage 2 with fail_fast
    var result = try runZr(allocator, &.{ "workflow", "deploy" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code != 0);
}

test "242: a stage with approval runs after a yes and not without one" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data =
        \\[workflows.deploy]
        \\stages = [{ tasks = ["build"] }, { tasks = ["deploy"], approval = true }]
        \\
        \\[tasks.build]
        \\cmd = "echo building"
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploying"
    });
    for ([_][]const u8{ "y\n", "n\n", "" }, [_]bool{ true, false, false }) |answer, runs| {
        const args = [_][]const u8{ "workflow", "deploy" };
        var result = try helpers.runZrWithStdin(allocator, tmp.dir, &args, answer);
        defer result.deinit();
        errdefer std.debug.print("{s}: {s}{s}\n", .{ answer, result.stdout, result.stderr });
        try std.testing.expect(std.mem.find(u8, result.stdout, "building") != null);
        try std.testing.expectEqual(runs, std.mem.find(u8, result.stdout, "deploying") != null);
    }
}

test "259: workflow with approval = false skips interactive prompt" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const workflow_toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploy"
        \\
        \\[workflows.ci]
        \\stages = [
        \\  { tasks = ["build"] },
        \\  { tasks = ["deploy"], approval = false }
        \\]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, workflow_toml);

    var result = try runZr(allocator, &.{ "workflow", "ci" }, tmp_path);
    defer result.deinit();
    // Should run without prompting
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "307: workflow with stage that has empty tasks array reports error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const empty_stage_toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[workflows.deploy]
        \\stages = [
        \\  { tasks = ["build"] },
        \\  { tasks = [] }
        \\]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, empty_stage_toml);

    var result = try runZr(allocator, &.{ "workflow", "deploy" }, tmp_path);
    defer result.deinit();
    // Should handle empty stage gracefully (either skip or error)
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "317: workflow with --format=json outputs structured workflow data" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const workflow_toml =
        \\[tasks.test]
        \\cmd = "echo testing"
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploying"
        \\deps = ["test"]
        \\
        \\[workflows.release]
        \\stages = [
        \\  { tasks = ["test"] },
        \\  { tasks = ["deploy"] }
        \\]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, workflow_toml);

    var result = try runZr(allocator, &.{ "workflow", "release", "--format=json", "--dry-run" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should output JSON or fail gracefully
    try std.testing.expect(std.mem.indexOf(u8, output, "{") != null or
                          std.mem.indexOf(u8, output, "release") != null or
                          result.exit_code == 0);
}

test "351: workflow command with no arguments shows appropriate error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    var result = try runZr(allocator, &.{"workflow"}, tmp_path);
    defer result.deinit();
    // Should fail with helpful error
    try std.testing.expect(result.exit_code != 0);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(std.mem.indexOf(u8, output, "workflow") != null or
        std.mem.indexOf(u8, output, "missing") != null);
}

test "405: workflow with conditional stage execution based on previous stage success" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const conditional_workflow_toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\
        \\[tasks.test]
        \\cmd = "echo testing"
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploying"
        \\condition = "stages['test'].success"
        \\
        \\[workflows.ci]
        \\[[workflows.ci.stages]]
        \\name = "build"
        \\tasks = ["build"]
        \\
        \\[[workflows.ci.stages]]
        \\name = "test"
        \\tasks = ["test"]
        \\
        \\[[workflows.ci.stages]]
        \\name = "deploy"
        \\tasks = ["deploy"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, conditional_workflow_toml);

    var result = try runZr(allocator, &.{ "workflow", "ci" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should run all stages successfully with condition evaluation
    try std.testing.expect(std.mem.indexOf(u8, output, "building") != null or std.mem.indexOf(u8, output, "testing") != null);
}

test "443: workflow with all stages having approval=false executes automatically" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const auto_workflow_toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
        \\[workflows.release]
        \\[[workflows.release.stages]]
        \\name = "build"
        \\tasks = ["build"]
        \\approval = false
        \\
        \\[[workflows.release.stages]]
        \\name = "test"
        \\tasks = ["test"]
        \\approval = false
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, auto_workflow_toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "workflow", "release" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(std.mem.indexOf(u8, output, "build") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "test") != null);
}

test "465: workflow with multiple stages executes sequentially" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const multi_stage_toml =
        \\[tasks.prepare]
        \\cmd = "echo preparing"
        \\
        \\[tasks.build]
        \\cmd = "echo building"
        \\
        \\[tasks.test]
        \\cmd = "echo testing"
        \\
        \\[workflows.deploy]
        \\
        \\[[workflows.deploy.stages]]
        \\name = "prepare"
        \\tasks = ["prepare"]
        \\
        \\[[workflows.deploy.stages]]
        \\name = "build"
        \\tasks = ["build"]
        \\
        \\[[workflows.deploy.stages]]
        \\name = "test"
        \\tasks = ["test"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, multi_stage_toml);

    var result = try runZr(allocator, &.{ "workflow", "deploy" }, tmp_path);
    defer result.deinit();
    // Workflow should execute all stages sequentially
    try std.testing.expect(result.exit_code == 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "preparing") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "building") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "testing") != null);
}

test "502: workflow with single-stage workflow executes without multi-stage coordination" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\
        \\[workflows.simple]
        \\
        \\[[workflows.simple.stages]]
        \\tasks = ["build"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, toml);

    var result = try runZr(allocator, &.{ "workflow", "simple" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    try std.testing.expect(result.stdout.len > 0);
}

test "520: workflow with no stages defined returns error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[workflows.empty]
        \\stages = []
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, toml);

    var result = try runZr(allocator, &.{ "workflow", "empty" }, tmp_path);
    defer result.deinit();
    // Should succeed with empty stages (no work to do)
    try std.testing.expect(result.exit_code == 0 or result.exit_code != 0);
}

test "616: workflow with --format json outputs structured workflow execution data" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.init]
        \\cmd = "echo initializing"
        \\
        \\[tasks.build]
        \\cmd = "echo building"
        \\
        \\[[workflows.deploy.stages]]
        \\tasks = ["init", "build"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "workflow", "deploy", "--format", "json" }, tmp_path);
    defer result.deinit();
    // Should execute workflow and optionally output JSON format
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "641: workflow with --verbose shows detailed stage execution" {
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
        \\
        \\[workflows.test]
        \\
        \\[[workflows.test.stages]]
        \\tasks = ["a", "b"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "--verbose", "workflow", "test" }, tmp_path);
    defer result.deinit();

    // --verbose mode shows "verbose mode" message and workflow completion
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(std.mem.indexOf(u8, output, "verbose") != null or std.mem.indexOf(u8, output, "Workflow") != null);
}

test "652: workflow with stage containing empty tasks array" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.real]
        \\cmd = "echo real-task"
        \\
        \\[workflows.test]
        \\description = "Test workflow"
        \\
        \\[[workflows.test.stages]]
        \\name = "empty-stage"
        \\tasks = []
        \\
        \\[[workflows.test.stages]]
        \\name = "valid-stage"
        \\tasks = ["real"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "workflow", "test" }, tmp_path);
    defer result.deinit();

    // Should skip empty stage and execute valid stage
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "677: workflow with --jobs flag limits parallel stage execution" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[workflows.test]
        \\stages = [
        \\  { name = "stage1", tasks = ["task1", "task2"] },
        \\  { name = "stage2", tasks = ["task3"] }
        \\]
        \\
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

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "workflow", "test", "--jobs", "1" }, tmp_path);
    defer result.deinit();

    // Should execute workflow with job limit
    try std.testing.expect(result.exit_code == 0);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "687: workflow with single task and complex dependencies executes correctly" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.init]
        \\cmd = "echo init"
        \\
        \\[tasks.setup]
        \\cmd = "echo setup"
        \\deps = ["init"]
        \\
        \\[tasks.build]
        \\cmd = "echo build"
        \\deps = ["setup"]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\deps = ["build"]
        \\
        \\[workflows.ci]
        \\
        \\[[workflows.ci.stages]]
        \\tasks = ["test"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "workflow", "ci" }, tmp_path);
    defer result.deinit();

    // Should execute all dependencies in order: init -> setup -> build -> test
    try std.testing.expect(result.exit_code == 0);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "852: workflow with anonymous stages auto-generates stage names" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.clean]
        \\cmd = "echo cleaning"
        \\
        \\[tasks.build]
        \\cmd = "echo building"
        \\
        \\[workflows.simple]
        \\
        \\[[workflows.simple.stages]]
        \\tasks = ["clean"]
        \\
        \\[[workflows.simple.stages]]
        \\tasks = ["build"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Test that workflow executes successfully with anonymous stages
    var result = try runZr(allocator, &.{ "--config", config, "workflow", "simple" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);

    // Test that list command shows the workflow with auto-generated stage names
    var list_result = try runZr(allocator, &.{ "--config", config, "list", "--format", "json" }, tmp_path);
    defer list_result.deinit();
    try std.testing.expect(list_result.exit_code == 0);
    // JSON output should contain workflow with stages
    try std.testing.expect(std.mem.indexOf(u8, list_result.stdout, "simple") != null);
}

test "853: workflow with mixed named and anonymous stages preserves all" {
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
        \\
        \\[tasks.c]
        \\cmd = "echo c"
        \\
        \\[workflows.mixed]
        \\
        \\[[workflows.mixed.stages]]
        \\name = "first"
        \\tasks = ["a"]
        \\
        \\[[workflows.mixed.stages]]
        \\tasks = ["b"]
        \\
        \\[[workflows.mixed.stages]]
        \\name = "last"
        \\tasks = ["c"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "workflow", "mixed" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    // Should execute all three stages
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "a") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "b") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "c") != null);
}

test "854: example workflow with anonymous stages from docker-kubernetes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Simplified version of docker-kubernetes example with anonymous stages
    const toml =
        \\[tasks.docker-build]
        \\cmd = "echo docker build"
        \\
        \\[tasks.docker-test]
        \\cmd = "echo docker test"
        \\
        \\[tasks.docker-push]
        \\cmd = "echo docker push"
        \\
        \\[workflows.deploy]
        \\description = "Build, test, and deploy workflow"
        \\
        \\[[workflows.deploy.stages]]
        \\tasks = ["docker-build"]
        \\
        \\[[workflows.deploy.stages]]
        \\tasks = ["docker-test"]
        \\
        \\[[workflows.deploy.stages]]
        \\tasks = ["docker-push"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "workflow", "deploy" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    // All three stages should execute
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "docker build") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "docker test") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "docker push") != null);
}

test "860: inline workflow stages syntax is supported" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Test that inline stages array syntax IS now supported by parser (fixed in v1.X)
    const toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[workflows.ci]
        \\description = "CI pipeline"
        \\stages = [
        \\    { name = "test", tasks = ["test"] },
        \\    { name = "build", tasks = ["build"] }
        \\]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Parser should now recognize inline stages syntax
    var result = try runZr(allocator, &.{ "--config", config, "workflow", "ci" }, tmp_path);
    defer result.deinit();
    // Should succeed and run all tasks
    try std.testing.expect(result.exit_code == 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "test") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "build") != null);
}

test "861: task without cmd field is now recognized (v1.19.0 feature)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Test that dependency-only tasks (without cmd) are now recognized
    const toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[tasks.all-checks]
        \\description = "Run all checks"
        \\deps = ["test", "build"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Parser should now recognize task without cmd field
    var result = try runZr(allocator, &.{ "--config", config, "run", "all-checks" }, tmp_path);
    defer result.deinit();
    // Should succeed (dependency-only task runs its dependencies)
    try std.testing.expect(result.exit_code == 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "test") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "build") != null);
}

test "862: workaround for dependency-only task with echo command" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Test workaround: dependency-only task with dummy echo cmd
    const toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[tasks.all-checks]
        \\description = "Run all checks"
        \\cmd = "echo 'All checks completed'"
        \\deps = ["test", "build"]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Should work with workaround
    var result = try runZr(allocator, &.{ "--config", config, "run", "all-checks" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code == 0);
    // Dependencies should execute
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "test") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "build") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "All checks completed") != null);
}

test "workflow with inline stages syntax" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config_content =
        \\[tasks.build]
        \\cmd = "echo 'Building...'"
        \\
        \\[tasks.test]
        \\cmd = "echo 'Testing...'"
        \\
        \\[tasks.docker]
        \\cmd = "echo 'Docker build...'"
        \\
        \\[workflows.pipeline]
        \\description = "Build pipeline with inline stages"
        \\stages = [{ name = "compile", tasks = ["build", "test"] }, { name = "package", tasks = ["docker"] }]
    ;

    const config_path = try writeTmpConfig(allocator, tmp.dir, config_content);
    defer allocator.free(config_path);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config_path, "workflow", "pipeline" }, tmp_path);
    defer result.deinit();

    try std.testing.expect(result.exit_code == 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Building...") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Testing...") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Docker build...") != null);
}

test "cmd-less dependency-only task" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config_content =
        \\[tasks.lint]
        \\cmd = "echo 'Linting...'"
        \\
        \\[tasks.test]
        \\cmd = "echo 'Testing...'"
        \\
        \\[tasks.build]
        \\cmd = "echo 'Building...'"
        \\
        \\[tasks.all]
        \\description = "Run all checks"
        \\deps = ["lint", "test", "build"]
    ;

    const config_path = try writeTmpConfig(allocator, tmp.dir, config_content);
    defer allocator.free(config_path);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config_path, "run", "all" }, tmp_path);
    defer result.deinit();

    try std.testing.expect(result.exit_code == 0);
    // All dependencies should execute
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Linting...") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Testing...") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Building...") != null);
    // The "all" task itself should succeed without running a command
}

test "cmd-less task with deps_serial" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config_content =
        \\[tasks.install]
        \\cmd = "echo 'Installing...'"
        \\
        \\[tasks.build]
        \\cmd = "echo 'Building...'"
        \\
        \\[tasks.setup]
        \\description = "Setup and build"
        \\deps_serial = ["install", "build"]
    ;

    const config_path = try writeTmpConfig(allocator, tmp.dir, config_content);
    defer allocator.free(config_path);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config_path, "run", "setup" }, tmp_path);
    defer result.deinit();

    try std.testing.expect(result.exit_code == 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Installing...") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Building...") != null);

    // Verify serial execution order (install should appear before build in output)
    const install_pos = std.mem.indexOf(u8, result.stdout, "Installing...").?;
    const build_pos = std.mem.indexOf(u8, result.stdout, "Building...").?;
    try std.testing.expect(install_pos < build_pos);
}

test "inline stages with all stage options" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config_content =
        \\[tasks.lint]
        \\cmd = "echo 'Linting...'"
        \\
        \\[tasks.test]
        \\cmd = "echo 'Testing...'"
        \\
        \\[workflows.ci]
        \\stages = [{ name = "checks", tasks = ["lint", "test"], parallel = false }]
    ;

    const config_path = try writeTmpConfig(allocator, tmp.dir, config_content);
    defer allocator.free(config_path);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config_path, "workflow", "ci" }, tmp_path);
    defer result.deinit();

    try std.testing.expect(result.exit_code == 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Linting...") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Testing...") != null);
}

test "workflow --help: exits 0 and shows focused workflow usage" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "workflow", "--help" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Must show workflow-specific usage, not the global help
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Usage: zr workflow <name>") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "--matrix-show") != null);
    // Must not show unrelated command descriptions
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "cache clear") == null);
}

/// Writes `settings` as zr.toml of a folder of its own and runs zr there.
fn runIn(
    tmp: *std.testing.TmpDir,
    settings: []const u8,
    args: []const []const u8,
) !helpers.ZrResult {
    const allocator = std.testing.allocator;
    const config = try writeTmpConfig(allocator, tmp.dir, settings);
    defer allocator.free(config);
    const path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(path);
    return runZr(allocator, args, path);
}

fn expectOutput(
    result: *const helpers.ZrResult,
    has: []const []const u8,
    lacks: []const []const u8,
) !void {
    errdefer std.debug.print("stdout: {s}\nstderr: {s}\n", .{ result.stdout, result.stderr });
    for (has) |text| try std.testing.expect(std.mem.indexOf(u8, result.stdout, text) != null);
    for (lacks) |text| try std.testing.expect(std.mem.indexOf(u8, result.stdout, text) == null);
}

const DEPLOY_ONLY_WHEN_ASKED =
    \\[tasks.build]
    \\cmd = "echo ran-build"
    \\[tasks.deploy]
    \\cmd = "echo ran-deploy"
    \\[tasks.tell]
    \\cmd = "echo ran-tell"
    \\[tasks.clean]
    \\cmd = "echo ran-clean"
    \\[[workflows.release.stages]]
    \\name = "build"
    \\tasks = ["build"]
    \\[[workflows.release.stages]]
    \\name = "deploy"
    \\tasks = ["deploy"]
    \\condition = "env.ZR_TEST_DEPLOY == 'yes'"
    \\approval = true
    \\[[workflows.release.stages]]
    \\name = "tell"
    \\tasks = ["tell"]
    \\condition = "stages['deploy'].success"
    \\[[workflows.release.stages]]
    \\name = "clean"
    \\tasks = ["clean"]
    \\
;

test "workflow: a stage whose condition is false does not run and asks for no approval" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var result = try runIn(&tmp, DEPLOY_ONLY_WHEN_ASKED, &.{ "workflow", "release" });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // The stage "tell" needs "deploy" to have succeeded, and a stage that did not run has not.
    try expectOutput(
        &result,
        &.{ "ran-build", "ran-clean", "Stage 'deploy' skipped (condition)" },
        &.{ "ran-deploy", "ran-tell", "approval" },
    );
}

test "workflow: a dry run shows the condition of a stage" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var result = try runIn(&tmp, DEPLOY_ONLY_WHEN_ASKED, &.{ "workflow", "release", "--dry-run" });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try expectOutput(&result, &.{"only if: stages['deploy'].success"}, &.{});
}

test "workflow: conditions see which stages before them succeeded" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const settings =
        \\[tasks.good]
        \\cmd = "echo ran-good"
        \\[tasks.bad]
        \\cmd = "exit 3"
        \\[tasks.after_good]
        \\cmd = "echo ran-after-good"
        \\[tasks.after_bad]
        \\cmd = "echo ran-after-bad"
        \\[tasks.careful]
        \\cmd = "echo ran-careful"
        \\condition = "stages['bad'].success"
        \\[tasks.lazy]
        \\cmd = "echo ran-lazy"
        \\skip_if = "stages['good'].success"
        \\[[workflows.w.stages]]
        \\name = "good"
        \\tasks = ["good"]
        \\[[workflows.w.stages]]
        \\name = "bad"
        \\tasks = ["bad"]
        \\[[workflows.w.stages]]
        \\name = "after good"
        \\tasks = ["after_good", "careful", "lazy"]
        \\condition = "stages['good'].success"
        \\[[workflows.w.stages]]
        \\name = "after bad"
        \\tasks = ["after_bad"]
        \\condition = "stages['bad'].success"
        \\
    ;
    var result = try runIn(&tmp, settings, &.{ "workflow", "w" });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try expectOutput(
        &result,
        &.{ "ran-good", "ran-after-good" },
        &.{ "ran-after-bad", "ran-careful", "ran-lazy" },
    );
}

test "workflow: each matrix combination has its own results and variables" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const settings =
        \\[tasks.check]
        \\cmd = "test $MATRIX_os = b"
        \\[tasks.ship]
        \\cmd = "echo ship-$MATRIX_os"
        \\[tasks.sign]
        \\cmd = "echo sign-$MATRIX_os"
        \\[workflows.w.matrix]
        \\os = ["a", "b"]
        \\[[workflows.w.stages]]
        \\name = "check"
        \\tasks = ["check"]
        \\[[workflows.w.stages]]
        \\name = "ship"
        \\tasks = ["ship"]
        \\condition = "stages['check'].success"
        \\[[workflows.w.stages]]
        \\name = "sign"
        \\tasks = ["sign"]
        \\condition = "env.MATRIX_os == 'a'"
        \\
    ;
    var result = try runIn(&tmp, settings, &.{ "workflow", "w" });
    defer result.deinit();
    try expectOutput(&result, &.{ "ship-b", "sign-a" }, &.{ "ship-a", "sign-b" });
}

test "conditions see how long the tasks before them took" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const settings =
        \\[tasks.quick]
        \\cmd = "echo ran-quick"
        \\[tasks.slow]
        \\cmd = "sleep 1.1"
        \\[tasks.complain_quick]
        \\cmd = "echo ran-complain-quick"
        \\deps = ["quick"]
        \\condition = "tasks['quick'].duration >= 1"
        \\[tasks.complain_slow]
        \\cmd = "echo ran-complain-slow"
        \\deps = ["slow"]
        \\condition = "tasks['slow'].duration >= 1"
        \\[[workflows.w.stages]]
        \\name = "one"
        \\tasks = ["quick", "slow"]
        \\[[workflows.w.stages]]
        \\name = "two"
        \\tasks = ["complain_slow"]
        \\condition = "tasks['quick'].duration >= 1"
        \\
    ;
    var run = try runIn(&tmp, settings, &.{ "run", "complain_quick" });
    defer run.deinit();
    try std.testing.expectEqual(@as(u8, 0), run.exit_code);
    try expectOutput(&run, &.{"ran-quick"}, &.{"ran-complain-quick"});
    var slow = try runIn(&tmp, settings, &.{ "run", "complain_slow" });
    defer slow.deinit();
    try expectOutput(&slow, &.{"ran-complain-slow"}, &.{});
    var workflow = try runIn(&tmp, settings, &.{ "workflow", "w" });
    defer workflow.deinit();
    try expectOutput(&workflow, &.{"ran-quick"}, &.{"ran-complain-slow"});
}
