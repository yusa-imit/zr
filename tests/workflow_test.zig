//! `zr workflow`: which tasks of a workflow run, in which order, and with which values.

const std = @import("std");
const Folder = @import("folder.zig").Folder;

const Text = []const u8;
const Texts = []const Text;

/// Runs each `args` in one folder with `settings`. The stages have a task each, or run their tasks
/// one after another, so the order of the output is always the same.
fn expectAll(settings: Text, cases: []const Case) !void {
    var folder: Folder = try .init(&.{.{ "zr.toml", settings }});
    defer folder.deinit();
    for (cases) |case| {
        try folder.expectAsking(case.args, case.input, case.code, case.stdout, case.stderr);
    }
}

const Case = struct {
    args: Texts,
    /// The answers of the user.
    input: Text = "",
    code: u8 = 0,
    stdout: Text = "",
    stderr: Text = "",
};

test "stages, one after another" {
    const settings =
        \\[tasks]
        \\one = { cmd = "echo 1" }
        \\two = { cmd = "echo 2" }
        \\three = { cmd = "echo 3" }
        \\
        \\[tasks.all]
        \\deps = ["two", "three"]
        \\
        \\[workflows.release]
        \\description = "All of it"
        \\[[workflows.release.stages]]
        \\name = "first"
        \\tasks = ["one"]
        \\[[workflows.release.stages]]
        \\tasks = ["two"]
        \\[[workflows.release.stages]]
        \\name = "nothing"
        \\tasks = []
        \\
        \\[workflows.serial]
        \\stages = [{ tasks = ["three", "one", "two"], parallel = false }]
        \\
        \\[workflows.short]
        \\tasks = ["one"]
        \\
        \\[workflows.empty]
        \\
        \\[workflows.typo]
        \\stages = [{ tasks = ["one", "tow"] }, { tasks = ["two"] }]
        \\
    ;
    const release =
        \\Workflow: release — All of it
        \\
        \\→ Stage: first
        \\1
        \\  ✓ one (Nms)
        \\  Stage 'first' done (Nms)
        \\
        \\→ Stage: stage-2
        \\2
        \\  ✓ two (Nms)
        \\  Stage 'stage-2' done (Nms)
        \\
        \\→ Stage: nothing
        \\
        \\✓ Workflow 'release' completed (Nms)
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "workflow", "release" }, .stdout = release },
        .{ .args = &.{"w/release"}, .stdout = release },
        // In the order in which they stand there
        .{ .args = &.{ "workflow", "serial" }, .stdout =
        \\Workflow: serial
        \\
        \\→ Stage: stage-1
        \\3
        \\1
        \\2
        \\  ✓ three (Nms)
        \\  ✓ one (Nms)
        \\  ✓ two (Nms)
        \\  3 tasks  v 3 passed  (Nms)
        \\
        \\✓ Workflow 'serial' completed (Nms)
        \\
        },
        .{ .args = &.{ "workflow", "short" }, .stdout =
        \\Workflow: short
        \\
        \\→ Stage: stage-1
        \\1
        \\  ✓ one (Nms)
        \\  Stage 'stage-1' done (Nms)
        \\
        \\✓ Workflow 'short' completed (Nms)
        \\
        },
        .{
            .args = &.{ "workflow", "empty" },
            .stdout = "Workflow: empty\n\n✓ Workflow 'empty' completed (Nms)\n",
        },
        .{ .args = &.{ "workflow", "typo" }, .code = 1, .stdout =
        \\Workflow: typo
        \\
        \\→ Stage: stage-1
        \\
        \\→ Stage: stage-2
        \\2
        \\  ✓ two (Nms)
        \\  Stage 'stage-2' done (Nms)
        \\
        \\✗ Workflow 'typo' finished with failures (Nms)
        \\
        , .stderr =
        \\✗ workflow: stage 'stage-1': task 'tow' not found
        \\
        \\  Hint: Run 'zr list' to see the tasks
        \\
        },
        .{ .args = &.{ "workflow", "relaese" }, .code = 1, .stderr =
        \\✗ workflow: 'relaese' not found
        \\
        \\  Did you mean?
        \\    release
        \\
        \\
        },
        .{ .args = &.{ "workflow", "something" }, .code = 1, .stderr =
        \\✗ workflow: 'something' not found
        \\
        \\  Hint: Run 'zr list' to see available workflows
        \\
        },
        .{ .args = &.{"workflow"}, .code = 1, .stderr =
        \\✗ workflow: missing workflow name
        \\
        \\  Hint: zr workflow --help
        \\
        },
    });
}

test "a stage that fails" {
    const settings =
        \\[tasks]
        \\bad = { cmd = "echo bad; exit 3" }
        \\good = { cmd = "echo good" }
        \\tell = { cmd = "echo told" }
        \\
        \\[workflows.on]
        \\stages = [{ tasks = ["bad"], on_failure = "tell" }, { tasks = ["good"] }]
        \\
        \\[workflows.stop]
        \\stages = [
        \\  { tasks = ["bad"], on_failure = "bad", fail_fast = true },
        \\  { tasks = ["good"] },
        \\]
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "workflow", "on" }, .code = 1, .stdout =
        \\Workflow: on
        \\
        \\→ Stage: stage-1
        \\bad
        \\⚠   Running on_failure task: tell
        \\told
        \\  ✓ tell (Nms)
        \\
        \\→ Stage: stage-2
        \\good
        \\  ✓ good (Nms)
        \\  Stage 'stage-2' done (Nms)
        \\
        \\✗ Workflow 'on' finished with failures (Nms)
        \\
        , .stderr = "  ✗ bad (exit: 3)\n" },
        .{ .args = &.{ "workflow", "stop" }, .code = 1, .stdout =
        \\Workflow: stop
        \\
        \\→ Stage: stage-1
        \\bad
        \\⚠   Running on_failure task: bad
        \\bad
        \\
        , .stderr =
        \\  ✗ bad (exit: 3)
        \\  ✗ bad (exit: 3)
        \\✗ workflow: stage 'stage-1' failed, so the workflow ends (fail_fast)
        \\
        },
    });
}

test "conditions see what ran before" {
    const settings =
        \\[tasks]
        \\good = { cmd = "echo good" }
        \\bad = { cmd = "exit 1" }
        \\slow = { cmd = "sleep 1.1" }
        \\never = { cmd = "echo never" }
        \\
        \\[tasks.careful]
        \\cmd = "echo never"
        \\condition = "stages['two'].success"
        \\
        \\[[workflows.w.stages]]
        \\name = "one"
        \\tasks = ["good"]
        \\[[workflows.w.stages]]
        \\name = "two"
        \\tasks = ["bad"]
        \\[[workflows.w.stages]]
        \\name = "after one"
        \\tasks = ["good"]
        \\condition = "stages['one'].success && tasks['good'].duration < 1"
        \\[[workflows.w.stages]]
        \\name = "after two"
        \\tasks = ["never"]
        \\condition = "stages['two'].success"
        \\approval = true
        \\[[workflows.w.stages]]
        \\name = "after after two"
        \\tasks = ["never"]
        \\condition = "stages['after two'].success"
        \\[[workflows.w.stages]]
        \\name = "careful"
        \\tasks = ["careful"]
        \\
        \\[workflows.time]
        \\stages = [
        \\  { tasks = ["slow"] },
        \\  { tasks = ["good"], condition = "tasks['slow'].duration >= 1" },
        \\]
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "workflow", "w" }, .code = 1, .stdout =
        \\Workflow: w
        \\
        \\→ Stage: one
        \\good
        \\  ✓ good (Nms)
        \\  Stage 'one' done (Nms)
        \\
        \\→ Stage: two
        \\
        \\→ Stage: after one
        \\good
        \\  ✓ good (Nms)
        \\  Stage 'after one' done (Nms)
        \\
        \\→ Stage: after two
        \\  Stage 'after two' skipped (condition)
        \\
        \\→ Stage: after after two
        \\  Stage 'after after two' skipped (condition)
        \\
        \\→ Stage: careful
        \\  - careful (its condition is false)
        \\  Stage 'careful' done (Nms)
        \\
        \\✗ Workflow 'w' finished with failures (Nms)
        \\
        , .stderr = "  ✗ bad (exit: 1)\n" },
        .{ .args = &.{ "workflow", "time" }, .stdout =
        \\Workflow: time
        \\
        \\→ Stage: stage-1
        \\  ✓ slow (Nms)
        \\  Stage 'stage-1' done (Nms)
        \\
        \\→ Stage: stage-2
        \\good
        \\  ✓ good (Nms)
        \\  Stage 'stage-2' done (Nms)
        \\
        \\✓ Workflow 'time' completed (Nms)
        \\
        },
    });
}

test "what needs a yes" {
    const settings =
        \\[tasks.ship]
        \\cmd = "echo shipped"
        \\
        \\[tasks.drop]
        \\cmd = "echo dropped"
        \\confirm = "Really delete the database?"
        \\
        \\[tasks.tag]
        \\cmd = "echo version {{version}}"
        \\input_prompt = [{ name = "version", prompt = "Which version?", default = "patch" }]
        \\
        \\[workflows.ship]
        \\stages = [{ name = "ship", tasks = ["ship"], approval = true }]
        \\
        \\[workflows.drop]
        \\tasks = ["drop"]
        \\
        \\[workflows.tag]
        \\stages = [{ tasks = ["tag"] }, { tasks = ["tag"] }]
        \\
    ;
    const shipped =
        \\shipped
        \\  ✓ ship (Nms)
        \\  Stage 'ship' done (Nms)
        \\
        \\✓ Workflow 'ship' completed (Nms)
        \\
    ;
    const question = "⚠   Manual approval required. Continue? (y/N): \n";
    const ship = "Workflow: ship\n\n→ Stage: ship\n";
    const ship_end = "\n✓ Workflow 'ship' completed (Nms)\n";
    const dropped =
        \\dropped
        \\  ✓ drop (Nms)
        \\  Stage 'stage-1' done (Nms)
        \\
        \\✓ Workflow 'drop' completed (Nms)
        \\
    ;
    const left =
        \\  - drop (left out)
        \\  Stage 'stage-1' done (Nms)
        \\
        \\✓ Workflow 'drop' completed (Nms)
        \\
    ;
    const drop = "Workflow: drop\n\n→ Stage: stage-1\n";
    const really = "Really delete the database? [y/N]: \n";
    // One answer is for all stages
    const tag =
        \\version {0s}
        \\  ✓ tag (Nms)
        \\  Stage 'stage-1' done (Nms)
        \\
        \\→ Stage: stage-2
        \\version {0s}
        \\  ✓ tag (Nms)
        \\  Stage 'stage-2' done (Nms)
        \\
        \\✓ Workflow 'tag' completed (Nms)
        \\
    ;
    const tag_start = "Workflow: tag\n\n→ Stage: stage-1\n";
    const which = "Which version? [patch]: \n";
    try expectAll(settings, &.{
        .{ .args = &.{"w/ship"}, .input = "y\n", .stdout = ship ++ question ++ shipped },
        .{
            .args = &.{"w/ship"},
            .input = "n\n",
            .stdout = ship ++ question ++ "  Stage 'ship' skipped by user\n" ++ ship_end,
        },
        .{
            .args = &.{"w/ship"},
            .stdout = ship ++ question ++ "  Stage 'ship' skipped (no input)\n" ++ ship_end,
        },
        .{ .args = &.{ "w/ship", "--yes" }, .stdout = ship ++ shipped },
        .{
            .args = &.{ "w/ship", "--non-interactive" },
            .stdout = ship ++ "  Stage 'ship' skipped (it needs a yes)\n" ++ ship_end,
        },
        .{ .args = &.{"w/drop"}, .input = "y\n", .stdout = drop ++ really ++ dropped },
        .{ .args = &.{"w/drop"}, .input = "n\n", .stdout = drop ++ really ++ left },
        .{ .args = &.{ "w/drop", "--yes" }, .stdout = drop ++ dropped },
        .{ .args = &.{ "w/drop", "--non-interactive" }, .stdout = drop ++ left, .stderr =
        \\⚠ workflow: stage 'stage-1': 'drop' is left out, because it needs a yes
        \\
        \\  Hint: --yes
        \\
        },
        .{
            .args = &.{"w/tag"},
            .input = "1.2\n",
            .stdout = tag_start ++ which ++ comptime std.fmt.comptimePrint(tag, .{"1.2"}),
        },
        .{
            .args = &.{ "w/tag", "--input=x=1", "--input", "version=3" },
            .stdout = tag_start ++ comptime std.fmt.comptimePrint(tag, .{"3"}),
        },
        .{ .args = &.{ "w/tag", "--input=version" }, .code = 1, .stderr =
        \\✗ workflow: --input needs name=value, not 'version'
        \\
        },
    });
}

test "a parameter is for the task that the stage gives it" {
    const settings =
        \\[tasks.deploy]
        \\cmd = "echo deploy to {{to}}"
        \\params = [{ name = "to" }]
        \\deps = ["build"]
        \\
        \\[tasks.build]
        \\cmd = "echo build for {{to}}"
        \\params = [{ name = "to", default = "me" }]
        \\
        \\[tasks.count]
        \\cmd = "echo {{n}}"
        \\params = [{ name = "n", type = "number", default = "1" }]
        \\
        \\[workflows.both]
        \\tasks = [
        \\  { name = "deploy", params = { to = "test" } },
        \\  { name = "deploy", params = { to = "shop" } },
        \\  "build",
        \\]
        \\
        \\[workflows.none]
        \\tasks = ["deploy"]
        \\
        \\[workflows.other]
        \\tasks = [{ name = "count", params = { m = "2" } }]
        \\
        \\[workflows.word]
        \\tasks = [{ name = "count", params = { n = "two" } }]
        \\
    ;
    const failed =
        \\Workflow: {0s}
        \\
        \\→ Stage: stage-1
        \\
        \\✗ Workflow '{0s}' finished with failures (Nms)
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "workflow", "both" }, .stdout =
        \\Workflow: both
        \\
        \\→ Stage: stage-1
        \\build for test
        \\deploy to test
        \\build for shop
        \\deploy to shop
        \\build for me
        \\  ✓ build (Nms)
        \\  ✓ deploy (Nms)
        \\  ✓ build (Nms)
        \\  ✓ deploy (Nms)
        \\  ✓ build (Nms)
        \\  5 tasks  v 5 passed  (Nms)
        \\
        \\✓ Workflow 'both' completed (Nms)
        \\
        },
        .{
            .args = &.{ "workflow", "none" },
            .code = 1,
            .stdout = comptime std.fmt.comptimePrint(failed, .{"none"}),
            .stderr =
            \\✗ workflow: stage 'stage-1': Required parameter 'to' not provided
            \\
            \\  Hint: Provide value via CLI
            \\
            ,
        },
        .{
            .args = &.{ "workflow", "other" },
            .code = 1,
            .stdout = comptime std.fmt.comptimePrint(failed, .{"other"}),
            .stderr = "✗ workflow: stage 'stage-1': Unknown parameter 'm' for task 'count'\n",
        },
        .{
            .args = &.{ "workflow", "word" },
            .code = 1,
            .stdout = comptime std.fmt.comptimePrint(failed, .{"word"}),
            .stderr = "✗ workflow: stage 'stage-1': Invalid value for parameter 'n': " ++
                "expected type 'number', got 'two'\n",
        },
    });
}

test "tasks of different stages: retries and outputs" {
    const settings =
        \\[tasks]
        \\use = { cmd = "echo got $ZR_OUTPUT_VERSION" }
        \\
        \\[tasks.flaky]
        \\cmd = "echo try; exit 1"
        \\retry = { max = 2 }
        \\
        \\[tasks.version]
        \\cmd = "echo 1.2"
        \\share_output = true
        \\
        \\[workflows.flaky]
        \\retry_budget = 3
        \\stages = [{ tasks = ["flaky"] }, { tasks = ["flaky"] }]
        \\
        \\[workflows.version]
        \\stages = [{ tasks = ["version"] }, { tasks = ["use"] }]
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "workflow", "flaky" }, .code = 1, .stdout =
        \\Workflow: flaky
        \\
        \\→ Stage: stage-1
        \\try
        \\try
        \\try
        \\
        \\→ Stage: stage-2
        \\try
        \\try
        \\
        \\✗ Workflow 'flaky' finished with failures (Nms)
        \\
        , .stderr = "  ✗ flaky (exit: 1)\n  ✗ flaky (exit: 1)\n" },
        .{ .args = &.{ "workflow", "version" }, .stdout =
        \\Workflow: version
        \\
        \\→ Stage: stage-1
        \\1.2
        \\  ✓ version (Nms)
        \\  Stage 'stage-1' done (Nms)
        \\
        \\→ Stage: stage-2
        \\got 1.2
        \\  ✓ use (Nms)
        \\  Stage 'stage-2' done (Nms)
        \\
        \\✓ Workflow 'version' completed (Nms)
        \\
        },
    });
}

test "once for each combination of a matrix" {
    const settings =
        \\[tasks]
        \\check = { cmd = "test $MATRIX_os != mac" }
        \\pack = { cmd = "echo pack-${matrix.os}-{{matrix.arch}}" }
        \\sign = { cmd = "echo sign-$WITH", env = { WITH = "${matrix.os}" } }
        \\
        \\[workflows.pack]
        \\description = "For all"
        \\stages = [{ tasks = ["pack"] }]
        \\[workflows.pack.matrix]
        \\os = ["linux", "mac"]
        \\arch = ["arm", "x86"]
        \\exclude = [{ os = "mac", arch = "x86" }]
        \\
        \\[workflows.sign]
        \\matrix = { os = ["linux", "mac"] }
        \\stages = [
        \\  { name = "check", tasks = ["check"] },
        \\  { tasks = ["sign"], condition = "stages['check'].success" },
        \\  { tasks = ["pack"], condition = "env.MATRIX_os == 'mac'" },
        \\]
        \\
        \\[workflows.nothing]
        \\tasks = ["sign"]
        \\matrix = { os = ["linux"], exclude = [{ os = "linux" }] }
        \\
        \\[workflows.plain]
        \\tasks = ["sign"]
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "workflow", "pack" }, .stdout =
        \\Workflow: pack — For all
        \\  Running 3 matrix combinations sequentially
        \\
        \\→ === Matrix combination 1/3 ===
        \\  arch: arm
        \\  os: linux
        \\
        \\→ Stage: stage-1
        \\pack-linux-arm
        \\  ✓ pack (Nms)
        \\  Stage 'stage-1' done (Nms)
        \\
        \\→ === Matrix combination 2/3 ===
        \\  arch: x86
        \\  os: linux
        \\
        \\→ Stage: stage-1
        \\pack-linux-x86
        \\  ✓ pack (Nms)
        \\  Stage 'stage-1' done (Nms)
        \\
        \\→ === Matrix combination 3/3 ===
        \\  arch: arm
        \\  os: mac
        \\
        \\→ Stage: stage-1
        \\pack-mac-arm
        \\  ✓ pack (Nms)
        \\  Stage 'stage-1' done (Nms)
        \\
        \\✓ Workflow 'pack' completed (Nms)
        \\  All 3 matrix combinations succeeded
        \\
        },
        .{ .args = &.{ "workflow", "pack", "--matrix-show" }, .stdout =
        \\Matrix combinations for workflow: pack
        \\  For all
        \\
        \\→ Combination 1:
        \\  arch: arm
        \\  os: linux
        \\
        \\→ Combination 2:
        \\  arch: x86
        \\  os: linux
        \\
        \\→ Combination 3:
        \\  arch: arm
        \\  os: mac
        \\
        \\3 combinations total
        \\
        \\No tasks were executed. Use 'zr workflow pack' to run.
        \\
        },
        // What ran for one combination does not count for the next
        .{ .args = &.{ "workflow", "sign" }, .code = 1, .stdout =
        \\Workflow: sign
        \\  Running 2 matrix combinations sequentially
        \\
        \\→ === Matrix combination 1/2 ===
        \\  os: linux
        \\
        \\→ Stage: check
        \\  ✓ check (Nms)
        \\  Stage 'check' done (Nms)
        \\
        \\→ Stage: stage-2
        \\sign-linux
        \\  ✓ sign (Nms)
        \\  Stage 'stage-2' done (Nms)
        \\
        \\→ Stage: stage-3
        \\  Stage 'stage-3' skipped (condition)
        \\
        \\→ === Matrix combination 2/2 ===
        \\  os: mac
        \\
        \\→ Stage: check
        \\
        \\→ Stage: stage-2
        \\  Stage 'stage-2' skipped (condition)
        \\
        \\→ Stage: stage-3
        \\pack-mac-{{matrix.arch}}
        \\  ✓ pack (Nms)
        \\  Stage 'stage-3' done (Nms)
        \\
        \\✗ Workflow 'sign' finished with failures (Nms)
        \\
        , .stderr = "  ✗ check (exit: 1)\n" },
        .{ .args = &.{ "workflow", "nothing" }, .code = 1, .stderr =
        \\✗ workflow: the matrix of 'nothing' leaves out every combination
        \\
        },
        .{ .args = &.{ "workflow", "plain", "--matrix-show" }, .stderr =
        \\⚠ workflow 'plain' has no matrix configuration
        \\
        },
    });
}

test "a dry run" {
    const settings =
        \\[tasks]
        \\test = { cmd = "echo test" }
        \\lint = { cmd = "echo lint" }
        \\
        \\[tasks.pack]
        \\cmd = "echo pack ${matrix.os}"
        \\confirm = true
        \\
        \\[workflows.w]
        \\description = "All of it"
        \\matrix = { os = ["linux", "mac"] }
        \\stages = [
        \\  { name = "check", tasks = ["test", "lint"] },
        \\  { name = "pack", tasks = ["pack"], condition = "stages['check'].success", approval = true },
        \\]
        \\
    ;
    const stages =
        \\
        \\→ Stage: check
        \\  Level 0  [parallel]
        \\    [?] → lint
        \\    [?] → test
        \\    $ echo test
        \\    $ echo lint
        \\
        \\→ Stage: pack
        \\  only if: stages['check'].success
        \\  Level 0  [?] → pack
        \\    $ echo pack
    ;
    const stdout = "Dry run — workflow: w\n  All of it\n" ++
        "\n→ === Matrix combination 1/2 ===\n  os: linux\n" ++ stages ++ " linux\n" ++
        "\n→ === Matrix combination 2/2 ===\n  os: mac\n" ++ stages ++ " mac\n" ++
        "\nNo tasks were executed.\n";
    try expectAll(settings, &.{
        .{ .args = &.{ "workflow", "w", "--dry-run" }, .stdout = stdout },
        .{ .args = &.{ "--dry-run", "w/w" }, .stdout = stdout },
    });
}
