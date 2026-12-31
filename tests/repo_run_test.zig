//! `zr repo run`: a task in several repositories.

const std = @import("std");
const io = std.testing.io;
const gpa = std.testing.allocator;
const helpers = @import("helpers.zig");

const REPOS =
    \\[repos.app]
    \\url = "none"
    \\path = "code/app"
    \\tags = ["service", "zig"]
    \\[repos.lib]
    \\url = "none"
    \\path = "code/lib"
    \\tags = ["lib"]
    \\[repos.docs]
    \\url = "none"
    \\path = "code/docs"
    \\[deps]
    \\app = ["lib"]
    \\
;

const APP =
    \\[tasks.gen]
    \\cmd = "echo ran-gen"
    \\[tasks.build]
    \\cmd = "echo ran-app; ls"
    \\deps = ["gen"]
    \\[tasks.much]
    \\cmd = "head -c 300000 /dev/zero | tr '\\0' x; echo; echo at-the-end"
    \\[tasks.one]
    \\cmd = "mkdir lock || exit 1; sleep 0.1; rmdir lock"
    \\[tasks.other]
    \\cmd = "mkdir lock || exit 1; sleep 0.1; rmdir lock"
    \\[tasks.both]
    \\deps = ["one", "other"]
    \\[tasks.bad]
    \\cmd = "echo why-it-failed; exit 3"
    \\
;

const Workspace = struct {
    tmp: std.testing.TmpDir,

    fn init() !Workspace {
        const tmp = std.testing.tmpDir(.{});
        const files = [_][2][]const u8{
            .{ "zr-repos.toml", REPOS },
            .{ "code/app/zr.toml", APP },
            .{ "code/lib/zr.toml", "[tasks.build]\ncmd = \"echo ran-lib\"\n" },
            .{ "code/docs/zr.toml", "[tasks.spell]\ncmd = \"echo ran-spell\"\n" },
        };
        for (files) |file| {
            const path, const text = file;
            if (std.fs.path.dirname(path)) |folder| try tmp.dir.createDirPath(io, folder);
            try tmp.dir.writeFile(io, .{ .sub_path = path, .data = text });
        }
        return .{ .tmp = tmp };
    }

    fn deinit(self: *Workspace) void {
        self.tmp.cleanup();
    }

    fn run(self: *Workspace, folder: []const u8, args: []const []const u8) !helpers.ZrResult {
        const path = try self.tmp.dir.realPathFileAlloc(io, folder, gpa);
        defer gpa.free(path);
        return helpers.runZr(gpa, args, path);
    }

    /// Fails unless zr succeeds and prints each of `texts` once, in this order.
    fn expect(self: *Workspace, args: []const []const u8, texts: []const []const u8) !void {
        var result = try self.run(".", args);
        defer result.deinit();
        try expectOutput(&result, 0, texts);
    }

    fn git(self: *Workspace, folder: []const u8, args: []const []const u8) !void {
        const path = try self.tmp.dir.realPathFileAlloc(io, folder, gpa);
        defer gpa.free(path);
        const identity = [_][]const u8{ "git", "-c", "user.name=t", "-c", "user.email=t@t" };
        const argv = try std.mem.concat(gpa, []const u8, &.{ &identity, args });
        defer gpa.free(argv);
        const result = try std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .path = path } });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(0, result.term.exited);
    }
};

fn expectOutput(result: *const helpers.ZrResult, code: u8, texts: []const []const u8) !void {
    errdefer std.debug.print("{s}{s}\n", .{ result.stdout, result.stderr });
    try std.testing.expectEqual(code, result.exit_code);
    var end: usize = 0;
    for (texts) |text| {
        errdefer std.debug.print("where is \"{s}\"?\n", .{text});
        try std.testing.expectEqual(1, std.mem.count(u8, result.stdout, text));
        const start = std.mem.find(u8, result.stdout, text).?;
        try std.testing.expect(start >= end);
        end = start + text.len;
    }
}

fn has(result: *const helpers.ZrResult, text: []const u8) bool {
    return std.mem.find(u8, result.stdout, text) != null or
        std.mem.find(u8, result.stderr, text) != null;
}

test "repo run: what the task needs, in the order of the repositories, in their folders" {
    var workspace: Workspace = try .init();
    defer workspace.deinit();
    const texts = [_][]const u8{ "ran-lib", "ran-gen", "ran-app", "zr.toml" };
    try workspace.expect(&.{ "repo", "run", "build" }, &texts);
}

test "repo run: a repository without the task is left out" {
    var workspace: Workspace = try .init();
    defer workspace.deinit();
    try workspace.expect(&.{ "repo", "run", "spell" }, &.{"ran-spell"});
    var result = try workspace.run(".", &.{ "repo", "run", "nobody-has-it" });
    defer result.deinit();
    try expectOutput(&result, 1, &.{});
}

test "repo run: a repository that is not cloned" {
    var workspace: Workspace = try .init();
    defer workspace.deinit();
    try workspace.tmp.dir.deleteTree(io, "code/lib");
    var result = try workspace.run(".", &.{ "repo", "run", "build" });
    defer result.deinit();
    try expectOutput(&result, 1, &.{"ran-app"});
    try std.testing.expect(has(&result, "code/lib"));
    try std.testing.expect(has(&result, "zr repo sync"));
    const args = [_][]const u8{ "repo", "run", "build", "--repos=lib", "--affected", "HEAD" };
    var affected = try workspace.run(".", &args);
    defer affected.deinit();
    try expectOutput(&affected, 1, &.{});
    try std.testing.expect(has(&affected, "zr repo sync"));
}

test "repo run: a task that prints much" {
    var workspace: Workspace = try .init();
    defer workspace.deinit();
    try workspace.expect(&.{ "repo", "run", "much" }, &.{"at-the-end"});
}

test "repo run: what a task that fails prints" {
    var workspace: Workspace = try .init();
    defer workspace.deinit();
    var result = try workspace.run(".", &.{ "repo", "run", "bad" });
    defer result.deinit();
    try expectOutput(&result, 1, &.{"why-it-failed"});
}

test "repo run: --jobs" {
    var workspace: Workspace = try .init();
    defer workspace.deinit();
    try workspace.expect(&.{ "repo", "run", "both", "--jobs", "1" }, &.{});
    try workspace.expect(&.{ "--jobs=1", "repo", "run", "both" }, &.{});
}

test "repo run: options with their value after =" {
    var workspace: Workspace = try .init();
    defer workspace.deinit();
    var result = try workspace.run(".", &.{ "repo", "run", "build", "--tags=lib,other" });
    defer result.deinit();
    try expectOutput(&result, 0, &.{"ran-lib"});
    try std.testing.expect(!has(&result, "ran-app"));
    var other = try workspace.run(".", &.{ "repo", "run", "build", "--repos=app" });
    defer other.deinit();
    try expectOutput(&other, 0, &.{"ran-app"});
    try std.testing.expect(!has(&other, "ran-lib"));
}

test "repo run: names that no repository has" {
    var workspace: Workspace = try .init();
    defer workspace.deinit();
    for ([_][]const u8{ "--repos=lib,typo", "--tags=typo", "--nonsense" }) |option| {
        var result = try workspace.run(".", &.{ "repo", "run", "build", option });
        defer result.deinit();
        try expectOutput(&result, 1, &.{});
        const word = if (std.mem.eql(u8, option, "--nonsense")) option else "typo";
        try std.testing.expect(has(&result, word));
        try std.testing.expect(!has(&result, "ran-"));
    }
}

test "repo run: from below, and with the file somewhere else" {
    var workspace: Workspace = try .init();
    defer workspace.deinit();
    var below = try workspace.run("code/app", &.{ "repo", "run", "build" });
    defer below.deinit();
    try expectOutput(&below, 0, &.{ "ran-lib", "ran-app" });
    const args = [_][]const u8{ "repo", "run", "build", "--config", "../zr-repos.toml" };
    var given = try workspace.run("code", &args);
    defer given.deinit();
    try expectOutput(&given, 0, &.{ "ran-lib", "ran-app" });
}

test "repo run: --affected runs only where something changed" {
    var workspace: Workspace = try .init();
    defer workspace.deinit();
    for ([_][]const u8{ "code/app", "code/lib", "code/docs" }) |folder| {
        try workspace.git(folder, &.{ "init", "-q", "." });
        try workspace.git(folder, &.{ "add", "." });
        try workspace.git(folder, &.{ "commit", "-qm", "all" });
    }
    try workspace.tmp.dir.writeFile(io, .{ .sub_path = "code/lib/new.txt", .data = "" });
    var result = try workspace.run(".", &.{ "repo", "run", "build", "--affected", "HEAD" });
    defer result.deinit();
    try expectOutput(&result, 0, &.{"ran-lib"});
    try std.testing.expect(!has(&result, "ran-app"));

    // A base that a repository does not have is no reason to leave it out.
    var unknown = try workspace.run(".", &.{ "repo", "run", "build", "--affected" });
    defer unknown.deinit();
    try expectOutput(&unknown, 1, &.{});
    try std.testing.expect(has(&unknown, "origin/main"));
}

test "repo run: a dependency that is no repository" {
    var workspace: Workspace = try .init();
    defer workspace.deinit();
    const file = "[repos.app]\nurl = \"none\"\npath = \"code/app\"\n[deps]\napp = [\"typo\"]\n";
    try workspace.tmp.dir.writeFile(io, .{ .sub_path = "zr-repos.toml", .data = file });
    var result = try workspace.run(".", &.{ "repo", "run", "build" });
    defer result.deinit();
    try expectOutput(&result, 1, &.{});
    try std.testing.expect(has(&result, "typo"));
}

test "repo graph: the formats" {
    var workspace: Workspace = try .init();
    defer workspace.deinit();
    const dot = [_][]const u8{ "digraph", "\"app\" -> \"lib\"" };
    try workspace.expect(&.{ "repo", "graph", "--format", "dot" }, &dot);
    try workspace.expect(&.{ "repo", "graph", "--format=dot" }, &.{"digraph"});
    var result = try workspace.run(".", &.{ "repo", "graph", "--format=json" });
    defer result.deinit();
    try expectOutput(&result, 0, &.{});
    const graph = try std.json.parseFromSlice(std.json.Value, gpa, result.stdout, .{});
    defer graph.deinit();
    try std.testing.expectEqual(3, graph.value.object.get("repositories").?.array.items.len);
}
