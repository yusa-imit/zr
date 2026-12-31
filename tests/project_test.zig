//! What zr says about a project: `zr status` and `zr tags`.

const Folder = @import("folder.zig").Folder;
const expectAll = @import("folder.zig").expectAll;

test "zr status" {
    const settings =
        \\[tasks.good]
        \\cmd = "echo good"
        \\
        \\[tasks.bad]
        \\cmd = "false"
        \\
        \\[tasks.other]
        \\cmd = "exit 3"
        \\
        \\[workflows.flow]
        \\stages = [{ name = "one", tasks = ["good"] }]
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{"status"}, .stdout =
        \\Settings  FOLDER/zr.toml
        \\Tasks     3
        \\Last run  none yet
        \\
        },
        .{ .args = &.{ "status", "--json" }, .stdout =
        \\{
        \\  "config": "FOLDER/zr.toml",
        \\  "task_count": 3,
        \\  "has_run_history": false,
        \\  "last_run": null,
        \\  "last_failures": []
        \\}
        \\
        },
        .{ .args = &.{ "run", "good" }, .stdout =
        \\good
        \\✓ good (Nms)
        \\
        },
        .{ .args = &.{"status"}, .stdout =
        \\Settings  FOLDER/zr.toml
        \\Tasks     3
        \\Last run  ✓ good, just now
        \\
        },
        .{
            .args = &.{ "run", "good,bad,other" },
            .code = 1,
            .stdout =
            \\Running 3 task(s):
            \\  - good
            \\  - bad
            \\  - other
            \\
            \\good
            \\✓ good (Nms)
            \\3 tasks  v 1 passed  x 2 failed  (Nms)
            \\
            ,
            .stderr =
            \\✗ bad (exit: 1)
            \\✗ other (exit: 3)
            \\
            ,
        },
        .{ .args = &.{"status"}, .stdout =
        \\Settings  FOLDER/zr.toml
        \\Tasks     3
        \\Last run  ✗ good,bad,other, just now
        \\
        \\Failed or left out:
        \\  bad
        \\  other
        \\
        \\  Hint: zr run --retry-failed runs them again
        \\
        },
        // What failed stays there until it has passed.
        .{ .args = &.{ "workflow", "flow" }, .stdout =
        \\Workflow: flow
        \\
        \\→ Stage: one
        \\good
        \\  ✓ good (Nms)
        \\  Stage 'one' done (Nms)
        \\
        \\✓ Workflow 'flow' completed (Nms)
        \\
        },
        .{ .args = &.{"status"}, .stdout =
        \\Settings  FOLDER/zr.toml
        \\Tasks     3
        \\Last run  ✗ good,bad,other, just now
        \\
        \\Failed or left out:
        \\  bad
        \\  other
        \\
        \\  Hint: zr run --retry-failed runs them again
        \\
        },
        .{ .args = &.{ "status", "--help" }, .stdout =
        \\Usage: zr status [options]
        \\
        \\Shows the number of tasks, and how the last run went.
        \\
        \\Options:
        \\  --json             Print JSON
        \\  --config <path>    The file with the settings (default: zr.toml)
        \\  -h, --help         Show this help
        \\
        },
        .{ .args = &.{ "status", "more" }, .code = 1, .stderr =
        \\✗ status: unexpected argument 'more'
        \\
        \\  Hint: zr status --help
        \\
        },
    });
}

test "zr tags" {
    const settings =
        \\[tasks.build]
        \\cmd = "zig build"
        \\description = { short = "Builds it", long = "Builds it\nfor real" }
        \\tags = ["ci", "release"]
        \\mixins = ["checked"]
        \\
        \\[tasks.test]
        \\cmd = "zig build test\necho done"
        \\tags = ["ci"]
        \\
        \\[tasks."say \"hi\""]
        \\cmd = "echo hi"
        \\tags = ["ci", "한글"]
        \\
        \\[tasks.all]
        \\deps = ["build", "test"]
        \\tags = ["release", "a \"b\""]
        \\
        \\[mixins.checked]
        \\tags = ["ci", "slow"]
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{"tags"}, .stdout =
        \\  a "b"    1 task
        \\  ci       3 tasks
        \\  release  2 tasks
        \\  slow     1 task
        \\  한글     1 task
        \\
        },
        .{ .args = &.{ "tags", "--sort=count" }, .stdout =
        \\  ci       3 tasks
        \\  release  2 tasks
        \\  a "b"    1 task
        \\  slow     1 task
        \\  한글     1 task
        \\
        },
        .{
            .args = &.{ "tags", "--json" },
            .stdout = "[{\"tag\":\"a \\\"b\\\"\",\"count\":1,\"tasks\":[\"all\"]}," ++
                "{\"tag\":\"ci\",\"count\":3,\"tasks\":[\"build\",\"say \\\"hi\\\"\"," ++
                "\"test\"]},{\"tag\":\"release\",\"count\":2,\"tasks\":[\"all\"," ++
                "\"build\"]},{\"tag\":\"slow\",\"count\":1,\"tasks\":[\"build\"]}," ++
                "{\"tag\":\"한글\",\"count\":1,\"tasks\":[\"say \\\"hi\\\"\"]}]\n",
        },
        .{
            .args = &.{ "--format", "json", "tags", "--sort", "count" },
            .stdout = "[{\"tag\":\"ci\",\"count\":3,\"tasks\":[\"build\",\"say \\\"hi\\\"\"," ++
                "\"test\"]},{\"tag\":\"release\",\"count\":2,\"tasks\":[\"all\"," ++
                "\"build\"]},{\"tag\":\"a \\\"b\\\"\",\"count\":1,\"tasks\":[\"all\"]}," ++
                "{\"tag\":\"slow\",\"count\":1,\"tasks\":[\"build\"]}," ++
                "{\"tag\":\"한글\",\"count\":1,\"tasks\":[\"say \\\"hi\\\"\"]}]\n",
        },
        .{ .args = &.{ "tags", "ci" }, .stdout =
        \\Tasks tagged 'ci':
        \\  build     Builds it
        \\  say "hi"  echo hi
        \\  test      zig build test
        \\
        },
        .{ .args = &.{ "tags", "release" }, .stdout =
        \\Tasks tagged 'release':
        \\  all
        \\  build  Builds it
        \\
        },
        .{ .args = &.{ "tags", "한글" }, .stdout =
        \\Tasks tagged '한글':
        \\  say "hi"  echo hi
        \\
        },
        .{
            .args = &.{ "tags", "ci", "--json" },
            .stdout = "[{\"name\":\"build\",\"description\":\"Builds it\"}," ++
                "{\"name\":\"say \\\"hi\\\"\"},{\"name\":\"test\"}]\n",
        },
        .{ .args = &.{ "tags", "a \"b\"", "--json" }, .stdout = "[{\"name\":\"all\"}]\n" },
        .{ .args = &.{ "tags", "none" }, .code = 1, .stderr =
        \\✗ tags: no task has the tag 'none'
        \\
        \\  Hint: zr tags lists all
        \\
        },
        .{ .args = &.{ "tags", "--sort=size" }, .code = 1, .stderr =
        \\✗ tags: wrong value --sort=size
        \\
        \\  Hint: name or count
        \\
        },
        .{ .args = &.{ "tags", "ci", "release" }, .code = 1, .stderr =
        \\✗ tags: unexpected argument 'release'
        \\
        \\  Hint: zr tags --help
        \\
        },
    });
}

test "no tags" {
    const settings =
        \\[tasks.build]
        \\cmd = "zig build"
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{"tags"}, .stdout = "No tags\n" },
        .{ .args = &.{ "tags", "--json" }, .stdout = "[]\n" },
        .{ .args = &.{ "tags", "ci" }, .code = 1, .stderr =
        \\✗ tags: no task has the tag 'ci'
        \\
        \\  Hint: zr tags lists all
        \\
        },
    });
}

// A terminal shows 한글 as four places, and a name of other tasks can stand below it.
test "columns with names that are not in Latin letters" {
    const settings =
        \\[tasks."빌드"]
        \\cmd = "echo 빌드"
        \\description = "The first one"
        \\tags = ["빠른"]
        \\
        \\[tasks.test]
        \\cmd = "false"
        \\description = "The second one"
        \\tags = ["ci"]
        \\
        \\[tasks."빌린"]
        \\cmd = "false"
        \\
        \\[workflows."배포"]
        \\description = "All"
        \\stages = [{ name = "one", tasks = ["test"] }]
        \\
    ;
    try expectAll(settings, &.{
        .{
            .args = &.{ "run", "빌드,test" },
            .code = 1,
            .stdout =
            \\Running 2 task(s):
            \\  - 빌드
            \\  - test
            \\
            \\빌드
            \\✓ 빌드 (Nms)
            \\2 tasks  v 1 passed  x 1 failed  (Nms)
            \\
            ,
            .stderr = "✗ test (exit: 1)\n",
        },
        .{ .args = &.{"tags"}, .stdout =
        \\  ci    1 task
        \\  빠른  1 task
        \\
        },
        .{ .args = &.{"list"}, .stdout =
        \\Tasks:
        \\  [t] → test                 The second one
        \\  → 빌드                 The first one
        \\  → 빌린
        \\
        \\Workflows:
        \\  → 배포                 All (1 stages)
        \\
        },
        .{ .args = &.{ "run", "비" }, .code = 1, .stderr =
        \\✗ run: Task '비' not found
        \\
        \\  Hint: Run 'zr list' to see available tasks
        \\
        },
        .{ .args = &.{ "run", "빌ㄷ" }, .code = 1, .stderr =
        \\✗ run: Task '빌ㄷ' not found
        \\
        \\  Did you mean?
        \\    빌드
        \\    빌린
        \\
        \\
        },
        .{ .args = &.{"history"}, .stdout =
        \\Recent Runs:
        \\
        \\✗  → 빌드,test             Nms  (2 task(s))  just now
        \\
        },
    });
}
