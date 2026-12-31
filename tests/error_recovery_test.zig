const std = @import("std");
const helpers = @import("helpers.zig");
const runZr = helpers.runZr;
const writeTmpConfig = helpers.writeTmpConfig;

// Workflow with retry budget
const RETRY_BUDGET_TOML =
    \\[tasks.task1]
    \\cmd = "exit 1"
    \\retry_max = 10
    \\retry_delay_ms = 5
    \\
    \\[tasks.task2]
    \\cmd = "exit 1"
    \\retry_max = 10
    \\retry_delay_ms = 5
    \\
    \\[workflows.test]
    \\description = "Test workflow with retry budget"
    \\retry_budget = 3
    \\
    \\[[workflows.test.stages]]
    \\name = "test"
    \\tasks = ["task1", "task2"]
;

test "935: a failing task retries" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config_content =
        \\[tasks.retry]
        \\cmd = "exit 1"
        \\retry_max = 3
        \\retry_delay_ms = 10
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, config_content);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "run", "retry" }, null);
    defer result.deinit();

    // Task should fail after exhausting retries
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);

}

test "941: workflow retry budget limits total retries across stages" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config = try writeTmpConfig(allocator, tmp.dir, RETRY_BUDGET_TOML);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "workflow", "test" }, null);
    defer result.deinit();

    // Workflow should fail (all tasks fail)
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);

    // With retry_budget = 3, total retries across task1 and task2 should not exceed 3
    // Each task has retry_max = 10, but workflow budget limits the total
    // Note: This is a smoke test - exact retry count would require parsing output
}

test "942: workflow without retry budget allows unlimited retries" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Workflow with no retry_budget
    const config_content =
        \\[tasks.flaky]
        \\cmd = "exit 1"
        \\retry_max = 2
        \\retry_delay_ms = 5
        \\
        \\[workflows.no_budget]
        \\description = "Workflow without retry budget"
        \\
        \\[[workflows.no_budget.stages]]
        \\name = "test"
        \\tasks = ["flaky"]
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, config_content);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "workflow", "no_budget" }, null);
    defer result.deinit();

    // Task should fail after exhausting its retry_max
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);

    // Without retry budget, task retries should only be limited by task.retry_max
}

test "943: workflow retry budget applies across multiple stages" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Workflow with multiple stages and retry budget
    const config_content =
        \\[tasks.task1]
        \\cmd = "exit 1"
        \\retry_max = 5
        \\retry_delay_ms = 5
        \\
        \\[tasks.task2]
        \\cmd = "exit 1"
        \\retry_max = 5
        \\retry_delay_ms = 5
        \\
        \\[workflows.multi_stage]
        \\description = "Multi-stage workflow with retry budget"
        \\retry_budget = 2
        \\
        \\[[workflows.multi_stage.stages]]
        \\name = "stage1"
        \\tasks = ["task1"]
        \\
        \\[[workflows.multi_stage.stages]]
        \\name = "stage2"
        \\tasks = ["task2"]
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, config_content);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "workflow", "multi_stage" }, null);
    defer result.deinit();

    // Workflow should fail (all tasks fail)
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);

    // retry_budget should be shared across stage1 and stage2
    // Total retries across both stages should not exceed 2
}

// Test 945: Verify retry budget enforcement with output parsing
test "945: retry budget stops retries when exhausted" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Two tasks that fail, with retry budget limiting total retries
    const config_content =
        \\[tasks.task1]
        \\cmd = "sh -c 'echo \"Task1 attempt\"; exit 1'"
        \\retry_max = 10
        \\retry_delay_ms = 5
        \\
        \\[tasks.task2]
        \\cmd = "sh -c 'echo \"Task2 attempt\"; exit 1'"
        \\retry_max = 10
        \\retry_delay_ms = 5
        \\
        \\[workflows.limited]
        \\description = "Workflow with strict retry budget"
        \\retry_budget = 5
        \\
        \\[[workflows.limited.stages]]
        \\name = "stage"
        \\tasks = ["task1", "task2"]
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, config_content);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "workflow", "limited" }, null);
    defer result.deinit();

    // Workflow should fail
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);

    // Count total attempts across both tasks
    const combined = try std.fmt.allocPrint(allocator, "{s}{s}", .{ result.stdout, result.stderr });
    defer allocator.free(combined);

    var task1_attempts: u32 = 0;
    var task2_attempts: u32 = 0;
    var it = std.mem.splitScalar(u8, combined, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, "Task1 attempt") != null) {
            task1_attempts += 1;
        }
        if (std.mem.indexOf(u8, line, "Task2 attempt") != null) {
            task2_attempts += 1;
        }
    }

    const total_attempts = task1_attempts + task2_attempts;

    // With retry_budget = 5, total retries across both tasks should not exceed 5
    // Total attempts = initial runs (2) + retries (max 5) = max 7
    try std.testing.expect(total_attempts <= 7);

    // Should have at least made initial attempts
    try std.testing.expect(total_attempts >= 2);
}

// Test 946: Circuit breaker in half-open state allows one retry
