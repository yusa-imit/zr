//! Short names for commands: from `zr alias add` and from the table `alias` of `~/.zrconfig`.

const std = @import("std");
const io = std.testing.io;
const gpa = std.testing.allocator;
const helpers = @import("helpers.zig");

const SETTINGS =
    \\[tasks.build]
    \\cmd = "printf 'build|' >> runs.txt"
    \\
    \\[tasks.test]
    \\cmd = "printf 'test|' >> runs.txt"
    \\deps = ["build"]
    \\
    \\[tasks.bad]
    \\cmd = "exit 3"
    \\
    \\[tasks.say]
    \\cmd = "printf '%s|' \"$TEXT\" >> runs.txt"
    \\env = { TEXT = "{{text}}" }
    \\params = [{ name = "text" }]
    \\
;

/// A project, and a home of its own.
const Sandbox = struct {
    tmp: std.testing.TmpDir,

    fn init(config: ?[]const u8, added: ?[]const u8) !Sandbox {
        const tmp = std.testing.tmpDir(.{});
        try tmp.dir.createDirPath(io, "home");
        try tmp.dir.createDirPath(io, "project");
        try tmp.dir.writeFile(io, .{ .sub_path = "project/zr.toml", .data = SETTINGS });
        if (config) |text| {
            try tmp.dir.writeFile(io, .{ .sub_path = "home/.zrconfig", .data = text });
        }
        if (added) |text| {
            try tmp.dir.createDirPath(io, "home/.zr");
            try tmp.dir.writeFile(io, .{ .sub_path = "home/.zr/aliases.toml", .data = text });
        }
        return .{ .tmp = tmp };
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }

    fn zr(self: *Sandbox, args: []const []const u8) !helpers.ZrResult {
        const home = try self.tmp.dir.realPathFileAlloc(io, "home", gpa);
        defer gpa.free(home);
        const project = try self.tmp.dir.realPathFileAlloc(io, "project", gpa);
        defer gpa.free(project);
        var env = try std.testing.environ.createMap(gpa);
        defer env.deinit();
        try env.put("HOME", home);
        try env.put("USERPROFILE", home);
        return helpers.runZrEnv(gpa, args, project, &env);
    }

    fn has(self: *Sandbox, path: []const u8) bool {
        var home = self.tmp.dir.openDir(io, "home", .{}) catch return false;
        defer home.close(io);
        return if (home.access(io, path, .{})) true else |_| false;
    }

    /// Runs zr and checks its exit code, which tasks ran, and what it says.
    fn expect(
        self: *Sandbox,
        args: []const []const u8,
        code: u8,
        runs: []const u8,
        text: []const u8,
    ) !void {
        var result = try self.zr(args);
        defer result.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
        const path = "project/runs.txt";
        const found = self.tmp.dir.readFileAlloc(io, path, gpa, .limited(1 << 16)) catch "";
        defer gpa.free(found);
        try std.testing.expectEqualStrings(runs, found);
        try std.testing.expectEqual(code, result.exit_code);
        const is_said = std.mem.find(u8, result.stdout, text) != null or
            std.mem.find(u8, result.stderr, text) != null;
        try std.testing.expect(is_said);
        self.tmp.dir.deleteFile(io, path) catch {};
    }
};

test "alias: add, list, show, change and remove" {
    var sandbox: Sandbox = try .init(null, null);
    defer sandbox.deinit();
    try sandbox.expect(&.{ "alias", "list" }, 0, "", "No aliases defined");
    try sandbox.expect(&.{ "alias", "add", "b", "run build" }, 0, "", "b -> run build");
    try sandbox.expect(&.{"b"}, 0, "build|", "");
    try sandbox.expect(&.{ "alias", "set", "b", "run test --only" }, 0, "", "Updated");
    try sandbox.expect(&.{ "alias", "add", "a_1-x", "list" }, 0, "", "");
    const all = "  a_1-x -> list\n  b -> run test --only\n";
    try sandbox.expect(&.{ "alias", "list" }, 0, "", all);
    try sandbox.expect(&.{ "alias", "ls" }, 0, "", all);
    for ([_][]const u8{ "show", "get" }) |command| {
        try sandbox.expect(&.{ "alias", command, "b" }, 0, "", "b -> run test --only\n");
        try sandbox.expect(&.{ "alias", command, "c" }, 1, "", "'c'");
    }
    for ([_][]const u8{ "remove", "rm", "delete" }) |command| {
        try sandbox.expect(&.{ "alias", "add", "c", "list" }, 0, "", "");
        try sandbox.expect(&.{ "alias", command, "c" }, 0, "", "");
        try sandbox.expect(&.{ "alias", command, "c" }, 1, "", "'c'");
        try sandbox.expect(&.{"c"}, 1, "", "Unknown command: c");
    }
    try sandbox.expect(&.{"b"}, 0, "test|", "");
}

test "alias: what add refuses" {
    var sandbox: Sandbox = try .init(null, null);
    defer sandbox.deinit();
    const add = [_][]const u8{ "alias", "add" };
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &(add ++ .{ "", "list" }), "name" },
        .{ &(add ++ .{ "a@b", "list" }), "name" },
        .{ &(add ++ .{ "a", "" }), "command" },
        .{ &(add ++ .{"a"}), "zr alias add <name> <command>" },
        // Nobody would ever get to it.
        .{ &(add ++ .{ "run", "list" }), "'run' is a command of zr" },
        // The shell has taken it apart, and zr does not know what belongs together.
        .{ &(add ++ .{ "a", "run", "build" }), "in quotes" },
        .{ &(add ++ .{ "a", "run 'build" }), "quote" },
        .{ &.{ "alias", "ad", "a", "list" }, "'ad'" },
    };
    for (cases) |case| try sandbox.expect(case[0], 1, "", case[1]);
    try std.testing.expect(!sandbox.has(".zr"));
}

test "alias: the words of a command, and those after the alias" {
    var sandbox: Sandbox = try .init(
        \\[alias]
        \\s = "run say 'two  words'"
        \\n = "run say"
        \\o = "run build --"
        \\
    , null);
    defer sandbox.deinit();
    try sandbox.expect(&.{"s"}, 0, "two  words|", "");
    try sandbox.expect(&.{ "n", "a b" }, 0, "a b|", "");
    try sandbox.expect(&.{ "n", "x", "--dry-run" }, 0, "", "Dry run");
    try sandbox.expect(&.{ "--dry-run", "o" }, 0, "", "Dry run");
}

test "alias: several commands" {
    var sandbox: Sandbox = try .init(null, null);
    defer sandbox.deinit();
    const both = "run build && run say x&&y && run test --only";
    try sandbox.expect(&.{ "alias", "add", "all", both }, 0, "", "");
    try sandbox.expect(&.{"all"}, 0, "build|x&&y|test|", "");
    // As in a shell, what comes after belongs to the last one. A preview is for all.
    try sandbox.expect(&.{ "alias", "add", "two", "run build && run say" }, 0, "", "");
    try sandbox.expect(&.{ "two", "z" }, 0, "build|z|", "");
    try sandbox.expect(&.{ "two", "z", "--dry-run" }, 0, "", "Dry run");
    // The first failure is the end.
    try sandbox.expect(&.{ "alias", "add", "stop", "run bad && run build" }, 0, "", "");
    try sandbox.expect(&.{"stop"}, 1, "", "");
}

test "alias: one that leads back to itself" {
    const config = "[alias]\na = \"b\"\nself = \"self --only\"\n";
    var sandbox: Sandbox = try .init(config, "b = \"c\"\nc = \"a x\"\n");
    defer sandbox.deinit();
    try sandbox.expect(&.{"a"}, 1, "", "a → b → c → a");
    try sandbox.expect(&.{"self"}, 1, "", "self → self");
    // To stand twice in a command is no circle.
    try sandbox.expect(&.{ "alias", "add", "b", "run build" }, 0, "", "");
    try sandbox.expect(&.{ "alias", "add", "twice", "b && b" }, 0, "", "");
    try sandbox.expect(&.{"twice"}, 0, "build|build|", "");
}

test "alias: ~/.zrconfig comes first, and a command of zr before both" {
    var sandbox: Sandbox = try .init(
        \\# Other tables are none of our business.
        \\[prompt]
        \\color = true
        \\[alias]
        \\x = "run build" # first
        \\list = "run bad"
        \\
    , "x = \"run test\"\nshow = \"run bad\"\n");
    defer sandbox.deinit();
    try sandbox.expect(&.{"x"}, 0, "build|", "");
    try sandbox.expect(&.{"list"}, 0, "", "test");
    try sandbox.expect(&.{ "alias", "list" }, 0, "", "x -> run build");
}

test "alias: a file with a mistake is named with the line" {
    const cases = [_]struct { ?[]const u8, ?[]const u8, []const u8 }{
        .{ "[alias]\nx = run\n", null, ".zrconfig:2:" },
        .{ "[alias]\nx = 3\n", null, ".zrconfig:2:" },
        .{ null, "y = \"run \"build\"\"\n", "aliases.toml:1:" },
    };
    for (cases) |case| {
        var sandbox: Sandbox = try .init(case[0], case[1]);
        defer sandbox.deinit();
        try sandbox.expect(&.{"x"}, 1, "", case[2]);
        try sandbox.expect(&.{ "alias", "add", "z", "list" }, 1, "", case[2]);
        // The commands of zr do not need the file.
        try sandbox.expect(&.{ "run", "build" }, 0, "build|", "");
    }
}
