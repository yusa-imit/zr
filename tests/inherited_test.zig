//! What a task has from elsewhere: mixins, templates, its group, other files and the workspace.

const Folder = @import("folder.zig").Folder;
const expectAll = @import("folder.zig").expectAll;

// A later mixin counts more than an earlier one, and what the task says itself most.
test "mixins" {
    const settings =
        \\[mixins.base]
        \\cmd = "echo base"
        \\cwd = "/tmp"
        \\description = "Of base"
        \\env = { LEVEL = "base", ONLY = "base", MINE = "base" }
        \\timeout = "1s"
        \\deps = ["one"]
        \\deps_serial = ["one"]
        \\tags = ["base", "all"]
        \\hooks = [{ cmd = "echo hook-base", point = "before" }]
        \\
        \\[mixins.inner]
        \\env = { LEVEL = "inner", INNER = "inner" }
        \\deps_serial = ["two"]
        \\tags = ["inner"]
        \\
        \\[mixins.outer]
        \\mixins = ["inner"]
        \\cmd = "echo outer"
        \\env = { LEVEL = "outer" }
        \\deps_serial = ["three"]
        \\deps_optional = ["three", "none"]
        \\deps_if = [{ task = "two", condition = "env.NEVER == 'set'" }]
        \\retry = { max = 3, delay = "100ms", backoff_multiplier = 2.0, jitter = true }
        \\tags = ["outer", "all"]
        \\hooks = [{ cmd = "echo hook-outer", point = "after" }]
        \\
        \\[mixins.empty]
        \\
        \\[tasks.both]
        \\mixins = ["base", "outer"]
        \\
        \\[tasks.own]
        \\mixins = ["outer", "empty", "base"]
        \\cmd = "echo own $LEVEL $INNER $ONLY $MINE"
        \\cwd = "/"
        \\description = "Of itself"
        \\timeout = "2s"
        \\env = { MINE = "own" }
        \\deps = ["two"]
        \\tags = ["own", "all"]
        \\retry = { max = 1 }
        \\hooks = [{ cmd = "echo hook-own", point = "before" }]
        \\
        \\[tasks.plain]
        \\mixins = ["empty"]
        \\cmd = "echo plain"
        \\
        \\[tasks.one]
        \\cmd = "echo one"
        \\
        \\[tasks.two]
        \\cmd = "echo two"
        \\
        \\[tasks.three]
        \\cmd = "echo three"
        \\
    ;
    try expectAll(settings, &.{
        .{
            .args = &.{ "show", "both" },
            .stdout = "[tasks.both]\n" ++
                "cmd = \"echo outer\"\n" ++
                "cwd = \"/tmp\"\n" ++
                "description = \"Of base\"\n" ++
                "deps = [\"one\"]\n" ++
                "deps_serial = [\"one\", \"two\", \"three\"]\n" ++
                "deps_if = [{ task = \"two\", condition = \"env.NEVER == 'set'\" }]\n" ++
                "deps_optional = [\"three\", \"none\"]\n" ++
                "env = { ONLY = \"base\", MINE = \"base\", INNER = \"inner\"," ++
                " LEVEL = \"outer\" }\n" ++
                "timeout_ms = 1000\n" ++
                "retry_max = 3\n" ++
                "retry_delay_ms = 100\n" ++
                "retry_backoff_multiplier = 2\n" ++
                "retry_jitter = true\n" ++
                "tags = [\"base\", \"all\", \"inner\", \"outer\"]\n" ++
                "hooks = [{ cmd = \"echo hook-base\", point = \"before\" }," ++
                " { cmd = \"echo hook-outer\", point = \"after\" }]\n" ++
                "mixins = [\"base\", \"outer\"]\n",
        },
        .{
            .args = &.{ "show", "own" },
            .stdout = "[tasks.own]\n" ++
                "cmd = \"echo own $LEVEL $INNER $ONLY $MINE\"\n" ++
                "cwd = \"/\"\n" ++
                "description = \"Of itself\"\n" ++
                "deps = [\"one\", \"two\"]\n" ++
                "deps_serial = [\"two\", \"three\", \"one\"]\n" ++
                "deps_if = [{ task = \"two\", condition = \"env.NEVER == 'set'\" }]\n" ++
                "deps_optional = [\"three\", \"none\"]\n" ++
                "env = { INNER = \"inner\", LEVEL = \"base\", ONLY = \"base\"," ++
                " MINE = \"own\" }\n" ++
                "timeout_ms = 2000\n" ++
                "retry_max = 1\n" ++
                "retry_delay_ms = 100\n" ++
                "retry_backoff_multiplier = 2\n" ++
                "retry_jitter = true\n" ++
                "tags = [\"inner\", \"outer\", \"all\", \"base\", \"own\"]\n" ++
                "hooks = [{ cmd = \"echo hook-outer\", point = \"after\" }," ++
                " { cmd = \"echo hook-base\", point = \"before\" }," ++
                " { cmd = \"echo hook-own\", point = \"before\" }]\n" ++
                "mixins = [\"outer\", \"empty\", \"base\"]\n",
        },
        .{ .args = &.{ "show", "plain" }, .stdout =
        \\[tasks.plain]
        \\cmd = "echo plain"
        \\mixins = ["empty"]
        \\
        },
        .{ .args = &.{ "run", "own", "-j", "1" }, .stdout =
        \\two
        \\three
        \\one
        \\hook-base
        \\hook-own
        \\own base inner base own
        \\hook-outer
        \\✓ two (Nms)
        \\✓ three (Nms)
        \\✓ one (Nms)
        \\✓ own (Nms)
        \\4 tasks  v 4 passed  (Nms)
        \\
        },
        .{ .args = &.{ "list", "--tags=all" }, .stdout =
        \\Tasks:
        \\  [b] → both                 Of base
        \\  [ow] → own                  Of itself  [~Nms (avg), N-Nms range]
        \\
        },
    });
}

test "a mixin that can't be used" {
    var folder: Folder = try .init(&.{
        .{
            "circle.toml",
            \\[mixins.a]
            \\mixins = ["b"]
            \\
            \\[mixins.b]
            \\mixins = ["a"]
            \\
            \\[tasks.test]
            \\cmd = "true"
            \\mixins = ["a"]
            \\
        },
        .{
            "none.toml",
            \\[tasks.test]
            \\cmd = "true"
            \\mixins = ["none"]
            \\
        },
        .{
            "inner.toml",
            \\[mixins.a]
            \\mixins = ["none"]
            \\
            \\[tasks.test]
            \\cmd = "true"
            \\mixins = ["a"]
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "--config", "circle.toml", "list" }, .code = 1, .stderr =
        \\error: circle.toml: tasks.test: the mixin "a" is in a cycle
        \\✗ Config: Failed to load circle.toml: CircularMixin
        \\
        },
        .{ .args = &.{ "--config", "none.toml", "list" }, .code = 1, .stderr =
        \\error: none.toml: tasks.test: there is no mixin "none"
        \\✗ Config: Failed to load none.toml: UndefinedMixin
        \\
        },
        .{ .args = &.{ "--config", "inner.toml", "list" }, .code = 1, .stderr =
        \\error: inner.toml: tasks.test: there is no mixin "none"
        \\✗ Config: Failed to load inner.toml: UndefinedMixin
        \\
        },
    });
}

test "templates" {
    const settings =
        \\[templates.service]
        \\params = ["name", "port"]
        \\cmd = "echo ${name}:${port} $SERVICE"
        \\description = "Starts ${name}"
        \\cwd = "/${name}"
        \\env = { SERVICE = "${name}", PORT = "${port}" }
        \\deps = ["prepare"]
        \\timeout = "5s"
        \\
        \\[tasks.tmp]
        \\template = "service"
        \\params = { name = "tmp", port = 3000 }
        \\
        \\[tasks.own]
        \\template = "service"
        \\params = { name = "x", port = "1" }
        \\cmd = "echo own $SERVICE $PORT"
        \\cwd = "/"
        \\env = { PORT = "2" }
        \\deps = []
        \\tags = ["mine"]
        \\
        \\[tasks.mixed]
        \\mixins = ["service"]
        \\params = { name = "tmp", port = 1 }
        \\
        \\[mixins.service]
        \\template = "service"
        \\env = { PORT = "3" }
        \\
        \\[tasks.prepare]
        \\cmd = "true"
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "show", "tmp" }, .stdout =
        \\[tasks.tmp]
        \\cmd = "echo tmp:3000 $SERVICE"
        \\cwd = "/tmp"
        \\description = "Starts tmp"
        \\deps = ["prepare"]
        \\env = { SERVICE = "tmp", PORT = "3000" }
        \\timeout_ms = 5000
        \\template = "service"
        \\params = { name = "tmp", port = "3000" }
        \\
        },
        .{ .args = &.{ "show", "own" }, .stdout =
        \\[tasks.own]
        \\cmd = "echo own $SERVICE $PORT"
        \\cwd = "/"
        \\description = "Starts x"
        \\deps = ["prepare"]
        \\env = { SERVICE = "x", PORT = "2" }
        \\timeout_ms = 5000
        \\tags = ["mine"]
        \\template = "service"
        \\params = { name = "x", port = "1" }
        \\
        },
        .{ .args = &.{ "show", "mixed" }, .stdout =
        \\[tasks.mixed]
        \\cmd = "echo tmp:1 $SERVICE"
        \\cwd = "/tmp"
        \\description = "Starts tmp"
        \\deps = ["prepare"]
        \\env = { SERVICE = "tmp", PORT = "3" }
        \\timeout_ms = 5000
        \\template = "service"
        \\params = { name = "tmp", port = "1" }
        \\mixins = ["service"]
        \\
        },
        .{ .args = &.{ "run", "own" }, .stdout =
        \\own x 2
        \\✓ prepare (Nms)
        \\✓ own (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
    });
}

test "a template that can't be used" {
    var folder: Folder = try .init(&.{
        .{
            "none.toml",
            \\[tasks.a]
            \\template = "none"
            \\
        },
        .{
            "missing.toml",
            \\[templates.t]
            \\params = ["x", "y"]
            \\cmd = "echo ${x} ${y}"
            \\
            \\[tasks.a]
            \\template = "t"
            \\params = { x = "1" }
            \\
        },
        .{
            "more.toml",
            \\[templates.t]
            \\params = ["x"]
            \\cmd = "echo ${x}"
            \\
            \\[tasks.a]
            \\template = "t"
            \\params = { x = "1", z = "2" }
            \\
        },
        .{
            "unknown.toml",
            \\[templates.t]
            \\params = []
            \\cmd = "echo ${x}"
            \\
            \\[tasks.a]
            \\template = "t"
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "--config", "none.toml", "list" }, .code = 1, .stderr =
        \\error: none.toml: tasks.a: there is no template "none"
        \\✗ Config: Failed to load none.toml: TemplateNotFound
        \\
        },
        .{ .args = &.{ "--config", "missing.toml", "list" }, .code = 1, .stderr =
        \\error: missing.toml: tasks.a: the parameter "y" of the template "t" has no value
        \\✗ Config: Failed to load missing.toml: MissingTemplateParameter
        \\
        },
        .{ .args = &.{ "--config", "more.toml", "list" }, .stdout =
        \\Tasks:
        \\  → a
        \\
        },
        .{ .args = &.{ "--config", "unknown.toml", "show", "a" }, .stdout =
        \\[tasks.a]
        \\cmd = "echo ${x}"
        \\template = "t"
        \\
        },
    });
}

// A section without a command gives its settings to the tasks below it.
test "groups" {
    const settings =
        \\[tasks.build]
        \\cwd = "/tmp"
        \\env = { CC = "gcc", SHARED = "group" }
        \\timeout = "60s"
        \\
        \\[tasks.build.compile]
        \\cmd = "echo $CC $SHARED $OWN"
        \\env = { CC = "clang", OWN = "task" }
        \\
        \\[tasks.build.link]
        \\cmd = "pwd"
        \\cwd = "/"
        \\timeout = "1s"
        \\
        \\[tasks.build.link.deep]
        \\cmd = "pwd"
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "show", "build.compile" }, .stdout =
        \\[tasks."build.compile"]
        \\cmd = "echo $CC $SHARED $OWN"
        \\cwd = "/tmp"
        \\env = { SHARED = "group", CC = "clang", OWN = "task" }
        \\timeout_ms = 60000
        \\
        },
        .{ .args = &.{ "show", "build.link" }, .stdout =
        \\[tasks."build.link"]
        \\cmd = "pwd"
        \\cwd = "/"
        \\env = { CC = "gcc", SHARED = "group" }
        \\timeout_ms = 1000
        \\
        },
        .{ .args = &.{ "show", "build.link.deep" }, .stdout =
        \\[tasks."build.link.deep"]
        \\cmd = "pwd"
        \\cwd = "/tmp"
        \\env = { CC = "gcc", SHARED = "group" }
        \\timeout_ms = 60000
        \\
        },
        .{ .args = &.{ "run", "build.compile" }, .stdout =
        \\clang group task
        \\✓ build.compile (Nms)
        \\
        },
        .{ .args = &.{ "list", "--group", "build" }, .stdout =
        \\Tasks:
        \\  → build                (group)  cwd: /tmp  timeout: 60s  env: 2 var(s)
        \\  [build.c] → build.compile         [~Nms (avg), N-Nms range]
        \\  → build.link
        \\  [build.link.] → build.link.deep
        \\
        },
        .{ .args = &.{ "run", "build" }, .code = 1, .stderr =
        \\✗ run: Ambiguous task prefix 'build'
        \\
        \\  Matching tasks:
        \\    build.compile
        \\    build.link
        \\    build.link.deep
        \\
        \\  Hint: Use a more specific prefix or full task name
        \\
        },
    });
}

test "other files" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\include = ["ci/tasks.toml", "b.toml"]
            \\
            \\[vars]
            \\place = "main"
            \\
            \\[templates.greet]
            \\params = ["who"]
            \\cmd = "echo greet-${who}"
            \\
            \\[mixins.loud]
            \\env = { LOUD = "from-main" }
            \\
            \\[tasks.all]
            \\cmd = "echo $LOUD $QUIET {{place}} {{more}}"
            \\mixins = ["quiet"]
            \\deps = ["hello", "db.seed"]
            \\concurrency_group = "few"
            \\
            \\[tasks.two]
            \\cmd = "echo two-main"
            \\
            \\[settings]
            \\jobs = 2
            \\
            \\[profiles.night]
            \\env = { STAGE = "night" }
            \\
        },
        .{
            "ci/tasks.toml",
            \\include = ["../c.toml"]
            \\
            \\[vars]
            \\place = "ci"
            \\more = "of-ci"
            \\
            \\[mixins.quiet]
            \\env = { QUIET = "quiet-from-ci" }
            \\mixins = ["loud"]
            \\
            \\[tasks.hello]
            \\template = "greet"
            \\params = { who = "ci" }
            \\
            \\[tasks.db]
            \\env = { DB = "db-from-ci" }
            \\
            \\[tasks.db.seed]
            \\cmd = "echo seed-$DB-$STAGE"
            \\
            \\[tasks.two]
            \\cmd = "echo two-ci"
            \\
            \\[tasks.three]
            \\cmd = "echo three-ci"
            \\
            \\[concurrency_groups.few]
            \\max_workers = 1
            \\
            \\[settings]
            \\default_profile = "night"
            \\
            \\[workflows.release]
            \\description = "Of ci"
            \\stages = [{ name = "one", tasks = ["two"] }]
            \\
        },
        .{
            "b.toml",
            \\include = ["c.toml"]
            \\
            \\[tasks.three]
            \\cmd = "echo three-b"
            \\
            \\[tasks.four]
            \\cmd = "echo four-b"
            \\
        },
        .{
            "c.toml",
            \\[tasks.four]
            \\cmd = "echo four-c"
            \\
            \\[tasks.five]
            \\cmd = "echo five-c"
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "list", "--source" }, .stdout =
        \\Tasks:
        \\  [a] → all
        \\  [d] → db.seed              [ci/tasks.toml]
        \\  [fi] → five                 [c.toml]
        \\  [fo] → four                 [b.toml]
        \\  [h] → hello                [ci/tasks.toml]
        \\  [th] → three                [ci/tasks.toml]
        \\  [tw] → two
        \\
        \\Workflows:
        \\  → release              Of ci (1 stages)
        \\
        },
        .{ .args = &.{ "validate", "--show-includes" }, .stdout =
        \\b.toml: 1 task
        \\c.toml: 1 task
        \\ci/tasks.toml: 3 tasks
        \\zr.toml: 2 tasks
        \\
        },
        .{ .args = &.{ "run", "all", "-j", "1" }, .stdout =
        \\seed-db-from-ci-night
        \\greet-ci
        \\from-main quiet-from-ci main of-ci
        \\✓ db.seed (Nms)
        \\✓ hello (Nms)
        \\✓ all (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "two,three,four,five", "-j", "1" }, .stdout =
        \\Running 4 task(s):
        \\  - two
        \\  - three
        \\  - four
        \\  - five
        \\
        \\two-main
        \\three-ci
        \\four-b
        \\five-c
        \\✓ two (Nms)
        \\✓ three (Nms)
        \\✓ four (Nms)
        \\✓ five (Nms)
        \\4 tasks  v 4 passed  (Nms)
        \\
        },
        .{ .args = &.{ "list", "--profiles" }, .stdout = "night\n" },
    });
}

// `[imports]` is the older way to write it.
test "other files that are not there, or that lead back" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[imports]
            \\files = ["more/tasks.toml"]
            \\
            \\[tasks.a]
            \\cmd = "echo a"
            \\
        },
        .{
            "more/tasks.toml",
            \\[tasks.b]
            \\cmd = "echo b"
            \\
        },
        .{ "none.toml", "include = [\"more/none.toml\"]\n" },
        .{ "deep.toml", "include = [\"more/deep.toml\"]\n" },
        .{ "more/deep.toml", "include = [\"none.toml\"]\n" },
        .{ "circle.toml", "include = [\"more/circle.toml\"]\n" },
        .{ "more/circle.toml", "include = [\"third.toml\"]\n" },
        .{ "more/third.toml", "include = [\"../circle.toml\"]\n" },
        .{ "below.toml", "include = [\"more/below.toml\"]\n" },
        .{ "more/below.toml", "include = [\"below.toml\"]\n" },
        .{ "self.toml", "include = [\"self.toml\"]\n" },
        .{ "wrong.toml", "include = [\"more/wrong.toml\"]\n" },
        .{
            "more/wrong.toml",
            \\[tasks.b]
            \\cmd = 3
            \\
        },
        .{ "list.toml", "include = \"more/tasks.toml\"\n" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "b" }, .stdout =
        \\b
        \\✓ b (Nms)
        \\
        },
        .{ .args = &.{ "--config", "none.toml", "list" }, .code = 1, .stderr =
        \\error: none.toml: cannot include "more/none.toml": FileNotFound
        \\✗ Config: Failed to load none.toml: IncludeNotRead
        \\
        },
        .{ .args = &.{ "--config", "deep.toml", "list" }, .code = 1, .stderr =
        \\error: more/deep.toml: cannot include "none.toml": FileNotFound
        \\✗ Config: Failed to load deep.toml: IncludeNotRead
        \\
        },
        .{
            .args = &.{ "--config", "circle.toml", "list" },
            .code = 1,
            .stderr = "error: circle.toml: the file includes itself: circle.toml → " ++
                "more/circle.toml → more/third.toml → circle.toml\n" ++
                "✗ Config: Failed to load circle.toml: CircularImport\n",
        },
        .{ .args = &.{ "--config", "self.toml", "list" }, .code = 1, .stderr =
        \\error: self.toml: the file includes itself: self.toml → self.toml
        \\✗ Config: Failed to load self.toml: CircularImport
        \\
        },
        .{ .args = &.{ "--config", "below.toml", "list" }, .code = 1, .stderr =
        \\error: more/below.toml: the file includes itself: more/below.toml → more/below.toml
        \\✗ Config: Failed to load below.toml: CircularImport
        \\
        },
        .{ .args = &.{ "--config", "wrong.toml", "list" }, .code = 1, .stderr =
        \\error: more/wrong.toml:2:1: tasks.b.cmd: expected string, found int
        \\✗ Config: Failed to load wrong.toml: TypeMismatch
        \\
        },
        .{ .args = &.{ "--config", "list.toml", "list" }, .code = 1, .stderr =
        \\error: list.toml:1:1: include: expected array, found string
        \\✗ Config: Failed to load list.toml: TypeMismatch
        \\
        },
    });
}

test "what a member has from its workspace" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[workspace]
            \\members = ["app", "lib"]
            \\
            \\[workspace.shared_tasks.lint]
            \\cmd = "echo lint in $(basename $PWD) $LEVEL"
            \\description = "Of all"
            \\mixins = ["strict"]
            \\tags = ["shared"]
            \\
            \\[workspace.shared_tasks.test]
            \\cmd = "echo test"
            \\deps = ["build", "lint"]
            \\timeout = "5s"
            \\env = { MODE = "shared" }
            \\
            \\[workspace.shared_tasks.check]
            \\template = "tool"
            \\params = { tool = "zig" }
            \\
            \\[templates.tool]
            \\params = ["tool"]
            \\cmd = "echo ${tool}"
            \\
            \\[mixins.strict]
            \\env = { LEVEL = "strict" }
            \\
            \\[tasks.root]
            \\cmd = "echo root"
            \\
        },
        .{
            "app/zr.toml",
            \\[tasks.build]
            \\cmd = "echo build app"
            \\
            \\[tasks.check]
            \\template = "tool"
            \\params = { tool = "own" }
            \\mixins = ["strict"]
            \\
        },
        .{
            "lib/zr.toml",
            \\[tasks.other]
            \\cmd = "echo other"
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "--config", "app/zr.toml", "list" }, .stdout =
        \\Tasks:
        \\  [b] → build
        \\  [c] → check
        \\  [l] → lint                 Of all (inherited)
        \\  [t] → test                 (inherited)
        \\
        },
        .{ .args = &.{ "--config", "app/zr.toml", "run", "test", "-j", "1" }, .stdout =
        \\build app
        \\lint in app strict
        \\test
        \\✓ build (Nms)
        \\✓ lint (Nms)
        \\✓ test (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
        .{ .args = &.{ "--config", "app/zr.toml", "show", "check" }, .stdout =
        \\[tasks.check]
        \\cmd = "echo own"
        \\env = { LEVEL = "strict" }
        \\template = "tool"
        \\params = { tool = "own" }
        \\mixins = ["strict"]
        \\
        },
        .{ .args = &.{ "--config", "app/zr.toml", "show", "test" }, .stdout =
        \\[tasks.test]
        \\cmd = "echo test"
        \\deps = ["build", "lint"]
        \\env = { MODE = "shared" }
        \\timeout_ms = 5000
        \\
        },
        .{ .args = &.{ "--config", "lib/zr.toml", "list", "--group-by-tags" }, .stdout =
        \\Tasks (grouped by tags):
        \\
        \\  [shared]
        \\    [l] → lint                 Of all (inherited)
        \\
        \\  [untagged]
        \\    [c] → check                (inherited)
        \\    [o] → other
        \\    [t] → test                 (inherited)
        \\
        },
        .{ .args = &.{ "--config", "lib/zr.toml", "run", "test" }, .code = 1, .stderr =
        \\✗ run: task 'test' needs 'build', which was not found
        \\
        \\  Hint: Run 'zr list' to see the tasks
        \\
        },
        .{ .args = &.{ "--config", "lib/zr.toml", "run", "check" }, .stdout =
        \\zig
        \\✓ check (Nms)
        \\
        },
        .{ .args = &.{"list"}, .stdout =
        \\Tasks:
        \\  [r] → root
        \\
        },
        .{ .args = &.{ "workspace", "run", "lint" }, .stdout =
        \\
        \\── app ──
        \\lint in app strict
        \\  ✓ app
        \\
        \\── lib ──
        \\lint in lib strict
        \\  ✓ lib
        \\
        \\✓ All 2 member(s) succeeded
        \\
        },
    });
}

// `members` can name a folder beside it. Only `zr workspace run` has the shared tasks there then.
test "a member beside its workspace" {
    var folder: Folder = try .init(&.{
        .{
            "all/zr.toml",
            \\[workspace]
            \\members = ["../beside"]
            \\
            \\[workspace.shared_tasks.lint]
            \\cmd = "echo lint $LEVEL"
            \\mixins = ["strict"]
            \\
            \\[mixins.strict]
            \\env = { LEVEL = "strict" }
            \\
        },
        .{
            "beside/zr.toml",
            \\[tasks.a]
            \\cmd = "echo a"
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "--config", "all/zr.toml", "workspace", "run", "lint" }, .stdout =
        \\
        \\── ../beside ──
        \\lint strict
        \\  ✓ ../beside
        \\
        \\✓ All 1 member(s) succeeded
        \\
        },
        .{ .args = &.{ "--config", "beside/zr.toml", "list" }, .stdout =
        \\Tasks:
        \\  → a
        \\
        },
    });
}
