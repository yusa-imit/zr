//! `sources` and `generates`: a task that would only make again what is there does not run.

const Folder = @import("folder.zig").Folder;
const expectAll = @import("folder.zig").expectAll;

test "it runs if a source is newer than a file that it makes" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[tasks.build]
            \\cmd = "echo builds; touch a.out b.out"
            \\sources = ["src/**/*.c", "Makefile"]
            \\generates = ["a.out", "b.out"]
            \\
            \\# Sets the times of files: long ago, or years from now.
            \\[tasks.old]
            \\cmd = "touch -t 200001010000 {{file}}"
            \\params = [{ name = "file" }]
            \\[tasks.new]
            \\cmd = "touch -t 209001010000 {{file}}"
            \\params = [{ name = "file" }]
            \\
        },
        .{ "src/top.c", "" },
        .{ "src/a/b/deep.c", "" },
        .{ "src/a/b/deep.h", "" },
        .{ "Makefile", "" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "-q", "run", "old", "file=Makefile src/top.c src/a/b/deep.c" } },
        .{ .args = &.{ "run", "build", "--dry-run" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  → build
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "list", "build", "--status" }, .stdout =
        \\Tasks:
        \\  ✗ [b] → build
        \\
        },
        .{ .args = &.{ "run", "build" }, .stdout =
        \\builds
        \\✓ build (Nms)
        \\
        },
        .{ .args = &.{ "run", "build" }, .stdout = "- build (up to date)\n" },
        .{ .args = &.{ "run", "build", "--dry-run" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  - build (up to date)
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "list", "build", "--status" }, .stdout =
        \\Tasks:
        \\  ✓ [b] → build                 [~Nms (avg), N-Nms range]
        \\
        },
        // Each source counts, at any depth, and nothing else.
        .{ .args = &.{ "-q", "run", "new", "src/a/b/deep.h" } },
        .{ .args = &.{ "-q", "run", "build" } },
        .{ .args = &.{ "-q", "run", "new", "src/a/b/deep.c" } },
        .{ .args = &.{ "-q", "run", "build" }, .stdout = "builds\n" },
        .{ .args = &.{ "-q", "run", "build" }, .stdout = "builds\n" },
        .{ .args = &.{ "list", "build", "--status" }, .stdout =
        \\Tasks:
        \\  ✗ [b] → build                 [~Nms (avg), N-Nms range]
        \\
        },
        .{ .args = &.{ "-q", "run", "old", "src/a/b/deep.c" } },
        .{ .args = &.{ "-q", "run", "build" } },
        .{ .args = &.{ "-q", "run", "new", "Makefile" } },
        .{ .args = &.{ "-q", "run", "build" }, .stdout = "builds\n" },
        .{ .args = &.{ "-q", "run", "old", "Makefile" } },
        // So does each of the files that it makes.
        .{ .args = &.{ "-q", "run", "old", "b.out" } },
        .{ .args = &.{ "-q", "run", "build" }, .stdout = "builds\n" },
        .{ .args = &.{ "-q", "run", "build" } },
        .{ .args = &.{ "run", "build", "--force" }, .stdout =
        \\builds
        \\✓ build (Nms)
        \\
        },
        .{ .args = &.{ "run", "build", "--force", "--dry-run" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  → build  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        },
    });
}

test "files that are not there" {
    const settings =
        \\[tasks.none]
        \\cmd = "echo none; touch none.out"
        \\sources = ["gone.c"]
        \\generates = ["none.out"]
        \\
        \\[tasks.pattern]
        \\cmd = "echo pattern; touch pattern.out"
        \\sources = ["*.none"]
        \\generates = ["pattern.out"]
        \\
        \\[tasks.folder]
        \\cmd = "echo folder; mkdir -p dist/js; touch dist/js/a.js"
        \\sources = ["zr.toml"]
        \\generates = ["dist/js/*.js"]
        \\
        \\[tasks.clean]
        \\cmd = "rm -r dist"
        \\[tasks.old]
        \\cmd = "touch -t 200001010000 zr.toml"
        \\# A source that is not there may be a mistake, and the command can say so.
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "none" }, .stdout =
        \\none
        \\✓ none (Nms)
        \\
        },
        .{ .args = &.{ "run", "none" }, .stdout =
        \\none
        \\✓ none (Nms)
        \\
        },
        // But a pattern can well find nothing.
        .{ .args = &.{ "run", "pattern" }, .stdout =
        \\pattern
        \\✓ pattern (Nms)
        \\
        },
        .{ .args = &.{ "run", "pattern" }, .stdout = "- pattern (up to date)\n" },
        .{ .args = &.{ "-q", "run", "old" } },
        .{ .args = &.{ "run", "folder" }, .stdout =
        \\folder
        \\✓ folder (Nms)
        \\
        },
        .{ .args = &.{ "run", "folder" }, .stdout = "- folder (up to date)\n" },
        .{ .args = &.{ "list", "--status" }, .stdout =
        \\Tasks:
        \\  ? [c] → clean
        \\  ✓ [f] → folder                [~Nms (avg), N-Nms range]
        \\  ✗ [n] → none                  [~Nms (avg), N-Nms range]
        \\  ? [o] → old                   [~Nms (avg), N-Nms range]
        \\  ✓ [p] → pattern               [~Nms (avg), N-Nms range]
        \\
        },
        .{ .args = &.{ "-q", "run", "clean" } },
        .{ .args = &.{ "list", "--status" }, .stdout =
        \\Tasks:
        \\  ? [c] → clean                 [~Nms (avg), N-Nms range]
        \\  ✗ [f] → folder                [~Nms (avg), N-Nms range]
        \\  ✗ [n] → none                  [~Nms (avg), N-Nms range]
        \\  ? [o] → old                   [~Nms (avg), N-Nms range]
        \\  ✓ [p] → pattern               [~Nms (avg), N-Nms range]
        \\
        },
        .{ .args = &.{ "run", "folder" }, .stdout =
        \\folder
        \\✓ folder (Nms)
        \\
        },
    });
}

test "what tells nothing" {
    const settings =
        \\[tasks.plain]
        \\cmd = "echo plain"
        \\[tasks.only_sources]
        \\cmd = "echo only sources"
        \\sources = ["zr.toml"]
        \\[tasks.only_files]
        \\cmd = "echo only files; touch only.out"
        \\generates = ["only.out"]
        \\[tasks.all]
        \\deps = ["plain"]
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "plain" }, .stdout =
        \\plain
        \\✓ plain (Nms)
        \\
        },
        .{ .args = &.{ "run", "plain" }, .stdout =
        \\plain
        \\✓ plain (Nms)
        \\
        },
        .{ .args = &.{ "run", "only_sources" }, .stdout =
        \\only sources
        \\✓ only_sources (Nms)
        \\
        },
        .{ .args = &.{ "run", "only_sources" }, .stdout =
        \\only sources
        \\✓ only_sources (Nms)
        \\
        },
        .{ .args = &.{ "run", "only_files" }, .stdout =
        \\only files
        \\✓ only_files (Nms)
        \\
        },
        .{ .args = &.{ "run", "only_files" }, .stdout = "- only_files (up to date)\n" },
        .{ .args = &.{ "list", "--status" }, .stdout =
        \\Tasks:
        \\  ? [a] → all
        \\  ✓ [only_f] → only_files            [~Nms (avg), N-Nms range]
        \\  ? [only_s] → only_sources          [~Nms (avg), N-Nms range]
        \\  ? [p] → plain                 [~Nms (avg), N-Nms range]
        \\
        },
    });
}

// What a task before it has made can be newer in the same moment, so the task runs then.
test "tasks that need others" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[tasks.app]
            \\cmd = "echo app; touch app.out"
            \\deps = ["group"]
            \\sources = ["app.c"]
            \\generates = ["app.out"]
            \\
            \\[tasks.group]
            \\deps = ["lib"]
            \\
            \\[tasks.lib]
            \\cmd = "echo lib; touch lib.out"
            \\sources = ["lib.c"]
            \\generates = ["lib.out"]
            \\
            \\[tasks.always]
            \\cmd = "echo always"
            \\[tasks.after]
            \\cmd = "echo after; touch after.out"
            \\deps = ["always"]
            \\sources = ["app.c"]
            \\generates = ["after.out"]
            \\
            \\# Runs after `always` here, and does not need it.
            \\[tasks.serial]
            \\deps_serial = ["always", "lib"]
            \\
            \\[tasks.old]
            \\cmd = "touch -t 200001010000 app.c lib.c"
            \\[tasks.new]
            \\cmd = "touch -t 209001010000 {{file}}"
            \\params = [{ name = "file" }]
            \\
        },
        .{ "app.c", "" },
        .{ "lib.c", "" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "-q", "run", "old" } },
        .{ .args = &.{ "run", "app" }, .stdout =
        \\lib
        \\app
        \\✓ lib (Nms)
        \\✓ group (Nms)
        \\✓ app (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "app" }, .stdout =
        \\- lib (up to date)
        \\✓ group (Nms)
        \\- app (up to date)
        \\3 tasks  v 1 passed  - 2 skipped  (Nms)
        \\
        },
        .{ .args = &.{ "run", "app", "--dry-run" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  - lib (up to date)
        \\  Level 1  → group
        \\  Level 2  - app (up to date)
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "list", "--status" }, .stdout =
        \\Tasks:
        \\  ✗ [af] → after
        \\  ? [al] → always
        \\  ✓ [ap] → app                   [~Nms (avg), N-Nms range]
        \\  ? [g] → group
        \\  ✓ [l] → lib
        \\  ? [n] → new                  (file)
        \\  ? [o] → old                   [~Nms (avg), N-Nms range]
        \\  ? [s] → serial
        \\
        },
        .{ .args = &.{ "-q", "run", "new", "lib.c" } },
        .{ .args = &.{ "run", "app", "--dry-run" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  → lib
        \\  Level 1  → group
        \\  Level 2  → app  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "list", "a", "--status" }, .stdout =
        \\Tasks:
        \\  ✗ [af] → after
        \\  ? [al] → always
        \\  ✗ [ap] → app                   [~Nms (avg), N-Nms range]
        \\  ? [s] → serial
        \\
        },
        .{ .args = &.{ "explain", "app" }, .stdout =
        \\3 tasks for app:
        \\
        \\1. lib
        \\   cmd = "echo lib; touch lib.out"
        \\   sources = ["lib.c"]
        \\   generates = ["lib.out"]
        \\
        \\2. group
        \\   deps = ["lib"]
        \\
        \\3. app  [~Nms (avg), N-Nms range]
        \\   cmd = "echo app; touch app.out"
        \\   deps = ["group"]
        \\   sources = ["app.c"]
        \\   generates = ["app.out"]
        \\
        \\Estimated total time: → Nms
        \\
        },
        .{ .args = &.{ "run", "app" }, .stdout =
        \\lib
        \\app
        \\✓ lib (Nms)
        \\✓ group (Nms)
        \\✓ app (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
        .{ .args = &.{ "-q", "run", "old" } },
        .{ .args = &.{ "-q", "run", "new", "app.c" } },
        .{ .args = &.{ "run", "app" }, .stdout =
        \\app
        \\- lib (up to date)
        \\✓ group (Nms)
        \\✓ app (Nms)
        \\3 tasks  v 2 passed  - 1 skipped  (Nms)
        \\
        },
        .{ .args = &.{ "-q", "run", "old" } },
        .{ .args = &.{ "run", "after" }, .stdout =
        \\always
        \\after
        \\✓ always (Nms)
        \\✓ after (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "after", "--dry-run" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  → always
        \\  Level 1  → after  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "list", "after", "--status" }, .stdout =
        \\Tasks:
        \\  ✗ [af] → after                 [~Nms (avg), N-Nms range]
        \\
        },
        .{ .args = &.{ "run", "after" }, .stdout =
        \\always
        \\after
        \\✓ always (Nms)
        \\✓ after (Nms)
        \\2 tasks  v 2 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "serial", "--dry-run" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  → always
        \\  Level 1  - lib (up to date)
        \\  Level 2  → serial
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "run", "serial" }, .stdout =
        \\always
        \\✓ always (Nms)
        \\- lib (up to date)
        \\✓ serial (Nms)
        \\3 tasks  v 2 passed  - 1 skipped  (Nms)
        \\
        },
        .{
            .args = &.{ "list", "lib", "--status", "--json" },
            .stdout = "{\"tasks\":[{\"name\":\"lib\",\"cmd\":\"echo lib; touch lib.out\"," ++
                "\"description\":null,\"internal\":false,\"silent\":false," ++
                "\"priority\":0,\"source_file\":null,\"aliases\":[],\"tags\":[]," ++
                "\"deps_count\":0,\"estimate\":null,\"is_done\":true}],\"workflows\":[]}\n",
        },
    });
}

test "the folder of the task" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[tasks.build]
            \\cmd = "echo builds; touch a.out"
            \\cwd = "app"
            \\sources = ["src"]
            \\generates = ["a.out"]
            \\[tasks.old]
            \\cmd = "touch -t 200001010000 app/src/a/x.txt app/src/y"
            \\[tasks.new]
            \\cmd = "touch -t 209001010000 app/src/a/x.txt"
            \\
        },
        .{ "app/src/a/x.txt", "" },
        .{ "app/src/y", "" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "-q", "run", "old" } },
        .{ .args = &.{ "run", "build" }, .stdout =
        \\builds
        \\✓ build (Nms)
        \\
        },
        .{ .args = &.{ "run", "build" }, .stdout = "- build (up to date)\n" },
        .{ .args = &.{ "list", "build", "--status" }, .stdout =
        \\Tasks:
        \\  ✓ [b] → build                 [~Nms (avg), N-Nms range]
        \\
        },
        .{ .args = &.{ "-q", "run", "new" } },
        .{ .args = &.{ "run", "build" }, .stdout =
        \\builds
        \\✓ build (Nms)
        \\
        },
    });
}

test "a plan says what a run would leave out, and why" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[tasks.all]
            \\deps = ["lint", "ci", "local", "made", "last"]
            \\
            \\[tasks.lint]
            \\cmd = "echo lints {{how}}"
            \\params = [{ name = "how", default = "fast" }]
            \\sources = ["a.c"]
            \\cache = true
            \\
            \\[tasks.ci]
            \\cmd = "echo ci"
            \\condition = "env.KIND == 'ci'"
            \\[tasks.local]
            \\cmd = "echo local"
            \\skip_if = "env.KIND == 'ci'"
            \\[tasks.made]
            \\cmd = "echo made"
            \\generates = ["a.c"]
            \\condition = "env.KIND != 'ci'"
            \\[tasks.last]
            \\cmd = "echo last"
            \\skip_if = "tasks['lint'].success"
            \\deps = ["lint"]
            \\
            \\[workflows.w]
            \\stages = [{ name = "s", tasks = ["lint", "ci"] }]
            \\
        },
        .{ "a.c", "" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "all", "--dry-run" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [parallel]
        \\    - ci (its condition is false)
        \\    → lint
        \\    → local
        \\    - made (up to date)
        \\  Level 1  - last (its skip_if is true)
        \\  Level 2  → all
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "run", "all", "--dry-run" }, .env = &.{.{ "KIND", "ci" }}, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [parallel]
        \\    → ci
        \\    → lint
        \\    - local (its skip_if is true)
        \\    - made (its condition is false)
        \\  Level 1  - last (its skip_if is true)
        \\  Level 2  → all
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "run", "all", "-j", "1" }, .stdout =
        \\lints fast
        \\local
        \\- ci (its condition is false)
        \\✓ lint (Nms)
        \\✓ local (Nms)
        \\- made (up to date)
        \\- last (its skip_if is true)
        \\✓ all (Nms)
        \\6 tasks  v 3 passed  - 3 skipped  (Nms)
        \\
        },
        .{ .args = &.{ "run", "all", "--dry-run" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [parallel]
        \\    - ci (its condition is false)
        \\    - lint (from the cache)
        \\    → local
        \\    - made (up to date)
        \\  Level 1  - last (its skip_if is true)
        \\  Level 2  → all  [~Nms (avg), N-Nms range]
        \\
        \\Estimated total time: → Nms
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "run", "lint", "how=slow", "--dry-run" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  → lint
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "run", "lint", "--dry-run", "--force" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  → lint
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "list", "--status" }, .stdout =
        \\Tasks:
        \\  ? [a] → all                   [~Nms (avg), N-Nms range]
        \\  ? [c] → ci
        \\  ? [la] → last
        \\  ✓ [li] → lint                 (how=fast)
        \\  ? [lo] → local
        \\  ✓ [m] → made
        \\
        \\Workflows:
        \\  → w                    (1 stage)
        \\
        },
        .{ .args = &.{ "explain", "lint", "ci" }, .stdout =
        \\2 tasks for lint, ci:
        \\
        \\1. ci  (its condition is false)
        \\   cmd = "echo ci"
        \\   condition = "env.KIND == 'ci'"
        \\
        \\2. lint  (from the cache)
        \\   cmd = "echo lints {{how}}"
        \\   cache = true
        \\   sources = ["a.c"]
        \\   task_params = [{ name = "how", default = "fast" }]
        \\
        },
        .{
            .args = &.{ "explain", "lint", "ci", "local", "--json" },
            .stdout = "{\"tasks\":[{\"name\":\"ci\",\"cmd\":\"echo ci\",\"deps\":[]," ++
                "\"skipped\":\"condition\"},{\"name\":\"lint\"," ++
                "\"cmd\":\"echo lints {{how}}\",\"deps\":[],\"skipped\":\"cached\"}," ++
                "{\"name\":\"local\",\"cmd\":\"echo local\",\"deps\":[]}],\"total\":3}\n",
        },
        .{ .args = &.{ "workflow", "w", "--dry-run" }, .stdout =
        \\Dry run — workflow: w
        \\
        \\→ Stage: s
        \\  Level 0  [parallel]
        \\    - ci (its condition is false)
        \\    - lint (from the cache)
        \\
        \\No tasks were executed.
        \\
        },
    });
}

test "a circle" {
    const settings =
        \\[tasks.a]
        \\cmd = "true"
        \\deps = ["b"]
        \\generates = ["zr.toml"]
        \\[tasks.b]
        \\cmd = "true"
        \\deps = ["a"]
        \\generates = ["none"]
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "list", "--status" }, .stdout =
        \\Tasks:
        \\  ✓ → a
        \\  ✗ → b
        \\
        },
    });
}

test "in a workspace" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[workspace]
            \\members = ["a", "b"]
            \\
        },
        .{
            "a/zr.toml",
            \\[tasks.build]
            \\cmd = "echo builds; touch a.out"
            \\generates = ["a.out"]
            \\deps = ["code"]
            \\[tasks.code]
            \\condition = "env.KIND == 'a'"
            \\
        },
        .{
            "b/zr.toml",
            \\[tasks.build]
            \\cmd = "true"
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "workspace", "run", "build" }, .stdout =
        \\
        \\── a ──
        \\builds
        \\  ✓ a
        \\
        \\── b ──
        \\  ✓ b
        \\
        \\✓ All 2 member(s) succeeded
        \\
        },
        .{
            .args = &.{ "workspace", "run", "build", "--dry-run" },
            .env = &.{.{ "KIND", "a" }},
            .stdout =
            \\
            \\── a (dry-run) ──
            \\  Level 0: code
            \\  Level 1: build (up to date)
            \\
            \\── b (dry-run) ──
            \\  Level 0: build
            \\
            \\✓ All 2 member(s) succeeded
            \\
            ,
        },
    });
}
