//! `zr repo sync` and `zr repo status` with repositories that git really has.

const std = @import("std");
const io = std.testing.io;
const gpa = std.testing.allocator;
const helpers = @import("helpers.zig");

const REPOS = "[repos.lib]\nurl = \"../origin\"\npath = \"code/lib\"\n";

/// `origin` with one commit, and `work` with a zr-repos.toml that names it.
const Setup = struct {
    tmp: std.testing.TmpDir,

    fn init() !Setup {
        var self: Setup = .{ .tmp = std.testing.tmpDir(.{}) };
        try self.tmp.dir.createDirPath(io, "work");
        try self.tmp.dir.createDirPath(io, "home");
        try self.write("work/zr-repos.toml", REPOS);
        try self.git(".", &.{ "init", "-q", "-b", "main", "origin" });
        try self.commit("origin", "first");
        return self;
    }

    fn deinit(self: *Setup) void {
        self.tmp.cleanup();
    }

    fn write(self: *Setup, path: []const u8, text: []const u8) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = path, .data = text });
    }

    fn command(self: *Setup, folder: []const u8, argv: []const []const u8) !helpers.ZrResult {
        const path = try self.tmp.dir.realPathFileAlloc(io, folder, gpa);
        defer gpa.free(path);
        return helpers.runCommand(gpa, argv, path);
    }

    fn git(self: *Setup, folder: []const u8, args: []const []const u8) !void {
        const who = [_][]const u8{ "git", "-c", "user.name=t", "-c", "user.email=t@t" };
        const argv = try std.mem.concat(gpa, []const u8, &.{ &who, args });
        defer gpa.free(argv);
        var result = try self.command(folder, argv);
        defer result.deinit();
        errdefer std.debug.print("{s}\n", .{result.stderr});
        try std.testing.expectEqual(0, result.exit_code);
    }

    /// Adds a file that is called `name`, and a commit with it.
    fn commit(self: *Setup, folder: []const u8, name: []const u8) !void {
        const path = try std.fs.path.join(gpa, &.{ folder, name });
        defer gpa.free(path);
        try self.write(path, "text\n");
        try self.git(folder, &.{ "add", name });
        try self.git(folder, &.{ "commit", "-qm", name });
    }

    fn clone(self: *Setup) !void {
        try self.git("work", &.{ "clone", "-q", "../origin", "code/lib" });
    }

    fn has(self: *Setup, path: []const u8) bool {
        return if (self.tmp.dir.access(io, path, .{})) true else |_| false;
    }

    fn zr(self: *Setup, folder: []const u8, args: []const []const u8) !helpers.ZrResult {
        const path = try self.tmp.dir.realPathFileAlloc(io, folder, gpa);
        defer gpa.free(path);
        const home = try self.tmp.dir.realPathFileAlloc(io, "home", gpa);
        defer gpa.free(home);
        var environ = try helpers.testEnviron(gpa);
        defer environ.deinit();
        try environ.put("HOME", home);
        return helpers.runZrEnv(gpa, args, path, &environ);
    }

    /// Runs zr in `work` and fails unless it ends with `code` and prints `texts`.
    fn expect(
        self: *Setup,
        args: []const []const u8,
        code: u8,
        texts: []const []const u8,
    ) !void {
        var result = try self.zr("work", args);
        defer result.deinit();
        errdefer std.debug.print("{s}{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expectEqual(code, result.exit_code);
        for (texts) |text| {
            errdefer std.debug.print("where is \"{s}\"?\n", .{text});
            const is_there = std.mem.find(u8, result.stdout, text) != null or
                std.mem.find(u8, result.stderr, text) != null;
            try std.testing.expect(is_there);
        }
    }
};

test "repo sync: clones, and then takes what is new" {
    var setup: Setup = try .init();
    defer setup.deinit();
    try setup.expect(&.{ "repo", "sync" }, 0, &.{"cloned"});
    try std.testing.expect(setup.has("work/code/lib/first"));
    try setup.commit("origin", "second");
    try setup.expect(&.{ "repo", "sync" }, 0, &.{"pulled"});
    try std.testing.expect(setup.has("work/code/lib/second"));
    try setup.expect(&.{ "repo", "sync" }, 0, &.{"up-to-date"});
}

test "repo sync: leaves another branch as it is" {
    var setup: Setup = try .init();
    defer setup.deinit();
    try setup.clone();
    try setup.git("work/code/lib", &.{ "switch", "-qc", "feature" });
    try setup.commit("origin", "second");
    try setup.expect(&.{ "repo", "sync" }, 0, &.{ "skipped", "feature", "main" });
    try std.testing.expect(!setup.has("work/code/lib/second"));
}

test "repo sync: does not merge" {
    var setup: Setup = try .init();
    defer setup.deinit();
    try setup.clone();
    try setup.commit("work/code/lib", "own");
    try setup.commit("origin", "second");
    try setup.expect(&.{ "repo", "sync" }, 1, &.{ "failed", "fast-forward" });
    try std.testing.expect(!setup.has("work/code/lib/second"));
}

test "repo sync: a folder that is no repository" {
    var setup: Setup = try .init();
    defer setup.deinit();
    // git would go to the repository around it.
    try setup.git(".", &.{ "clone", "-q", "origin", "around" });
    try setup.commit("origin", "second");
    try setup.tmp.dir.createDirPath(io, "around/code/lib");
    try setup.write("around/zr-repos.toml", REPOS);
    for ([_][]const u8{ "sync", "status" }) |name| {
        var result = try setup.zr("around", &.{ "repo", name });
        defer result.deinit();
        errdefer std.debug.print("{s}{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expectEqual(1, result.exit_code);
        try std.testing.expect(std.mem.find(u8, result.stdout, "no git repository") != null);
    }
    try std.testing.expect(!setup.has("around/second"));
}

test "repo sync: says why git failed" {
    var setup: Setup = try .init();
    defer setup.deinit();
    try setup.write("work/zr-repos.toml", "[repos.lib]\nurl = \"../typo\"\npath = \"lib\"\n");
    try setup.expect(&.{ "repo", "sync" }, 1, &.{"repository '../typo' does not exist"});
}

test "repo status: branch, commits and files" {
    var setup: Setup = try .init();
    defer setup.deinit();
    try setup.clone();
    try setup.expect(&.{ "repo", "status" }, 0, &.{ "✓ lib", "main" });
    try setup.commit("work/code/lib", "own");
    try setup.commit("origin", "second");
    try setup.git("work/code/lib", &.{ "fetch", "-q" });
    try setup.write("work/code/lib/first", "other\n");
    try setup.write("work/code/lib/new", "");
    const texts = [_][]const u8{ "⚠ lib", "[↑1 ↓1]", "1 modified", "1 untracked" };
    try setup.expect(&.{ "repo", "status" }, 1, &texts);

    var result = try setup.zr("work", &.{ "repo", "status", "--format", "json" });
    defer result.deinit();
    try std.testing.expectEqual(1, result.exit_code);
    const Repo = struct {
        name: []const u8,
        path: []const u8,
        state: []const u8,
        problem: ?[]const u8 = null,
        branch: ?[]const u8,
        ahead: u32,
        behind: u32,
        modified: u32,
        untracked: u32,
    };
    const Status = struct { repositories: []const Repo };
    const status = try std.json.parseFromSlice(Status, gpa, result.stdout, .{});
    defer status.deinit();
    const lib: Repo = .{
        .name = "lib",
        .path = "code/lib",
        .state = "changed",
        .branch = "main",
        .ahead = 1,
        .behind = 1,
        .modified = 1,
        .untracked = 1,
    };
    try std.testing.expectEqualDeep(@as([]const Repo, &.{lib}), status.value.repositories);
}

test "workspace sync: counts in its own folder only" {
    var setup: Setup = try .init();
    defer setup.deinit();
    try setup.write("work/zr.toml", "[tasks.t]\ncmd = \"true\"\n");
    try setup.tmp.dir.createDirPath(io, "work/below");
    var synced = try setup.zr("work/below", &.{ "workspace", "sync" });
    defer synced.deinit();
    try std.testing.expectEqual(0, synced.exit_code);
    try setup.expect(&.{ "workspace", "list" }, 0, &.{"code/lib"});
    try setup.tmp.dir.createDirPath(io, "other/member");
    try setup.write("other/zr.toml", "[workspace]\nmembers = [\"member\"]\n");
    try setup.write("other/member/zr.toml", "[tasks.t]\ncmd = \"true\"\n");
    var result = try setup.zr("other", &.{ "workspace", "list" });
    defer result.deinit();
    errdefer std.debug.print("{s}{s}\n", .{ result.stdout, result.stderr });
    try std.testing.expect(std.mem.find(u8, result.stdout, "code/lib") == null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "member") != null);
}
