//! `zr show TASK`: all settings of a task, in the form of a zr.toml.

const std = @import("std");
const helpers = @import("helpers.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

const PLAIN = "[tasks.dep]\ncmd = \"true\"\n";

/// A task as zr shows it.
const SHOWN =
    \\[tasks."a.b c"]
    \\cmd = "echo \"x\\y\"\n# 한글"
    \\cwd = "/tmp"
    \\description = { short = "One", long = "One\nand two" }
    \\outputs = { "x/y" = "z" }
    \\deps_serial = ["dep"]
    \\deps_if = [{ task = "dep", condition = "env.X == \"1\"" }]
    \\env = { A = "1", "B C" = "\"" }
    \\env_file = [".env"]
    \\timeout_ms = 5000
    \\allow_failure = true
    \\retry_max = 2
    \\retry_delay_ms = 1000
    \\retry_backoff = true
    \\retry_backoff_multiplier = 1.5
    \\retry_on_codes = [3, 4]
    \\cache = true
    \\tags = ["ci", "test"]
    \\watch = { debounce_ms = 50, patterns = ["*.c"] }
    \\hooks = [{ cmd = "true", point = "before", failure_strategy = "abort_task", env = { Q = "r" } }]
    \\output_mode = "buffer"
    \\task_params = [{ name = "p", type = "number", default = "3" }]
    \\notify_on = "failure"
    \\input_prompt = [{ name = "q", type = "string", choices = ["a", "b"], secret = true }]
    \\confirm = true
    \\priority = -3
    \\
;

fn show(settings: []const u8, task: []const u8) !helpers.ZrResult {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = settings });
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    return helpers.runZr(gpa, &.{ "show", task }, path);
}

fn expectShown(settings: []const u8, task: []const u8, shown: []const u8) !void {
    var result = try show(settings, task);
    defer result.deinit();
    try std.testing.expectEqualStrings(shown, result.stdout);
    try std.testing.expectEqual(0, result.exit_code);
}

test "show: what is shown could stand in a zr.toml" {
    try expectShown(PLAIN ++ SHOWN, "a.b c", SHOWN);
    try expectShown(PLAIN ++ SHOWN, "dep", PLAIN);
}

test "show: what comes from other sections, and no secrets" {
    const settings =
        \\[mixins.slow]
        \\timeout = "2m"
        \\env = { TOKEN = "geheim", KEY = "geheim", PLACE = "far" }
        \\[templates.say]
        \\cmd = "echo {{word}}"
        \\params = ["word"]
        \\[tasks.greet]
        \\template = "say"
        \\params = { word = "hello" }
        \\mixins = ["slow"]
        \\secrets = ["TOKEN"]
        \\redact = ["KEY"]
        \\aliases = ["hi"]
        \\
    ;
    var result = try show(settings, "hi");
    defer result.deinit();
    const lines = [_][]const u8{
        "\ncmd = \"echo hello\"\n", "\ntimeout_ms = 120000\n",   "TOKEN = \"***\", KEY = \"***\"",
        "PLACE = \"far\"",          "\nsecrets = [\"TOKEN\"]\n",
    };
    errdefer std.debug.print("{s}", .{result.stdout});
    for (lines) |line| try std.testing.expect(std.mem.find(u8, result.stdout, line) != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "geheim") == null);
}

test "show: a task that is not there" {
    var result = try show(PLAIN, "deb");
    defer result.deinit();
    try std.testing.expectEqual(1, result.exit_code);
    try std.testing.expectEqualStrings("", result.stdout);
    const text = "✗ show: Task 'deb' not found\n\n  Did you mean?\n    dep\n";
    try std.testing.expect(std.mem.startsWith(u8, result.stderr, text));
}
