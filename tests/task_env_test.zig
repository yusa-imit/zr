//! The variables of a task: what it gets, and what the commands say that it gets.

const std = @import("std");
const helpers = @import("helpers.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

const SETTINGS =
    \\[vars]
    \\region = "eu"
    \\
    \\[tasks.show]
    \\cmd = "env | grep '^T_' | sort"
    \\env_file = ["own.env", "more.env"]
    \\secrets = ["T_KEY"]
    \\params = [{ name = "who", default = "me" }]
    \\
    \\[tasks.show.env]
    \\T_SHELL = "/x:${T_SHELL}"
    \\T_FIRST = "1"
    \\T_SECOND = "${T_FIRST}2"
    \\T_THIRD = "${T_SECOND}3"
    \\T_URL = "http://${T_HOST}/"
    \\T_NONE = "[${NO_SUCH_VARIABLE}]"
    \\T_TEXT = "$T_FIRST $$ \\${T_FIRST} `pwd` \"'!"
    \\T_WHO = "{{who}} in {{region}}"
    \\T_PLACE = "task"
    \\T_WITH_KEY = "key=${T_KEY}"
    \\
    \\[tasks.plain]
    \\cmd = "echo \"$T_SHELL $T_SECOND\""
    \\env = { T_SHELL = "/x:${T_SHELL}", T_FIRST = "1", T_SECOND = "${T_FIRST}2" }
    \\
    \\[tasks.circle]
    \\cmd = "echo ran"
    \\env = { T_A = "${T_B}", T_B = "${T_A}" }
    \\env_file = "own.env"
    \\
    \\[tasks.when]
    \\cmd = "echo ran"
    \\condition = "env.T_HOST == 'example'"
    \\env_file = "own.env"
    \\
    \\[tasks.kept]
    \\cmd = "echo {{region}} $T_SHELL"
    \\sources = ["zr.toml"]
    \\cache = true
    \\env = { T_WHERE = "{{region}}" }
    \\
    \\[profiles.far]
    \\env = { T_PLACE = "far" }
    \\
;

const MORE =
    \\T_FROM=${T_HOST}/${T_DOTENV}
    \\T_PATH=/y:${T_PATH}
    \\T_KEEP=${NOT_THERE}
    \\
;

const Project = struct {
    tmp: std.testing.TmpDir,
    path: [:0]const u8,

    fn init() !Project {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const files = [_][2][]const u8{
            .{ "zr.toml", SETTINGS },
            .{ ".env", "T_DOTENV=dotenv\nT_PLACE=dotenv\n" },
            .{ "own.env", "T_HOST=example\nT_PLACE=file\nT_KEY=hidden-value\n" },
            .{ "more.env", MORE },
        };
        for (files) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
        try tmp.dir.createDirPath(io, "below");
        return .{ .tmp = tmp, .path = try tmp.dir.realPathFileAlloc(io, ".", gpa) };
    }

    fn deinit(self: *Project) void {
        gpa.free(self.path);
        self.tmp.cleanup();
    }

    /// Runs zr in the folder `below` of the project.
    fn zr(self: *const Project, args: []const []const u8) !helpers.ZrResult {
        const config = try std.fs.path.join(gpa, &.{ self.path, "zr.toml" });
        defer gpa.free(config);
        const below = try std.fs.path.join(gpa, &.{ self.path, "below" });
        defer gpa.free(below);
        var env = try helpers.testEnviron(gpa);
        defer env.deinit();
        try env.put("T_SHELL", "shell");
        try env.put("T_PATH", "path");
        const all = try std.mem.concat(gpa, []const u8, &.{ &.{ "--config", config }, args });
        defer gpa.free(all);
        return helpers.runZrEnv(gpa, all, below, &env);
    }

    fn expect(self: *const Project, args: []const []const u8, lines: []const []const u8) !void {
        var result = try self.zr(args);
        defer result.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
        for (lines) |line| {
            errdefer std.debug.print("no {s} in\n", .{line});
            try std.testing.expect(std.mem.find(u8, result.stdout, line) != null);
        }
        try std.testing.expectEqual(0, result.exit_code);
    }
};

/// What the task `show` gets, apart from its secret.
const VARIABLES = [_][]const u8{
    "T_DOTENV=dotenv",
    "T_FIRST=1",
    "T_FROM=example/dotenv",
    "T_HOST=example",
    "T_KEEP=${NOT_THERE}",
    "T_NONE=[]",
    "T_PATH=/y:path",
    "T_PLACE=task",
    "T_SECOND=12",
    "T_SHELL=/x:shell",
    "T_TEXT=$T_FIRST $$ ${T_FIRST} `pwd` \"'!",
    "T_THIRD=123",
    "T_URL=http://example/",
    "T_WHO=me in eu",
};

test "task env: a value refers to those that the task gets, and in itself to the next one" {
    var project: Project = try .init();
    defer project.deinit();
    try project.expect(&.{ "run", "show" }, &VARIABLES);
    try project.expect(&.{ "run", "plain" }, &.{"/x:shell 12\n"});
    const args = [_][]const u8{ "run", "show", "who=you", "--env", "T_HOST=other" };
    try project.expect(&args, &.{ "T_URL=http://other/\n", "T_WHO=you in eu\n" });
}

test "task env: each command shows what the task gets, without its secrets" {
    var project: Project = try .init();
    defer project.deinit();
    const secrets = [_][]const u8{ "T_KEY=***", "T_WITH_KEY=key=***" };
    const lines = VARIABLES ++ secrets;
    for ([_][]const []const u8{
        &.{ "env", "--task", "show" },
        &.{ "env", "--task", "show", "--layers" },
        &.{ "run", "show", "--show-env", "--dry-run" },
        &.{ "list", "show", "--show-env" },
    }) |args| {
        try project.expect(args, &lines);
        var result = try project.zr(args);
        defer result.deinit();
        try std.testing.expect(std.mem.find(u8, result.stdout, "hidden-value") == null);
        try std.testing.expect(std.mem.find(u8, result.stdout, "ZR_PARAM") == null);
    }
    const you = [_][]const u8{ "run", "show", "who=you", "--env", "T_HOST=x", "--show-env", "-n" };
    try project.expect(&you, &.{ "T_URL=http://x/", "T_WHO=you in eu" });
    const profile = [_][]const u8{ "env", "--task", "show", "--profile", "far" };
    try project.expect(&profile, &.{"T_PLACE=far"});
    const one = [_][]const u8{ "env", "--task", "show", "--resolve", "T_WITH_KEY" };
    try project.expect(&one, &.{"T_WITH_KEY=key=hidden-value\n"});
}

test "task env: a shell gets the same with env --export and export" {
    var project: Project = try .init();
    defer project.deinit();
    for ([_][]const []const u8{
        &.{ "env", "--task", "show", "--export", "bash" },
        &.{ "export", "--task", "show" },
    }) |args| {
        var result = try project.zr(args);
        defer result.deinit();
        const script = try std.mem.concat(gpa, u8, &.{ result.stdout, "env | grep '^T_' | sort" });
        defer gpa.free(script);
        var shell = try helpers.runCommand(gpa, &.{ "sh", "-c", script }, project.path);
        defer shell.deinit();
        errdefer std.debug.print("{s}\n{s}\n", .{ script, shell.stderr });
        for (VARIABLES ++ [_][]const u8{"T_KEY=hidden-value"}) |line| {
            errdefer std.debug.print("no {s}\n", .{line});
            try std.testing.expect(std.mem.find(u8, shell.stdout, line) != null);
        }
    }
    try project.expect(&.{ "export", "--task", "show", "--profile", "far" }, &.{"T_PLACE=\"far\""});
}

test "task env: values that need each other are an error that names one" {
    var project: Project = try .init();
    defer project.deinit();
    for ([_][]const []const u8{ &.{ "run", "circle" }, &.{ "env", "--task", "circle" } }) |args| {
        var result = try project.zr(args);
        defer result.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expect(result.exit_code != 0);
        try std.testing.expect(std.mem.find(u8, result.stderr, "T_") != null);
        try std.testing.expect(std.mem.find(u8, result.stdout, "ran") == null);
    }
    const settings = "[tasks.a]\ncmd = \"echo\"\nenv = { T_A = \"${T_B}\", T_B = \"${T_A}\" }\n";
    try project.tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = settings });
    var result = try project.zr(&.{"list"});
    defer result.deinit();
    const text = "zr.toml: tasks.a: the value of T_";
    try std.testing.expect(std.mem.find(u8, result.stderr, text) != null);
    try std.testing.expectEqual(1, result.exit_code);
}

test "task env: a condition and the cache see what the task gets" {
    var project: Project = try .init();
    defer project.deinit();
    try project.expect(&.{ "run", "when" }, &.{"ran\n"});
    try project.expect(&.{ "run", "kept" }, &.{"eu shell\n"});
    try project.expect(&.{ "list", "kept", "--show-cache" }, &.{"cached"});
}

const ENV_FILE =
    \\# T_NO = comment
    \\T_HASH=ab#c # comment
    \\T_DOUBLE="a # \"b\"\tc" # comment
    \\T_SINGLE='a # \t "b"'
    \\export T_EXPORT=yes
    \\T_JSON={"a": "b"}
    \\T_OPEN="a
    \\T_BOTH="a" "b"
    \\T_EMPTY=
    \\no variable
    \\  T_TWICE = 1
    \\T_TWICE=2
    \\
;

test "task env: .env, env_file and --env-file are read alike" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const settings =
        \\[tasks.dotenv]
        \\cmd = "env | grep '^T_' | sort"
        \\
        \\[tasks.file]
        \\cmd = "env | grep '^T_' | sort"
        \\env_file = "own.env"
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = settings });
    try tmp.dir.writeFile(io, .{ .sub_path = "own.env", .data = ENV_FILE });
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    const expected =
        \\T_BOTH="a" "b"
        \\T_DOUBLE=a # "b"
    ++ "\tc\n" ++
        \\T_EMPTY=
        \\T_EXPORT=yes
        \\T_HASH=ab#c
        \\T_JSON={"a": "b"}
        \\T_OPEN="a
        \\T_SINGLE=a # \t "b"
        \\T_TWICE=2
        \\
    ;
    const cases = [_][]const []const u8{
        &.{ "run", "file" },
        &.{ "run", "dotenv", "--env-file", "own.env" },
        &.{ "run", "dotenv" },
    };
    for (cases, 0..) |args, index| {
        if (index == 2) try tmp.dir.writeFile(io, .{ .sub_path = ".env", .data = ENV_FILE });
        var result = try helpers.runZr(gpa, args, path);
        defer result.deinit();
        errdefer std.debug.print("{s}: {s}\n", .{ args[1], result.stderr });
        const output = result.stdout[0..std.mem.find(u8, result.stdout, "✓").?];
        try std.testing.expectEqualStrings(expected, output);
    }
    // A folder can have that name too.
    try tmp.dir.deleteFile(io, ".env");
    try tmp.dir.createDirPath(io, ".env");
    var result = try helpers.runZr(gpa, &.{ "run", "file" }, path);
    defer result.deinit();
    try std.testing.expectEqual(0, result.exit_code);
}
