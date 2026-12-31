//! `--dry-run` with the commands that have no preview, and with those that only read.

const Folder = @import("folder.zig").Folder;

const HOME: []const [2][]const u8 = &.{.{ "HOME", "FOLDER" }};

test "a command without a preview refuses, and changes nothing" {
    var folder: Folder = try .init(&.{
        .{
            "app/zr.toml",
            \\[tasks.build]
            \\cmd = "echo builds"
            \\[workspace]
            \\members = ["packages/*"]
            \\
        },
        .{
            "app/zr-repos.toml",
            \\[repos.a]
            \\url = "none"
            \\path = "a"
            \\
        },
        .{ "app/.zr_history", "x\n" },
        .{ "app/.zr/cache/build/0-1/manifest.json", "{}\n" },
        .{ ".zr/toolchains/node-20/bin/node", "x\n" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{
            .args = &.{ "alias", "add", "x", "run build", "--dry-run" },
            .folder = "app",
            .env = HOME,
            .code = 1,
            .stderr =
            \\✗ alias: this command has no preview for --dry-run, so nothing was run or changed
            \\
            \\  Hint: Run it without --dry-run to do it for real
            \\
            ,
        },
        .{
            .args = &.{ "cache", "clear", "--dry-run" },
            .folder = "app",
            .env = HOME,
            .code = 1,
            .stderr =
            \\✗ cache: this command has no preview for --dry-run, so nothing was run or changed
            \\
            \\  Hint: Run it without --dry-run to do it for real
            \\
            ,
        },
        .{
            .args = &.{ "history", "clear", "--dry-run" },
            .folder = "app",
            .env = HOME,
            .code = 1,
            .stderr =
            \\✗ history: this command has no preview for --dry-run, so nothing was run or changed
            \\
            \\  Hint: Run it without --dry-run to do it for real
            \\
            ,
        },
        .{
            .args = &.{ "workspace", "sync", "--dry-run" },
            .folder = "app",
            .env = HOME,
            .code = 1,
            .stderr =
            \\✗ workspace: this command has no preview for --dry-run, so nothing was run or changed
            \\
            \\  Hint: Run it without --dry-run to do it for real
            \\
            ,
        },
        .{
            .args = &.{ "repo", "sync", "--dry-run" },
            .folder = "app",
            .env = HOME,
            .code = 1,
            .stderr =
            \\✗ repo: this command has no preview for --dry-run, so nothing was run or changed
            \\
            \\  Hint: Run it without --dry-run to do it for real
            \\
            ,
        },
        .{
            .args = &.{ "watch", "build", "--dry-run" },
            .folder = "app",
            .env = HOME,
            .code = 1,
            .stderr =
            \\✗ watch: this command has no preview for --dry-run, so nothing was run or changed
            \\
            \\  Hint: Run it without --dry-run to do it for real
            \\
            ,
        },
        .{ .args = &.{ "upgrade", "--dry-run" }, .folder = "app", .env = HOME, .code = 1, .stderr =
        \\✗ upgrade: this command has no preview for --dry-run, so nothing was run or changed
        \\
        \\  Hint: Run it without --dry-run to do it for real
        \\
        },
        .{
            .args = &.{ "completion", "--install", "--dry-run" },
            .folder = "app",
            .env = HOME,
            .code = 1,
            .stderr =
            \\✗ completion: this command has no preview for --dry-run, so nothing was run or changed
            \\
            \\  Hint: Run it without --dry-run to do it for real
            \\
            ,
        },
        .{ .args = &.{ "-n", "clean", "--all" }, .folder = "app", .env = HOME, .stdout =
        \\Would delete .zr/cache (3B)
        \\Would delete .zr_history (2B)
        \\Would delete FOLDER/.zr/toolchains (2B)
        \\
        },
    });
    try folder.expectNames(
        \\.zr/toolchains/node-20/bin/node
        \\app/.zr/cache/build/0-1/manifest.json
        \\app/.zr_history
        \\app/zr-repos.toml
        \\app/zr.toml
        \\
    );
}

test "one that only reads takes no notice" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[tasks.build]
            \\cmd = "echo builds"
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "list", "--dry-run" }, .stdout =
        \\Tasks:
        \\  [b] → build
        \\
        },
        .{ .args = &.{ "graph", "--dry-run" }, .stdout =
        \\Dependency Graph:
        \\
        \\  Level 0:
        \\    → build
        \\
        },
        .{ .args = &.{ "validate", "-n" }, .stdout = "✓ Configuration valid: 1 task\n" },
        .{ .args = &.{ "show", "build", "--dry-run" }, .stdout =
        \\[tasks.build]
        \\cmd = "echo builds"
        \\
        },
        .{ .args = &.{ "tags", "-n" }, .stdout = "No tags\n" },
        .{ .args = &.{ "history", "--dry-run" }, .code = 1, .stderr =
        \\✗ history: this command has no preview for --dry-run, so nothing was run or changed
        \\
        \\  Hint: Run it without --dry-run to do it for real
        \\
        },
    });
    try folder.expectNames(
        \\zr.toml
        \\
    );
}

test "it reaches the command behind an alias" {
    var folder: Folder = try .init(&.{
        .{
            "app/zr.toml",
            \\[tasks.build]
            \\cmd = "echo >> ran.txt"
            \\
        },
        .{
            ".zrconfig",
            \\[alias]
            \\short = "run build"
            \\
        },
        .{
            ".zr/aliases.toml",
            \\b = "run build"
            \\args = "run build -- --fast"
            \\wipe = "clean --all"
            \\
        },
        .{ ".zr/plugins/x", "x\n" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "b", "--dry-run" }, .folder = "app", .env = HOME, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  → build
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "--dry-run", "b" }, .folder = "app", .env = HOME, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  → build
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "short", "-n" }, .folder = "app", .env = HOME, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  → build
        \\
        \\No tasks were executed.
        \\
        },
        .{ .args = &.{ "args", "--dry-run" }, .folder = "app", .env = HOME, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  → build
        \\
        \\No tasks were executed.
        \\
        \\CLI env overrides:
        \\  ZR_ARGS=--fast --dry-run
        \\
        },
        .{
            .args = &.{ "wipe", "--dry-run" },
            .folder = "app",
            .env = HOME,
            .stdout = "Would delete FOLDER/.zr/plugins (2B)\n",
        },
        .{ .args = &.{"run build --dry-run"}, .folder = "app", .env = HOME, .stdout =
        \\Dry run — execution plan:
        \\  Level 0  → build
        \\
        \\No tasks were executed.
        \\
        },
    });
    try folder.expectNames(
        \\.zr/aliases.toml
        \\.zr/plugins/x
        \\.zrconfig
        \\app/zr.toml
        \\
    );
}
