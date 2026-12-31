//! Which tasks `zr run` runs: by their names, tags and folders, and without some of them.

const Folder = @import("folder.zig").Folder;
const expectAll = @import("folder.zig").expectAll;

// An exact name comes first, then an alias, then the start of just one name.
test "a name" {
    const settings =
        \\[tasks.build]
        \\cmd = "echo build"
        \\aliases = ["make", "compile"]
        \\
        \\[tasks.b]
        \\cmd = "echo b"
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
        \\[tasks.teardown]
        \\cmd = "echo teardown"
        \\
        \\[tasks.secret]
        \\cmd = "echo secret"
        \\internal = true
        \\
        \\[tasks.uses]
        \\cmd = "echo uses"
        \\deps = ["secret"]
        \\
        \\[tasks."빌드"]
        \\cmd = "echo 빌드"
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "b" }, .stdout =
        \\b
        \\✓ b (Nms)
        \\
        },
        .{
            .args = &.{ "run", "bu" },
            .stdout =
            \\build
            \\✓ build (Nms)
            \\
            ,
            .stderr = "Resolved 'bu' → 'build'\n",
        },
        .{ .args = &.{ "run", "make" }, .stdout =
        \\build
        \\✓ build (Nms)
        \\
        },
        .{
            .args = &.{ "run", "comp" },
            .stdout =
            \\build
            \\✓ build (Nms)
            \\
            ,
            .stderr = "Resolved 'comp' → 'build'\n",
        },
        .{ .args = &.{ "run", "te" }, .code = 1, .stderr =
        \\✗ run: Ambiguous task prefix 'te'
        \\
        \\  Matching tasks:
        \\    teardown
        \\    test
        \\
        \\  Hint: Use a more specific prefix or full task name
        \\
        },
        .{ .args = &.{ "run", "tset" }, .code = 1, .stderr =
        \\✗ run: Task 'tset' not found
        \\
        \\  Did you mean?
        \\    test
        \\    uses
        \\
        \\
        },
        .{ .args = &.{ "run", "nothing-like-it" }, .code = 1, .stderr =
        \\✗ run: Task 'nothing-like-it' not found
        \\
        \\  Hint: Run 'zr list' to see available tasks
        \\
        },
        .{ .args = &.{ "run", "secret" }, .stdout =
        \\secret
        \\✓ secret (Nms)
        \\
        },
        .{
            .args = &.{ "run", "sec" },
            .stdout =
            \\secret
            \\✓ secret (Nms)
            \\
            ,
            .stderr = "Resolved 'sec' → 'secret'\n",
        },
        .{ .args = &.{ "run", "uses" }, .stdout =
        \\secret
        \\uses
        \\✓ secret (Nms)
        \\✓ uses (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{
            .args = &.{ "run", "빌" },
            .stdout =
            \\빌드
            \\✓ 빌드 (Nms)
            \\
            ,
            .stderr = "Resolved '빌' → '빌드'\n",
        },
        .{
            .args = &.{ "run", "build,make,bui" },
            .stdout =
            \\build
            \\✓ build (Nms)
            \\
            ,
            .stderr = "Resolved 'bui' → 'build'\n",
        },
        .{ .args = &.{ "run", "build,nobody" }, .code = 1, .stderr =
        \\✗ run: Task 'nobody' not found
        \\
        \\  Hint: Run 'zr list' to see available tasks
        \\
        },
        .{ .args = &.{ "run", "build," }, .stdout =
        \\build
        \\✓ build (Nms)
        \\
        },
        .{ .args = &.{ "run", "," }, .code = 1, .stderr =
        \\✗ run: missing task name
        \\
        \\  Hint: zr run <task-name>, where zr list shows the names
        \\
        },
        .{ .args = &.{ "run", "" }, .code = 1, .stderr =
        \\✗ run: missing task name
        \\
        \\  Hint: zr run <task-name>, where zr list shows the names
        \\
        },
        .{ .args = &.{"run"}, .code = 1, .stderr =
        \\✗ run: missing task name
        \\
        \\  Hint: zr run <task-name>, where zr list shows the names
        \\
        },
    });
}

test "aliases that can't be" {
    var folder: Folder = try .init(&.{
        .{
            "name.toml",
            \\[tasks.build]
            \\cmd = "true"
            \\aliases = ["test"]
            \\
            \\[tasks.test]
            \\cmd = "true"
            \\
        },
        .{
            "twice.toml",
            \\[tasks.build]
            \\cmd = "true"
            \\aliases = ["b"]
            \\
            \\[tasks.bundle]
            \\cmd = "true"
            \\aliases = ["b"]
            \\
        },
        .{
            "itself.toml",
            \\[tasks.build]
            \\cmd = "true"
            \\aliases = ["build"]
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "list", "--config", "name.toml" }, .code = 1, .stderr =
        \\error: name.toml: tasks.build.aliases: "test" is the name of a task
        \\✗ Config: Failed to load name.toml: InvalidSetting
        \\
        },
        .{ .args = &.{ "run", "build", "--config", "twice.toml" }, .code = 1, .stderr =
        \\error: twice.toml: tasks.bundle.aliases: "b" stands for the task "build" already
        \\✗ Config: Failed to load twice.toml: InvalidSetting
        \\
        },
        .{ .args = &.{ "run", "build", "--config", "itself.toml" }, .code = 1, .stderr =
        \\error: itself.toml: tasks.build.aliases: "build" is the name of a task
        \\✗ Config: Failed to load itself.toml: InvalidSetting
        \\
        },
        .{ .args = &.{ "validate", "--config", "twice.toml" }, .code = 1, .stderr =
        \\error: twice.toml: tasks.bundle.aliases: "b" stands for the task "build" already
        \\✗ Config: Failed to load twice.toml: InvalidSetting
        \\
        },
    });
}

// `*` stands for any text and `?` for one letter. `lint.*` means the tasks of a group.
test "a pattern" {
    const settings =
        \\[tasks."test:unit"]
        \\cmd = "echo unit"
        \\
        \\[tasks."test:e2e"]
        \\cmd = "echo e2e"
        \\
        \\[tasks."test:e2e:smoke"]
        \\cmd = "echo smoke"
        \\
        \\[tasks.build]
        \\cmd = "echo build"
        \\
        \\[tasks.build-docker]
        \\cmd = "echo docker"
        \\deps = ["build"]
        \\
        \\[tasks.lint.zig]
        \\cmd = "echo lint zig"
        \\
        \\[tasks.lint.toml]
        \\cmd = "echo lint toml"
        \\deps = ["build"]
        \\
        \\[tasks.empty]
        \\env = { A = "1" }
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "test:*" }, .stdout =
        \\Selected 3 task(s):
        \\  - test:e2e
        \\  - test:e2e:smoke
        \\  - test:unit
        \\
        \\e2e
        \\smoke
        \\unit
        \\✓ test:e2e (Nms)
        \\✓ test:e2e:smoke (Nms)
        \\✓ test:unit (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "test:**" }, .stdout =
        \\Selected 3 task(s):
        \\  - test:e2e
        \\  - test:e2e:smoke
        \\  - test:unit
        \\
        \\e2e
        \\smoke
        \\unit
        \\✓ test:e2e (Nms)
        \\✓ test:e2e:smoke (Nms)
        \\✓ test:unit (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "test:*:*" }, .stdout =
        \\Selected 1 task(s):
        \\  - test:e2e:smoke
        \\
        \\smoke
        \\✓ test:e2e:smoke (Nms)
        \\
        },
        .{ .args = &.{ "run", "**:smoke" }, .stdout =
        \\Selected 1 task(s):
        \\  - test:e2e:smoke
        \\
        \\smoke
        \\✓ test:e2e:smoke (Nms)
        \\
        },
        .{ .args = &.{ "run", "build*" }, .stdout =
        \\Selected 2 task(s):
        \\  - build
        \\  - build-docker
        \\
        \\build
        \\docker
        \\✓ build (Nms)
        \\✓ build-docker (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "build?docker" }, .stdout =
        \\Selected 1 task(s):
        \\  - build-docker
        \\
        \\build
        \\docker
        \\✓ build (Nms)
        \\✓ build-docker (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "buil?" }, .stdout =
        \\Selected 1 task(s):
        \\  - build
        \\
        \\build
        \\✓ build (Nms)
        \\
        },
        .{ .args = &.{ "run", "*" }, .stdout =
        \\Selected 7 task(s):
        \\  - build
        \\  - build-docker
        \\  - lint.toml
        \\  - lint.zig
        \\  - test:e2e
        \\  - test:e2e:smoke
        \\  - test:unit
        \\
        \\build
        \\docker
        \\lint toml
        \\lint zig
        \\e2e
        \\smoke
        \\unit
        \\✓ build (Nms)
        \\✓ build-docker (Nms)
        \\✓ lint.toml (Nms)
        \\✓ lint.zig (Nms)
        \\✓ test:e2e (Nms)
        \\✓ test:e2e:smoke (Nms)
        \\✓ test:unit (Nms)
        \\7 tasks  v 7 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "-j1", "lint.*" }, .stdout =
        \\build
        \\lint zig
        \\lint toml
        \\✓ build (Nms)
        \\✓ lint.zig (Nms)
        \\✓ lint.toml (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "lint" }, .code = 1, .stderr =
        \\✗ run: Ambiguous task prefix 'lint'
        \\
        \\  Matching tasks:
        \\    lint.toml
        \\    lint.zig
        \\
        \\  Hint: Use a more specific prefix or full task name
        \\
        },
        .{ .args = &.{ "run", "lint.zig" }, .stdout =
        \\lint zig
        \\✓ lint.zig (Nms)
        \\
        },
        .{
            .args = &.{ "run", "lint.z" },
            .stdout =
            \\lint zig
            \\✓ lint.zig (Nms)
            \\
            ,
            .stderr = "Resolved 'lint.z' → 'lint.zig'\n",
        },
        .{ .args = &.{ "run", "nothing*" }, .code = 1, .stderr =
        \\✗ run: No tasks match nothing*
        \\
        \\  Hint: Run 'zr list' to see available tasks and their tags
        \\
        },
        .{ .args = &.{ "run", "nothing.*" }, .code = 1, .stderr =
        \\✗ run: No tasks found in group 'nothing'
        \\
        \\  Hint: Run 'zr list' to see available tasks and their tags
        \\
        },
        .{ .args = &.{ "run", "test:*,build" }, .stdout =
        \\Selected 4 task(s):
        \\  - test:e2e
        \\  - test:e2e:smoke
        \\  - test:unit
        \\  - build
        \\
        \\e2e
        \\smoke
        \\unit
        \\build
        \\✓ test:e2e (Nms)
        \\✓ test:e2e:smoke (Nms)
        \\✓ test:unit (Nms)
        \\✓ build (Nms)
        \\4 tasks  v 4 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "empty.*" }, .code = 1, .stderr =
        \\✗ run: No tasks found in group 'empty'
        \\
        \\  Hint: Run 'zr list' to see available tasks and their tags
        \\
        },
    });
}

// With several tags a task has to have all of them. Without a name all tasks can be meant.
test "tags and folders" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[tasks.a]
            \\cmd = "echo a"
            \\tags = ["fast", "ci"]
            \\
            \\[tasks.b]
            \\cmd = "echo b"
            \\tags = ["slow", "ci"]
            \\cwd = "web"
            \\
            \\[tasks.c]
            \\cmd = "echo c"
            \\tags = ["fast"]
            \\cwd = "web/app"
            \\
            \\[tasks.d]
            \\cmd = "echo d"
            \\deps = ["b"]
            \\cwd = "website"
            \\
        },
        .{ "web/app/empty", "" },
        .{ "website/empty", "" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "--tag=ci" }, .stdout =
        \\Selected 2 task(s):
        \\  - a
        \\  - b
        \\
        \\a
        \\b
        \\✓ a (Nms)
        \\✓ b (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "--tag", "ci", "--tag", "fast" }, .stdout =
        \\Selected 1 task(s):
        \\  - a
        \\
        \\a
        \\✓ a (Nms)
        \\
        },
        .{ .args = &.{ "run", "--exclude-tag=slow" }, .stdout =
        \\Selected 3 task(s):
        \\  - a
        \\  - c
        \\  - d
        \\
        \\a
        \\c
        \\b
        \\d
        \\✓ a (Nms)
        \\✓ c (Nms)
        \\✓ b (Nms)
        \\✓ d (Nms)
        \\4 tasks  v 4 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "--exclude-tag=slow", "--exclude-tag=fast" }, .stdout =
        \\Selected 1 task(s):
        \\  - d
        \\
        \\b
        \\d
        \\✓ b (Nms)
        \\✓ d (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "--tag=ci", "--exclude-tag=slow" }, .stdout =
        \\Selected 1 task(s):
        \\  - a
        \\
        \\a
        \\✓ a (Nms)
        \\
        },
        .{ .args = &.{ "run", "?", "--tag=fast" }, .stdout =
        \\Selected 2 task(s):
        \\  - a
        \\  - c
        \\
        \\a
        \\c
        \\✓ a (Nms)
        \\✓ c (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "b", "--tag=slow" }, .stdout =
        \\Selected 1 task(s):
        \\  - b
        \\
        \\b
        \\✓ b (Nms)
        \\
        },
        .{ .args = &.{ "run", "b", "--tag=fast" }, .code = 1, .stderr =
        \\✗ run: No tasks match b --tag=fast
        \\
        \\  Hint: Run 'zr list' to see available tasks and their tags
        \\
        },
        .{ .args = &.{ "run", "a,b", "--exclude-tag=slow" }, .stdout =
        \\Selected 1 task(s):
        \\  - a
        \\
        \\a
        \\✓ a (Nms)
        \\
        },
        .{ .args = &.{ "run", "--dir=web" }, .stdout =
        \\Selected 2 task(s):
        \\  - b
        \\  - c
        \\
        \\b
        \\c
        \\✓ b (Nms)
        \\✓ c (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "--dir=web/app/" }, .stdout =
        \\Selected 1 task(s):
        \\  - c
        \\
        \\c
        \\✓ c (Nms)
        \\
        },
        .{ .args = &.{ "run", "--dir=nowhere" }, .code = 1, .stderr =
        \\✗ run: No tasks match --dir=nowhere
        \\
        \\  Hint: Run 'zr list' to see available tasks and their tags
        \\
        },
        .{ .args = &.{ "run", "--tag=none" }, .code = 1, .stderr =
        \\✗ run: No tasks match --tag=none
        \\
        \\  Hint: Run 'zr list' to see available tasks and their tags
        \\
        },
        .{ .args = &.{ "run", "--tag" }, .code = 1, .stderr =
        \\✗ run: missing value after --tag
        \\
        \\  Hint: zr run --help
        \\
        },
        .{ .args = &.{ "run", "--tag=ci", "-n" }, .stdout =
        \\Selected 2 task(s):
        \\  - a
        \\  - b
        \\
        \\Dry run — execution plan:
        \\  Level 0  [?] → a  [~Nms (avg), N-Nms range]
        \\  Level 1  [?] → b  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        },
        .{
            .args = &.{ "run", "--tag=ci", "--json" },
            .stdout = "{\"success\":true,\"elapsed_ms\":N,\"tasks\":[{\"name\":\"a\"," ++
                "\"success\":true,\"exit_code\":0,\"duration_ms\":N,\"skipped\":false}," ++
                "{\"name\":\"b\",\"success\":true,\"exit_code\":0,\"duration_ms\":N," ++
                "\"skipped\":false}]}\n",
            .stderr =
            \\a
            \\b
            \\
            ,
        },
    });
}

// What is left out counts as done for those that need it.
test "without some of them" {
    const settings =
        \\[tasks.a]
        \\cmd = "echo a"
        \\
        \\[tasks.b]
        \\cmd = "echo b"
        \\aliases = ["bee"]
        \\deps = ["a"]
        \\
        \\[tasks.c]
        \\cmd = "echo c"
        \\deps_serial = ["a", "b"]
        \\
        \\[tasks.d]
        \\cmd = "echo d"
        \\deps_optional = ["a", "gone"]
        \\deps_if = [{ task = "b", condition = "true" }]
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "c", "--skip=a" }, .stdout =
        \\b
        \\c
        \\- a (left out)
        \\✓ b (Nms)
        \\✓ c (Nms)
        \\3 tasks  v 2 passed  - 1 skipped  (Nms)
        \\
        },
        .{ .args = &.{ "run", "c", "--skip", "a,b" }, .stdout =
        \\c
        \\- a (left out)
        \\- b (left out)
        \\✓ c (Nms)
        \\3 tasks  v 1 passed  - 2 skipped  (Nms)
        \\
        },
        .{ .args = &.{ "run", "c", "--skip=a", "--skip=b" }, .stdout =
        \\c
        \\- a (left out)
        \\- b (left out)
        \\✓ c (Nms)
        \\3 tasks  v 1 passed  - 2 skipped  (Nms)
        \\
        },
        .{ .args = &.{ "run", "c", "--skip=c" }, .stdout =
        \\a
        \\b
        \\✓ a (Nms)
        \\✓ b (Nms)
        \\- c (left out)
        \\3 tasks  v 2 passed  - 1 skipped  (Nms)
        \\
        },
        .{ .args = &.{ "run", "c", "--skip=nobody" }, .code = 1, .stderr =
        \\✗ run: --skip: Task 'nobody' not found
        \\
        \\  Hint: Run 'zr list' to see available tasks
        \\
        },
        .{ .args = &.{ "run", "c", "--skip=bee" }, .stdout =
        \\a
        \\c
        \\✓ a (Nms)
        \\- b (left out)
        \\✓ c (Nms)
        \\3 tasks  v 2 passed  - 1 skipped  (Nms)
        \\
        },
        .{ .args = &.{ "run", "c", "--skip=" }, .stdout =
        \\a
        \\b
        \\c
        \\✓ a (Nms)
        \\✓ b (Nms)
        \\✓ c (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "c", "--skip=?" }, .stdout =
        \\- a (left out)
        \\- b (left out)
        \\- c (left out)
        \\3 tasks  - 3 skipped  (Nms)
        \\
        },
        .{
            .args = &.{ "run", "c", "--skip=x*" },
            .code = 1,
            .stderr = "✗ run: --skip: No tasks match x*\n",
        },
        .{ .args = &.{ "run", "d", "--skip=a,b" }, .stdout =
        \\d
        \\- a (left out)
        \\- b (left out)
        \\✓ d (Nms)
        \\3 tasks  v 1 passed  - 2 skipped  (Nms)
        \\
        },
        .{
            .args = &.{ "run", "c", "--skip=a", "--json" },
            .stdout = "{\"success\":true,\"elapsed_ms\":N,\"tasks\":[{\"name\":\"a\"," ++
                "\"success\":true,\"exit_code\":0,\"duration_ms\":N,\"skipped\":true," ++
                "\"reason\":\"left out\"},{\"name\":\"b\",\"success\":true," ++
                "\"exit_code\":0,\"duration_ms\":N,\"skipped\":false}," ++
                "{\"name\":\"c\",\"success\":true,\"exit_code\":0,\"duration_ms\":N," ++
                "\"skipped\":false}]}\n",
            .stderr =
            \\b
            \\c
            \\
            ,
        },
        .{ .args = &.{ "run", "c", "--skip=a", "-n" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [-] a  (left out)
        \\  Level 1  [?] → b
        \\  Level 2  [?] → c  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "run", "c", "--skip=a,b,c", "-n" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [-] a  (left out)
        \\  Level 1  [-] b  (left out)
        \\  Level 2  [-] c  (left out)
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "run", "c", "--skip=a", "--explain" }, .stdout =
        \\2 tasks for c:
        \\
        \\1. b
        \\   cmd = "echo b"
        \\   deps = ["a"]
        \\   aliases = ["bee"]
        \\
        \\2. c  [~Nms (avg), N-Nms range]
        \\   cmd = "echo c"
        \\   deps_serial = ["a", "b"]
        \\
        \\Estimated total time: → Nms
        \\
        },
        .{ .args = &.{ "run", "c", "--only" }, .stdout =
        \\c
        \\✓ c (Nms)
        \\
        },
        .{ .args = &.{ "run", "d", "--only" }, .stdout =
        \\d
        \\✓ d (Nms)
        \\
        },
        .{ .args = &.{ "run", "b,c", "--only" }, .stdout =
        \\Running 2 task(s):
        \\  - b
        \\  - c
        \\
        \\b
        \\c
        \\✓ b (Nms)
        \\✓ c (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "c", "--only", "-n" }, .stdout =
        \\(--only mode: dependencies skipped)
        \\Dry run — execution plan:
        \\  Level 0  [?] → c  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        },
        .{
            .args = &.{ "run", "c", "--only", "--json" },
            .stdout = "{\"success\":true,\"elapsed_ms\":N,\"tasks\":[{\"name\":\"c\"," ++
                "\"success\":true,\"exit_code\":0,\"duration_ms\":N,\"skipped\":false}]}\n",
            .stderr = "c\n",
        },
        .{ .args = &.{ "run", "nobody", "--only" }, .code = 1, .stderr =
        \\✗ run: Task 'nobody' not found
        \\
        \\  Hint: Run 'zr list' to see available tasks
        \\
        },
    });
}

// A tag for one run is in the history, and `zr list` can show it.
test "tags for a run" {
    const settings =
        \\[tasks.build]
        \\cmd = "echo build"
        \\tags = ["own"]
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "build", "--add-tag=ci", "--add-tag", "pr-1" }, .stdout =
        \\build
        \\✓ build (Nms)
        \\
        },
        .{ .args = &.{ "run", "build" }, .stdout =
        \\build
        \\✓ build (Nms)
        \\
        },
        .{ .args = &.{ "run", "build", "--add-tag=ci", "-n" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [?] → build  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        \\Runtime tags:
        \\  each task: +ci
        \\
        },
        .{ .args = &.{"history"}, .stdout =
        \\Recent Runs:
        \\
        \\✓  → build                 Nms  (1 task(s))  just now  [ci,pr-1]
        \\✓  → build                 Nms  (1 task(s))  just now
        \\
        },
        .{ .args = &.{ "history", "--tag=ci" }, .stdout =
        \\Recent Runs:
        \\
        \\✓  → build                 Nms  (1 task(s))  just now  [ci,pr-1]
        \\
        },
        .{ .args = &.{ "history", "--tag=own" }, .stdout = "No such runs.\n" },
        .{ .args = &.{ "history", "--limit=1" }, .stdout =
        \\Recent Runs:
        \\
        \\✓  → build                 Nms  (1 task(s))  just now
        \\
        },
        .{ .args = &.{ "list", "--last-run-tags" }, .stdout =
        \\Tasks:
        \\  [b] → build                 [~Nms (avg), N-Nms range]
        \\
        },
        .{ .args = &.{ "run", "build", "--tag=ci" }, .code = 1, .stderr =
        \\✗ run: No tasks match build --tag=ci
        \\
        \\  Hint: Run 'zr list' to see available tasks and their tags
        \\
        },
    });
}

// What several of them need runs once. They run in the order in which they are named.
test "several tasks" {
    const settings =
        \\[tasks.lib]
        \\cmd = "echo lib"
        \\
        \\[tasks.a]
        \\cmd = "echo a"
        \\deps = ["lib"]
        \\
        \\[tasks.b]
        \\cmd = "echo b"
        \\deps = ["lib"]
        \\
        \\[tasks.greet]
        \\cmd = "echo hello {{who}}"
        \\params = [{ name = "who" }]
        \\
        \\[tasks.ask]
        \\cmd = "echo {{size}}"
        \\input_prompt = [{ name = "size", type = "number" }]
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "b,a" }, .stdout =
        \\Running 2 task(s):
        \\  - b
        \\  - a
        \\
        \\lib
        \\b
        \\a
        \\✓ lib (Nms)
        \\✓ b (Nms)
        \\✓ a (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "a,lib,b,a" }, .stdout =
        \\Running 3 task(s):
        \\  - a
        \\  - lib
        \\  - b
        \\
        \\lib
        \\a
        \\b
        \\✓ lib (Nms)
        \\✓ a (Nms)
        \\✓ b (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "a,b", "--only" }, .stdout =
        \\Running 2 task(s):
        \\  - a
        \\  - b
        \\
        \\a
        \\b
        \\✓ a (Nms)
        \\✓ b (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "a,b", "--junit=out.xml" }, .stdout =
        \\Running 2 task(s):
        \\  - a
        \\  - b
        \\
        \\lib
        \\a
        \\b
        \\✓ lib (Nms)
        \\✓ a (Nms)
        \\✓ b (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "a,gone" }, .code = 1, .stderr =
        \\✗ run: Task 'gone' not found
        \\
        \\  Hint: Run 'zr list' to see available tasks
        \\
        },
        .{
            .args = &.{ "run", "a,greet" },
            .code = 1,
            .stdout =
            \\Running 2 task(s):
            \\  - a
            \\  - greet
            \\
            \\
            ,
            .stderr =
            \\✗ run: Required parameter 'who' not provided
            \\
            \\  Hint: Provide value via CLI
            \\
            ,
        },
        .{
            .args = &.{ "run", "a,greet", "what=x" },
            .code = 1,
            .stdout =
            \\Running 2 task(s):
            \\  - a
            \\  - greet
            \\
            \\
            ,
            .stderr = "✗ run: Unknown parameter 'what' for task 'a,greet'\n",
        },
        .{
            .args = &.{ "run", "a,greet", "you" },
            .code = 1,
            .stdout =
            \\Running 2 task(s):
            \\  - a
            \\  - greet
            \\
            \\
            ,
            .stderr =
            \\✗ run: with 2 tasks, 'you' needs the name of a parameter
            \\
            \\  Hint: name=value
            \\
            ,
        },
        .{ .args = &.{ "run", "a,greet", "who=you" }, .stdout =
        \\Running 2 task(s):
        \\  - a
        \\  - greet
        \\
        \\lib
        \\a
        \\hello you
        \\✓ lib (Nms)
        \\✓ a (Nms)
        \\✓ greet (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
        .{
            .args = &.{ "run", "a,ask", "--input=size=x" },
            .code = 1,
            .stdout =
            \\Running 2 task(s):
            \\  - a
            \\  - ask
            \\
            \\
            ,
            .stderr =
            \\✗ run: Input 'size': expected number, got 'x'
            \\
            \\  Hint: Use --input size=<value>
            \\
            ,
        },
        .{ .args = &.{ "run", "a", "b" }, .code = 1, .stderr =
        \\✗ run: 'a' takes no value 'b'
        \\
        \\  Hint: to run both: zr run a,b
        \\
        },
        .{ .args = &.{"history"}, .stdout =
        \\Recent Runs:
        \\
        \\✓  → b,a                   Nms  (3 task(s))  just now
        \\✓  → a,lib,b               Nms  (3 task(s))  just now
        \\✓  → a,b                   Nms  (2 task(s))  just now
        \\✓  → a,b                   Nms  (3 task(s))  just now
        \\✓  → a,greet               Nms  (3 task(s))  just now  (who=you)
        \\
        },
        .{ .args = &.{"!!"}, .stdout =
        \\→ Re-running: a,greet who=you
        \\Running 2 task(s):
        \\  - a
        \\  - greet
        \\
        \\lib
        \\a
        \\hello you
        \\✓ lib (Nms)
        \\✓ a (Nms)
        \\✓ greet (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
    });
}

// One of them runs again if two want different values for it.
test "a task that several need with other values" {
    const settings =
        \\[tasks.lib]
        \\cmd = "echo lib {{mode}}"
        \\params = [{ name = "mode", default = "plain" }]
        \\
        \\[tasks.fast]
        \\cmd = "echo fast"
        \\params = [{ name = "mode", default = "release" }]
        \\deps = ["lib"]
        \\
        \\[tasks.small]
        \\cmd = "echo small"
        \\params = [{ name = "mode", default = "small" }]
        \\deps = ["lib"]
        \\
        \\[tasks.any]
        \\cmd = "echo any"
        \\deps = ["lib"]
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "fast,small" }, .stdout =
        \\Running 2 task(s):
        \\  - fast
        \\  - small
        \\
        \\lib release
        \\fast
        \\lib small
        \\small
        \\✓ lib (Nms)
        \\✓ fast (Nms)
        \\✓ lib (Nms)
        \\✓ small (Nms)
        \\4 tasks  v 4 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "fast,small", "mode=release" }, .stdout =
        \\Running 2 task(s):
        \\  - fast
        \\  - small
        \\
        \\lib release
        \\fast
        \\small
        \\✓ lib (Nms)
        \\✓ fast (Nms)
        \\✓ small (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "any" }, .stdout =
        \\lib plain
        \\any
        \\✓ lib (Nms)
        \\✓ any (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "any", "mode=x" }, .stdout =
        \\lib x
        \\any
        \\✓ lib (Nms)
        \\✓ any (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
    });
}

test "the tasks of a group" {
    const settings =
        \\[tasks.up.one]
        \\cmd = "echo one $X {{who}}"
        \\params = [{ name = "who", default = "me" }]
        \\
        \\[tasks.up.two]
        \\cmd = "echo two"
        \\confirm = true
        \\deps = ["up.one"]
        \\
        \\[tasks.up.two.three]
        \\cmd = "echo {{size}}"
        \\input_prompt = [{ name = "size", default = "5" }]
        \\deps = ["up.two"]
        \\
    ;
    try expectAll(settings, &.{
        .{
            .args = &.{ "run", "up.*", "--non-interactive", "--env=X=x" },
            .stdout =
            \\one x me
            \\✓ up.one (Nms)
            \\- up.two (left out)
            \\- up.two.three (left out)
            \\3 tasks  v 1 passed  - 2 skipped  (Nms)
            \\
            ,
            .stderr =
            \\⚠ run: 'up.two' is left out, because it needs a yes
            \\
            \\  Hint: --yes
            \\
            ,
        },
        .{ .args = &.{ "run", "up.*", "--yes", "--input=size=7", "who=you" }, .stdout =
        \\one you
        \\two
        \\7
        \\✓ up.one (Nms)
        \\✓ up.two (Nms)
        \\✓ up.two.three (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "up.*", "value" }, .code = 1, .stderr =
        \\✗ run: with 3 tasks, 'value' needs the name of a parameter
        \\
        \\  Hint: name=value
        \\
        },
        .{ .args = &.{ "run", "up.two.*", "--yes", "--non-interactive" }, .stdout =
        \\one me
        \\two
        \\5
        \\✓ up.one (Nms)
        \\✓ up.two (Nms)
        \\✓ up.two.three (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "up.*", "--skip=up.two" }, .stdout =
        \\size [5]: 
        \\one me
        \\5
        \\✓ up.one (Nms)
        \\- up.two (left out)
        \\✓ up.two.three (Nms)
        \\3 tasks  v 2 passed  - 1 skipped  (Nms)
        \\
        },
        .{ .args = &.{ "run", "up.*", "-n" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [?] → up.one
        \\  Level 1  [?] → up.two
        \\  Level 2  [?] → up.two.three
        \\
        \\No tasks were executed.
        \\
        \\Input prompts:
        \\  size: size [default: 5]
        \\
        \\Confirmations required:
        \\  up.two: Run task 'up.two'?
        \\
        },
        .{ .args = &.{ "history", "--limit=1" }, .stdout =
        \\Recent Runs:
        \\
        \\✓  → up.*                  Nms  (3 task(s))  just now  (size=5)
        \\
        },
    });
}
