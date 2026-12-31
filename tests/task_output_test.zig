//! What a task prints: who sees it, when, and what is hidden in it.

const std = @import("std");
const io = std.testing.io;
const gpa = std.testing.allocator;
const helpers = @import("helpers.zig");

const Project = struct {
    tmp: std.testing.TmpDir,

    fn init(settings: []const u8) !Project {
        const tmp = std.testing.tmpDir(.{});
        try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = settings });
        return .{ .tmp = tmp };
    }

    fn deinit(self: *Project) void {
        self.tmp.cleanup();
    }

    fn run(self: *Project, args: []const []const u8) !helpers.ZrResult {
        const path = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(path);
        const argv = try std.mem.concat(gpa, []const u8, &.{ &.{"run"}, args });
        defer gpa.free(argv);
        var environ = try helpers.testEnviron(gpa);
        defer environ.deinit();
        try environ.put("FROM_SHELL", "from-the-shell");
        try environ.put("KEY", "first-half\nsecond-half");
        return helpers.runZrEnv(gpa, argv, path, &environ);
    }
};

/// How often `text` stands in what zr has printed.
fn count(result: *const helpers.ZrResult, text: []const u8) usize {
    return std.mem.count(u8, result.stdout, text) + std.mem.count(u8, result.stderr, text);
}

/// Settings that make zr read what the task prints, each of which used to go another way.
const kinds = [_][]const u8{
    "cache = true",
    "share_output = true",
    "secrets = [\"FROM_SHELL\"]",
    "redact = [\"X\"]",
};

fn settingsOf(kind: []const u8, cmd: []const u8) ![]const u8 {
    return std.fmt.allocPrint(gpa, "[tasks.t]\ncmd = '''{s}'''\n{s}\n", .{ cmd, kind });
}

test "task output: both streams, on their own ones" {
    for (kinds) |kind| {
        const settings = try settingsOf(kind, "echo to-out; echo to-err >&2");
        defer gpa.free(settings);
        var project: Project = try .init(settings);
        defer project.deinit();
        for ([_][]const []const u8{ &.{"t"}, &.{ "t", "--grep=to-" } }) |args| {
            var result = try project.run(args);
            defer result.deinit();
            errdefer std.debug.print("{s}: {s}|{s}\n", .{ kind, result.stdout, result.stderr });
            try std.testing.expectEqual(0, result.exit_code);
            try std.testing.expect(std.mem.find(u8, result.stdout, "to-out") != null);
            try std.testing.expect(std.mem.find(u8, result.stderr, "to-err") != null);
        }
    }
}

test "task output: a line is there as soon as the task has written it" {
    const helper = "[tasks.all]\ncmd = \"$ZR run t --force > seen.txt\"\n";
    for (kinds) |kind| {
        const cmd = "echo early; sleep 0.2; grep -c early seen.txt";
        const task = try settingsOf(kind, cmd);
        defer gpa.free(task);
        const settings = try std.mem.concat(gpa, u8, &.{ helper, task });
        defer gpa.free(settings);
        var project: Project = try .init(settings);
        defer project.deinit();
        const path = try project.tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(path);
        const zr = try std.Io.Dir.cwd().realPathFileAlloc(io, "zig-out/bin/zr", gpa);
        defer gpa.free(zr);
        var environ = try helpers.testEnviron(gpa);
        defer environ.deinit();
        try environ.put("ZR", zr);
        try environ.put("FROM_SHELL", "from-the-shell");
        var result = try helpers.runZrEnv(gpa, &.{ "run", "all" }, path, &environ);
        defer result.deinit();
        const seen = try project.tmp.dir.readFileAlloc(io, "seen.txt", gpa, .limited(1 << 16));
        defer gpa.free(seen);
        errdefer std.debug.print("{s}: {s}\n", .{ kind, seen });
        try std.testing.expectEqual(0, result.exit_code);
        try std.testing.expect(std.mem.find(u8, seen, "early\n1\n") != null);
    }
}

test "task output: nothing is left out of much" {
    for (kinds) |kind| {
        const settings = try settingsOf(kind, "yes 0123456789abcdef | head -n 200000");
        defer gpa.free(settings);
        var project: Project = try .init(settings);
        defer project.deinit();
        var result = try project.run(&.{"t"});
        defer result.deinit();
        errdefer std.debug.print("{s}\n", .{kind});
        try std.testing.expectEqual(200_000, count(&result, "0123456789abcdef\n"));
    }
}

test "task output: a secret is hidden wherever it shows" {
    const cmd = "echo a=$MINE b=$FROM_SHELL; echo \"$KEY\"";
    const head = "env = { MINE = \"mine-only\" }\nsecrets = [\"MINE\", \"FROM_SHELL\", \"KEY\"]\n";
    const more = [_][]const u8{
        "cache = true",
        "share_output = true",
        "silent = true\nallow_failure = false",
        "output_mode = \"stream\"\noutput_file = \"log.txt\"",
        "",
    };
    for (more) |setting| {
        const kind = try std.mem.concat(gpa, u8, &.{ head, setting });
        defer gpa.free(kind);
        const is_silent = std.mem.startsWith(u8, setting, "silent");
        const settings = try settingsOf(kind, if (is_silent) cmd ++ "; exit 1" else cmd);
        defer gpa.free(settings);
        var project: Project = try .init(settings);
        defer project.deinit();
        const hidden = [_][]const u8{ "mine-only", "from-the-shell", "first-half", "second-half" };
        const variants = [_][]const []const u8{
            &.{"t"},
            &.{ "t", "--grep=a=" },
            &.{ "t", "--output-on-failure" },
        };
        for (variants) |args| {
            var result = try project.run(args);
            defer result.deinit();
            errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
            for (hidden) |text| {
                try std.testing.expectEqual(0, count(&result, text));
            }
        }
        if (std.mem.find(u8, setting, "log.txt") == null) continue;
        const log = try project.tmp.dir.readFileAlloc(io, "log.txt", gpa, .limited(1 << 16));
        defer gpa.free(log);
        try std.testing.expectEqualStrings("a=*** b=***\n***\n***\n", log);
    }
}

test "task output: output_if = false hides it" {
    for (kinds) |kind| {
        const with = try std.fmt.allocPrint(gpa, "{s}\noutput_if = \"false\"", .{kind});
        defer gpa.free(with);
        const settings = try settingsOf(with, "echo to-out");
        defer gpa.free(settings);
        var project: Project = try .init(settings);
        defer project.deinit();
        var result = try project.run(&.{"t"});
        defer result.deinit();
        errdefer std.debug.print("{s}\n", .{kind});
        try std.testing.expectEqual(0, count(&result, "to-out"));
    }
}

test "task output: a task may print a lot that nobody reads" {
    const settings =
        \\[tasks.t]
        \\cmd = "seq 100000; echo end > end.txt"
        \\timeout = "5s"
        \\output_if = "false"
    ;
    var project: Project = try .init(settings);
    defer project.deinit();
    var result = try project.run(&.{"t"});
    defer result.deinit();
    try std.testing.expectEqual(0, result.exit_code);
    try project.tmp.dir.access(io, "end.txt", .{});
}

test "task output: nothing to read for a task whose output zr reads" {
    for ([_][]const u8{ "output_if = \"false\"", "output_mode = \"buffer\"" }) |kind| {
        const settings = try settingsOf(kind, "cat > input.txt; echo $? > code.txt");
        defer gpa.free(settings);
        var project: Project = try .init(settings);
        defer project.deinit();
        var result = try project.run(&.{"t"});
        defer result.deinit();
        const code = try project.tmp.dir.readFileAlloc(io, "code.txt", gpa, .limited(100));
        defer gpa.free(code);
        try std.testing.expectEqualStrings("0\n", code);
    }
}

test "task output: a task that can't start says why" {
    const settings = "[tasks.t]\ncmd = \"echo ran\"\ncwd = \"nowhere\"\n";
    var project: Project = try .init(settings);
    defer project.deinit();
    var result = try project.run(&.{"t"});
    defer result.deinit();
    try std.testing.expectEqual(1, result.exit_code);
    try std.testing.expectEqual(1, count(&result, "nowhere can't be used: FileNotFound"));
}

test "task output: a silent task that fails shows both streams" {
    const settings = "[tasks.t]\ncmd = \"echo to-out; echo to-err >&2; exit 1\"\nsilent = true\n";
    var project: Project = try .init(settings);
    defer project.deinit();
    var result = try project.run(&.{"t"});
    defer result.deinit();
    try std.testing.expectEqual(1, count(&result, "to-out"));
    try std.testing.expectEqual(1, count(&result, "to-err"));
}

test "task output: a retry after a text that the task prints" {
    const cmd = "echo $1 try >> tries; echo connection $1 refused >&2; test $(wc -l < tries) = 3";
    const kind =
        \\retry = { max = 5, delay = "1ms", on_patterns = ["PATTERN"] }
        \\share_output = SHARE
    ;
    for ([_][2][]const u8{ .{ "refused", "false" }, .{ "refused", "true" } }) |values| {
        const with = try std.mem.replaceOwned(u8, gpa, kind, "PATTERN", values[0]);
        defer gpa.free(with);
        const all = try std.mem.replaceOwned(u8, gpa, with, "SHARE", values[1]);
        defer gpa.free(all);
        const settings = try settingsOf(all, cmd);
        defer gpa.free(settings);
        var project: Project = try .init(settings);
        defer project.deinit();
        var result = try project.run(&.{"t"});
        defer result.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expectEqual(0, result.exit_code);
    }
    const other = try settingsOf(
        "retry = { max = 5, delay = \"1ms\", on_patterns = [\"timeout\"] }",
        cmd,
    );
    defer gpa.free(other);
    var project: Project = try .init(other);
    defer project.deinit();
    var result = try project.run(&.{"t"});
    defer result.deinit();
    try std.testing.expectEqual(1, count(&result, "refused"));
    try std.testing.expectEqual(1, result.exit_code);
}

test "task output: what is shared is all of the last try, whatever is shown" {
    const settings =
        \\[tasks.a]
        \\cmd = "echo one; echo two; test -e again || { touch again; exit 1; }"
        \\share_output = true
        \\retry = { max = 1, delay = "1ms" }
        \\[tasks.t]
        \\cmd = "printf '%s' \"$ZR_OUTPUT_A\" | tr '\\n' '+'; echo"
        \\deps = ["a"]
        \\
    ;
    var project: Project = try .init(settings);
    defer project.deinit();
    var result = try project.run(&.{ "t", "--grep=one" });
    defer result.deinit();
    errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
    try std.testing.expectEqual(1, count(&result, "one+two\n"));
}

test "task output: a file that can't be written" {
    const settings =
        \\[tasks.t]
        \\cmd = "touch ran"
        \\output_mode = "stream"
        \\output_file = "absent/log.txt"
        \\
    ;
    var project: Project = try .init(settings);
    defer project.deinit();
    var result = try project.run(&.{"t"});
    defer result.deinit();
    try std.testing.expectEqual(1, result.exit_code);
    try std.testing.expect(std.mem.find(u8, result.stderr, "absent/log.txt") != null);
    try std.testing.expectError(error.FileNotFound, project.tmp.dir.access(io, "ran", .{}));
}

test "task output: the answer to a secret question is hidden in all tasks of the run" {
    var project: Project = try .init(
        \\[tasks.login]
        \\cmd = "echo login {{token}}"
        \\input_prompt = [{ name = "token", prompt = "Token", type = "secret" }]
        \\
        \\[tasks.after]
        \\cmd = "echo after $T >&2"
        \\env = { T = "-{{token}}-" }
        \\deps = ["login"]
        \\
    );
    defer project.deinit();
    for ([_][]const []const u8{ &.{}, &.{"--json"}, &.{"--show-outputs"} }) |more| {
        const args = &.{ "after", "--input", "token=sesame" };
        const all_args = try std.mem.concat(gpa, []const u8, &.{ args, more });
        defer gpa.free(all_args);
        var result = try project.run(all_args);
        defer result.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expectEqual(0, result.exit_code);
        try std.testing.expectEqual(0, count(&result, "sesame"));
        try std.testing.expectEqual(1, count(&result, "login ***"));
        try std.testing.expectEqual(1, count(&result, "after -***-"));
    }
}
