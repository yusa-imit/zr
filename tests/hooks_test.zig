//! Commands around a task, and tasks around a run.

const Folder = @import("folder.zig").Folder;
const expectAll = @import("folder.zig").expectAll;

// `after` comes first, and `failure` after `timeout`. Tries that others follow have no hooks.
test "the hooks of a task" {
    const settings =
        \\[tasks.all]
        \\cmd = "echo task; exit {{code}}"
        \\params = [{ name = "code", default = "0" }]
        \\retry = { max = 1 }
        \\
        \\[[tasks.all.hooks]]
        \\point = "timeout"
        \\cmd = "echo timeout"
        \\
        \\[[tasks.all.hooks]]
        \\point = "failure"
        \\cmd = "echo failure"
        \\
        \\[[tasks.all.hooks]]
        \\point = "success"
        \\cmd = "echo success"
        \\
        \\[[tasks.all.hooks]]
        \\point = "after"
        \\cmd = "echo after"
        \\
        \\[[tasks.all.hooks]]
        \\point = "before"
        \\cmd = "echo before"
        \\
        \\[[tasks.all.hooks]]
        \\point = "before"
        \\cmd = "echo before 2"
        \\
        \\[[tasks.all.hooks]]
        \\point = "after"
        \\cmd = "echo after 2"
        \\
        \\[tasks.slow]
        \\cmd = "sleep 5"
        \\timeout = "50ms"
        \\hooks = [
        \\  { point = "failure", cmd = "echo failure $ZR_EXIT_CODE" },
        \\  { point = "timeout", cmd = "echo timeout $ZR_EXIT_CODE" },
        \\]
        \\
        \\[tasks.again]
        \\cmd = "echo task; test -e done || { touch done; exit 1; }"
        \\retry = { max = 1 }
        \\hooks = [
        \\  { point = "failure", cmd = "echo failure" },
        \\  { point = "success", cmd = "echo success" },
        \\]
        \\
        \\[tasks.allowed]
        \\cmd = "exit 1"
        \\allow_failure = true
        \\hooks = [{ point = "failure", cmd = "echo failure" }]
        \\
        \\[tasks.group]
        \\deps = ["allowed"]
        \\hooks = [
        \\  { point = "before", cmd = "echo before" },
        \\  { point = "success", cmd = "echo success" },
        \\]
        \\
        \\[tasks.left-out]
        \\cmd = "echo task"
        \\skip_if = "true"
        \\hooks = [
        \\  { point = "before", cmd = "echo before" },
        \\  { point = "after", cmd = "echo after" },
        \\]
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "all" }, .stdout =
        \\before
        \\before 2
        \\task
        \\after
        \\after 2
        \\success
        \\✓ all (Nms)
        \\
        },
        .{
            .args = &.{ "run", "all", "code=3" },
            .code = 1,
            .stdout =
            \\before
            \\before 2
            \\task
            \\task
            \\after
            \\after 2
            \\failure
            \\
            ,
            .stderr = "✗ all (exit: 3, 2 tries)\n",
        },
        .{ .args = &.{ "run", "all", "--silent" }, .stdout = "✓ all (Nms)\n" },
        .{ .args = &.{ "run", "all", "--grep=task" }, .stdout =
        \\before
        \\before 2
        \\task
        \\after
        \\after 2
        \\success
        \\✓ all (Nms)
        \\
        },
        .{
            .args = &.{ "run", "all", "--json" },
            .stdout = "{\"success\":true,\"elapsed_ms\":N,\"tasks\":[{\"name\":\"all\"," ++
                "\"success\":true,\"exit_code\":0,\"duration_ms\":N,\"skipped\":false}]}\n",
            .stderr =
            \\before
            \\before 2
            \\task
            \\after
            \\after 2
            \\success
            \\
            ,
        },
        .{
            .args = &.{ "run", "slow" },
            .code = 1,
            .stdout =
            \\timeout 124
            \\failure 124
            \\
            ,
            .stderr =
            \\✗ [slow]: stopped after its timeout of Nms
            \\✗ slow (exit: 124)
            \\
            ,
        },
        .{ .args = &.{ "run", "again" }, .stdout =
        \\task
        \\task
        \\success
        \\✓ again (Nms, 2 tries)
        \\
        },
        .{
            .args = &.{ "run", "allowed" },
            .stdout = "failure\n",
            .stderr = "✗ allowed (exit: 1)\n",
        },
        .{
            .args = &.{ "run", "group" },
            .stdout =
            \\failure
            \\before
            \\success
            \\✓ group (Nms)
            \\2 tasks  v 1 passed  x 1 failed  (Nms)
            \\
            ,
            .stderr = "✗ allowed (exit: 1)\n",
        },
        .{ .args = &.{ "run", "left-out" }, .stdout = "- left-out (its skip_if is true)\n" },
    });
}

// A hook has the variables of the task, then its own, and those about the task and its end.
test "what a hook can use" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[vars]
            \\where = "x"
            \\
            \\[tasks.t]
            \\cmd = "exit 3"
            \\env = { STAGE = "live", OTHER = "of the task", KEY = "s3cret" }
            \\redact = ["KEY"]
            \\
            \\[[tasks.t.hooks]]
            \\point = "before"
            \\cmd = "echo $STAGE, $OTHER, $FROM_SHELL, [$ZR_EXIT_CODE]"
            \\env = { OTHER = "of the hook in {{where}}" }
            \\
            \\[[tasks.t.hooks]]
            \\point = "failure"
            \\cmd = "for f in {{where}} y; do echo ${f} ${TASK_NAME} ${EXIT_CODE}; done"
            \\
            \\[[tasks.t.hooks]]
            \\point = "failure"
            \\cmd = "echo $ZR_TASK_NAME $ZR_EXIT_CODE $ZR_ERROR_MESSAGE; echo $KEY >&2"
            \\
            \\[tasks.folder]
            \\cmd = "basename $PWD"
            \\cwd = "sub"
            \\
            \\[[tasks.folder.hooks]]
            \\point = "before"
            \\cmd = "test -e zr.toml && echo in the project"
            \\
            \\[[tasks.folder.hooks]]
            \\point = "after"
            \\cmd = "basename $PWD"
            \\working_dir = "{{where}}"
            \\
            \\[tasks.made]
            \\cmd = "echo $TOKEN"
            \\env_file = "made.env"
            \\required_env = ["TOKEN"]
            \\hooks = [{ point = "before", cmd = "echo TOKEN=abc > made.env" }]
            \\
        },
        .{ "sub/empty", "" },
        .{ "x/empty", "" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{
            .args = &.{ "run", "t" },
            .env = &.{.{ "FROM_SHELL", "shell" }},
            .code = 1,
            .stdout =
            \\live, of the hook in x, shell, []
            \\x t 3
            \\y t 3
            \\t 3 Task failed
            \\
            ,
            .stderr =
            \\***
            \\✗ t (exit: 3)
            \\
            ,
        },
        .{ .args = &.{ "run", "folder" }, .stdout =
        \\in the project
        \\sub
        \\x
        \\✓ folder (Nms)
        \\
        },
        .{ .args = &.{ "run", "made" }, .stdout =
        \\abc
        \\✓ made (Nms)
        \\
        },
    });
}

// The task goes on, but for `abort_task` before it.
test "hooks that fail" {
    const settings =
        \\[tasks.goes-on]
        \\cmd = "echo task"
        \\
        \\[[tasks.goes-on.hooks]]
        \\point = "before"
        \\cmd = "exit 1"
        \\
        \\[[tasks.goes-on.hooks]]
        \\point = "before"
        \\cmd = "echo unreached"
        \\working_dir = "nowhere"
        \\failure_strategy = "continue_task"
        \\
        \\[[tasks.goes-on.hooks]]
        \\point = "after"
        \\cmd = "exit 7"
        \\failure_strategy = "abort_task"
        \\
        \\[[tasks.goes-on.hooks]]
        \\point = "after"
        \\cmd = "echo after"
        \\
        \\[[tasks.goes-on.hooks]]
        \\point = "success"
        \\cmd = "echo success"
        \\
        \\[tasks.ends]
        \\cmd = "echo task"
        \\
        \\[[tasks.ends.hooks]]
        \\point = "before"
        \\cmd = "exit 2"
        \\failure_strategy = "abort_task"
        \\
        \\[[tasks.ends.hooks]]
        \\point = "before"
        \\cmd = "echo second"
        \\
        \\[[tasks.ends.hooks]]
        \\point = "after"
        \\cmd = "echo after"
        \\
        \\[[tasks.ends.hooks]]
        \\point = "failure"
        \\cmd = "echo failure"
        \\
        \\[tasks.next]
        \\cmd = "echo next"
        \\deps = ["ends"]
        \\
    ;
    try expectAll(settings, &.{
        .{
            .args = &.{ "run", "goes-on" },
            .stdout =
            \\task
            \\success
            \\✓ goes-on (Nms)
            \\
            ,
            .stderr =
            \\⚠ [goes-on]: the hook for `before` has failed (exit: 1)
            \\✗ [goes-on]: the folder FOLDER/nowhere can't be used: FileNotFound
            \\⚠ [goes-on]: the hook for `before` has failed (exit: 1)
            \\⚠ [goes-on]: the hook for `after` has failed (exit: 7)
            \\
            ,
        },
        .{ .args = &.{ "run", "ends" }, .code = 1, .stderr =
        \\⚠ [ends]: the hook for `before` has failed (exit: 2)
        \\✗ ends (exit: 1)
        \\
        },
        .{ .args = &.{ "run", "next" }, .code = 1, .stderr =
        \\⚠ [ends]: the hook for `before` has failed (exit: 2)
        \\✗ ends (exit: 1)
        \\
        },
    });
}

test "hooks that are written wrong" {
    var folder: Folder = try .init(&.{
        .{
            "point.toml",
            \\[tasks.a]
            \\cmd = "true"
            \\hooks = [{ point = "during", cmd = "true" }]
            \\
        },
        .{
            "strategy.toml",
            \\[tasks.a]
            \\hooks = [{ point = "after", cmd = "true", failure_strategy = "ignore" }]
            \\
        },
        .{
            "none.toml",
            \\[tasks.a]
            \\cmd = "true"
            \\hooks = [{ point = "after" }]
            \\
        },
        .{
            "settings.toml",
            \\[settings]
            \\before_all = ["nobody"]
            \\
            \\[tasks.a]
            \\cmd = "true"
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{
            .args = &.{ "run", "a", "--config", "point.toml" },
            .code = 1,
            .stderr = "error: point.toml:3:12: tasks.a.hooks[0].point: expected one of " ++
                "\"before\", \"after\", \"success\", \"failure\", \"timeout\"\n" ++
                "✗ Config: Failed to load point.toml: InvalidValue\n",
        },
        .{
            .args = &.{ "run", "a", "--config", "strategy.toml" },
            .code = 1,
            .stderr = "error: strategy.toml:2:43: tasks.a.hooks[0].failure_strategy: " ++
                "expected one of \"continue_task\", \"abort_task\"\n" ++
                "✗ Config: Failed to load strategy.toml: InvalidValue\n",
        },
        .{ .args = &.{ "run", "a", "--config", "none.toml" }, .code = 1, .stderr =
        \\error: none.toml:3:10: tasks.a.hooks[0]: missing field "cmd"
        \\✗ Config: Failed to load none.toml: MissingField
        \\
        },
        .{
            .args = &.{ "run", "a", "--config", "settings.toml" },
            .code = 1,
            .stdout = "⟳ Running before_all hooks...\n",
            .stderr =
            \\✗ run: before_all: task 'nobody' not found
            \\
            \\  Hint: Run 'zr list' to see the tasks
            \\
            ,
        },
        .{ .args = &.{ "validate", "--config", "settings.toml" }, .code = 1, .stderr =
        \\✗ settings.before_all: there is no task "nobody"
        \\✗ Configuration not valid: 1 error
        \\
        },
    });
}

// They run with what they need, before and after all others.
test "the hooks of a run" {
    const settings =
        \\[settings]
        \\before_all = ["check", "start"]
        \\on_success = ["celebrate"]
        \\on_error = ["collect"]
        \\after_all = ["clean"]
        \\
        \\[tasks]
        \\prepare = { cmd = "echo prepare" }
        \\check = { cmd = "echo check", deps = ["prepare"] }
        \\start = { cmd = "echo start" }
        \\celebrate = { cmd = "echo celebrate" }
        \\collect = { cmd = "echo collect" }
        \\clean = { cmd = "echo clean; exit 1" }
        \\good = { cmd = "echo good" }
        \\bad = { cmd = "echo bad; exit 1" }
        \\allowed = { cmd = "echo allowed; exit 1", allow_failure = true }
        \\
        \\[[workflows.w.stages]]
        \\tasks = ["good"]
        \\
    ;
    try expectAll(settings, &.{
        .{
            .args = &.{ "run", "good", "-j1" },
            .stdout =
            \\⟳ Running before_all hooks...
            \\prepare
            \\start
            \\check
            \\good
            \\✓ good (Nms)
            \\⟳ Running on_success hooks...
            \\celebrate
            \\⟳ Running after_all hooks...
            \\clean
            \\
            ,
            .stderr = "✗ run: a task of after_all has failed\n",
        },
        .{
            .args = &.{ "run", "bad", "-j1" },
            .code = 1,
            .stdout =
            \\⟳ Running before_all hooks...
            \\prepare
            \\start
            \\check
            \\bad
            \\⟳ Running on_error hooks...
            \\collect
            \\⟳ Running after_all hooks...
            \\clean
            \\
            ,
            .stderr =
            \\✗ bad (exit: 1)
            \\✗ run: a task of after_all has failed
            \\
            ,
        },
        .{
            .args = &.{ "run", "good,bad", "-j1" },
            .code = 1,
            .stdout =
            \\Running 2 task(s):
            \\  - good
            \\  - bad
            \\
            \\⟳ Running before_all hooks...
            \\prepare
            \\start
            \\check
            \\good
            \\bad
            \\✓ good (Nms)
            \\2 tasks  v 1 passed  x 1 failed  (Nms)
            \\⟳ Running on_error hooks...
            \\collect
            \\⟳ Running after_all hooks...
            \\clean
            \\
            ,
            .stderr =
            \\✗ bad (exit: 1)
            \\✗ run: a task of after_all has failed
            \\
            ,
        },
        .{
            .args = &.{ "run", "allowed", "-j1" },
            .stdout =
            \\⟳ Running before_all hooks...
            \\prepare
            \\start
            \\check
            \\allowed
            \\⟳ Running on_success hooks...
            \\celebrate
            \\⟳ Running after_all hooks...
            \\clean
            \\
            ,
            .stderr =
            \\✗ allowed (exit: 1)
            \\✗ run: a task of after_all has failed
            \\
            ,
        },
        .{
            .args = &.{ "run", "good", "-j1", "--json" },
            .stdout = "{\"success\":true,\"elapsed_ms\":N,\"tasks\":[{\"name\":\"good\"," ++
                "\"success\":true,\"exit_code\":0,\"duration_ms\":N,\"skipped\":false}]}\n",
            .stderr =
            \\prepare
            \\start
            \\check
            \\good
            \\celebrate
            \\clean
            \\✗ run: a task of after_all has failed
            \\
            ,
        },
        .{ .args = &.{ "run", "good", "-n" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [?] → good  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        \\Run lifecycle hooks:
        \\  before_all: check, start
        \\  after_all: clean
        \\  on_success: celebrate
        \\  on_error: collect
        \\
        },
        .{
            .args = &.{ "run", "good", "-j1", "-q" },
            .stdout =
            \\prepare
            \\start
            \\check
            \\good
            \\celebrate
            \\clean
            \\
            ,
            .stderr = "✗ run: a task of after_all has failed\n",
        },
        .{
            .args = &.{ "run", "good", "-j1", "--silent" },
            .stdout =
            \\⟳ Running before_all hooks...
            \\✓ good (Nms)
            \\⟳ Running on_success hooks...
            \\⟳ Running after_all hooks...
            \\
            ,
            .stderr =
            \\clean
            \\✗ run: a task of after_all has failed
            \\
            ,
        },
        .{ .args = &.{ "workflow", "w" }, .stdout =
        \\Workflow: w
        \\
        \\→ Stage: stage-1
        \\good
        \\  ✓ good (Nms)
        \\  Stage 'stage-1' done (Nms)
        \\
        \\✓ Workflow 'w' completed (Nms)
        \\
        },
        .{ .args = &.{ "run", "nobody" }, .code = 1, .stderr =
        \\✗ run: Task 'nobody' not found
        \\
        \\  Did you mean?
        \\    good
        \\
        \\
        },
        .{ .args = &.{"history"}, .stdout =
        \\Recent Runs:
        \\
        \\✓  → good                  Nms  (1 task(s))  just now
        \\✗  → bad                   Nms  (1 task(s))  just now
        \\✗  → good,bad              Nms  (2 task(s))  just now
        \\✓  → allowed               Nms  (1 task(s))  just now
        \\✓  → good                  Nms  (1 task(s))  just now
        \\✓  → good                  Nms  (1 task(s))  just now
        \\✓  → good                  Nms  (1 task(s))  just now
        \\
        },
    });
}

test "a run that does not begin" {
    const settings =
        \\[settings]
        \\before_all = ["check"]
        \\on_error = ["collect"]
        \\after_all = ["clean"]
        \\
        \\[tasks]
        \\check = { cmd = "echo check; exit 1" }
        \\collect = { cmd = "echo collect" }
        \\clean = { cmd = "echo clean" }
        \\good = { cmd = "echo good" }
        \\
    ;
    try expectAll(settings, &.{
        .{
            .args = &.{ "run", "good" },
            .code = 1,
            .stdout =
            \\⟳ Running before_all hooks...
            \\check
            \\
            ,
            .stderr = "✗ run: a task of before_all has failed\n",
        },
        .{ .args = &.{ "run", "good", "--json" }, .code = 1, .stderr =
        \\check
        \\✗ run: a task of before_all has failed
        \\
        },
    });
}

test "questions of a hook" {
    const settings =
        \\[settings]
        \\before_all = ["ask"]
        \\after_all = ["clean"]
        \\
        \\[tasks]
        \\ask = { cmd = "echo ask" , confirm = "Really?" }
        \\clean = { cmd = "echo clean {{what}}", params = [{ name = "what", default = "all" }] }
        \\good = { cmd = "echo good" }
        \\
    ;
    try expectAll(settings, &.{
        .{
            .args = &.{ "run", "good" },
            .input = "n\n",
            .code = 1,
            .stdout =
            \\⟳ Running before_all hooks...
            \\Really? [y/N]: 
            \\
            ,
            .stderr = "✗ run: nothing runs without a yes to the tasks of before_all\n",
        },
        .{ .args = &.{ "run", "good", "--yes" }, .stdout =
        \\⟳ Running before_all hooks...
        \\ask
        \\good
        \\✓ good (Nms)
        \\⟳ Running after_all hooks...
        \\clean all
        \\
        },
        .{
            .args = &.{ "run", "good", "--non-interactive" },
            .code = 1,
            .stdout = "⟳ Running before_all hooks...\n",
            .stderr =
            \\⚠ run: before_all: 'ask' is left out, because it needs a yes
            \\
            \\  Hint: --yes
            \\✗ run: nothing runs without a yes to the tasks of before_all
            \\
            ,
        },
    });
}
