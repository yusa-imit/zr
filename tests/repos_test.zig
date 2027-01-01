//! `zr repo run`: a task in several repositories, which a zr-repos.toml names.

const io = @import("std").testing.io;
const Folder = @import("folder.zig").Folder;

test "a task in all repositories, in the order in which they need each other" {
    var folder: Folder = try .init(&.{
        .{
            "zr-repos.toml",
            \\[repos.app]
            \\url = "none"
            \\path = "code/app"
            \\tags = ["service", "zig"]
            \\[repos.lib]
            \\url = "none"
            \\path = "code/lib"
            \\tags = ["lib"]
            \\[repos.docs]
            \\url = "none"
            \\path = "code/docs"
            \\[deps]
            \\app = ["lib"]
            \\
        },
        .{
            "code/app/zr.toml",
            \\[tasks.gen]
            \\cmd = "echo generates"
            \\[tasks.build]
            \\cmd = "echo builds the app; ls"
            \\deps = ["gen"]
            \\[tasks.much]
            \\cmd = "head -c 300000 /dev/zero; echo at the end"
            \\silent = true
            \\[tasks.bad]
            \\cmd = "echo why it failed; exit 3"
            \\[tasks.one]
            \\cmd = "mkdir lock || exit 1; sleep 0.1; rmdir lock"
            \\[tasks.other]
            \\cmd = "mkdir lock || exit 1; sleep 0.1; rmdir lock"
            \\[tasks.both]
            \\deps = ["one", "other"]
            \\
        },
        .{
            "code/lib/zr.toml",
            \\[tasks.build]
            \\cmd = "echo builds the lib"
            \\
        },
        .{
            "code/docs/zr.toml",
            \\[tasks.spell]
            \\cmd = "echo spells"
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "repo", "run", "build" }, .stdout =
        \\
        \\── lib ──
        \\builds the lib
        \\  ✓ lib
        \\
        \\── app ──
        \\generates
        \\builds the app
        \\zr.toml
        \\  ✓ app
        \\
        \\  (1 repository without the task 'build')
        \\✓ 2 repositories succeeded
        \\
        },
        .{ .args = &.{ "repo", "run", "build", "--dry-run" }, .stdout =
        \\
        \\── lib (dry-run) ──
        \\  Level 0: build
        \\
        \\── app (dry-run) ──
        \\  Level 0: gen
        \\  Level 1: build
        \\
        \\  (1 repository without the task 'build')
        \\
        },
        .{ .args = &.{ "-n", "repo", "run", "build" }, .stdout =
        \\
        \\── lib (dry-run) ──
        \\  Level 0: build
        \\
        \\── app (dry-run) ──
        \\  Level 0: gen
        \\  Level 1: build
        \\
        \\  (1 repository without the task 'build')
        \\
        },
        .{ .args = &.{ "repo", "run", "spell" }, .stdout =
        \\
        \\── docs ──
        \\spells
        \\  ✓ docs
        \\
        \\  (2 repositories without the task 'spell')
        \\✓ 1 repository succeeded
        \\
        },
        .{
            .args = &.{ "repo", "run", "nobody" },
            .code = 1,
            .stderr = "✗ no repository has the task 'nobody'\n",
        },
        .{
            .args = &.{ "repo", "run", "bad" },
            .code = 1,
            .stdout =
            \\
            \\── app ──
            \\why it failed
            \\
            \\  (2 repositories without the task 'bad')
            \\
            ,
            .stderr =
            \\  ✗ app: task failed
            \\✗ one or more repositories failed
            \\
            ,
        },
        .{ .args = &.{ "repo", "run", "much" }, .stdout =
        \\
        \\── app ──
        \\  ✓ app
        \\
        \\  (2 repositories without the task 'much')
        \\✓ 1 repository succeeded
        \\
        },
        .{ .args = &.{ "repo", "run", "both", "--jobs", "1" }, .stdout =
        \\
        \\── app ──
        \\  ✓ app
        \\
        \\  (2 repositories without the task 'both')
        \\✓ 1 repository succeeded
        \\
        },
        .{ .args = &.{ "-j1", "repo", "run", "both" }, .stdout =
        \\
        \\── app ──
        \\  ✓ app
        \\
        \\  (2 repositories without the task 'both')
        \\✓ 1 repository succeeded
        \\
        },
        .{ .args = &.{ "repo", "run", "build", "--tags=lib,other" }, .stdout =
        \\
        \\── lib ──
        \\builds the lib
        \\  ✓ lib
        \\
        \\✓ 1 repository succeeded
        \\
        },
        .{ .args = &.{ "repo", "run", "build", "--repos=app" }, .stdout =
        \\
        \\── app ──
        \\generates
        \\builds the app
        \\zr.toml
        \\  ✓ app
        \\
        \\✓ 1 repository succeeded
        \\
        },
        .{ .args = &.{ "repo", "run", "build", "--repos", "app,lib", "--tags", "zig" }, .stdout =
        \\
        \\── app ──
        \\generates
        \\builds the app
        \\zr.toml
        \\  ✓ app
        \\
        \\✓ 1 repository succeeded
        \\
        },
        .{
            .args = &.{ "repo", "run", "build", "--repos=lib,typo" },
            .code = 1,
            .stderr = "✗ There is no repository called \"typo\"\n",
        },
        .{
            .args = &.{ "repo", "run", "build", "--tags=typo" },
            .code = 1,
            .stderr = "✗ No repository has the tags \"typo\"\n",
        },
        .{ .args = &.{ "repo", "run", "build", "--nonsense" }, .code = 1, .stderr =
        \\✗ repo run: there is no option --nonsense
        \\
        \\  Hint: zr repo run --help
        \\
        },
        .{ .args = &.{ "repo", "run" }, .code = 1, .stderr =
        \\✗ repo run: missing task name
        \\
        \\  Hint: zr repo run --help
        \\
        },
        .{ .args = &.{ "repo", "run", "build" }, .folder = "code/app", .stdout =
        \\
        \\── lib ──
        \\builds the lib
        \\  ✓ lib
        \\
        \\── app ──
        \\generates
        \\builds the app
        \\zr.toml
        \\  ✓ app
        \\
        \\  (1 repository without the task 'build')
        \\✓ 2 repositories succeeded
        \\
        },
        .{
            .args = &.{ "repo", "run", "build", "--config", "../zr-repos.toml" },
            .folder = "code",
            .stdout =
            \\
            \\── lib ──
            \\builds the lib
            \\  ✓ lib
            \\
            \\── app ──
            \\generates
            \\builds the app
            \\zr.toml
            \\  ✓ app
            \\
            \\  (1 repository without the task 'build')
            \\✓ 2 repositories succeeded
            \\
            ,
        },
    });
    try folder.tmp.dir.deleteTree(io, "code/lib");
    try folder.expectAll(&.{
        .{
            .args = &.{ "repo", "run", "build" },
            .code = 1,
            .stdout =
            \\
            \\── app ──
            \\generates
            \\builds the app
            \\zr.toml
            \\  ✓ app
            \\
            \\  (1 repository without the task 'build')
            \\
            ,
            .stderr =
            \\✗ lib: there is no code/lib/zr.toml
            \\
            \\  Hint: zr repo sync --clone-missing
            \\✗ one or more repositories failed
            \\
            ,
        },
        .{
            .args = &.{ "repo", "run", "build", "--repos=lib", "--affected", "HEAD" },
            .code = 1,
            .stdout = "\n",
            .stderr =
            \\✗ lib: there is no code/lib/zr.toml
            \\
            \\  Hint: zr repo sync --clone-missing
            \\✗ one or more repositories failed
            \\
            ,
        },
    });
}

test "only where something has changed" {
    var folder: Folder = try .init(&.{
        .{
            "zr-repos.toml",
            \\[repos.a]
            \\url = "none"
            \\path = "a"
            \\[repos.b]
            \\url = "none"
            \\path = "b"
            \\
        },
        .{
            "a.toml",
            \\[repos.a]
            \\url = "none"
            \\path = "a"
            \\
        },
        .{
            "a/zr.toml",
            \\[tasks.build]
            \\cmd = "echo a"
            \\
        },
        .{
            "b/zr.toml",
            \\[tasks.build]
            \\cmd = "echo b"
            \\
        },
    });
    defer folder.deinit();
    try folder.commit("a");
    try folder.commit("b");
    try folder.expectAll(&.{
        .{
            .args = &.{ "repo", "run", "build", "--affected", "HEAD" },
            .stdout = "No repository has changed\n",
        },
    });
    try folder.write("a/new", "\n");
    try folder.expectAll(&.{
        .{ .args = &.{ "repo", "run", "build", "--affected", "HEAD" }, .stdout =
        \\
        \\── a ──
        \\a
        \\  ✓ a
        \\
        \\✓ 1 repository succeeded
        \\
        },
        .{ .args = &.{ "repo", "run", "build", "--affected=HEAD" }, .stdout =
        \\
        \\── a ──
        \\a
        \\  ✓ a
        \\
        \\✓ 1 repository succeeded
        \\
        },
        .{ .args = &.{ "repo", "run", "--affected", "HEAD", "build" }, .stdout =
        \\
        \\── a ──
        \\a
        \\  ✓ a
        \\
        \\✓ 1 repository succeeded
        \\
        },
        .{ .args = &.{ "--affected", "HEAD", "repo", "run", "build" }, .stdout =
        \\
        \\── a ──
        \\a
        \\  ✓ a
        \\
        \\✓ 1 repository succeeded
        \\
        },
        .{ .args = &.{ "repo", "run", "build", "--affected", "HEAD", "-n" }, .stdout =
        \\
        \\── a (dry-run) ──
        \\  Level 0: build
        \\
        },
        // Without a base it is `origin/main`, and the next option is not taken for one.
        .{ .args = &.{ "repo", "run", "build", "--affected", "--dry-run" }, .code = 1, .stderr =
        \\✗ a: can't tell what has changed since origin/main
        \\
        \\  Hint: Is this a repository of git, and is origin/main a commit or a branch in it?
        \\
        },
    });
    try folder.tmp.dir.createDirPath(io, "a/.git/refs/remotes/origin");
    try folder.tmp.dir.createDirPath(io, "b/.git/refs/remotes/origin");
    try folder.write("a/.git/refs/remotes/origin/main", "ref: refs/heads/main\n");
    try folder.write("b/.git/refs/remotes/origin/main", "ref: refs/heads/main\n");
    try folder.expectAll(&.{
        .{ .args = &.{ "repo", "run", "build", "--affected", "--dry-run" }, .stdout =
        \\
        \\── a (dry-run) ──
        \\  Level 0: build
        \\
        },
        .{
            .args = &.{ "repo", "run", "build", "--affected", "--repos", "b", "-n" },
            .stdout = "No repository has changed\n",
        },
        .{ .args = &.{ "repo", "run", "build", "--config", "a.toml" }, .stdout =
        \\
        \\── a ──
        \\a
        \\  ✓ a
        \\
        \\✓ 1 repository succeeded
        \\
        },
        .{ .args = &.{ "repo", "status" }, .code = 1, .stdout =
        \\
        \\Repository Status:
        \\
        \\  ⚠ a                    main 1 untracked
        \\  ✓ b                    main
        \\
        \\
        },
        .{ .args = &.{ "repo", "status", "--format", "json" }, .code = 1, .stdout =
        \\{
        \\  "repositories": [
        \\    {
        \\      "name": "a",
        \\      "path": "a",
        \\      "state": "changed",
        \\      "problem": null,
        \\      "branch": "main",
        \\      "ahead": 0,
        \\      "behind": 0,
        \\      "modified": 0,
        \\      "untracked": 1
        \\    },
        \\    {
        \\      "name": "b",
        \\      "path": "b",
        \\      "state": "clean",
        \\      "problem": null,
        \\      "branch": "main",
        \\      "ahead": 0,
        \\      "behind": 0,
        \\      "modified": 0,
        \\      "untracked": 0
        \\    }
        \\  ]
        \\}
        \\
        },
        .{ .args = &.{ "repo", "status", "--repos", "a" }, .code = 1, .stderr =
        \\✗ repo status: there is no option --repos
        \\
        \\  Hint: zr repo status --help
        \\
        },
        .{ .args = &.{ "repo", "sync", "--dry-run" }, .code = 1, .stderr =
        \\✗ repo: this command has no preview for --dry-run, so nothing was run or changed
        \\
        \\  Hint: Run it without --dry-run to do it for real
        \\
        },
    });
}

test "files that name no repositories, or wrong ones" {
    var folder: Folder = try .init(&.{
        .{ "empty.toml", "# nothing\n" },
        .{
            "circle.toml",
            \\[repos.a]
            \\url = "none"
            \\path = "a"
            \\[repos.b]
            \\url = "none"
            \\path = "b"
            \\[deps]
            \\a = ["b"]
            \\b = ["a"]
            \\
        },
        .{
            "typo.toml",
            \\[repos.a]
            \\url = "none"
            \\path = "a"
            \\[deps]
            \\a = ["typo"]
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "repo", "run", "build" }, .code = 1, .stderr =
        \\✗ repo: zr-repos.toml not found
        \\
        \\  Hint: It has a section [repos.NAME] for each repository
        \\
        },
        .{ .args = &.{ "repo", "sync" }, .code = 1, .stderr =
        \\✗ repo: zr-repos.toml not found
        \\
        \\  Hint: It has a section [repos.NAME] for each repository
        \\
        },
        .{ .args = &.{ "repo", "status" }, .code = 1, .stderr =
        \\✗ repo: zr-repos.toml not found
        \\
        \\  Hint: It has a section [repos.NAME] for each repository
        \\
        },
        .{ .args = &.{ "repo", "graph" }, .code = 1, .stderr =
        \\✗ repo: zr-repos.toml not found
        \\
        \\  Hint: It has a section [repos.NAME] for each repository
        \\
        },
        .{ .args = &.{"repo"}, .stdout =
        \\Usage: zr repo <command> [options]
        \\
        \\Several repositories, which a zr-repos.toml names.
        \\
        \\  sync      Clone those that are missing, and pull the others
        \\  status    Show the state of all of them
        \\  graph     Show how they depend on each other
        \\  run       Run a task in all of them
        \\
        \\`zr repo <command> --help` tells more about one.
        \\
        },
        .{ .args = &.{ "repo", "info" }, .code = 1, .stderr =
        \\✗ repo: unknown subcommand 'info'
        \\
        \\  Hint: sync, status, graph or run
        \\
        },
        .{
            .args = &.{ "repo", "run", "build", "--config", "circle.toml" },
            .code = 1,
            .stderr = "✗ Repositories depend on each other: a → b → a\n",
        },
        .{
            .args = &.{ "repo", "graph", "--config", "circle.toml" },
            .code = 1,
            .stderr = "✗ Repositories depend on each other: a → b → a\n",
        },
        .{ .args = &.{ "repo", "run", "build", "--config", "typo.toml" }, .code = 1, .stderr =
        \\error: typo.toml: deps: a = ["typo"]: both have to be in repos
        \\✗ Failed to load typo.toml: UnknownRepository
        \\
        },
        .{ .args = &.{ "repo", "status", "--config", "typo.toml" }, .code = 1, .stderr =
        \\error: typo.toml: deps: a = ["typo"]: both have to be in repos
        \\✗ Failed to load typo.toml: UnknownRepository
        \\
        },
        .{ .args = &.{ "repo", "sync", "--config", "empty.toml" }, .code = 1, .stderr =
        \\✗ repo: empty.toml names no repository
        \\
        \\  Hint: It has a section [repos.NAME] for each repository
        \\
        },
        .{ .args = &.{ "repo", "status", "--config", "empty.toml" }, .code = 1, .stderr =
        \\✗ repo: empty.toml names no repository
        \\
        \\  Hint: It has a section [repos.NAME] for each repository
        \\
        },
        .{ .args = &.{ "repo", "run", "build", "--config", "empty.toml" }, .code = 1, .stderr =
        \\✗ repo: empty.toml names no repository
        \\
        \\  Hint: It has a section [repos.NAME] for each repository
        \\
        },
    });
}
