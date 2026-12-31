//! `zr run` with several tasks is one run: what they share runs once, and there is one result.

const std = @import("std");
const io = std.testing.io;
const gpa = std.testing.allocator;
const helpers = @import("helpers.zig");

const SETTINGS =
    \\[tasks.lib]
    \\cmd = "echo lib >> runs.txt"
    \\
    \\[tasks.a]
    \\cmd = "echo a $X >> runs.txt"
    \\deps = ["lib"]
    \\tags = ["letter"]
    \\
    \\[tasks.b]
    \\cmd = "echo b $X >> runs.txt"
    \\deps = ["lib"]
    \\tags = ["letter"]
    \\
    \\[tasks.bad]
    \\cmd = "echo bad >> runs.txt; test -e fixed"
    \\
    \\[tasks.after_bad]
    \\cmd = "echo after_bad >> runs.txt"
    \\deps = ["bad"]
    \\
;

const Project = struct {
    tmp: std.testing.TmpDir,
    path: [:0]const u8,

    fn init(settings: []const u8) !Project {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = settings });
        return .{ .tmp = tmp, .path = try tmp.dir.realPathFileAlloc(io, ".", gpa) };
    }

    fn deinit(project: *Project) void {
        gpa.free(project.path);
        project.tmp.cleanup();
    }

    /// Runs zr with `args`. The tasks must then have written `runs` into `runs.txt`.
    fn expect(
        project: *Project,
        args: []const []const u8,
        code: u8,
        runs: []const u8,
    ) !helpers.ZrResult {
        var result = try helpers.runZr(gpa, args, project.path);
        errdefer result.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
        const dir = project.tmp.dir;
        const text = dir.readFileAlloc(io, "runs.txt", gpa, .limited(1 << 16)) catch "";
        defer gpa.free(text);
        dir.deleteFile(io, "runs.txt") catch {};
        try std.testing.expectEqualStrings(runs, text);
        try std.testing.expectEqual(code, result.exit_code);
        return result;
    }

    /// The same, and `text` stands in what zr shows.
    fn expectText(
        project: *Project,
        args: []const []const u8,
        code: u8,
        runs: []const u8,
        text: []const u8,
    ) !void {
        var result = try project.expect(args, code, runs);
        defer result.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
        const shown = try std.mem.concat(gpa, u8, &.{ result.stdout, result.stderr });
        defer gpa.free(shown);
        try std.testing.expect(std.mem.find(u8, shown, text) != null);
    }

    /// The same, and `text` does not stand in what zr shows.
    fn expectNoText(
        project: *Project,
        args: []const []const u8,
        code: u8,
        runs: []const u8,
        text: []const u8,
    ) !void {
        var result = try project.expect(args, code, runs);
        defer result.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expect(std.mem.find(u8, result.stdout, text) == null);
        try std.testing.expect(std.mem.find(u8, result.stderr, text) == null);
    }
};

test "several tasks: what they share runs once, and they run in their order" {
    var project: Project = try .init(SETTINGS);
    defer project.deinit();
    try project.expectText(&.{ "run", "b,a" }, 0, "lib\nb\na\n", "3 passed");
    try project.expectText(&.{ "run", "a,lib,b,a" }, 0, "lib\na\nb\n", "3 passed");
    try project.expectText(&.{ "run", "--tag=letter" }, 0, "lib\na\nb\n", "Selected 2 task(s)");
    try project.expectText(&.{ "run", "?" }, 0, "lib\na\nb\n", "3 passed");
    try project.expectText(&.{ "run", "a,b", "--only" }, 0, "a\nb\n", "2 passed");
}

test "several tasks: one JSON document, one report and one table" {
    var project: Project = try .init(SETTINGS);
    defer project.deinit();
    var result = try project.expect(&.{ "run", "a,b", "--json" }, 0, "lib\na\nb\n");
    defer result.deinit();
    const Document = struct { success: bool, tasks: []const struct { name: []const u8 } };
    const parsed = try std.json.parseFromSlice(
        Document,
        gpa,
        result.stdout,
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.value.success);
    try std.testing.expectEqual(3, parsed.value.tasks.len);

    const args = [_][]const u8{ "run", "b,a", "--summary", "--junit=out.xml" };
    var second = try project.expect(&args, 0, "lib\nb\na\n");
    defer second.deinit();
    try std.testing.expectEqual(1, std.mem.count(u8, second.stdout, "Run Summary"));
    const report = try project.tmp.dir.readFileAlloc(io, "out.xml", gpa, .limited(1 << 16));
    defer gpa.free(report);
    try std.testing.expect(std.mem.find(u8, report, "<testsuite name=\"b,a\" tests=\"3\"") != null);
}

test "several tasks: the others run after a failure, but not what needs the one that failed" {
    var project: Project = try .init(SETTINGS);
    defer project.deinit();
    const names = "after_bad,a";
    try project.expectText(&.{ "run", names }, 1, "bad\nlib\na\n", "after_bad (not run, because");
    // What failed runs again, and what did not get its turn.
    const retry = [_][]const u8{ "run", "--retry-failed" };
    try project.expectText(&retry, 1, "bad\n", "Retrying 2 failed task(s)");
    try project.tmp.dir.writeFile(io, .{ .sub_path = "fixed", .data = "" });
    try project.expectText(&retry, 0, "bad\nafter_bad\n", "2 passed");
    try project.expectText(&retry, 0, "", "No previous failures");
}

test "several tasks: --fail-fast starts nothing after a failure" {
    var project: Project = try .init(SETTINGS);
    defer project.deinit();
    const args = [_][]const u8{ "run", "after_bad,a", "--fail-fast" };
    try project.expectText(&args, 1, "bad\n", "has left out after_bad, a");
}

test "several tasks: nothing runs if something is wrong with one of them" {
    var project: Project = try .init(SETTINGS ++
        \\[tasks.greet]
        \\cmd = "echo hello {{who}} >> runs.txt"
        \\params = [{ name = "who" }]
        \\
        \\[tasks.ask]
        \\cmd = "echo {{size}} >> runs.txt"
        \\input_prompt = [{ name = "size", type = "number" }]
        \\
    );
    defer project.deinit();
    try project.expectText(&.{ "run", "a,gone" }, 1, "", "run: Task 'gone' not found");
    try project.expectText(&.{ "run", "a,greet" }, 1, "", "Required parameter 'who'");
    try project.expectText(&.{ "run", "a,greet", "what=x" }, 1, "", "Unknown parameter 'what'");
    try project.expectText(&.{ "run", "a,greet", "you" }, 1, "", "name=value");
    try project.expectText(&.{ "run", "a,ask", "--input=size=x" }, 1, "", "Input 'size'");
    // One of the tasks takes the parameter, and that is enough.
    const args = [_][]const u8{ "run", "a,greet", "who=you" };
    try project.expectText(&args, 0, "lib\na\nhello you\n", "3 passed");
}

test "several tasks: a dependency runs again only for another value of a parameter" {
    var project: Project = try .init(
        \\[tasks.lib]
        \\cmd = "echo lib {{mode}} >> runs.txt"
        \\params = [{ name = "mode", default = "plain" }]
        \\
        \\[tasks.fast]
        \\cmd = "echo fast >> runs.txt"
        \\params = [{ name = "mode", default = "release" }]
        \\deps = ["lib"]
        \\
        \\[tasks.small]
        \\cmd = "echo small >> runs.txt"
        \\params = [{ name = "mode", default = "small" }]
        \\deps = ["lib"]
        \\
        \\[tasks.any]
        \\cmd = "echo any >> runs.txt"
        \\deps = ["lib"]
        \\
    );
    defer project.deinit();
    const each = "lib release\nfast\nlib small\nsmall\n";
    try project.expectText(&.{ "run", "fast,small" }, 0, each, "4 passed");
    const same = "lib release\nfast\nsmall\n";
    try project.expectText(&.{ "run", "fast,small", "mode=release" }, 0, same, "3 passed");
    // The value of a dependency: its default, or what is given.
    try project.expectText(&.{ "run", "any" }, 0, "lib plain\nany\n", "2 passed");
    try project.expectText(&.{ "run", "any", "mode=x" }, 0, "lib x\nany\n", "2 passed");
}

test "several tasks: hooks around all of them, and one line in the history" {
    var project: Project = try .init(SETTINGS ++
        \\[tasks.start]
        \\cmd = "echo start >> runs.txt"
        \\
        \\[tasks.end]
        \\cmd = "echo end >> runs.txt"
        \\
        \\[settings]
        \\before_all = ["start"]
        \\after_all = ["end"]
        \\
    );
    defer project.deinit();
    const runs = "start\nlib\na\nb\nend\n";
    try project.expectText(&.{ "run", "a,b" }, 0, runs, "3 passed");
    try project.expectText(&.{"history"}, 0, "", "a,b");
    try project.expectText(&.{"!!"}, 0, runs, "Re-running: a,b");
    // Each of them counts as run.
    try project.expectText(&.{ "list", "--recent" }, 0, "", "Tasks:\n  → b\n  → a\n");
}

test "several tasks: a group obeys the options of a run" {
    var project: Project = try .init(
        \\[tasks.up.one]
        \\cmd = "echo one $X {{who}} >> runs.txt; echo SHOWN"
        \\params = [{ name = "who", default = "me" }]
        \\
        \\[tasks.up.two]
        \\cmd = "echo two >> runs.txt"
        \\confirm = true
        \\deps = ["up.one"]
        \\
        \\[tasks.up.two.three]
        \\cmd = "echo {{size}} >> runs.txt"
        \\input_prompt = [{ name = "size", default = "5" }]
        \\deps = ["up.two"]
        \\
        \\[tasks.end]
        \\cmd = "echo end >> runs.txt"
        \\
        \\[settings]
        \\after_all = ["end"]
        \\
    );
    defer project.deinit();
    const group = [_][]const u8{ "run", "up.*" };
    const quiet = group ++ .{ "--non-interactive", "--env=X=x" };
    try project.expectText(&quiet, 0, "one x me\nend\n", "SHOWN");
    const yes = group ++ .{ "--yes", "--input=size=7", "who=you", "--output-on-failure" };
    try project.expectNoText(&yes, 0, "one you\ntwo\n7\nend\n", "SHOWN");
    try project.expectText(&.{"history"}, 0, "", "up.*");
    try project.expectText(&(group ++ .{"value"}), 1, "", "name=value");
}

test "several tasks: those of a group run side by side" {
    // Each of them waits for the other one.
    var project: Project = try .init(
        \\[tasks.pair.left]
        \\cmd = "touch left; for i in $(seq 99); do test -e right && exit 0; sleep 0.1; done; false"
        \\
        \\[tasks.pair.right]
        \\cmd = "touch right; for i in $(seq 99); do test -e left && exit 0; sleep 0.1; done; false"
        \\
    );
    defer project.deinit();
    try project.expectText(&.{ "run", "pair.*", "-j", "2" }, 0, "", "2 passed");
}

test "several tasks: the preview shows each once, and only their questions" {
    var project: Project = try .init(SETTINGS ++
        \\[tasks.other]
        \\cmd = "true"
        \\confirm = "Really?"
        \\input_prompt = [{ name = "secret_size" }]
        \\secrets = ["OTHER_KEY"]
        \\
        \\[tasks.c]
        \\cmd = "true"
        \\deps = ["lib"]
        \\confirm = "Is it c?"
        \\input_prompt = [{ name = "size", default = "5" }]
        \\secrets = ["C_KEY"]
        \\
    );
    defer project.deinit();
    var result = try project.expect(&.{ "run", "b,c", "--dry-run" }, 0, "");
    defer result.deinit();
    errdefer std.debug.print("{s}\n", .{result.stdout});
    try std.testing.expectEqual(1, std.mem.count(u8, result.stdout, "lib"));
    try std.testing.expectEqual(1, std.mem.count(u8, result.stdout, "execution plan"));
    for ([_][]const u8{ "Is it c?", "size", "C_KEY" }) |text| {
        try std.testing.expect(std.mem.find(u8, result.stdout, text) != null);
    }
    for ([_][]const u8{ "Really?", "secret_size", "OTHER_KEY" }) |text| {
        try std.testing.expect(std.mem.find(u8, result.stdout, text) == null);
    }
}

test "confirm_if: a variable or a parameter decides whether there is a question" {
    var project: Project = try .init(
        \\[tasks.drop]
        \\cmd = "echo drop >> runs.txt"
        \\params = [{ name = "place", default = "here" }]
        \\confirm = "Drop it?"
        \\confirm_if = "params.place == 'live'"
        \\
        \\[tasks.live]
        \\cmd = "echo live >> runs.txt"
        \\env = { STAGE = "live" }
        \\confirm_if = "env.STAGE == 'live'"
        \\
        \\[tasks.old]
        \\cmd = "echo old >> runs.txt"
        \\params = [{ name = "place", default = "here" }]
        \\confirm_if = "{{place}} == live"
        \\
    );
    defer project.deinit();
    const quiet = "--non-interactive";
    try project.expectText(&.{ "run", "drop", quiet }, 0, "drop\n", "drop");
    try project.expectText(&.{ "run", "drop", "place=live", quiet }, 0, "", "");
    try project.expectText(&.{ "run", "live", quiet }, 0, "", "");
    try project.expectText(&.{ "run", "live", "--yes" }, 0, "live\n", "live");
    try project.expectText(&.{ "run", "old", quiet }, 0, "old\n", "old");
    try project.expectText(&.{ "run", "old", "live", quiet }, 0, "", "");
}

test "max_concurrent: so many variants of a task with a matrix run at once" {
    // `mkdir` fails for the one that starts while another one runs.
    var project: Project = try .init(
        \\[tasks.alone]
        \\cmd = "mkdir lock && sleep 0.2 && rmdir lock && echo ${matrix.n} >> runs.txt"
        \\matrix = { n = ["1", "2", "3"] }
        \\max_concurrent = 1
        \\
    );
    defer project.deinit();
    try project.expectText(&.{ "run", "alone", "-j", "3" }, 0, "1\n2\n3\n", "4 passed");
}
