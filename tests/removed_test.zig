//! What zr says about the commands that it does not have any more.

const std = @import("std");
const helpers = @import("helpers.zig");

test "a command that was removed says so" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{
        "add",        "analytics",   "artifacts", "bench",       "ci",
        "codeowners", "conformance", "context",   "deps",        "doctor",
        "edit",       "estimate",    "failures",  "interactive", "interactive-run",
        "irun",       "lint",        "live",      "lsp",         "mcp",
        "monitor",    "plugin",      "publish",   "registry",    "schedule",
        "secrets",    "setup",       "template",  "tools",
    }) |command| {
        var result = try helpers.runZr(allocator, &.{ command, "--help" }, null);
        defer result.deinit();
        try std.testing.expectEqual(1, result.exit_code);
        errdefer std.debug.print("zr {s}: {s}\n", .{ command, result.stderr });
        try std.testing.expect(std.mem.find(u8, result.stderr, "removed in 2.0.0") != null);
        try std.testing.expect(std.mem.find(u8, result.stderr, "zr 1.114.0") != null);
    }
}

test "a command that was removed says how to run a task of that name" {
    var result = try helpers.runZr(std.testing.allocator, &.{"lint"}, null);
    defer result.deinit();
    errdefer std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(std.mem.find(u8, result.stderr, "zr run lint") != null);
}

test "zr version shows the version and does not change one" {
    const allocator = std.testing.allocator;
    var shown = try helpers.runZr(allocator, &.{"version"}, null);
    defer shown.deinit();
    try std.testing.expectEqual(0, shown.exit_code);
    try std.testing.expect(std.mem.startsWith(u8, shown.stdout, "zr "));
    var bump = try helpers.runZr(allocator, &.{ "version", "--bump=major" }, null);
    defer bump.deinit();
    try std.testing.expectEqual(1, bump.exit_code);
    try std.testing.expect(std.mem.find(u8, bump.stderr, "zr 1.114.0") != null);
}

/// Every command that reads the file refuses it with these words.
fn expectRefused(file: []const u8, words: []const u8) !void {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const config = try helpers.writeTmpConfig(allocator, tmp.dir, file);
    defer allocator.free(config);
    for ([_][]const []const u8{ &.{ "run", "build" }, &.{"list"}, &.{"validate"} }) |command| {
        var args: [4][]const u8 = .{ "--config", config, command[0], "" };
        if (command.len == 2) args[3] = command[1];
        var result = try helpers.runZr(allocator, args[0 .. 2 + command.len], null);
        defer result.deinit();
        errdefer std.debug.print("zr {s}: {s}\n", .{ command[0], result.stderr });
        try std.testing.expectEqual(1, result.exit_code);
        try std.testing.expect(std.mem.find(u8, result.stderr, words) != null);
        try std.testing.expect(std.mem.find(u8, result.stdout, "built") == null);
    }
}

test "a section that was removed is an error that names it" {
    inline for (.{
        "[plugins.env]", "[[constraints]]",         "[metadata]",
        "[versioning]",  "[conformance]",           "[[conformance.rules]]",
        "[tools]",       "[tasks.build.toolchain]", "[cache.remote]",
    }) |section| {
        const file = "[tasks.build]\ncmd = \"echo built\"\n\n" ++ section ++ "\na = 1\n";
        const name = comptime name: {
            var parts = std.mem.splitBackwardsScalar(u8, std.mem.trim(u8, section, "[]"), '.');
            const last = parts.first();
            break :name if (std.mem.find(u8, "env rules", last) != null) parts.next().? else last;
        };
        const words = "\"" ++ name ++ "\" was removed in 2.0.0";
        try expectRefused(file, words);
    }
}

test "a setting of a task that was removed is an error that names the task" {
    inline for (.{
        "artifacts = [\"a\"]",       "artifact_retention = \"7d\"",  "compress_artifacts = false",
        "toolchain = [\"node@20\"]", "requires = { node = \"20\" }", "max_cpu = 2",
        "max_memory = \"1GB\"",      "cpu_affinity = [0]",           "numa_node = 0",
        "remote = \"ci@host\"",      "remote_cwd = \"/srv\"",        "remote_env = { A = \"b\" }",
    }) |line| {
        const file = "[tasks.build]\ncmd = \"echo built\"\n" ++ line ++ "\n";
        const key = line[0..comptime std.mem.findScalar(u8, line, ' ').?];
        const words = "zr.toml:3:1: tasks.build: \"" ++ key ++ "\" was removed in 2.0.0";
        try expectRefused(file, words);
    }
}

test "names of things that were removed can be used in a script and as variables" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const config = try helpers.writeTmpConfig(allocator, tmp.dir,
        \\[tasks.build.env]
        \\artifacts = "built"
        \\
        \\[tasks.build]
        \\cmd = "echo $artifacts"
        \\description = """
        \\[plugins.env]
        \\"""
        \\
    );
    defer allocator.free(config);
    var result = try helpers.runZr(allocator, &.{ "--config", config, "run", "build" }, null);
    defer result.deinit();
    errdefer std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expectEqual(0, result.exit_code);
    try std.testing.expect(std.mem.find(u8, result.stdout, "built") != null);
}

test "zr run without a task says where to find one" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const config = try helpers.writeTmpConfig(allocator, tmp.dir, "[tasks.a]\ncmd = \"true\"\n");
    defer allocator.free(config);
    var result = try helpers.runZr(allocator, &.{ "--config", config, "run" }, null);
    defer result.deinit();
    errdefer std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expectEqual(1, result.exit_code);
    try std.testing.expect(std.mem.find(u8, result.stderr, "zr list") != null);
}

test "zr graph refuses the views that were removed" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const config = try helpers.writeTmpConfig(allocator, tmp.dir, "[tasks.a]\ncmd = \"true\"\n");
    defer allocator.free(config);
    const removed = [_][]const u8{
        "--interactive", "--watch", "--format=tui", "--format=interactive",
    };
    for (removed) |arg| {
        var result = try helpers.runZr(allocator, &.{ "--config", config, "graph", arg }, null);
        defer result.deinit();
        errdefer std.debug.print("{s}: {s}\n", .{ arg, result.stdout });
        try std.testing.expectEqual(1, result.exit_code);
        try std.testing.expectEqualStrings("", result.stdout);
    }
}

test "a setting that was removed is an error in a template and in a shared task too" {
    const text = "cmd = \"echo built\"\ntoolchain = [\"node@20\"]\n";
    const refused = "build: \"toolchain\" was removed in 2.0.0";
    try expectRefused("[templates.build]\n" ++ text, refused);
    const shared = "[workspace]\nmembers = []\n[workspace.shared_tasks.build]\n";
    try expectRefused(shared ++ text, refused);
}

test "a task can set its own PATH" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const config = try helpers.writeTmpConfig(allocator, tmp.dir,
        \\[tasks.build]
        \\cmd = "echo $PATH"
        \\env = { PATH = "/usr/bin:/bin:/of/this/task" }
        \\
    );
    defer allocator.free(config);
    var result = try helpers.runZr(allocator, &.{ "--config", config, "run", "build" }, null);
    defer result.deinit();
    try std.testing.expect(std.mem.find(u8, result.stdout, "/bin:/of/this/task") != null);
}
