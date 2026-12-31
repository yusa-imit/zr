//! `zr run`: what it runs, in which order, and what it says about that.

const std = @import("std");
const Folder = @import("folder.zig").Folder;
const expectAll = @import("folder.zig").expectAll;
const helpers = @import("helpers.zig");

const gpa = std.testing.allocator;

const Text = []const u8;
const LONG: Text = &@as([300]u8, @splat('a'));

test "one task" {
    const settings =
        \\[tasks.hello]
        \\cmd = "echo hello"
        \\
        \\[tasks.lines]
        \\cmd = "echo 'one & two' && echo \"$NAME\" | cat; echo three"
        \\env = { NAME = "a=b;c" }
        \\
        \\[tasks.nothing]
        \\cmd = ""
        \\
        \\[tasks."@!#$"]
        \\cmd = "echo special"
        \\
        \\[tasks.fails]
        \\cmd = "echo why; exit 3"
        \\
        \\[tasks.may-fail]
        \\cmd = "exit 3"
        \\allow_failure = true
        \\
        \\[tasks.again]
        \\cmd = "echo try; exit 1"
        \\retry = { max = 2 }
        \\
        \\[tasks.slow]
        \\cmd = "sleep 10"
        \\timeout = "100ms"
        \\
        \\[tasks.elsewhere]
        \\cmd = "echo never"
        \\condition = "platform == 'nowhere'"
        \\
        \\[tasks.changes]
        \\cmd = "echo '[tasks.new]' >> zr.toml; echo 'cmd = \"echo new\"' >> zr.toml"
        \\
    ;
    const hello = "hello\n✓ hello (Nms)\n";
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "hello" }, .stdout = hello },
        .{ .args = &.{ "run", "hello", "--no-color" }, .stdout = hello },
        .{ .args = &.{ "run", "hello", "--jobs=9999" }, .stdout = hello },
        .{ .args = &.{ "run", "hello", "--quiet" }, .stdout = "hello\n" },
        .{ .args = &.{ "run", "hello", "--quiet", "--verbose" }, .stdout = "hello\n" },
        .{ .args = &.{ "run", "hello", "--verbose" }, .stdout = "[verbose mode]\n" ++ hello },
        .{ .args = &.{ "run", "lines" }, .stdout =
        \\one & two
        \\a=b;c
        \\three
        \\✓ lines (Nms)
        \\
        },
        .{ .args = &.{ "run", "nothing" }, .stdout = "✓ nothing (Nms)\n" },
        .{ .args = &.{ "run", "@!#$" }, .stdout = "special\n✓ @!#$ (Nms)\n" },
        .{
            .args = &.{ "run", "fails" },
            .code = 1,
            .stdout = "why\n",
            .stderr = "✗ fails (exit: 3)\n",
        },
        .{ .args = &.{ "run", "may-fail" }, .stderr = "✗ may-fail (exit: 3)\n" },
        .{
            .args = &.{ "run", "again" },
            .code = 1,
            .stdout = "try\ntry\ntry\n",
            .stderr = "✗ again (exit: 1)\n",
        },
        .{ .args = &.{ "run", "slow" }, .code = 1, .stderr =
        \\✗ [slow]: stopped after its timeout of Nms
        \\✗ slow (exit: 124)
        \\
        },
        .{
            .args = &.{ "run", "elsewhere" },
            .stdout = "- elsewhere (its condition is false)\n",
        },
        .{ .args = &.{ "run", "changes" }, .stdout = "✓ changes (Nms)\n" },
        .{ .args = &.{ "run", "new" }, .stdout = "new\n✓ new (Nms)\n" },
        .{
            .args = &.{ "--format=json", "run", "hello" },
            .stdout = "{\"success\":true,\"elapsed_ms\":N,\"tasks\":[{\"name\":\"hello\"," ++
                "\"success\":true,\"exit_code\":0,\"duration_ms\":N,\"skipped\":false}]}\n",
            .stderr = "hello\n",
        },
    });
}

test "a task with others before it" {
    const settings =
        \\[tasks.a]
        \\cmd = "echo a"
        \\
        \\[tasks.b_1]
        \\cmd = "echo b"
        \\deps = ["a"]
        \\
        \\[tasks.early]
        \\cmd = "echo early"
        \\deps = []
        \\
        \\[tasks.c-2]
        \\cmd = "echo c"
        \\deps = ["b_1", "a"]
        \\deps_serial = ["early", "a"]
        \\deps_optional = ["a", "missing"]
        \\deps_if = [
        \\  { task = "never", condition = "platform == 'nowhere'" },
        \\  { task = "always", condition = "platform != 'nowhere'" },
        \\]
        \\
        \\[tasks.never]
        \\cmd = "echo never"
        \\
        \\[tasks.always]
        \\cmd = "echo always"
        \\
        \\[tasks.fails]
        \\cmd = "exit 3"
        \\
        \\[tasks.may-fail]
        \\cmd = "exit 3"
        \\allow_failure = true
        \\
        \\[tasks.after-failure]
        \\cmd = "echo never"
        \\deps = ["fails"]
        \\
        \\[tasks.after-allowed]
        \\cmd = "echo after"
        \\deps = ["may-fail"]
        \\
        \\[tasks.one]
        \\cmd = "echo never"
        \\deps_serial = ["other"]
        \\
        \\[tasks.other]
        \\cmd = "echo never"
        \\deps = ["one"]
        \\
        \\[tasks.self]
        \\cmd = "echo never"
        \\deps = ["self"]
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "c-2", "--jobs=1" }, .stdout =
        \\always
        \\early
        \\a
        \\b
        \\c
        \\✓ always (Nms)
        \\✓ early (Nms)
        \\✓ a (Nms)
        \\✓ b_1 (Nms)
        \\✓ c-2 (Nms)
        \\5 tasks  v 5 passed  (Nms)
        \\
        },
        .{
            .args = &.{ "run", "after-failure" },
            .code = 1,
            .stderr = "✗ fails (exit: 3)\n",
        },
        .{ .args = &.{ "run", "after-allowed" }, .stdout =
        \\after
        \\✓ after-allowed (Nms)
        \\2 tasks  v 1 passed  x 1 failed  (Nms)
        \\
        , .stderr = "✗ may-fail (exit: 3)\n" },
        .{ .args = &.{ "run", "one" }, .code = 1, .stderr =
        \\✗ run: circular dependency: one → other → one
        \\
        \\  Hint: Take one of these dependencies out
        \\
        },
        .{ .args = &.{ "run", "self" }, .code = 1, .stderr =
        \\✗ run: circular dependency: self → self
        \\
        \\  Hint: Take one of these dependencies out
        \\
        },
    });
}

test "a matrix, and the variables of a profile" {
    const settings =
        \\[tasks.build]
        \\cmd = "echo ${matrix.os}-${matrix.mode} for $STAGE"
        \\matrix = { os = ["linux", "mac"], mode = ["debug", "fast"] }
        \\
        \\[tasks.stage]
        \\cmd = "echo $STAGE $OTHER"
        \\env = { STAGE = "none", OTHER = "other" }
        \\
        \\[profiles.dev]
        \\env = { STAGE = "dev" }
        \\
        \\[profiles.live]
        \\env = { STAGE = "live=1" }
        \\
    ;
    try expectAll(settings, &.{
        .{ .args = &.{ "run", "build", "--jobs=1", "--profile", "dev" }, .stdout =
        \\linux-debug for dev
        \\mac-debug for dev
        \\linux-fast for dev
        \\mac-fast for dev
        \\Matrix task: build
        \\✓ build:mode=debug:os=linux (Nms)
        \\✓ build:mode=debug:os=mac (Nms)
        \\✓ build:mode=fast:os=linux (Nms)
        \\✓ build:mode=fast:os=mac (Nms)
        \\✓ build (Nms)
        \\5 tasks  v 5 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "stage" }, .stdout = "none other\n✓ stage (Nms)\n" },
        // The last one counts
        .{
            .args = &.{ "run", "stage", "--profile=dev", "--profile=live" },
            .stdout = "live=1 other\n✓ stage (Nms)\n",
        },
        .{
            .args = &.{ "--config=zr.toml", "run", "stage", "--profile=none" },
            .code = 1,
            .stderr =
            \\✗ profile: 'none' not found in zr.toml
            \\
            \\  Hint: Add [profiles.none] to your zr.toml
            \\
            ,
        },
    });
}

test "what can't be run" {
    var folder: Folder = try .init(&.{
        .{ "zr.toml", "[tasks.hello]\ncmd = \"echo hello\"\n" },
        .{ "open.toml", "[tasks.hello\ncmd = \"echo hello\"\n" },
    });
    defer folder.deinit();
    const no_jobs = "✗ --jobs: value must be >= 1 (use 1 for sequential execution)\n" ++
        "\n  Hint: zr --jobs 4 run <task>\n";
    const no_members = "✗ run: --affected is for workspaces and repositories\n" ++
        "\n  Hint: zr --affected origin/main workspace run <task>\n";
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "hallo" }, .code = 1, .stderr =
        \\✗ run: Task 'hallo' not found
        \\
        \\  Did you mean?
        \\    hello
        \\
        \\
        },
        .{
            .args = &.{ "run", LONG },
            .code = 1,
            .stderr = "✗ run: Task '" ++ LONG ++ "' not found\n\n" ++
                "  Hint: Run 'zr list' to see available tasks\n",
        },
        .{ .args = &.{ "run", "hello", "--jobs=0" }, .code = 1, .stderr = no_jobs },
        .{ .args = &.{ "run", "hello", "--jobs", "-1" }, .code = 1, .stderr = no_jobs },
        .{ .args = &.{ "--jobs", "x", "run", "hello" }, .code = 1, .stderr =
        \\✗ --jobs: invalid value — must be a positive integer
        \\
        \\  Hint: zr --jobs 4 run <task>
        \\
        },
        .{ .args = &.{ "run", "hello", "--format", "toml" }, .code = 1, .stderr =
        \\✗ --format: unknown format 'toml'
        \\
        \\  Hint: supported formats: text, json
        \\
        },
        .{ .args = &.{ "--config", "none.toml", "run", "hello" }, .code = 1, .stderr =
        \\✗ Config: none.toml not found
        \\
        \\  Hint: Run 'zr init' to create a new configuration file
        \\
        },
        .{ .args = &.{ "--config", "open.toml", "run", "hello" }, .code = 1, .stderr =
        \\error: open.toml:1:13: unexpected token
        \\✗ Config: Failed to load open.toml: UnexpectedToken
        \\
        },
        .{ .args = &.{ "run", "hello", "--affected=HEAD" }, .code = 1, .stderr = no_members },
        .{ .args = &.{ "--affected", "HEAD", "run", "hello" }, .code = 1, .stderr = no_members },
    });
}

test "tasks by the folder that they run in, which can have a space" {
    var folder: Folder = try .init(&.{
        .{
            "a b/zr.toml",
            \\[tasks.front]
            \\cmd = "basename \"$PWD\""
            \\cwd = "sub/front end"
            \\
            \\[tasks.back]
            \\cmd = "basename \"$PWD\""
            \\cwd = "back"
            \\
            \\[tasks.top]
            \\cmd = "basename \"$PWD\""
            \\
        },
        .{ "a b/sub/front end/x", "" },
        .{ "a b/back/x", "" },
    });
    defer folder.deinit();
    const config = "--config=a b/zr.toml";
    try folder.expectAll(&.{
        .{ .args = &.{ config, "run", "top" }, .stdout = "a b\n✓ top (Nms)\n" },
        .{ .args = &.{ config, "run", "--dir=sub", "*" }, .stdout =
        \\Selected 1 task(s):
        \\  - front
        \\
        \\front end
        \\✓ front (Nms)
        \\
        },
        .{ .args = &.{ config, "run", "--dir=/none", "*" }, .code = 1, .stderr =
        \\✗ run: No tasks match * --dir=/none
        \\
        \\  Hint: Run 'zr list' to see available tasks and their tags
        \\
        },
    });
}

test "a plan has the times of the runs before" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[tasks.build]
            \\cmd = "echo never"
            \\
            \\[tasks.new]
            \\cmd = "echo never"
            \\deps = ["build"]
            \\
        },
        .{
            ".zr_history",
            "1771430920\tbuild\tok\t5000\t1\t0\t0\t0\t\t\n" ++
                "1771430950\tbuild\tok\t6000\t1\t0\t0\t0\t\t\n" ++
                "1771430980\tbuild\tok\t7000\t1\t0\t0\t0\t\t\n",
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "new", "--dry-run" }, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  [?] → build  [~6.0s (avg), 5.0-7.0s range]
        \\  Level 1  [?] → new
        \\
        \\Estimated total time: → 6.0s
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "--dry-run", "--verbose", "run", "build" }, .stdout =
        \\[verbose mode]
        \\Dry run — execution plan:
        \\  Level 0  [?] → build  [~6.0s (avg), 5.0-7.0s range]
        \\
        \\Estimated total time: → 6.0s
        \\
        \\No tasks were executed.
        \\
        },
    });
}

test "a megabyte of output" {
    var folder: Folder = try .init(&.{
        .{ "zr.toml", "[tasks.count]\ncmd = \"seq 1 200000\"\n" },
    });
    defer folder.deinit();
    var expected: std.Io.Writer.Allocating = .init(gpa);
    defer expected.deinit();
    for (1..200_001) |number| try expected.writer.print("{d}\n", .{number});
    var result = try helpers.runZr(gpa, &.{ "run", "count" }, folder.path);
    defer result.deinit();
    const last = std.mem.findLast(u8, result.stdout, "✓").?;
    // Not `expectEqualStrings`, which would print all of it
    try std.testing.expect(std.mem.eql(u8, expected.written(), result.stdout[0..last]));
    try std.testing.expectEqual(0, result.exit_code);
}
