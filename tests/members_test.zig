//! The members of a workspace: which they are, in which order a task runs in them, and which of
//! them have changed.

const std = @import("std");
const Folder = @import("folder.zig").Folder;

const Text = []const u8;
const Texts = []const Text;

const Case = struct { args: Texts, code: u8 = 0, stdout: Text = "", stderr: Text = "" };

fn expectAll(folder: *Folder, cases: []const Case) !void {
    for (cases) |case| {
        try folder.expectAsking(case.args, "", case.code, case.stdout, case.stderr);
    }
}

fn build(comptime name: Text, comptime needs: Text) Text {
    return "[tasks.build]\ncmd = \"echo build " ++ name ++ "\"\n\n" ++
        "[workspace]\ndependencies = [" ++ needs ++ "]\n";
}

/// `app` needs `web`, which needs `core`.
fn makeWorkspace() !Folder {
    return .init(&.{
        .{
            "zr.toml",
            \\[workspace]
            \\members = ["libs/*", "app", "libs/core", "none/*"]
            \\ignore = ["libs/old", "libs/x*"]
            \\
            \\[tasks.top]
            \\cmd = "echo top"
            \\
        },
        .{ "app/zr.toml", comptime build("app", "\"libs/web\"") },
        .{ "libs/core/zr.toml", comptime build("core", "") },
        .{ "libs/old/zr.toml", comptime build("old", "") },
        .{ "libs/web/zr.toml", comptime build("web", "\"libs/core\", \"libs/typo\"") },
        .{ "libs/x1/zr.toml", comptime build("x1", "") },
        .{ "libs/docs/README.md", "" },
    });
}

test "the folders of the members" {
    var folder = try makeWorkspace();
    defer folder.deinit();
    try expectAll(&folder, &.{
        .{ .args = &.{ "workspace", "list" }, .stdout =
        \\Workspace Members (3):
        \\  app
        \\  libs/core
        \\  libs/web
        \\
        },
        .{ .args = &.{ "workspace", "list", "--format", "json" }, .stdout =
        \\{"members":[{"path":"app"},{"path":"libs/core"},{"path":"libs/web"}]}
        \\
        },
        .{ .args = &.{ "list", "--members" }, .stdout = "app\nlibs/core\nlibs/web\n" },
        .{ .args = &.{ "workspace", "list", "app" }, .code = 1, .stderr =
        \\✗ workspace list: unexpected argument 'app'
        \\
        \\  Hint: zr workspace list --help
        \\
        },
    });
}

test "a task runs first in the members that others need" {
    var folder = try makeWorkspace();
    defer folder.deinit();
    const all =
        \\
        \\── libs/core ──
        \\build core
        \\  ✓ libs/core
        \\
        \\── libs/web ──
        \\build web
        \\  ✓ libs/web
        \\
        \\── app ──
        \\build app
        \\  ✓ app
        \\
        \\✓ All 3 member(s) succeeded
        \\
    ;
    try expectAll(&folder, &.{
        .{ .args = &.{ "workspace", "run", "build" }, .stdout = all },
        .{ .args = &.{ "workspace", "run", "build", "--dry-run" }, .stdout =
        \\
        \\── libs/core (dry-run) ──
        \\  Level 0: build
        \\
        \\── libs/web (dry-run) ──
        \\  Level 0: build
        \\
        \\── app (dry-run) ──
        \\  Level 0: build
        \\
        \\✓ All 3 member(s) succeeded
        \\
        },
        .{ .args = &.{ "workspace", "run", "top" }, .code = 1, .stderr =
        \\✗ no member(s) define task 'top'
        \\
        },
        .{ .args = &.{ "workspace", "run", "build", "--jobs=0" }, .code = 1, .stderr =
        \\✗ --jobs: value must be >= 1 (use 1 for sequential execution)
        \\
        \\  Hint: zr --jobs 4 run <task>
        \\
        },
    });
    // Two that need each other run too.
    try folder.write("libs/core/zr.toml", comptime build("core", "\"libs/web\""));
    try expectAll(&folder, &.{.{ .args = &.{ "workspace", "run", "build" }, .stdout = all }});
}

test "a member that fails, one without the task and one that can't be read" {
    var folder: Folder = try .init(&.{
        .{ "zr.toml", "[workspace]\nmembers = [\"m/*\"]\n" },
        .{ "m/a/zr.toml", "[tasks.test]\ncmd = \"echo a; exit 3\"\n" },
        .{ "m/b/zr.toml", "[tasks.other]\ncmd = \"echo b\"\n" },
        .{ "m/c/zr.toml", "[tasks.test]\ncmd = \"echo $STAGE\"\nenv = { STAGE = \"dev\" }\n" ++
            "[profiles.prod]\nenv = { STAGE = \"prod\" }\n" },
    });
    defer folder.deinit();
    try expectAll(&folder, &.{
        .{ .args = &.{ "workspace", "run", "test" }, .code = 1, .stdout =
        \\
        \\── m/a ──
        \\a
        \\
        \\── m/c ──
        \\dev
        \\  ✓ m/c
        \\
        \\  (1 member(s) skipped — task 'test' not defined)
        \\
        , .stderr =
        \\  ✗ m/a: task failed
        \\✗ one or more member(s) failed
        \\
        },
        .{
            .args = &.{ "workspace", "run", "test", "--format=json" },
            .code = 1,
            .stdout = "{\"task\":\"test\",\"members\":[{\"path\":\"m/a\",\"success\":false}," ++
                "{\"path\":\"m/c\",\"success\":true}],\"ran\":2,\"skipped\":1,\"success\":false}\n",
            .stderr = "a\ndev\n",
        },
    });
    try folder.write("zr.toml", "[workspace]\nmembers = [\"m/c\", \"m/a\"]\n[profiles.prod]\n");
    try folder.write("m/a/zr.toml", "[tasks.test\n");
    const args: Texts = &.{ "--profile=prod", "workspace", "run", "test" };
    const stdout = "\n── m/c ──\nprod\n  ✓ m/c\n\n";
    try expectAll(&folder, &.{.{ .args = args, .code = 1, .stdout = stdout, .stderr =
        \\error: m/a/zr.toml:1:12: unexpected token
        \\✗ m/a: failed: UnexpectedToken
        \\✗ one or more member(s) failed
        \\
    }});
}

test "without members, and without a workspace" {
    var folder: Folder = try .init(&.{
        .{ "zr.toml", "[workspace]\nmembers = []\n" },
        .{ "alone.toml", "[tasks.build]\ncmd = \"echo build\"\n" },
    });
    defer folder.deinit();
    const missing =
        \\: no [workspace] section in alone.toml
        \\
        \\  Hint: Add [workspace] members = ["packages/*"] to your zr.toml
        \\
    ;
    try expectAll(&folder, &.{
        .{
            .args = &.{ "workspace", "list" },
            .stdout = "Workspace Members (0):\n" ++
                "  (no members found — check your glob patterns)\n",
        },
        .{ .args = &.{ "workspace", "list", "--format=json" }, .stdout = "{\"members\":[]}\n" },
        .{ .args = &.{ "workspace", "run", "build" }, .code = 1, .stderr =
        \\✗ workspace: no member directories found
        \\
        \\  Hint: Check your [workspace] members patterns
        \\
        },
        .{
            .args = &.{ "--config", "alone.toml", "workspace", "list" },
            .code = 1,
            .stderr = "✗ workspace" ++ missing,
        },
        .{
            .args = &.{ "--config", "alone.toml", "affected", "build" },
            .code = 1,
            .stderr = "✗ affected" ++ missing,
        },
        .{ .args = &.{ "workspace", "sync" }, .code = 1, .stderr =
        \\✗ workspace sync: zr-repos.toml not found
        \\
        \\  Hint: Create a zr-repos.toml file with a section [repos.NAME] for each
        \\
        },
        .{ .args = &.{ "workspace", "affected" }, .code = 1, .stderr =
        \\✗ workspace: unknown subcommand 'affected'
        \\
        \\  Hint: list, run or sync
        \\
        },
        .{ .args = &.{"affected"}, .code = 1, .stderr =
        \\✗ affected: missing task name
        \\
        \\  Hint: zr affected --help
        \\
        },
    });
}

test "the members that have changed" {
    var folder = try makeWorkspace();
    defer folder.deinit();
    try folder.commit();
    const nothing = "{\"task\":\"build\",\"members\":[]," ++
        "\"ran\":0,\"skipped\":0,\"success\":true}\n";
    try expectAll(&folder, &.{
        .{ .args = &.{ "affected", "--list" }, .stdout = "✓ No affected projects found\n" },
        .{
            .args = &.{ "affected", "--list", "--format=json" },
            .stdout = "{\"affected\":[]}\n",
        },
        .{
            .args = &.{ "affected", "build" },
            .stdout = "✓ No affected projects — nothing to run\n",
        },
        .{ .args = &.{ "affected", "build", "--format=json" }, .stdout = nothing },
        .{
            .args = &.{ "workspace", "run", "build", "--affected", "HEAD" },
            .stdout = "✓ No affected projects — nothing to run\n",
        },
        .{ .args = &.{ "affected", "--list", "--base=typo" }, .code = 1, .stderr =
        \\✗ affected: can't tell what has changed since typo: GitDiffFailed
        \\
        \\  Hint: Is this a repository of git, and is typo a commit or a branch in it?
        \\
        },
    });

    // One that git does not know yet, and one that belongs to no member.
    try folder.write("libs/web/new.txt", "");
    try folder.write("libs/docs/README.md", "text");
    const list: Texts = &.{ "affected", "--list", "--format=json" };
    const with_all =
        \\Affected projects (2):
        \\
        \\  • libs/web
        \\  • app
        \\
        \\── libs/web ──
        \\build web
        \\  ✓ libs/web
        \\
        \\── app ──
        \\build app
        \\  ✓ app
        \\
        \\✓ All 2 member(s) succeeded
        \\
    ;
    try expectAll(&folder, &.{
        .{ .args = list, .stdout = "{\"affected\":[\"libs/web\"]}\n" },
        .{
            .args = list ++ .{"--include-dependents"},
            .stdout = "{\"affected\":[\"libs/web\",\"app\"]}\n",
        },
        .{
            .args = list ++ .{"--include-dependencies"},
            .stdout = "{\"affected\":[\"libs/core\",\"libs/web\"]}\n",
        },
        .{ .args = list ++ .{"--exclude-self"}, .stdout = "{\"affected\":[\"app\"]}\n" },
        .{
            .args = list ++ .{ "--exclude-self", "--include-dependencies" },
            .stdout = "{\"affected\":[\"libs/core\",\"app\"]}\n",
        },
        .{ .args = &.{ "affected", "build", "--include-dependents" }, .stdout = with_all },
        .{ .args = &.{ "--affected", "HEAD", "workspace", "run", "build" }, .stdout = with_all },
        .{ .args = &.{ "affected", "build", "--exclude-self", "--dry-run" }, .stdout =
        \\Affected projects (1):
        \\
        \\  • app
        \\
        \\── app (dry-run) ──
        \\  Level 0: build
        \\
        \\✓ All 1 member(s) succeeded
        \\
        },
    });

    // What stands in the last commit does not count.
    try folder.commit();
    try expectAll(&folder, &.{.{ .args = list, .stdout = "{\"affected\":[]}\n" }});
}
