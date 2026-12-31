//! What the reader of zr.toml makes of a file.

const std = @import("std");
const parser = @import("parser.zig");
const types = @import("types.zig");
const parseToml = parser.parseToml;

test "parse timeout and allow_failure from toml" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const toml_content =
        \\[tasks.build]
        \\cmd = "zig build"
        \\timeout = "5m"
        \\allow_failure = true
    ;

    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const task = config.tasks.get("build").?;
    try std.testing.expectEqual(@as(?u64, 5 * 60_000), task.timeout_ms);
    try std.testing.expect(task.allow_failure);
}

test "parse tags from toml" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const toml_content =
        \\[tasks.build]
        \\cmd = "zig build"
        \\tags = ["build", "ci", "production"]
        \\
        \\[tasks.test]
        \\cmd = "zig build test"
        \\tags = ["test", "ci"]
    ;

    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const build_task = config.tasks.get("build").?;
    try std.testing.expectEqual(@as(usize, 3), build_task.tags.len);
    try std.testing.expectEqualStrings("build", build_task.tags[0]);
    try std.testing.expectEqualStrings("ci", build_task.tags[1]);
    try std.testing.expectEqualStrings("production", build_task.tags[2]);

    const test_task = config.tasks.get("test").?;
    try std.testing.expectEqual(@as(usize, 2), test_task.tags.len);
    try std.testing.expectEqualStrings("test", test_task.tags[0]);
    try std.testing.expectEqualStrings("ci", test_task.tags[1]);
}

test "parseToml on empty content produces an empty config" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var config = try parseToml(io, allocator, "");
    defer config.deinit();

    try std.testing.expect(config.tasks.count() == 0);
}

test "parseToml task map keys mirror each task's own name field" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const toml_content =
        \\[tasks.build]
        \\cmd = "zig build"
        \\
        \\[tasks.test]
        \\cmd = "zig build test"
    ;

    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    var it = config.tasks.iterator();
    var checked: usize = 0;
    while (it.next()) |entry| {
        try std.testing.expectEqualStrings(entry.key_ptr.*, entry.value_ptr.name);
        checked += 1;
    }
    try std.testing.expect(checked == 2);
}

test "parse simple toml config" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const toml_content =
        \\[tasks.build]
        \\cmd = "zig build"
        \\description = "Build the project"
        \\
        \\[tasks.test]
        \\cmd = "zig build test"
        \\deps = ["build"]
    ;

    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expect(config.tasks.count() == 2);

    const build_task = config.tasks.get("build").?;
    try std.testing.expectEqualStrings("zig build", build_task.cmd);
    try std.testing.expectEqualStrings("Build the project", build_task.description.?.getShort());

    const test_task = config.tasks.get("test").?;
    try std.testing.expectEqualStrings("zig build test", test_task.cmd);
    try std.testing.expect(test_task.deps.len == 1);
    try std.testing.expectEqualStrings("build", test_task.deps[0]);
}

test "parse deps_serial from toml" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const toml_content =
        \\[tasks.backup]
        \\cmd = "echo backup"
        \\
        \\[tasks.migrate]
        \\cmd = "echo migrate"
        \\
        \\[tasks.verify]
        \\cmd = "echo verify"
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploy"
        \\deps_serial = ["backup", "migrate", "verify"]
    ;

    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const deploy = config.tasks.get("deploy").?;
    try std.testing.expectEqual(@as(usize, 3), deploy.deps_serial.len);
    try std.testing.expectEqualStrings("backup", deploy.deps_serial[0]);
    try std.testing.expectEqualStrings("migrate", deploy.deps_serial[1]);
    try std.testing.expectEqualStrings("verify", deploy.deps_serial[2]);
    try std.testing.expectEqual(@as(usize, 0), deploy.deps.len);
}

test "parse env from toml" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const toml_content =
        \\[tasks.build]
        \\cmd = "zig build"
        \\env = { NODE_ENV = "production", DEBUG = "false" }
    ;

    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const task = config.tasks.get("build").?;
    try std.testing.expectEqual(@as(usize, 2), task.env.len);

    // Find each key-value pair (order may vary since we split by comma)
    var found_node_env = false;
    var found_debug = false;
    for (task.env) |pair| {
        if (std.mem.eql(u8, pair[0], "NODE_ENV")) {
            try std.testing.expectEqualStrings("production", pair[1]);
            found_node_env = true;
        } else if (std.mem.eql(u8, pair[0], "DEBUG")) {
            try std.testing.expectEqualStrings("false", pair[1]);
            found_debug = true;
        }
    }
    try std.testing.expect(found_node_env);
    try std.testing.expect(found_debug);
}

test "parse retry from toml inline table" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const toml_content =
        \\[tasks.deploy]
        \\cmd = "deploy.sh"
        \\retry = { max = 3, delay = "5s", backoff = "exponential" }
    ;

    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const task = config.tasks.get("deploy").?;
    try std.testing.expectEqual(@as(u32, 3), task.retry_max);
    try std.testing.expectEqual(@as(u64, 5_000), task.retry_delay_ms);
    try std.testing.expect(task.retry_backoff);
}

test "parse retry with no backoff" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const toml_content =
        \\[tasks.fetch]
        \\cmd = "curl https://example.com"
        \\retry = { max = 2, delay = "1s" }
    ;

    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const task = config.tasks.get("fetch").?;
    try std.testing.expectEqual(@as(u32, 2), task.retry_max);
    try std.testing.expectEqual(@as(u64, 1_000), task.retry_delay_ms);
    try std.testing.expect(!task.retry_backoff);
}

test "parse condition from toml" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Use single-quoted style to avoid escape complexity: condition = "true"
    const toml_content =
        \\[tasks.deploy]
        \\cmd = "deploy.sh"
        \\condition = "env.CI"
    ;

    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const task = config.tasks.get("deploy").?;
    try std.testing.expect(task.condition != null);
    try std.testing.expectEqualStrings("env.CI", task.condition.?);
}

test "parse workflow from toml" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const toml_content =
        \\[tasks.clean]
        \\cmd = "echo clean"
        \\
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[workflows.release]
        \\description = "Full release pipeline"
        \\
        \\[[workflows.release.stages]]
        \\name = "prepare"
        \\tasks = ["clean"]
        \\parallel = true
        \\
        \\[[workflows.release.stages]]
        \\name = "build"
        \\tasks = ["build"]
        \\parallel = false
        \\fail_fast = true
    ;

    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expectEqual(@as(usize, 2), config.tasks.count());
    try std.testing.expectEqual(@as(usize, 1), config.workflows.count());

    const wf = config.workflows.get("release").?;
    try std.testing.expectEqualStrings("Full release pipeline", wf.description.?);
    try std.testing.expectEqual(@as(usize, 2), wf.stages.len);

    const s0 = wf.stages[0];
    try std.testing.expectEqualStrings("prepare", s0.name);
    try std.testing.expectEqual(@as(usize, 1), s0.tasks.len);
    try std.testing.expectEqualStrings("clean", s0.tasks[0]);
    try std.testing.expect(s0.parallel);
    try std.testing.expect(!s0.fail_fast);

    const s1 = wf.stages[1];
    try std.testing.expectEqualStrings("build", s1.name);
    try std.testing.expect(!s1.parallel);
    try std.testing.expect(s1.fail_fast);
}

test "parse profile with global env from toml" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const toml_content =
        \\[tasks.build]
        \\cmd = "zig build"
        \\
        \\[profiles.dev]
        \\env = { NODE_ENV = "development", DEBUG = "true" }
    ;

    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expectEqual(@as(usize, 1), config.profiles.count());

    const prof = config.profiles.get("dev").?;
    try std.testing.expectEqualStrings("dev", prof.name);
    try std.testing.expectEqual(@as(usize, 2), prof.env.len);

    var found_node_env = false;
    var found_debug = false;
    for (prof.env) |pair| {
        if (std.mem.eql(u8, pair[0], "NODE_ENV")) {
            try std.testing.expectEqualStrings("development", pair[1]);
            found_node_env = true;
        } else if (std.mem.eql(u8, pair[0], "DEBUG")) {
            try std.testing.expectEqualStrings("true", pair[1]);
            found_debug = true;
        }
    }
    try std.testing.expect(found_node_env);
    try std.testing.expect(found_debug);
}

test "parse profile with task override from toml" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const toml_content =
        \\[tasks.build]
        \\cmd = "zig build"
        \\
        \\[profiles.ci]
        \\env = { CI = "true" }
        \\
        \\[profiles.ci.tasks.build]
        \\cmd = "zig build -Doptimize=ReleaseSafe"
        \\env = { RELEASE = "1" }
    ;

    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const prof = config.profiles.get("ci").?;
    try std.testing.expectEqualStrings("ci", prof.name);
    try std.testing.expectEqual(@as(usize, 1), prof.env.len);
    try std.testing.expectEqualStrings("CI", prof.env[0][0]);
    try std.testing.expectEqualStrings("true", prof.env[0][1]);

    const ov = prof.task_overrides.get("build").?;
    try std.testing.expect(ov.cmd != null);
    try std.testing.expectEqualStrings("zig build -Doptimize=ReleaseSafe", ov.cmd.?);
    try std.testing.expectEqual(@as(usize, 1), ov.env.len);
    try std.testing.expectEqualStrings("RELEASE", ov.env[0][0]);
    try std.testing.expectEqualStrings("1", ov.env[0][1]);
}

test "applyProfile: global env added to all tasks" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const toml_content =
        \\[tasks.build]
        \\cmd = "zig build"
        \\
        \\[tasks.test]
        \\cmd = "zig build test"
        \\
        \\[profiles.dev]
        \\env = { DEBUG = "1" }
    ;

    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try config.applyProfile("dev");

    // Both tasks should now have DEBUG=1 in their env
    const build = config.tasks.get("build").?;
    var found = false;
    for (build.env) |pair| {
        if (std.mem.eql(u8, pair[0], "DEBUG") and std.mem.eql(u8, pair[1], "1")) found = true;
    }
    try std.testing.expect(found);

    const tst = config.tasks.get("test").?;
    found = false;
    for (tst.env) |pair| {
        if (std.mem.eql(u8, pair[0], "DEBUG") and std.mem.eql(u8, pair[1], "1")) found = true;
    }
    try std.testing.expect(found);
}

test "applyProfile: task-level cmd override" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const toml_content =
        \\[tasks.build]
        \\cmd = "zig build"
        \\
        \\[profiles.release]
        \\env = {}
        \\
        \\[profiles.release.tasks.build]
        \\cmd = "zig build -Doptimize=ReleaseFast"
    ;

    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try config.applyProfile("release");

    const build = config.tasks.get("build").?;
    try std.testing.expectEqualStrings("zig build -Doptimize=ReleaseFast", build.cmd);
}

test "applyProfile: error on unknown profile" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const toml_content =
        \\[tasks.build]
        \\cmd = "zig build"
    ;

    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const result = config.applyProfile("nonexistent");
    try std.testing.expectError(error.ProfileNotFound, result);
}

test "parse multiple profiles from toml" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const toml_content =
        \\[tasks.build]
        \\cmd = "zig build"
        \\
        \\[profiles.dev]
        \\env = { DEBUG = "true" }
        \\
        \\[profiles.prod]
        \\env = { OPTIMIZE = "true" }
    ;

    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expectEqual(@as(usize, 2), config.profiles.count());
    try std.testing.expect(config.profiles.get("dev") != null);
    try std.testing.expect(config.profiles.get("prod") != null);
}

test "parse max_concurrent from toml" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.build]
        \\cmd = "make"
        \\max_concurrent = 3
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();
    const task = config.tasks.get("build").?;
    try std.testing.expectEqual(@as(u32, 3), task.max_concurrent);
}

test "max_concurrent defaults to 0" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.build]
        \\cmd = "make"
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();
    const task = config.tasks.get("build").?;
    try std.testing.expectEqual(@as(u32, 0), task.max_concurrent);
}

test "parse workspace section from toml" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.build]
        \\cmd = "make"
        \\
        \\[workspace]
        \\members = ["packages/*", "apps/*"]
        \\ignore = ["**/node_modules"]
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expect(config.workspace != null);
    const ws = config.workspace.?;
    try std.testing.expectEqual(@as(usize, 2), ws.members.len);
    try std.testing.expectEqualStrings("packages/*", ws.members[0]);
    try std.testing.expectEqualStrings("apps/*", ws.members[1]);
    try std.testing.expectEqual(@as(usize, 1), ws.ignore.len);
    try std.testing.expectEqualStrings("**/node_modules", ws.ignore[0]);
}

test "workspace null when no workspace section" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.build]
        \\cmd = "make"
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();
    try std.testing.expect(config.workspace == null);
}

test "parse cache = true from toml" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.build]
        \\cmd = "make"
        \\cache = true
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();
    const task = config.tasks.get("build").?;
    try std.testing.expect(task.cache);
}

test "cache defaults to false" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.build]
        \\cmd = "make"
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();
    const task = config.tasks.get("build").?;
    try std.testing.expect(!task.cache);
}

test "parse cache config" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var config = try parseToml(io, allocator, "[cache]\nenabled = false\n");
    defer config.deinit();
    try std.testing.expect(!config.cache.enabled);
}

test "parse workflow with approval and on_failure" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[tasks.deploy]
        \\cmd = "echo deploy"
        \\
        \\[tasks.notify]
        \\cmd = "echo notify"
        \\
        \\[workflows.release]
        \\description = "Release with approval"
        \\
        \\[[workflows.release.stages]]
        \\name = "build"
        \\tasks = ["build"]
        \\parallel = true
        \\
        \\[[workflows.release.stages]]
        \\name = "deploy"
        \\tasks = ["deploy"]
        \\approval = true
        \\on_failure = "notify"
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const wf = config.workflows.get("release").?;
    try std.testing.expectEqualStrings("release", wf.name);
    try std.testing.expectEqual(@as(usize, 2), wf.stages.len);

    // First stage: no approval, no on_failure
    const stage1 = wf.stages[0];
    try std.testing.expectEqualStrings("build", stage1.name);
    try std.testing.expectEqual(false, stage1.approval);
    try std.testing.expect(stage1.on_failure == null);

    // Second stage: approval=true, on_failure="notify"
    const stage2 = wf.stages[1];
    try std.testing.expectEqualStrings("deploy", stage2.name);
    try std.testing.expectEqual(true, stage2.approval);
    try std.testing.expect(stage2.on_failure != null);
    try std.testing.expectEqualStrings("notify", stage2.on_failure.?);
}

test "parse workflow with anonymous stages (auto-generated names)" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.clean]
        \\cmd = "echo clean"
        \\
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
        \\[workflows.pipeline]
        \\description = "Pipeline with anonymous stages"
        \\
        \\[[workflows.pipeline.stages]]
        \\tasks = ["clean"]
        \\
        \\[[workflows.pipeline.stages]]
        \\tasks = ["build", "test"]
        \\parallel = true
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const wf = config.workflows.get("pipeline").?;
    try std.testing.expectEqualStrings("pipeline", wf.name);
    try std.testing.expectEqual(@as(usize, 2), wf.stages.len);

    // First anonymous stage should get auto-generated name "stage-1"
    const stage1 = wf.stages[0];
    try std.testing.expectEqualStrings("stage-1", stage1.name);
    try std.testing.expectEqual(@as(usize, 1), stage1.tasks.len);
    try std.testing.expectEqualStrings("clean", stage1.tasks[0]);

    // Second anonymous stage should get auto-generated name "stage-2"
    const stage2 = wf.stages[1];
    try std.testing.expectEqualStrings("stage-2", stage2.name);
    try std.testing.expectEqual(@as(usize, 2), stage2.tasks.len);
    try std.testing.expectEqualStrings("build", stage2.tasks[0]);
    try std.testing.expectEqualStrings("test", stage2.tasks[1]);
    try std.testing.expect(stage2.parallel);
}

test "parse workflow with mixed named and anonymous stages" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.clean]
        \\cmd = "echo clean"
        \\
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
        \\[workflows.mixed]
        \\
        \\[[workflows.mixed.stages]]
        \\name = "prepare"
        \\tasks = ["clean"]
        \\
        \\[[workflows.mixed.stages]]
        \\tasks = ["build"]
        \\
        \\[[workflows.mixed.stages]]
        \\name = "verify"
        \\tasks = ["test"]
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const wf = config.workflows.get("mixed").?;
    try std.testing.expectEqual(@as(usize, 3), wf.stages.len);

    // First stage has explicit name
    try std.testing.expectEqualStrings("prepare", wf.stages[0].name);
    try std.testing.expectEqualStrings("clean", wf.stages[0].tasks[0]);

    // Second stage is anonymous, should get "stage-2" (counting from existing stages)
    try std.testing.expectEqualStrings("stage-2", wf.stages[1].name);
    try std.testing.expectEqualStrings("build", wf.stages[1].tasks[0]);

    // Third stage has explicit name
    try std.testing.expectEqualStrings("verify", wf.stages[2].name);
    try std.testing.expectEqualStrings("test", wf.stages[2].tasks[0]);
}

test "parse workflow with only anonymous stages preserves all stages" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.a]
        \\cmd = "echo a"
        \\
        \\[tasks.b]
        \\cmd = "echo b"
        \\
        \\[tasks.c]
        \\cmd = "echo c"
        \\
        \\[workflows.simple]
        \\
        \\[[workflows.simple.stages]]
        \\tasks = ["a"]
        \\
        \\[[workflows.simple.stages]]
        \\tasks = ["b"]
        \\
        \\[[workflows.simple.stages]]
        \\tasks = ["c"]
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const wf = config.workflows.get("simple").?;
    try std.testing.expectEqual(@as(usize, 3), wf.stages.len);

    // All three stages should be preserved with auto-generated names
    try std.testing.expectEqualStrings("stage-1", wf.stages[0].name);
    try std.testing.expectEqualStrings("a", wf.stages[0].tasks[0]);

    try std.testing.expectEqualStrings("stage-2", wf.stages[1].name);
    try std.testing.expectEqualStrings("b", wf.stages[1].tasks[0]);

    try std.testing.expectEqualStrings("stage-3", wf.stages[2].name);
    try std.testing.expectEqualStrings("c", wf.stages[2].tasks[0]);
}

test "parse deps_if from toml" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.lint]
        \\cmd = "echo lint"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
        \\[tasks.build]
        \\cmd = "echo build"
        \\deps_if = [
        \\    { task = "lint", condition = "platform.is_linux" },
        \\    { task = "test", condition = "env.CI == 'true'" },
        \\]
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expectEqual(@as(usize, 3), config.tasks.count());

    const task = config.tasks.get("build").?;
    try std.testing.expectEqualStrings("build", task.name);
    try std.testing.expectEqual(@as(usize, 2), task.deps_if.len);

    // First conditional dep
    try std.testing.expectEqualStrings("lint", task.deps_if[0].task);
    try std.testing.expectEqualStrings("platform.is_linux", task.deps_if[0].condition);

    // Second conditional dep
    try std.testing.expectEqualStrings("test", task.deps_if[1].task);
    try std.testing.expectEqualStrings("env.CI == 'true'", task.deps_if[1].condition);
}

test "parse deps_optional from toml" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.format]
        \\cmd = "echo format"
        \\
        \\[tasks.lint]
        \\cmd = "echo lint"
        \\
        \\[tasks.build]
        \\cmd = "echo build"
        \\deps_optional = ["format", "lint"]
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expectEqual(@as(usize, 3), config.tasks.count());

    const task = config.tasks.get("build").?;
    try std.testing.expectEqualStrings("build", task.name);
    try std.testing.expectEqual(@as(usize, 2), task.deps_optional.len);

    try std.testing.expectEqualStrings("format", task.deps_optional[0]);
    try std.testing.expectEqualStrings("lint", task.deps_optional[1]);
}

test "parse combined deps, deps_serial, deps_if, deps_optional" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.install]
        \\cmd = "echo install"
        \\
        \\[tasks.generate]
        \\cmd = "echo generate"
        \\
        \\[tasks.lint]
        \\cmd = "echo lint"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
        \\[tasks.format]
        \\cmd = "echo format"
        \\
        \\[tasks.build]
        \\cmd = "echo build"
        \\deps = ["install"]
        \\deps_serial = ["generate"]
        \\deps_if = [{ task = "lint", condition = "platform.is_linux" }]
        \\deps_optional = ["format", "test"]
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expectEqual(@as(usize, 6), config.tasks.count());

    const task = config.tasks.get("build").?;
    try std.testing.expectEqualStrings("build", task.name);

    // Check parallel deps
    try std.testing.expectEqual(@as(usize, 1), task.deps.len);
    try std.testing.expectEqualStrings("install", task.deps[0]);

    // Check serial deps
    try std.testing.expectEqual(@as(usize, 1), task.deps_serial.len);
    try std.testing.expectEqualStrings("generate", task.deps_serial[0]);

    // Check conditional deps
    try std.testing.expectEqual(@as(usize, 1), task.deps_if.len);
    try std.testing.expectEqualStrings("lint", task.deps_if[0].task);
    try std.testing.expectEqualStrings("platform.is_linux", task.deps_if[0].condition);

    // Check optional deps
    try std.testing.expectEqual(@as(usize, 2), task.deps_optional.len);
    try std.testing.expectEqualStrings("format", task.deps_optional[0]);
    try std.testing.expectEqualStrings("test", task.deps_optional[1]);
}

test "parse deps_if with complex condition expressions" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.deploy_staging]
        \\cmd = "echo deploy staging"
        \\
        \\[tasks.deploy_prod]
        \\cmd = "echo deploy prod"
        \\
        \\[tasks.release]
        \\cmd = "echo release"
        \\deps_if = [
        \\  { task = "deploy_staging", condition = "env.BRANCH == 'staging' && platform.is_linux" },
        \\    { task = "deploy_prod", condition = "env.BRANCH == 'main' || env.FORCE_PROD == '1'" },
        \\]
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const task = config.tasks.get("release").?;
    try std.testing.expectEqual(@as(usize, 2), task.deps_if.len);

    try std.testing.expectEqualStrings("deploy_staging", task.deps_if[0].task);
    try std.testing.expectEqualStrings(
        "env.BRANCH == 'staging' && platform.is_linux",
        task.deps_if[0].condition,
    );

    try std.testing.expectEqualStrings("deploy_prod", task.deps_if[1].task);
    try std.testing.expectEqualStrings(
        "env.BRANCH == 'main' || env.FORCE_PROD == '1'",
        task.deps_if[1].condition,
    );
}

test "empty deps_if and deps_optional arrays" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.build]
        \\cmd = "echo build"
        \\deps_if = []
        \\deps_optional = []
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const task = config.tasks.get("build").?;
    try std.testing.expectEqual(@as(usize, 0), task.deps_if.len);
    try std.testing.expectEqual(@as(usize, 0), task.deps_optional.len);
}

test "parse inline workflow stages syntax" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
        \\[tasks.docker]
        \\cmd = "echo docker"
        \\
        \\[workflows.pipeline]
        \\description = "Build pipeline with inline stages"
        \\stages = [
        \\    { name = "compile", tasks = ["build", "test"] },
        \\    { name = "package", tasks = ["docker"] },
        \\]
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expectEqual(@as(usize, 1), config.workflows.count());

    const wf = config.workflows.get("pipeline").?;
    try std.testing.expectEqualStrings("pipeline", wf.name);
    try std.testing.expectEqualStrings("Build pipeline with inline stages", wf.description.?);
    try std.testing.expectEqual(@as(usize, 2), wf.stages.len);

    // First stage
    try std.testing.expectEqualStrings("compile", wf.stages[0].name);
    try std.testing.expectEqual(@as(usize, 2), wf.stages[0].tasks.len);
    try std.testing.expectEqualStrings("build", wf.stages[0].tasks[0]);
    try std.testing.expectEqualStrings("test", wf.stages[0].tasks[1]);

    // Second stage
    try std.testing.expectEqualStrings("package", wf.stages[1].name);
    try std.testing.expectEqual(@as(usize, 1), wf.stages[1].tasks.len);
    try std.testing.expectEqualStrings("docker", wf.stages[1].tasks[0]);
}

test "parse a workflow stage with all its options" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.lint]
        \\cmd = "echo lint"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
        \\[[workflows.ci.stages]]
        \\name = "checks"
        \\tasks = ["lint", "test"]
        \\parallel = false
        \\fail_fast = true
        \\condition = "platform.is_linux"
        \\approval = true
        \\on_failure = "continue"
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const wf = config.workflows.get("ci").?;
    try std.testing.expectEqual(@as(usize, 1), wf.stages.len);

    const stage = wf.stages[0];
    try std.testing.expectEqualStrings("checks", stage.name);
    try std.testing.expectEqual(false, stage.parallel);
    try std.testing.expectEqual(true, stage.fail_fast);
    try std.testing.expectEqualStrings("platform.is_linux", stage.condition.?);
    try std.testing.expectEqual(true, stage.approval);
    try std.testing.expectEqualStrings("continue", stage.on_failure.?);
}

test "parse cmd-less dependency-only task" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.lint]
        \\cmd = "echo lint"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[tasks.all]
        \\description = "Run all checks"
        \\deps = ["lint", "test", "build"]
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expectEqual(@as(usize, 4), config.tasks.count());

    const task = config.tasks.get("all").?;
    try std.testing.expectEqualStrings("all", task.name);
    try std.testing.expectEqualStrings("Run all checks", task.description.?.getShort());
    try std.testing.expectEqualStrings("", task.cmd); // Empty cmd
    try std.testing.expectEqual(@as(usize, 3), task.deps.len);
    try std.testing.expectEqualStrings("lint", task.deps[0]);
    try std.testing.expectEqualStrings("test", task.deps[1]);
    try std.testing.expectEqualStrings("build", task.deps[2]);
}

test "parse cmd-less task with deps_serial" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.install]
        \\cmd = "npm install"
        \\
        \\[tasks.build]
        \\cmd = "npm run build"
        \\
        \\[tasks.setup]
        \\description = "Setup and build"
        \\deps_serial = ["install", "build"]
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const task = config.tasks.get("setup").?;
    try std.testing.expectEqualStrings("", task.cmd);
    try std.testing.expectEqual(@as(usize, 2), task.deps_serial.len);
    try std.testing.expectEqualStrings("install", task.deps_serial[0]);
    try std.testing.expectEqualStrings("build", task.deps_serial[1]);
}

test "parse task with before hook" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.build]
        \\cmd = "zig build"
        \\
        \\[[tasks.build.hooks]]
        \\cmd = "echo 'Starting build...'"
        \\point = "before"
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const task = config.tasks.get("build").?;
    try std.testing.expectEqual(@as(usize, 1), task.hooks.len);

    const hook = task.hooks[0];
    try std.testing.expectEqualStrings("echo 'Starting build...'", hook.cmd);
    try std.testing.expectEqual(types.HookPoint.before, hook.point);
    try std.testing.expectEqual(types.HookFailureStrategy.continue_task, hook.failure_strategy);
}

test "parse task with multiple hooks" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.deploy]
        \\cmd = "kubectl apply -f deployment.yaml"
        \\
        \\[[tasks.deploy.hooks]]
        \\cmd = "echo 'Pre-deployment check'"
        \\point = "before"
        \\
        \\[[tasks.deploy.hooks]]
        \\cmd = "echo 'Deployment successful!'"
        \\point = "success"
        \\
        \\[[tasks.deploy.hooks]]
        \\cmd = "echo 'Deployment failed!' && exit 1"
        \\point = "failure"
        \\failure_strategy = "abort_task"
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const task = config.tasks.get("deploy").?;
    try std.testing.expectEqual(@as(usize, 3), task.hooks.len);

    // Before hook
    try std.testing.expectEqualStrings("echo 'Pre-deployment check'", task.hooks[0].cmd);
    try std.testing.expectEqual(types.HookPoint.before, task.hooks[0].point);
    try std.testing.expectEqual(
        types.HookFailureStrategy.continue_task,
        task.hooks[0].failure_strategy,
    );

    // Success hook
    try std.testing.expectEqualStrings("echo 'Deployment successful!'", task.hooks[1].cmd);
    try std.testing.expectEqual(types.HookPoint.success, task.hooks[1].point);

    // Failure hook
    try std.testing.expectEqualStrings("echo 'Deployment failed!' && exit 1", task.hooks[2].cmd);
    try std.testing.expectEqual(types.HookPoint.failure, task.hooks[2].point);
    try std.testing.expectEqual(
        types.HookFailureStrategy.abort_task,
        task.hooks[2].failure_strategy,
    );
}

test "parse task hook with working directory and env" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.test]
        \\cmd = "npm test"
        \\
        \\[[tasks.test.hooks]]
        \\cmd = "echo 'Running in ${WORKING_DIR}'"
        \\point = "before"
        \\working_dir = "/tmp/test"
        \\env = { TEST_ENV = "production", DEBUG = "true" }
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const task = config.tasks.get("test").?;
    try std.testing.expectEqual(@as(usize, 1), task.hooks.len);

    const hook = task.hooks[0];
    try std.testing.expectEqualStrings("echo 'Running in ${WORKING_DIR}'", hook.cmd);
    try std.testing.expectEqual(types.HookPoint.before, hook.point);
    try std.testing.expectEqualStrings("/tmp/test", hook.working_dir.?);
    try std.testing.expectEqual(@as(usize, 2), hook.env.len);
}

test "parse task hook with timeout and after points" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.long_task]
        \\cmd = "sleep 100"
        \\timeout = "10s"
        \\
        \\[[tasks.long_task.hooks]]
        \\cmd = "echo 'Task timed out!'"
        \\point = "timeout"
        \\
        \\[[tasks.long_task.hooks]]
        \\cmd = "echo 'Task completed'"
        \\point = "after"
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const task = config.tasks.get("long_task").?;
    try std.testing.expectEqual(@as(usize, 2), task.hooks.len);

    // Timeout hook
    try std.testing.expectEqualStrings("echo 'Task timed out!'", task.hooks[0].cmd);
    try std.testing.expectEqual(types.HookPoint.timeout, task.hooks[0].point);

    // After hook
    try std.testing.expectEqualStrings("echo 'Task completed'", task.hooks[1].cmd);
    try std.testing.expectEqual(types.HookPoint.after, task.hooks[1].point);
}

test "parse [settings] section with default_profile" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[settings]
        \\default_profile = "dev"
        \\
        \\[tasks.hello]
        \\cmd = "echo hi"
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expect(config.settings.default_profile != null);
    try std.testing.expectEqualStrings("dev", config.settings.default_profile.?);
}

test "parse [settings] section without default_profile leaves it null" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.hello]
        \\cmd = "echo hi"
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expect(config.settings.default_profile == null);
}

test "parse [settings] section does not break adjacent sections" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[settings]
        \\default_profile = "staging"
        \\
        \\[vars]
        \\FOO = "bar"
        \\
        \\[tasks.build]
        \\cmd = "make"
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expectEqualStrings("staging", config.settings.default_profile.?);
    try std.testing.expect(config.vars.get("FOO") != null);
    try std.testing.expectEqualStrings("bar", config.vars.get("FOO").?);
    try std.testing.expect(config.tasks.get("build") != null);
}

test "parse [settings] jobs field is stored correctly" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[settings]
        \\jobs = 4
        \\
        \\[tasks.build]
        \\cmd = "zig build"
        \\
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expect(config.settings.jobs != null);
    try std.testing.expectEqual(@as(u32, 4), config.settings.jobs.?);
}

test "parse [settings] default_timeout field is stored in seconds" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[settings]
        \\default_timeout = 120
        \\
        \\[tasks.build]
        \\cmd = "zig build"
        \\
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expect(config.settings.default_timeout != null);
    try std.testing.expectEqual(@as(u64, 120), config.settings.default_timeout.?);
}

test "parse [settings] jobs and default_timeout together" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[settings]
        \\jobs = 2
        \\default_timeout = 60
        \\default_profile = "dev"
        \\
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expectEqual(@as(u32, 2), config.settings.jobs.?);
    try std.testing.expectEqual(@as(u64, 60), config.settings.default_timeout.?);
    try std.testing.expectEqualStrings("dev", config.settings.default_profile.?);
}

test "parse [settings] before_all lifecycle hook" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[settings]
        \\before_all = ["setup", "check-tools"]
        \\
        \\[tasks.setup]
        \\cmd = "echo setup"
        \\
        \\[tasks.check-tools]
        \\cmd = "echo check"
        \\
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const before = config.settings.before_all orelse return error.TestUnexpectedNull;
    try std.testing.expectEqual(@as(usize, 2), before.len);
    try std.testing.expectEqualStrings("setup", before[0]);
    try std.testing.expectEqualStrings("check-tools", before[1]);
}

test "parse [settings] all lifecycle hooks" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[settings]
        \\before_all = ["setup"]
        \\after_all = ["cleanup"]
        \\on_error = ["alert"]
        \\on_success = ["notify"]
        \\
        \\[tasks.setup]
        \\cmd = "echo s"
        \\[tasks.cleanup]
        \\cmd = "echo c"
        \\[tasks.alert]
        \\cmd = "echo a"
        \\[tasks.notify]
        \\cmd = "echo n"
        \\
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expect(config.settings.before_all != null);
    try std.testing.expect(config.settings.after_all != null);
    try std.testing.expect(config.settings.on_error != null);
    try std.testing.expect(config.settings.on_success != null);
    try std.testing.expectEqualStrings("setup", config.settings.before_all.?[0]);
    try std.testing.expectEqualStrings("cleanup", config.settings.after_all.?[0]);
    try std.testing.expectEqualStrings("alert", config.settings.on_error.?[0]);
    try std.testing.expectEqualStrings("notify", config.settings.on_success.?[0]);
}

test "parse task with priority field positive value" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.critical]
        \\cmd = "echo critical"
        \\priority = 100
        \\
        \\[tasks.normal]
        \\cmd = "echo normal"
        \\
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const critical = config.tasks.get("critical") orelse return error.TaskNotFound;
    const normal = config.tasks.get("normal") orelse return error.TaskNotFound;
    try std.testing.expectEqual(@as(i32, 100), critical.priority);
    try std.testing.expectEqual(@as(i32, 0), normal.priority);
}

test "parse task with priority field negative value" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.low]
        \\cmd = "echo low"
        \\priority = -5
        \\
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const low = config.tasks.get("low") orelse return error.TaskNotFound;
    try std.testing.expectEqual(@as(i32, -5), low.priority);
}

test "parse task priority defaults to 0 when not specified" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.mytask]
        \\cmd = "echo hello"
        \\
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const task = config.tasks.get("mytask") orelse return error.TaskNotFound;
    try std.testing.expectEqual(@as(i32, 0), task.priority);
}

test "parse load_dotenv = false at root level" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\load_dotenv = false
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expectEqual(false, config.load_dotenv);
}

test "parse load_dotenv = true at root level" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\load_dotenv = true
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expectEqual(true, config.load_dotenv);
}

test "parse missing load_dotenv defaults to true" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;
    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    try std.testing.expectEqual(true, config.load_dotenv);
}

test "parseToml: task inherits advanced retry fields from its template" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const toml_content =
        \\[templates.retrying]
        \\cmd = "echo hi"
        \\
        \\[templates.retrying.retry]
        \\max = 3
        \\delay = "2s"
        \\backoff_multiplier = 2.5
        \\jitter = true
        \\max_backoff = "30s"
        \\on_codes = [1, 2]
        \\on_patterns = ["timeout", "connection refused"]
        \\
        \\[tasks.build]
        \\template = "retrying"
    ;

    var config = try parseToml(io, allocator, toml_content);
    defer config.deinit();

    const task = config.tasks.get("build").?;

    // Basic retry fields already worked via templates before this test; keep them as a
    // sanity check that the template was applied at all.
    try std.testing.expectEqual(@as(u32, 3), task.retry_max);
    try std.testing.expectEqual(@as(u64, 2_000), task.retry_delay_ms);

    // The 5 advanced retry fields must be inherited from the template too, not silently
    // dropped to their zero values.
    try std.testing.expect(task.retry_backoff_multiplier != null);
    try std.testing.expectEqual(@as(f64, 2.5), task.retry_backoff_multiplier.?);
    try std.testing.expect(task.retry_jitter);
    try std.testing.expect(task.max_backoff_ms != null);
    try std.testing.expectEqual(@as(u64, 30_000), task.max_backoff_ms.?);
    try std.testing.expectEqual(@as(usize, 2), task.retry_on_codes.len);
    try std.testing.expectEqual(@as(u8, 1), task.retry_on_codes[0]);
    try std.testing.expectEqual(@as(u8, 2), task.retry_on_codes[1]);
    try std.testing.expectEqual(@as(usize, 2), task.retry_on_patterns.len);
    try std.testing.expectEqualStrings("timeout", task.retry_on_patterns[0]);
    try std.testing.expectEqualStrings("connection refused", task.retry_on_patterns[1]);
}

test "a comment after a value is not part of it" {
    var config = try parseToml(std.testing.io, std.testing.allocator,
        \\[tasks.a] # the first
        \\cmd = "echo '#1'" # says so
        \\deps = ["b"] # needs b
        \\
        \\[tasks.b]
        \\cmd = "true"
    );
    defer config.deinit();
    const task = config.tasks.get("a").?;
    try std.testing.expectEqualStrings("echo '#1'", task.cmd);
    try std.testing.expectEqual(1, task.deps.len);
}

test "the lines of a command stay lines" {
    var config = try parseToml(std.testing.io, std.testing.allocator,
        \\[tasks.a]
        \\cmd = """
        \\cd web
        \\npm test"""
        \\[tasks.b]
        \\cmd = '''
        \\echo "a\b" \
        \\  c'''
    );
    defer config.deinit();
    try std.testing.expectEqualStrings("cd web\nnpm test", config.tasks.get("a").?.cmd);
    try std.testing.expectEqualStrings("echo \"a\\b\" \\\n  c", config.tasks.get("b").?.cmd);
}

test "a template may stand after the task that uses it" {
    var config = try parseToml(std.testing.io, std.testing.allocator,
        \\[tasks.greet]
        \\template = "say"
        \\params = { word = "hi" }
        \\
        \\[templates.say]
        \\cmd = "echo {{word}}"
        \\params = ["word"]
    );
    defer config.deinit();
    try std.testing.expectEqualStrings("echo hi", config.tasks.get("greet").?.cmd);
}

test "a task that has its command from a template may set its own env" {
    var config = try parseToml(std.testing.io, std.testing.allocator,
        \\[templates.say]
        \\cmd = "echo $WORD"
        \\
        \\[tasks.greet]
        \\template = "say"
        \\env = { WORD = "hi" }
        \\timeout = "5s"
    );
    defer config.deinit();
    const task = config.tasks.get("greet").?;
    try std.testing.expectEqualStrings("echo $WORD", task.cmd);
    try std.testing.expectEqualStrings("hi", task.env[0][1]);
    try std.testing.expectEqual(5_000, task.timeout_ms.?);
    try std.testing.expectEqual(0, config.group_configs.count());
}

test "the tables of a task may stand before and after it" {
    var config = try parseToml(std.testing.io, std.testing.allocator,
        \\[tasks.a.env]
        \\WHERE = "before"
        \\
        \\[tasks.a]
        \\cmd = "echo $WHERE"
        \\
        \\[tasks.b]
        \\cmd = "echo $WHERE"
        \\
        \\[tasks.b.env]
        \\WHERE = "after"
    );
    defer config.deinit();
    try std.testing.expectEqualStrings("before", config.tasks.get("a").?.env[0][1]);
    try std.testing.expectEqualStrings("after", config.tasks.get("b").?.env[0][1]);
}

test "a dot in the name of a task" {
    var config = try parseToml(std.testing.io, std.testing.allocator,
        \\[tasks.build]
        \\cwd = "src"
        \\env = { MODE = "all" }
        \\
        \\[tasks.build.linux]
        \\cmd = "make linux"
        \\
        \\[tasks."build.mac"]
        \\cmd = "make mac"
        \\env = { MODE = "own" }
    );
    defer config.deinit();
    // `[tasks.build]` does nothing by itself, so it is what the tasks below it start from.
    try std.testing.expectEqual(2, config.tasks.count());
    const linux = config.tasks.get("build.linux").?;
    try std.testing.expectEqualStrings("make linux", linux.cmd);
    try std.testing.expectEqualStrings("src", linux.cwd.?);
    try std.testing.expectEqualStrings("all", linux.env[0][1]);
    try std.testing.expectEqualStrings("own", config.tasks.get("build.mac").?.env[0][1]);
}

test "a matrix task keeps its other settings" {
    var config = try parseToml(std.testing.io, std.testing.allocator,
        \\[tasks.test]
        \\cmd = "make test-${matrix.os}"
        \\skip_if = "env.CI == 'true'"
        \\secrets = ["TOKEN"]
        \\matrix = { os = ["linux", "mac"] }
    );
    defer config.deinit();
    const task = config.tasks.get("test:os=mac").?;
    try std.testing.expectEqualStrings("make test-mac", task.cmd);
    try std.testing.expectEqualStrings("env.CI == 'true'", task.skip_if.?);
    try std.testing.expectEqualStrings("TOKEN", task.secrets.?[0]);
}

/// Expects that `text` is refused, with `words` about the place `line`:`col`. 0 stands for none.
fn expectProblem(text: []const u8, line: u32, col: u32, words: []const u8) !void {
    var problem: parser.Diagnostics = undefined;
    if (parser.parse(std.testing.io, std.testing.allocator, text, &problem)) |parsed| {
        var config = parsed;
        config.deinit();
        return error.TestExpectedError;
    } else |_| {}
    try std.testing.expectEqualStrings(words, problem.message());
    try std.testing.expectEqual(.{ line, col }, .{ problem.line, problem.col });
}

test "a key that zr does not know is an error with its place" {
    try expectProblem("[tasks.a]\ncmd = \"true\"\ntimeuot = \"5s\"\n", 3, 1,
        \\tasks.a: unknown field "timeuot"
    );
    // The keys of such a section were once taken for the task before it.
    try expectProblem("[tasks.a]\ncmd = \"echo a\"\n[profile.fast]\ncmd = \"echo b\"\n", 3, 2,
        \\unknown field "profile"
    );
    try expectProblem("[global]\nshell = \"bash\"\n", 1, 2,
        \\"global" never had an effect. Take it out
    );
}

test "a value of the wrong kind is an error with its place" {
    try expectProblem("[tasks.a]\ncmd = \"true\"\nallow_failure = \"yes\"\n", 3, 1,
        \\tasks.a.allow_failure: expected bool, found string
    );
    try expectProblem("[tasks.a]\ncmd = \"true\"\ntimeout = \"5 minutes\"\n", 3, 1,
        \\tasks.a.timeout: expected a time such as "500ms", "30s", "5m" or "2h"
    );
    try expectProblem("[tasks.a]\ncmd = \"true\"\ndeps = [\"b\", 3]\n", 3, 14,
        \\tasks.a.deps[1]: expected string, found int
    );
    try expectProblem("[tasks.a\ncmd = \"true\"\n", 1, 9, "unexpected token");
}

test "what a task wants and the file does not have is an error that names both" {
    try expectProblem("[tasks.a]\ntemplate = \"none\"\n", 0, 0,
        \\tasks.a: there is no template "none"
    );
    try expectProblem(
        \\[templates.say]
        \\cmd = "echo {{word}}"
        \\params = ["word"]
        \\[tasks.a]
        \\template = "say"
    , 0, 0,
        \\tasks.a: the parameter "word" of the template "say" has no value
    );
    try expectProblem(
        \\[tasks]
        \\"a.b" = { cmd = "true" }
        \\a = { b = { cmd = "false" } }
    , 0, 0,
        \\tasks: two are called "a.b"
    );
    try expectProblem("[vars]\nA = { cmd = \"exit 3\", on_error = \"fail\" }\n", 0, 0,
        \\vars.A: the command failed (CommandFailed): exit 3
    );
}

test "a setting with a few words to choose from takes no other" {
    try expectProblem("[tasks.a]\noutput_mode = \"append\"\n", 2, 1,
        \\tasks.a.output_mode: expected one of "stream", "buffer", "discard"
    );
    try expectProblem("[tasks.a]\nnotify_on = \"never\"\n", 2, 1,
        \\tasks.a.notify_on: expected one of "always", "success", "failure"
    );
    try expectProblem(
        \\[tasks.a]
        \\task_params = [{ name = "p", type = "integer" }]
    , 2, 30,
        \\tasks.a.task_params[0].type: expected one of "string", "number", "bool"
    );
    try expectProblem(
        \\[tasks.a]
        \\input_prompt = [{ name = "p", type = "boolean" }]
    , 2, 31,
        \\tasks.a.input_prompt[0].type: expected one of "string", "number", "bool", "secret"
    );
}

test "output_mode and output_file have to fit" {
    try expectProblem("[tasks.a]\noutput_mode = \"stream\"\n", 0, 0,
        \\tasks.a: the output_mode "stream" needs an output_file
    );
    try expectProblem(
        \\[tasks.a]
        \\output_mode = "discard"
        \\output_file = "a.log"
    , 0, 0,
        \\tasks.a: with the output_mode "discard" nothing goes to the output_file
    );
}

/// A file with something of everything.
const everything =
    \\include = ["other.toml"]
    \\load_dotenv = false
    \\[cache]
    \\enabled = true
    \\[settings]
    \\jobs = 3
    \\[vars]
    \\name = "zr"
    \\shout = { cmd = "echo HI" }
    \\[concurrency_groups.db]
    \\max_workers = 1
    \\[templates.say]
    \\cmd = "echo {{word}}"
    \\params = ["word"]
    \\env = { A = "template" }
    \\[mixins.careful]
    \\retry = { max = 2, backoff = "exponential" }
    \\hooks = [{ cmd = "true", point = "before" }]
    \\[profiles.ci]
    \\env = { CI = "1" }
    \\tasks.build.cmd = "make ci"
    \\[workflows.all]
    \\stages = [{ tasks = ["build", { name = "greet", params = { word = "hi" } }] }]
    \\matrix = { os = ["a", "b"], exclude = [{ os = "b" }] }
    \\[workspace]
    \\members = ["web"]
    \\shared_tasks.lint.cmd = "make lint"
    \\[tasks.build]
    \\cmd = "make"
    \\description = "builds"
    \\deps_if = [{ task = "greet", condition = "platform.is_linux" }]
    \\watch = { patterns = ["src/**"], debounce = "1s" }
    \\matrix = { os = ["linux", "mac"] }
    \\outputs = { "bin/a" = "the program" }
    \\task_params = [{ name = "level", default = 3 }]
    \\input_prompt = [{ name = "who", prompt = "Who?", choices = ["a", "b"] }]
    \\[tasks.greet]
    \\template = "say"
    \\params = { word = "hi" }
    \\mixins = ["careful"]
    \\[tasks.group]
    \\cwd = "src"
;

fn parseEverything(gpa: std.mem.Allocator) !void {
    var problem: parser.Diagnostics = .init(0, 0, "", null);
    var config = try parser.parse(std.testing.io, gpa, everything, &problem);
    config.deinit();
}

test "a file with something of everything, also when memory runs out" {
    try parseEverything(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseEverything, .{});
}
