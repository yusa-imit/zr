//! A task that runs in several folders, those of a workspace or of several repositories, asks what
//! it asks in one, and has its parameters.

const std = @import("std");
const gpa = std.testing.allocator;
const Folder = @import("folder.zig").Folder;

const Text = []const u8;
const Texts = []const Text;

const TASKS =
    \\[tasks.drop]
    \\cmd = "echo dropped"
    \\confirm = "Really?"
    \\
    \\[tasks.tag]
    \\cmd = "echo version {{version}}"
    \\input_prompt = [{ name = "version", prompt = "Which version?" }]
    \\
    \\[tasks.deploy]
    \\cmd = "echo deploy to {{to}}"
    \\params = [{ name = "to", default = "test" }]
    \\
;

const Case = struct {
    args: Texts,
    /// The answers of the user.
    input: Text = "",
    code: u8 = 0,
    stdout: Text = "",
    stderr: Text = "",
};

fn expectAll(folder: *Folder, command: Text, cases: []const Case) !void {
    for (cases) |case| {
        const args = try std.mem.concat(gpa, Text, &.{ &.{ command, "run" }, case.args });
        defer gpa.free(args);
        try folder.expectAsking(args, case.input, case.code, case.stdout, case.stderr);
    }
}

test "what the members of a workspace ask" {
    var folder: Folder = try .init(&.{
        .{ "zr.toml", "[workspace]\nmembers = [\"app\", \"lib\"]\n" },
        .{ "app/zr.toml", TASKS },
        .{ "lib/zr.toml", TASKS },
    });
    defer folder.deinit();
    try expectAll(&folder, "workspace", &.{
        // Each member has a question of its own.
        .{ .args = &.{"drop"}, .input = "n\ny\n", .stdout =
        \\
        \\── app ──
        \\Really? [y/N]: 
        \\  - app (left out)
        \\
        \\── lib ──
        \\Really? [y/N]: 
        \\dropped
        \\  ✓ lib
        \\
        \\✓ All 1 member(s) succeeded
        \\
        },
        .{ .args = &.{ "drop", "--yes" }, .stdout =
        \\
        \\── app ──
        \\dropped
        \\  ✓ app
        \\
        \\── lib ──
        \\dropped
        \\  ✓ lib
        \\
        \\✓ All 2 member(s) succeeded
        \\
        },
        .{ .args = &.{ "drop", "--non-interactive" }, .stdout =
        \\
        \\── app ──
        \\  - app (left out)
        \\
        \\── lib ──
        \\  - lib (left out)
        \\
        \\
        , .stderr =
        \\⚠ app: 'drop' is left out, because it needs a yes
        \\
        \\  Hint: --yes
        \\⚠ lib: 'drop' is left out, because it needs a yes
        \\
        \\  Hint: --yes
        \\
        },
        // An answer is for all members.
        .{ .args = &.{"tag"}, .input = "1.2\n", .stdout =
        \\
        \\── app ──
        \\Which version?: 
        \\version 1.2
        \\  ✓ app
        \\
        \\── lib ──
        \\version 1.2
        \\  ✓ lib
        \\
        \\✓ All 2 member(s) succeeded
        \\
        },
        .{ .args = &.{"deploy"}, .stdout =
        \\
        \\── app ──
        \\deploy to test
        \\  ✓ app
        \\
        \\── lib ──
        \\deploy to test
        \\  ✓ lib
        \\
        \\✓ All 2 member(s) succeeded
        \\
        },
        .{ .args = &.{ "deploy", "--param", "to=shop" }, .stdout =
        \\
        \\── app ──
        \\deploy to shop
        \\  ✓ app
        \\
        \\── lib ──
        \\deploy to shop
        \\  ✓ lib
        \\
        \\✓ All 2 member(s) succeeded
        \\
        },
        .{ .args = &.{ "deploy", "--param=shop" }, .code = 1, .stderr =
        \\✗ workspace run: --param needs name=value, not 'shop'
        \\
        },
    });
    const outcomes = "{\"task\":\"drop\",\"members\":[{\"path\":\"lib\",\"success\":true}]," ++
        "\"ran\":1,\"skipped\":1,\"success\":true}\n";
    // The questions and what the tasks print stand on stderr then.
    const args: Texts = &.{ "--format=json", "workspace", "run", "drop" };
    try folder.expectAsking(args, "n\ny\n", 0, outcomes, "Really? [y/N]: \n" ++
        "  - app (left out)\nReally? [y/N]: \ndropped\n");
}

test "what the repositories ask" {
    var folder: Folder = try .init(&.{
        .{ "zr-repos.toml", "[repos.web]\nurl = \"none\"\npath = \"web\"\n" },
        .{ "web/zr.toml", TASKS },
    });
    defer folder.deinit();
    const dropped = "dropped\n  ✓ web\n\n✓ All 1 repositories succeeded\n";
    try expectAll(&folder, "repo", &.{
        .{
            .args = &.{"drop"},
            .input = "n\n",
            .stdout = "\n── web ──\nReally? [y/N]: \n  - web (left out)\n\n",
        },
        .{
            .args = &.{"drop"},
            .input = "y\n",
            .stdout = "\n── web ──\nReally? [y/N]: \n" ++ dropped,
        },
        .{ .args = &.{ "drop", "--yes" }, .stdout = "\n── web ──\n" ++ dropped },
    });
}
