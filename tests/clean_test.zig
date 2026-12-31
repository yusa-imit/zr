//! `zr clean` deletes what zr has written down, and its preview names all of that. Each test has a
//! home and a project of its own.

const std = @import("std");
const io = std.testing.io;
const gpa = std.testing.allocator;
const helpers = @import("helpers.zig");

/// What zr writes, and the option that deletes it. Nothing deletes a file without one.
const FILES = [_]struct { path: []const u8, option: ?[]const u8, shown: []const u8 }{
    .{ .path = "project/.zr/cache/t/a-b/output", .option = "--cache", .shown = ".zr/cache" },
    .{ .path = "home/.zr/cache/1f", .option = "--cache", .shown = "home/.zr/cache" },
    .{ .path = "project/.zr_history", .option = "--history", .shown = ".zr_history" },
    .{
        .path = "project/.zr/last-failures.txt",
        .option = "--history",
        .shown = ".zr/last-failures.txt",
    },
    .{ .path = "project/.zr/failures/t.json", .option = "--history", .shown = ".zr/failures" },
    .{
        .path = "home/.zr/toolchains/node/bin/node",
        .option = "--toolchains",
        .shown = "home/.zr/toolchains",
    },
    .{
        .path = "home/.zr/plugins/p/plugin.toml",
        .option = "--plugins",
        .shown = "home/.zr/plugins",
    },
    .{
        .path = "home/.zr/synthetic-workspace/metadata.json",
        .option = "--synthetic",
        .shown = "home/.zr/synthetic-workspace",
    },
    .{ .path = "home/.zr/aliases.toml", .option = null, .shown = "" },
    .{ .path = "home/.zr_history", .option = null, .shown = "" },
    .{ .path = "project/out/app", .option = null, .shown = "" },
};

const Sandbox = struct {
    tmp: std.testing.TmpDir,

    fn init(has_files: bool) !Sandbox {
        var self: Sandbox = .{ .tmp = std.testing.tmpDir(.{}) };
        try self.tmp.dir.createDirPath(io, "home");
        try self.tmp.dir.createDirPath(io, "project");
        // Without one, zr would go to a zr.toml above.
        try self.tmp.dir.writeFile(io, .{ .sub_path = "project/zr.toml", .data = "" });
        if (!has_files) return self;
        for (FILES) |file| {
            try self.tmp.dir.createDirPath(io, std.fs.path.dirname(file.path).?);
            try self.tmp.dir.writeFile(io, .{ .sub_path = file.path, .data = "x" });
        }
        return self;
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
        return if (self.tmp.dir.access(io, path, .{})) true else |_| false;
    }
};

/// Whether `args` say to delete the files that `option` stands for.
fn isMeant(args: []const []const u8, option: ?[]const u8) bool {
    const name = option orelse return false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--all") or std.mem.eql(u8, arg, name)) return true;
    }
    return false;
}

/// Checks that `stdout` has one line with `verb` for each place that `args` mean, and no other.
fn expectLines(stdout: []const u8, verb: []const u8, args: []const []const u8) !void {
    var count: usize = 0;
    for (FILES) |file| if (isMeant(args, file.option)) {
        count += 1;
        const text = try std.fmt.allocPrint(gpa, "{s} (1B)\n", .{file.shown});
        defer gpa.free(text);
        try std.testing.expect(std.mem.find(u8, stdout, text) != null);
    };
    try std.testing.expectEqual(count, std.mem.count(u8, stdout, verb));
}

test "clean: the preview names all that the command deletes, and it deletes nothing else" {
    const variants = [_][]const []const u8{
        &.{ "clean", "--cache" },     &.{ "clean", "--history" },
        &.{ "clean", "--plugins" },   &.{ "clean", "--toolchains" },
        &.{ "clean", "--synthetic" }, &.{ "clean", "--history", "--cache" },
        &.{ "clean", "--all" },
    };
    for (variants) |args| {
        var sandbox: Sandbox = try .init(true);
        defer sandbox.deinit();
        const dry_args = try std.mem.concat(gpa, []const u8, &.{ args, &.{"--dry-run"} });
        defer gpa.free(dry_args);
        var preview = try sandbox.zr(dry_args);
        defer preview.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ preview.stdout, preview.stderr });
        try std.testing.expectEqual(0, preview.exit_code);
        try expectLines(preview.stdout, "Would delete ", args);
        for (FILES) |file| try std.testing.expect(sandbox.has(file.path));

        var result = try sandbox.zr(args);
        defer result.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expectEqual(0, result.exit_code);
        try expectLines(result.stdout, "Deleted ", args);
        for (FILES) |file| {
            try std.testing.expectEqual(!isMeant(args, file.option), sandbox.has(file.path));
        }
    }
}

test "clean: --history deletes what the project has run" {
    var sandbox: Sandbox = try .init(false);
    defer sandbox.deinit();
    const settings = "[tasks.bad]\ncmd = \"exit 3\"\n";
    try sandbox.tmp.dir.writeFile(io, .{ .sub_path = "project/zr.toml", .data = settings });
    var failed = try sandbox.zr(&.{ "run", "bad" });
    defer failed.deinit();
    var cleaned = try sandbox.zr(&.{ "clean", "--history" });
    defer cleaned.deinit();
    try std.testing.expectEqual(0, cleaned.exit_code);

    var history = try sandbox.zr(&.{"history"});
    defer history.deinit();
    try std.testing.expect(std.mem.find(u8, history.stdout, "bad") == null);
    var again = try sandbox.zr(&.{ "run", "--retry-failed" });
    defer again.deinit();
    try std.testing.expect(std.mem.find(u8, again.stdout, "No previous failures") != null);
}

test "clean: nothing to delete" {
    var sandbox: Sandbox = try .init(false);
    defer sandbox.deinit();
    for ([_][]const []const u8{ &.{ "clean", "--all" }, &.{ "clean", "--all", "-n" } }) |args| {
        var result = try sandbox.zr(args);
        defer result.deinit();
        try std.testing.expectEqual(0, result.exit_code);
        try std.testing.expectEqualStrings("Nothing to delete\n", result.stdout);
        try std.testing.expect(!sandbox.has("home/.zr") and !sandbox.has("project/.zr"));
    }
}

test "clean: with something wrong or no option, it deletes nothing" {
    const cases = [_]struct { []const []const u8, u8, []const u8, []const u8 }{
        .{ &.{ "clean", "--cache", "--histroy" }, 1, "", "clean: unknown option --histroy" },
        .{ &.{ "clean", "--all", "cache" }, 1, "", "clean: 'cache'?\n\n  Hint: zr clean --help" },
        .{ &.{"clean"}, 0, "Usage: zr clean", "" },
        .{ &.{ "clean", "--help", "--all" }, 0, "Usage: zr clean", "" },
        .{ &.{ "clean", "--dry-run" }, 0, "Usage: zr clean", "" },
    };
    for (cases) |case| {
        const args, const code, const stdout, const stderr = case;
        var sandbox: Sandbox = try .init(true);
        defer sandbox.deinit();
        var result = try sandbox.zr(args);
        defer result.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expectEqual(code, result.exit_code);
        try std.testing.expect(std.mem.find(u8, result.stdout, stdout) != null);
        try std.testing.expect(std.mem.find(u8, result.stderr, stderr) != null);
        for (FILES) |file| try std.testing.expect(sandbox.has(file.path));
    }
}
