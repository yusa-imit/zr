//! What happens after a failure: another try, the end of the run, or the other tasks.

const Folder = @import("folder.zig").Folder;
const expectAll = @import("folder.zig").expectAll;

// `max` counts the tries after the first one. The last one that passes, or `max`, ends them.
test "another try" {
    const settings =
        \\[tasks.always]
        \\cmd = "echo try; exit 3"
        \\retry = { max = 2 }
        \\
        \\[tasks.once]
        \\cmd = "echo try; test -e done || { touch done; exit 1; }"
        \\retry = { max = 5, delay = "1ms" }
        \\
        \\[tasks.never]
        \\cmd = "echo try"
        \\retry = { max = 5, delay = "1h" }
        \\
        \\[tasks.none]
        \\cmd = "echo try; exit 1"
        \\retry = { max = 0 }
        \\
        \\[tasks.next]
        \\cmd = "echo next"
        \\deps = ["always", "once"]
        \\
        \\[tasks.slow]
        \\cmd = "echo try; sleep 5"
        \\timeout = "50ms"
        \\retry = { max = 1, on_codes = [124] }
        \\
        \\[tasks.allowed]
        \\cmd = "echo try; exit 1"
        \\retry = { max = 1 }
        \\allow_failure = true
        \\
        \\[tasks.after]
        \\cmd = "echo after"
        \\deps = ["allowed"]
        \\
    ;
    try expectAll(settings, &.{
        .{
            .args = &.{ "run", "always" },
            .code = 1,
            .stdout =
            \\try
            \\try
            \\try
            \\
            ,
            .stderr = "✗ always (exit: 3, 3 tries)\n",
        },
        .{ .args = &.{ "run", "once" }, .stdout =
        \\try
        \\try
        \\✓ once (Nms, 2 tries)
        \\
        },
        .{ .args = &.{ "run", "never" }, .stdout =
        \\try
        \\✓ never (Nms)
        \\
        },
        .{
            .args = &.{ "run", "none" },
            .code = 1,
            .stdout = "try\n",
            .stderr = "✗ none (exit: 1)\n",
        },
        .{
            .args = &.{ "run", "next" },
            .code = 1,
            .stdout =
            \\try
            \\try
            \\try
            \\try
            \\✓ once (Nms)
            \\2 tasks  v 1 passed  x 1 failed  (Nms)
            \\
            ,
            .stderr = "✗ always (exit: 3, 3 tries)\n",
        },
        .{
            .args = &.{ "run", "slow" },
            .code = 1,
            .stdout =
            \\try
            \\try
            \\
            ,
            .stderr =
            \\✗ [slow]: stopped after its timeout of Nms
            \\✗ [slow]: stopped after its timeout of Nms
            \\✗ slow (exit: 124, 2 tries)
            \\
            ,
        },
        .{
            .args = &.{ "run", "after" },
            .stdout =
            \\try
            \\try
            \\after
            \\✓ after (Nms)
            \\2 tasks  v 1 passed  x 1 failed  (Nms)
            \\
            ,
            .stderr = "✗ allowed (exit: 1, 2 tries)\n",
        },
        .{
            .args = &.{ "run", "always,once", "--json" },
            .code = 1,
            .stdout = "{\"success\":false,\"elapsed_ms\":N,\"tasks\":[{\"name\":\"always\"," ++
                "\"success\":false,\"exit_code\":3,\"duration_ms\":N,\"tries\":3," ++
                "\"skipped\":false},{\"name\":\"once\",\"success\":true," ++
                "\"exit_code\":0,\"duration_ms\":N,\"skipped\":false}]}\n",
            .stderr =
            \\try
            \\try
            \\try
            \\try
            \\
            ,
        },
        .{ .args = &.{"history"}, .stdout =
        \\Recent Runs:
        \\
        \\✗  → always                Nms  (1 task(s))  just now
        \\✓  → once                  Nms  (1 task(s))  just now
        \\✓  → never                 Nms  (1 task(s))  just now
        \\✗  → none                  Nms  (1 task(s))  just now
        \\✗  → next                  Nms  (2 task(s))  just now
        \\✗  → slow                  Nms  (1 task(s))  just now
        \\✓  → after                 Nms  (2 task(s))  just now
        \\✗  → always,once           Nms  (2 task(s))  just now
        \\
        },
    });
}

// With `on_codes` and `on_patterns` only some failures are worth another try.
test "which failures" {
    const settings =
        \\[tasks.codes]
        \\cmd = "echo try; exit {{code}}"
        \\params = [{ name = "code" }]
        \\retry = { max = 1, on_codes = [2, 255] }
        \\
        \\[tasks.texts]
        \\cmd = "echo try; echo '{{text}}' >&2; exit 1"
        \\params = [{ name = "text" }]
        \\retry = { max = 1, on_patterns = ["FLAKY", "timed out"] }
        \\
        \\[tasks.both]
        \\cmd = "echo '{{text}}'; exit {{code}}"
        \\params = [{ name = "text" }, { name = "code" }]
        \\retry = { max = 1, on_codes = [2], on_patterns = ["FLAKY"] }
        \\
        \\[tasks.hidden]
        \\cmd = "echo $KEY; exit 1"
        \\env = { KEY = "FLAKY" }
        \\redact = ["KEY"]
        \\retry = { max = 1, on_patterns = ["FLAKY"] }
        \\
    ;
    try expectAll(settings, &.{
        .{
            .args = &.{ "run", "codes", "code=2" },
            .code = 1,
            .stdout =
            \\try
            \\try
            \\
            ,
            .stderr = "✗ codes (exit: 2, 2 tries)\n",
        },
        .{
            .args = &.{ "run", "codes", "code=255" },
            .code = 1,
            .stdout =
            \\try
            \\try
            \\
            ,
            .stderr = "✗ codes (exit: 255, 2 tries)\n",
        },
        .{
            .args = &.{ "run", "codes", "code=3" },
            .code = 1,
            .stdout = "try\n",
            .stderr = "✗ codes (exit: 3)\n",
        },
        .{
            .args = &.{ "run", "texts", "text=FLAKY" },
            .code = 1,
            .stdout =
            \\try
            \\try
            \\
            ,
            .stderr =
            \\FLAKY
            \\FLAKY
            \\✗ texts (exit: 1, 2 tries)
            \\
            ,
        },
        .{
            .args = &.{ "run", "texts", "text=it timed out." },
            .code = 1,
            .stdout =
            \\try
            \\try
            \\
            ,
            .stderr =
            \\it timed out.
            \\it timed out.
            \\✗ texts (exit: 1, 2 tries)
            \\
            ,
        },
        .{
            .args = &.{ "run", "texts", "text=flaky" },
            .code = 1,
            .stdout = "try\n",
            .stderr =
            \\flaky
            \\✗ texts (exit: 1)
            \\
            ,
        },
        .{
            .args = &.{ "run", "both", "text=FLAKY", "code=2" },
            .code = 1,
            .stdout =
            \\FLAKY
            \\FLAKY
            \\
            ,
            .stderr = "✗ both (exit: 2, 2 tries)\n",
        },
        .{
            .args = &.{ "run", "both", "text=FLAKY", "code=1" },
            .code = 1,
            .stdout = "FLAKY\n",
            .stderr = "✗ both (exit: 1)\n",
        },
        .{
            .args = &.{ "run", "both", "text=other", "code=2" },
            .code = 1,
            .stdout = "other\n",
            .stderr = "✗ both (exit: 2)\n",
        },
        .{
            .args = &.{ "run", "hidden" },
            .code = 1,
            .stdout =
            \\***
            \\***
            \\
            ,
            .stderr = "✗ hidden (exit: 1, 2 tries)\n",
        },
    });
}

// The same settings as an inline table, a section, or with the names that came first.
test "how to write it" {
    const settings =
        \\[tasks.inline]
        \\cmd = "echo try; exit 1"
        \\retry = { max = 1, delay = "1ms", backoff = "exponential" }
        \\
        \\[tasks.section]
        \\cmd = "echo try; exit 1"
        \\
        \\[tasks.section.retry]
        \\max = 1
        \\delay_ms = 3600000
        \\max_backoff_ms = 1
        \\backoff_multiplier = 3
        \\jitter = true
        \\on_codes = [1]
        \\on_patterns = ["try"]
        \\
        \\[tasks.old]
        \\cmd = "echo try; exit 1"
        \\retry_max = 1
        \\retry_delay_ms = 1
        \\retry_backoff = true
        \\retry_on_codes = [1]
        \\
        \\[tasks.linear]
        \\cmd = "echo try; exit 1"
        \\retry = { max = 1, delay_ms = 1, backoff = "linear" }
        \\
        \\[mixins.careful]
        \\retry = { max = 1, delay = "1ms", on_codes = [1, 2] }
        \\
        \\[tasks.mixed]
        \\cmd = "echo try; exit 2"
        \\mixins = ["careful"]
        \\retry = { delay_ms = 2 }
        \\
        \\[tasks.never]
        \\cmd = "echo try; exit 2"
        \\mixins = ["careful"]
        \\retry = { max = 0, on_codes = [] }
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "show", "inline" }, .stdout =
        \\[tasks.inline]
        \\cmd = "echo try; exit 1"
        \\retry = { max = 1, delay_ms = 1, backoff_multiplier = 2 }
        \\
        },
        .{
            .args = &.{ "show", "section" },
            .stdout = "[tasks.section]\n" ++
                "cmd = \"echo try; exit 1\"\n" ++
                "retry = { max = 1, delay_ms = 3600000, backoff_multiplier = 3," ++
                " jitter = true, max_backoff_ms = 1, on_codes = [1]," ++
                " on_patterns = [\"try\"] }\n",
        },
        .{ .args = &.{ "show", "old" }, .stdout =
        \\[tasks.old]
        \\cmd = "echo try; exit 1"
        \\retry = { max = 1, delay_ms = 1, backoff_multiplier = 2, on_codes = [1] }
        \\
        },
        .{ .args = &.{ "show", "mixed" }, .stdout =
        \\[tasks.mixed]
        \\cmd = "echo try; exit 2"
        \\retry = { max = 1, delay_ms = 2, on_codes = [1, 2] }
        \\mixins = ["careful"]
        \\
        },
        .{ .args = &.{ "show", "never" }, .stdout =
        \\[tasks.never]
        \\cmd = "echo try; exit 2"
        \\retry = { max = 0, delay_ms = 1, on_codes = [] }
        \\mixins = ["careful"]
        \\
        },
        .{
            .args = &.{ "run", "inline,section,old,linear,mixed,never", "-j1" },
            .code = 1,
            .stdout =
            \\Running 6 task(s):
            \\  - inline
            \\  - section
            \\  - old
            \\  - linear
            \\  - mixed
            \\  - never
            \\
            \\try
            \\try
            \\try
            \\try
            \\try
            \\try
            \\try
            \\try
            \\try
            \\try
            \\try
            \\6 tasks  x 6 failed  (Nms)
            \\
            ,
            .stderr =
            \\✗ inline (exit: 1, 2 tries)
            \\✗ section (exit: 1, 2 tries)
            \\✗ old (exit: 1, 2 tries)
            \\✗ linear (exit: 1, 2 tries)
            \\✗ mixed (exit: 2, 2 tries)
            \\✗ never (exit: 2)
            \\
            ,
        },
    });
}

test "wrong settings" {
    var folder: Folder = try .init(&.{
        .{
            "both.toml",
            \\[tasks.t]
            \\cmd = "true"
            \\retry = { max = 1 }
            \\
            \\[tasks.t.retry]
            \\delay = "1s"
            \\
        },
        .{
            "wrong.toml",
            \\[tasks.a]
            \\cmd = "true"
            \\retry = { max = -1 }
            \\
        },
        .{
            "delay.toml",
            \\[tasks.a]
            \\cmd = "true"
            \\retry = { max = 1, delay = "soon" }
            \\
        },
        .{
            "backoff.toml",
            \\[tasks.a]
            \\cmd = "true"
            \\retry = { max = 1, backoff = "quadratic" }
            \\
        },
        .{
            "codes.toml",
            \\[tasks.a]
            \\cmd = "true"
            \\retry = { max = 1, on_codes = [256] }
            \\
        },
        .{
            "factor.toml",
            \\[tasks.a]
            \\cmd = "true"
            \\retry = { max = 1, delay = "1ms", backoff_multiplier = -1 }
            \\
        },
        .{
            "name.toml",
            \\[tasks.a]
            \\cmd = "true"
            \\retry = { times = 3 }
            \\
        },
        .{
            "number.toml",
            \\[tasks.a]
            \\cmd = "true"
            \\retry = 3
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "t", "--config", "both.toml" }, .code = 1, .stderr =
        \\error: both.toml:5:10: table `retry` cannot be redefined or extended (defined at line 3)
        \\✗ Config: Failed to load both.toml: TableRedefined
        \\
        },
        .{ .args = &.{ "run", "a", "--config", "wrong.toml" }, .code = 1, .stderr =
        \\error: wrong.toml:3:11: tasks.a.retry.max: -1 is out of range for u32
        \\✗ Config: Failed to load wrong.toml: IntegerOutOfRange
        \\
        },
        .{
            .args = &.{ "run", "a", "--config", "delay.toml" },
            .code = 1,
            .stderr = "error: delay.toml:3:20: tasks.a.retry.delay: expected a time such as " ++
                "\"Nms\", \"30s\", \"5m\" or \"2h\"\n" ++
                "✗ Config: Failed to load delay.toml: InvalidValue\n",
        },
        .{
            .args = &.{ "run", "a", "--config", "backoff.toml" },
            .code = 1,
            .stderr = "error: backoff.toml:3:20: tasks.a.retry.backoff: expected " ++
                "\"exponential\", \"linear\", true or false\n" ++
                "✗ Config: Failed to load backoff.toml: InvalidValue\n",
        },
        .{ .args = &.{ "run", "a", "--config", "codes.toml" }, .code = 1, .stderr =
        \\error: codes.toml:3:32: tasks.a.retry.on_codes[0]: 256 is out of range for u8
        \\✗ Config: Failed to load codes.toml: IntegerOutOfRange
        \\
        },
        .{ .args = &.{ "run", "a", "--config", "factor.toml" }, .code = 1, .stderr =
        \\error: factor.toml:3:35: tasks.a.retry.backoff_multiplier: expected 0 or a number above it
        \\✗ Config: Failed to load factor.toml: InvalidValue
        \\
        },
        .{ .args = &.{ "run", "a", "--config", "name.toml" }, .code = 1, .stderr =
        \\error: name.toml:3:11: tasks.a.retry: unknown field "times"
        \\✗ Config: Failed to load name.toml: UnknownField
        \\
        },
        .{ .args = &.{ "run", "a", "--config", "number.toml" }, .code = 1, .stderr =
        \\error: number.toml:3:1: tasks.a.retry: expected map, found int
        \\✗ Config: Failed to load number.toml: TypeMismatch
        \\
        },
    });
}

// All tasks of a workflow have `retry_budget` together.
test "the retries of a workflow" {
    const settings =
        \\[tasks.a]
        \\cmd = "echo a; exit 1"
        \\retry = { max = 3 }
        \\
        \\[tasks.b]
        \\cmd = "echo b; exit 1"
        \\retry = { max = 3 }
        \\
        \\[[workflows.all.stages]]
        \\tasks = ["a"]
        \\
        \\[[workflows.all.stages]]
        \\tasks = ["b"]
        \\
        \\[workflows.few]
        \\retry_budget = 4
        \\
        \\[[workflows.few.stages]]
        \\tasks = ["a"]
        \\
        \\[[workflows.few.stages]]
        \\tasks = ["b"]
        \\
        \\[workflows.none]
        \\retry_budget = 0
        \\
        \\[[workflows.none.stages]]
        \\tasks = ["a", "b"]
        \\parallel = false
        \\
    ;
    try expectAll(settings, &.{
        .{
            .args = &.{ "workflow", "all" },
            .code = 1,
            .stdout =
            \\Workflow: all
            \\
            \\→ Stage: stage-1
            \\a
            \\a
            \\a
            \\a
            \\
            \\→ Stage: stage-2
            \\b
            \\b
            \\b
            \\b
            \\
            \\✗ Workflow 'all' finished with failures (Nms)
            \\
            ,
            .stderr =
            \\  ✗ a (exit: 1, 4 tries)
            \\  ✗ b (exit: 1, 4 tries)
            \\
            ,
        },
        .{
            .args = &.{ "workflow", "few" },
            .code = 1,
            .stdout =
            \\Workflow: few
            \\
            \\→ Stage: stage-1
            \\a
            \\a
            \\a
            \\a
            \\
            \\→ Stage: stage-2
            \\b
            \\b
            \\
            \\✗ Workflow 'few' finished with failures (Nms)
            \\
            ,
            .stderr =
            \\  ✗ a (exit: 1, 4 tries)
            \\  ✗ b (exit: 1, 2 tries)
            \\
            ,
        },
        .{
            .args = &.{ "workflow", "none" },
            .code = 1,
            .stdout =
            \\Workflow: none
            \\
            \\→ Stage: stage-1
            \\a
            \\
            \\✗ Workflow 'none' finished with failures (Nms)
            \\
            ,
            .stderr = "  ✗ a (exit: 1)\n",
        },
    });
}

// The other tasks go on after a failure. With `--fail-fast` they don't.
test "after a failure" {
    const settings =
        \\[tasks.a-bad]
        \\cmd = "echo a; exit 1"
        \\tags = ["t"]
        \\
        \\[tasks.b]
        \\cmd = "echo b"
        \\tags = ["t"]
        \\
        \\[tasks.c]
        \\cmd = "echo c"
        \\deps = ["a-bad"]
        \\tags = ["t", "u"]
        \\
        \\[tasks.allowed]
        \\cmd = "echo allowed; exit 1"
        \\allow_failure = true
        \\
        \\[tasks.d]
        \\cmd = "echo d"
        \\deps_serial = ["a-bad", "b"]
        \\
        \\[tasks.e]
        \\cmd = "echo e"
        \\deps_serial = ["allowed", "b"]
        \\
    ;
    try expectAll(settings, &.{
        .{
            .args = &.{ "run", "a-bad,b", "-j1" },
            .code = 1,
            .stdout =
            \\Running 2 task(s):
            \\  - a-bad
            \\  - b
            \\
            \\a
            \\b
            \\✓ b (Nms)
            \\2 tasks  v 1 passed  x 1 failed  (Nms)
            \\
            ,
            .stderr = "✗ a-bad (exit: 1)\n",
        },
        .{
            .args = &.{ "run", "a-bad,b", "-j1", "--fail-fast" },
            .code = 1,
            .stdout =
            \\Running 2 task(s):
            \\  - a-bad
            \\  - b
            \\
            \\a
            \\
            ,
            .stderr =
            \\✗ a-bad (exit: 1)
            \\✗ run: --fail-fast has left out b
            \\
            ,
        },
        .{
            .args = &.{ "run", "--tag=t", "-j1" },
            .code = 1,
            .stdout =
            \\Selected 3 task(s):
            \\  - a-bad
            \\  - b
            \\  - c
            \\
            \\a
            \\b
            \\✓ b (Nms)
            \\3 tasks  v 1 passed  x 1 failed  - 1 skipped  (Nms)
            \\
            ,
            .stderr =
            \\✗ a-bad (exit: 1)
            \\✗ c (not run, because a task that it needs has failed)
            \\
            ,
        },
        .{
            .args = &.{ "run", "--tag=t", "-j1", "--fail-fast" },
            .code = 1,
            .stdout =
            \\Selected 3 task(s):
            \\  - a-bad
            \\  - b
            \\  - c
            \\
            \\a
            \\
            ,
            .stderr =
            \\✗ a-bad (exit: 1)
            \\✗ run: --fail-fast has left out b, c
            \\
            ,
        },
        .{
            .args = &.{ "run", "--tag=t", "--tag=u", "-j1", "--fail-fast" },
            .code = 1,
            .stdout =
            \\Selected 1 task(s):
            \\  - c
            \\
            \\a
            \\
            ,
            .stderr =
            \\✗ a-bad (exit: 1)
            \\✗ run: --fail-fast has left out c
            \\
            ,
        },
        .{
            .args = &.{ "run", "allowed,b", "-j1", "--fail-fast" },
            .stdout =
            \\Running 2 task(s):
            \\  - allowed
            \\  - b
            \\
            \\allowed
            \\b
            \\✓ b (Nms)
            \\2 tasks  v 1 passed  x 1 failed  (Nms)
            \\
            ,
            .stderr = "✗ allowed (exit: 1)\n",
        },
        .{
            .args = &.{ "run", "a-bad,b", "-j1", "--fail-fast", "--json" },
            .code = 1,
            .stdout = "{\"success\":false,\"elapsed_ms\":N,\"tasks\":[{\"name\":\"a-bad\"," ++
                "\"success\":false,\"exit_code\":1,\"duration_ms\":N," ++
                "\"skipped\":false}]}\n",
            .stderr =
            \\a
            \\✗ run: --fail-fast has left out b
            \\
            ,
        },
        .{ .args = &.{ "run", "a-bad,b", "-j1", "--fail-fast", "-n" }, .stdout =
        \\Running 2 task(s):
        \\  - a-bad
        \\  - b
        \\
        \\Dry run — execution plan:
        \\  Level 0  [?] → a-bad
        \\  Level 1  [?] → b
        \\
        \\No tasks were executed.
        \\
        },
        .{
            .args = &.{ "run", "b,a-bad", "-j1", "--fail-fast" },
            .code = 1,
            .stdout =
            \\Running 2 task(s):
            \\  - b
            \\  - a-bad
            \\
            \\b
            \\a
            \\✓ b (Nms)
            \\2 tasks  v 1 passed  x 1 failed  (Nms)
            \\
            ,
            .stderr = "✗ a-bad (exit: 1)\n",
        },
        .{
            .args = &.{ "run", "a-bad", "--fail-fast" },
            .code = 1,
            .stdout = "a\n",
            .stderr = "✗ a-bad (exit: 1)\n",
        },
        .{ .args = &.{ "run", "d" }, .code = 1, .stdout = "a\n", .stderr = "✗ a-bad (exit: 1)\n" },
        .{
            .args = &.{ "run", "e" },
            .stdout =
            \\allowed
            \\b
            \\e
            \\✓ b (Nms)
            \\✓ e (Nms)
            \\3 tasks  v 2 passed  x 1 failed  (Nms)
            \\
            ,
            .stderr = "✗ allowed (exit: 1)\n",
        },
        .{
            .args = &.{ "run", "c,b", "-j1", "--summary" },
            .code = 1,
            .stdout =
            \\Running 2 task(s):
            \\  - c
            \\  - b
            \\
            \\a
            \\b
            \\✓ b (Nms)
            \\3 tasks  v 1 passed  x 1 failed  - 1 skipped  (Nms)
            \\Run Summary
            \\  ✗ a-bad  exit: 1
            \\  ✗ c      not run, because a task that it needs has failed
            \\  ✓ b      Nms
            \\
            ,
            .stderr =
            \\✗ a-bad (exit: 1)
            \\✗ c (not run, because a task that it needs has failed)
            \\
            ,
        },
    });
}

// Those that have failed or did not get their turn, until all have passed.
test "the last failures again" {
    const settings =
        \\[tasks.a]
        \\cmd = "test -e a || { touch a; exit 1; }"
        \\
        \\[tasks.b]
        \\cmd = "test -e b || { touch b; exit 1; }"
        \\
        \\[tasks.c]
        \\cmd = "echo c"
        \\deps = ["a"]
        \\
        \\[tasks.good]
        \\cmd = "echo good"
        \\
        \\[tasks.allowed]
        \\cmd = "exit 1"
        \\allow_failure = true
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "--retry-failed" }, .stdout = "→ No previous failures to retry.\n" },
        .{
            .args = &.{ "run", "good,b,c,allowed", "-j1" },
            .code = 1,
            .stdout =
            \\Running 4 task(s):
            \\  - good
            \\  - b
            \\  - c
            \\  - allowed
            \\
            \\good
            \\✓ good (Nms)
            \\5 tasks  v 1 passed  x 3 failed  - 1 skipped  (Nms)
            \\
            ,
            .stderr =
            \\✗ b (exit: 1)
            \\✗ a (exit: 1)
            \\✗ c (not run, because a task that it needs has failed)
            \\✗ allowed (exit: 1)
            \\
            ,
        },
        .{ .args = &.{ "run", "--retry-failed", "-n" }, .stdout =
        \\Retrying 3 failed task(s):
        \\  - b
        \\  - a
        \\  - c
        \\
        \\Dry run — execution plan:
        \\  Level 0  [?] → b
        \\  Level 1  [?] → a
        \\  Level 2  [?] → c
        \\
        \\No tasks were executed.
        \\
        },
        .{
            .args = &.{ "run", "a", "--retry-failed" },
            .code = 1,
            .stderr = "✗ run: --retry-failed takes the tasks of the last run, not 'a'\n",
        },
        .{ .args = &.{ "run", "--retry-failed", "-j1" }, .stdout =
        \\Retrying 3 failed task(s):
        \\  - b
        \\  - a
        \\  - c
        \\
        \\c
        \\✓ b (Nms)
        \\✓ a (Nms)
        \\✓ c (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "--retry-failed" }, .stdout = "→ No previous failures to retry.\n" },
        .{ .args = &.{ "run", "allowed" }, .stderr = "✗ allowed (exit: 1)\n" },
        .{ .args = &.{ "run", "--retry-failed" }, .stdout = "→ No previous failures to retry.\n" },
    });
}

test "what did not get its turn" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[tasks.bad]
            \\cmd = "test -e fine"
            \\
            \\[tasks.b]
            \\cmd = "echo b"
            \\
            \\[tasks.c]
            \\cmd = "echo c"
            \\deps_serial = ["bad", "b"]
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "c" }, .code = 1, .stderr = "✗ bad (exit: 1)\n" },
        .{ .args = &.{ "run", "--retry-failed", "-n" }, .stdout =
        \\Retrying 2 failed task(s):
        \\  - bad
        \\  - c
        \\
        \\Dry run — execution plan:
        \\  Level 0  [?] → bad
        \\  Level 1  [?] → b
        \\  Level 2  [?] → c  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        },
        .{
            .args = &.{ "run", "bad,b,c", "-j1", "--fail-fast" },
            .code = 1,
            .stdout =
            \\Running 3 task(s):
            \\  - bad
            \\  - b
            \\  - c
            \\
            \\
            ,
            .stderr =
            \\✗ bad (exit: 1)
            \\✗ run: --fail-fast has left out b, c
            \\
            ,
        },
    });
    try folder.write("fine", "\n");
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "--retry-failed", "-j1" }, .stdout =
        \\Retrying 3 failed task(s):
        \\  - bad
        \\  - b
        \\  - c
        \\
        \\b
        \\c
        \\✓ bad (Nms)
        \\✓ b (Nms)
        \\✓ c (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
    });
}
