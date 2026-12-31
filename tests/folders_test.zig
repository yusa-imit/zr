//! Where tasks run, and which folder the paths in the settings count from.

const io = @import("std").testing.io;
const Folder = @import("folder.zig").Folder;

test "the folder of a task" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[vars]
            \\name = "deep"
            \\[tasks.here]
            \\cmd = "pwd"
            \\[tasks.below]
            \\cmd = "pwd"
            \\cwd = "a/b/c"
            \\[tasks.dots]
            \\cmd = "pwd"
            \\cwd = "././a//b/../b/"
            \\[tasks.root]
            \\cmd = "pwd"
            \\cwd = "/"
            \\[tasks.hangul]
            \\cmd = "pwd"
            \\cwd = "두 번째 폴더"
            \\[tasks.param]
            \\cmd = "pwd"
            \\cwd = "a/{{where}}"
            \\params = [{ name = "where", default = "b" }]
            \\[tasks.variable]
            \\cmd = "pwd"
            \\cwd = "${A_FOLDER}/b"
            \\env = { A_FOLDER = "a" }
            \\[tasks.each]
            \\cmd = "pwd"
            \\cwd = "a/${matrix.dir}"
            \\matrix = { dir = ["b", "x"] }
            \\[tasks.none]
            \\cmd = "pwd"
            \\cwd = "none"
            \\[tasks.file]
            \\cmd = "pwd"
            \\cwd = "zr.toml"
            \\
        },
        .{ "a/b/c/x", "" },
        .{ "a/x/y", "" },
        .{ "두 번째 폴더/x", "" },
        .{
            "project/zr.toml",
            \\[tasks.above]
            \\cmd = "pwd"
            \\cwd = ".."
            \\
        },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "here" }, .stdout =
        \\FOLDER
        \\✓ here (Nms)
        \\
        },
        .{ .args = &.{ "run", "below" }, .stdout =
        \\FOLDER/a/b/c
        \\✓ below (Nms)
        \\
        },
        .{ .args = &.{ "run", "dots" }, .stdout =
        \\FOLDER/a/b
        \\✓ dots (Nms)
        \\
        },
        .{ .args = &.{ "run", "above" }, .folder = "project", .stdout =
        \\FOLDER
        \\✓ above (Nms)
        \\
        },
        .{ .args = &.{ "run", "root" }, .stdout =
        \\/
        \\✓ root (Nms)
        \\
        },
        .{ .args = &.{ "run", "hangul" }, .stdout =
        \\FOLDER/두 번째 폴더
        \\✓ hangul (Nms)
        \\
        },
        .{ .args = &.{ "run", "param" }, .stdout =
        \\FOLDER/a/b
        \\✓ param (Nms)
        \\
        },
        .{ .args = &.{ "run", "param", "where=x" }, .stdout =
        \\FOLDER/a/x
        \\✓ param (Nms)
        \\
        },
        .{ .args = &.{ "run", "variable" }, .stdout =
        \\FOLDER/a/b
        \\✓ variable (Nms)
        \\
        },
        .{ .args = &.{ "run", "each", "-j", "1" }, .stdout =
        \\FOLDER/a/b
        \\FOLDER/a/x
        \\✓ each:dir=b (Nms)
        \\✓ each:dir=x (Nms)
        \\✓ each (Nms)
        \\3 tasks  v 3 passed  (Nms)
        \\
        },
        .{ .args = &.{ "run", "none" }, .code = 1, .stderr =
        \\✗ [none]: the folder FOLDER/none can't be used: FileNotFound
        \\✗ none (exit: 1)
        \\
        },
        .{ .args = &.{ "run", "file" }, .code = 1, .stderr =
        \\✗ [file]: the folder FOLDER/zr.toml can't be used: NotDir
        \\✗ file (exit: 1)
        \\
        },
    });
}

// Only the paths in the arguments count from there.
test "zr started below the folder of zr.toml" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[tasks.where]
            \\cmd = "pwd; ls"
            \\cwd = "web"
            \\[tasks.build]
            \\cmd = "echo builds; cat in.txt > out.txt"
            \\sources = ["in.txt"]
            \\generates = ["out.txt"]
            \\[tasks.old]
            \\cmd = "touch -t 200001010000 in.txt"
            \\[tasks.say]
            \\cmd = "echo $FROM_DOTENV $FROM_FILE $FROM_ARGUMENT"
            \\env_file = "task.env"
            \\[workspace]
            \\members = ["web"]
            \\
        },
        .{ ".env", "FROM_DOTENV=dotenv\n" },
        .{ "task.env", "FROM_FILE=file\n" },
        .{ "in.txt", "" },
        .{ "web/in-web.txt", "" },
        .{
            "web/zr.toml",
            \\[tasks.dev]
            \\cmd = "echo dev"
            \\
        },
        .{ "below/deep/here.env", "FROM_ARGUMENT=argument\n" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "run", "where" }, .folder = "below/deep", .stdout =
        \\FOLDER/web
        \\in-web.txt
        \\zr.toml
        \\✓ where (Nms)
        \\
        },
        .{ .args = &.{ "run", "say" }, .folder = "below/deep", .stdout =
        \\dotenv file
        \\✓ say (Nms)
        \\
        },
        .{ .args = &.{ "run", "old", "-q" }, .folder = "below/deep" },
        .{ .args = &.{ "run", "build" }, .folder = "below/deep", .stdout =
        \\builds
        \\✓ build (Nms)
        \\
        },
        .{
            .args = &.{ "run", "build" },
            .folder = "below/deep",
            .stdout = "- build (up to date)\n",
        },
        .{ .args = &.{ "list", "build", "--status" }, .folder = "below/deep", .stdout =
        \\Tasks:
        \\  ✓ [b] → build                 [~Nms (avg), N-Nms range]
        \\
        },
        .{ .args = &.{ "history", "--limit", "1" }, .stdout =
        \\Recent Runs:
        \\
        \\✓  → build                 Nms  (1 task(s))  just now
        \\
        },
        .{ .args = &.{ "history", "--limit", "1" }, .folder = "below", .stdout =
        \\Recent Runs:
        \\
        \\✓  → build                 Nms  (1 task(s))  just now
        \\
        },
        .{ .args = &.{ "workspace", "list" }, .folder = "below/deep", .stdout =
        \\Workspace Members (1):
        \\  web
        \\
        },
        .{ .args = &.{ "workspace", "run", "dev" }, .folder = "below/deep", .stdout =
        \\
        \\── web ──
        \\dev
        \\  ✓ web
        \\
        \\✓ All 1 member(s) succeeded
        \\
        },
        .{
            .args = &.{ "run", "say", "--env-file", "here.env", "--junit", "report.xml" },
            .folder = "below/deep",
            .stdout =
            \\dotenv file argument
            \\✓ say (Nms)
            \\
            ,
        },
        .{ .args = &.{ "--config", "../zr.toml", "run", "say" }, .folder = "below", .stdout =
        \\dotenv file
        \\✓ say (Nms)
        \\
        },
        .{ .args = &.{ "--config", "web/zr.toml", "run", "dev" }, .stdout =
        \\dev
        \\✓ dev (Nms)
        \\
        },
        .{ .args = &.{"init"}, .folder = "below/deep", .stdout =
        \\✓ Made zr.toml with an example.
        \\  zr list         what is in it
        \\  zr run hello    the first task
        \\
        },
    });
    try folder.tmp.dir.access(io, "below/deep/report.xml", .{});
    try folder.tmp.dir.access(io, "below/deep/zr.toml", .{});
    try folder.tmp.dir.access(io, "web/.zr_history", .{});
    try folder.expectNoFile("below/deep/.zr_history");
    try folder.expectNoFile("report.xml");
}

// With its files, as if zr was started there.
test "a member of a workspace runs in its folder" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[workspace]
            \\members = ["app", "lib"]
            \\
        },
        .{
            ".env",
            \\ONE=workspace
            \\TWO=workspace
            \\
        },
        .{
            "lib/zr.toml",
            \\[tasks.build]
            \\cmd = "echo lib"
            \\
        },
        .{ "app/.env", "ONE=member\n" },
        .{ "app/task.env", "THREE=file\n" },
        .{ "app/sub/in-sub.txt", "" },
        .{
            "app/zr.toml",
            \\[tasks.build]
            \\cmd = "pwd; ls"
            \\[tasks.say]
            \\cmd = "echo $ONE $TWO $THREE"
            \\env_file = "task.env"
            \\[tasks.sub]
            \\cmd = "ls"
            \\cwd = "sub"
            \\[tasks.made]
            \\cmd = "echo made; touch out.txt"
            \\sources = ["*.none"]
            \\generates = ["out.txt"]
            \\[workspace]
            \\dependencies = ["lib"]
            \\
        },
        .{
            ".gitignore",
            \\.zr*
            \\out.txt
            \\
        },
    });
    defer folder.deinit();
    try folder.commit(".");
    try folder.expectAll(&.{
        .{ .args = &.{ "workspace", "run", "build" }, .stdout =
        \\
        \\── lib ──
        \\lib
        \\  ✓ lib
        \\
        \\── app ──
        \\FOLDER/app
        \\sub
        \\task.env
        \\zr.toml
        \\  ✓ app
        \\
        \\✓ All 2 member(s) succeeded
        \\
        },
        .{ .args = &.{ "run", "build" }, .folder = "app", .stdout =
        \\FOLDER/app
        \\sub
        \\task.env
        \\zr.toml
        \\✓ build (Nms)
        \\
        },
        .{ .args = &.{ "workspace", "run", "sub" }, .stdout =
        \\
        \\── app ──
        \\in-sub.txt
        \\  ✓ app
        \\
        \\  (1 member(s) skipped — task 'sub' not defined)
        \\✓ All 1 member(s) succeeded
        \\
        },
        .{ .args = &.{ "run", "sub" }, .folder = "app", .stdout =
        \\in-sub.txt
        \\✓ sub (Nms)
        \\
        },
        .{ .args = &.{ "workspace", "run", "say" }, .stdout =
        \\
        \\── app ──
        \\member workspace file
        \\  ✓ app
        \\
        \\  (1 member(s) skipped — task 'say' not defined)
        \\✓ All 1 member(s) succeeded
        \\
        },
        .{ .args = &.{ "run", "say" }, .folder = "app", .stdout =
        \\member workspace file
        \\✓ say (Nms)
        \\
        },
        .{ .args = &.{ "workspace", "run", "made" }, .stdout =
        \\
        \\── app ──
        \\made
        \\  ✓ app
        \\
        \\  (1 member(s) skipped — task 'made' not defined)
        \\✓ All 1 member(s) succeeded
        \\
        },
        .{ .args = &.{ "run", "made" }, .folder = "app", .stdout = "- made (up to date)\n" },
    });
    try folder.write("app/new.txt", "\n");
    try folder.expectAll(&.{
        .{ .args = &.{ "--affected", "HEAD", "workspace", "run", "build" }, .stdout =
        \\Affected projects (1):
        \\
        \\  • app
        \\
        \\── app ──
        \\FOLDER/app
        \\new.txt
        \\out.txt
        \\sub
        \\task.env
        \\zr.toml
        \\  ✓ app
        \\
        \\✓ All 1 member(s) succeeded
        \\
        },
    });
    try folder.tmp.dir.deleteFile(io, "app/new.txt");
    try folder.write("lib/zr.toml",
        \\[tasks.build]
        \\cmd = "echo new lib"
        \\
    );
    try folder.expectAll(&.{
        .{ .args = &.{ "affected", "build", "--include-dependents" }, .stdout =
        \\Affected projects (2):
        \\
        \\  • lib
        \\  • app
        \\
        \\── lib ──
        \\new lib
        \\  ✓ lib
        \\
        \\── app ──
        \\FOLDER/app
        \\out.txt
        \\sub
        \\task.env
        \\zr.toml
        \\  ✓ app
        \\
        \\✓ All 2 member(s) succeeded
        \\
        },
        .{ .args = &.{ "affected", "build", "--include-dependents", "--exclude-self" }, .stdout =
        \\Affected projects (1):
        \\
        \\  • app
        \\
        \\── app ──
        \\FOLDER/app
        \\out.txt
        \\sub
        \\task.env
        \\zr.toml
        \\  ✓ app
        \\
        \\✓ All 1 member(s) succeeded
        \\
        },
    });
}

test "which folders are members" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[workspace]
            \\members = ["apps/*", "services/*/backend", "libs/", "./tools/x", "apps/web", "none/*"]
            \\
        },
        .{ "apps/web/zr.toml", "[tasks.a]\n" },
        .{ "apps/with space/zr.toml", "[tasks.a]\n" },
        .{ "apps/no-settings/x", "" },
        .{ "apps/deep/er/zr.toml", "[tasks.a]\n" },
        .{ "services/api/backend/zr.toml", "[tasks.a]\n" },
        .{ "services/api/zr.toml", "[tasks.a]\n" },
        .{ "libs/zr.toml", "[tasks.a]\n" },
        .{ "libs/inner/zr.toml", "[tasks.a]\n" },
        .{ "tools/x/zr.toml", "[tasks.a]\n" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{ .args = &.{ "workspace", "list" }, .stdout =
        \\Workspace Members (5):
        \\  apps/web
        \\  apps/with space
        \\  libs
        \\  services/api/backend
        \\  tools/x
        \\
        },
        .{ .args = &.{ "workspace", "run", "a" }, .stdout =
        \\
        \\── apps/web ──
        \\  ✓ apps/web
        \\
        \\── apps/with space ──
        \\  ✓ apps/with space
        \\
        \\── libs ──
        \\  ✓ libs
        \\
        \\── services/api/backend ──
        \\  ✓ services/api/backend
        \\
        \\── tools/x ──
        \\  ✓ tools/x
        \\
        \\✓ All 5 member(s) succeeded
        \\
        },
    });
}

test "a change counts for the member that it is in" {
    var folder: Folder = try .init(&.{
        .{
            "zr.toml",
            \\[workspace]
            \\members = ["core/", "core-utils", "core/inner"]
            \\
        },
        .{ "core/zr.toml", "[tasks.a]\n" },
        .{ "core-utils/zr.toml", "[tasks.a]\n" },
        .{ "core/inner/zr.toml", "[tasks.a]\n" },
        .{ "readme", "" },
    });
    defer folder.deinit();
    try folder.commit(".");
    try folder.write("core-utils/x", "\n");
    try folder.expectAll(&.{
        .{ .args = &.{ "affected", "--list", "--base", "HEAD" }, .stdout =
        \\Affected projects (1):
        \\
        \\  • core-utils
        \\
        },
    });
    try folder.tmp.dir.deleteFile(io, "core-utils/x");
    try folder.write("core/inner/x", "\n");
    try folder.expectAll(&.{
        .{ .args = &.{ "affected", "--list", "--base", "HEAD" }, .stdout =
        \\Affected projects (1):
        \\
        \\  • core/inner
        \\
        },
    });
    try folder.write("readme", "new\n");
    try folder.expectAll(&.{
        .{ .args = &.{ "affected", "--list", "--base", "HEAD" }, .stdout =
        \\Affected projects (1):
        \\
        \\  • core/inner
        \\
        },
    });
}
