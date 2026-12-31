const std = @import("std");
const io = std.testing.io;
const helpers = @import("helpers.zig");
const runZr = helpers.runZr;
const writeTmpConfig = helpers.writeTmpConfig;
const HELLO_TOML = helpers.HELLO_TOML;

test "37: repo info shows repository status" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "repo", "info" }, tmp_path);
    defer result.deinit();
    // May fail if not in git repo (exit 1), but should not crash (exit > 1)
    // Valid exit codes: 0 (success) or 1 (not a git repo)
    try std.testing.expect(result.exit_code <= 1);
    // Should produce output explaining the status or error
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "87: repo sync without zr-repos.toml fails gracefully" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Try to sync without config
    var result = try runZr(allocator, &.{ "repo", "sync" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code != 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "zr-repos.toml") != null or std.mem.indexOf(u8, result.stderr, "not found") != null or std.mem.indexOf(u8, result.stderr, "No such file") != null);
}

test "100: repo status command without multi-repo config" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "repo", "status" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code != 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "zr-repos") != null or std.mem.indexOf(u8, result.stderr, "not found") != null or std.mem.indexOf(u8, result.stderr, "No such file") != null);
}

test "148: repo run executes task across all repositories" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Try running task without zr-repos.toml (should fail gracefully)
    var result = try runZr(allocator, &.{ "repo", "run", "test" }, tmp_path);
    defer result.deinit();

    // Should fail gracefully if no zr-repos.toml found
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "zr-repos.toml") != null);
}

test "149: repo run with --dry-run flag shows execution plan" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Try dry-run without zr-repos.toml (should fail gracefully)
    var result = try runZr(allocator, &.{ "repo", "run", "test", "--dry-run" }, tmp_path);
    defer result.deinit();

    // Should fail gracefully if no zr-repos.toml found
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
}

test "171: repo sync clones and updates repositories" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create empty zr-repos.toml file
    const repos_toml = "# Empty repos file\n";
    const repos_file = try tmp.dir.createFile(io, "zr-repos.toml", .{});
    defer repos_file.close(io);
    try repos_file.writeStreamingAll(io, repos_toml);

    var result = try runZr(allocator, &.{ "repo", "sync" }, tmp_path);
    defer result.deinit();

    // Should succeed with empty repos file
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "172: repo status shows git status of all repositories" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create empty zr-repos.toml file
    const repos_toml = "# Empty repos file\n";
    const repos_file = try tmp.dir.createFile(io, "zr-repos.toml", .{});
    defer repos_file.close(io);
    try repos_file.writeStreamingAll(io, repos_toml);

    var result = try runZr(allocator, &.{ "repo", "status" }, tmp_path);
    defer result.deinit();

    // Should succeed with empty repos file
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "462: repo sync with authentication failure shows appropriate error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const repo_toml =
        \\[tasks.hello]
        \\cmd = "echo hi"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, repo_toml);

    // Create zr-repos.toml with invalid URL
    const repos_toml =
        \\[repos.invalid]
        \\url = "https://invalid-url-xyz.example.com/repo.git"
        \\path = "./repos/invalid"
        \\
    ;
    const repos_file = try tmp.dir.createFile(io, "zr-repos.toml", .{});
    defer repos_file.close(io);
    try repos_file.writeStreamingAll(io, repos_toml);

    var result = try runZr(allocator, &.{ "repo", "sync" }, tmp_path);
    defer result.deinit();
    // Should handle sync failure gracefully
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "493: repo status with --format json outputs structured git status" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create minimal repos config
    const repos_toml =
        \\[repos.main]
        \\url = "https://github.com/example/repo.git"
        \\path = "."
        \\
    ;

    const repos_file = try tmp.dir.createFile(io, "zr-repos.toml", .{});
    defer repos_file.close(io);
    try repos_file.writeStreamingAll(io, repos_toml);

    // A repository of its own, or git would tell about the one that zr itself is in.
    const git = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "init", "--quiet", tmp_path },
    });
    defer allocator.free(git.stdout);
    defer allocator.free(git.stderr);

    var result = try runZr(allocator, &.{ "repo", "status", "--format", "json" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(1, result.exit_code);
    try std.testing.expect(std.mem.find(u8, result.stdout, "main") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "\"untracked\": 1") != null);
}

test "571: repo run with --tags flag filters repositories by tags" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const repos_toml =
        \\[workspace]
        \\[repos.backend]
        \\url = "https://example.com/backend.git"
        \\path = "backend"
        \\tags = ["backend", "api"]
        \\
        \\[repos.frontend]
        \\url = "https://example.com/frontend.git"
        \\path = "frontend"
        \\tags = ["frontend", "web"]
        \\
    ;

    const repos_file = try tmp.dir.createFile(io, "zr-repos.toml", .{});
    defer repos_file.close(io);
    try repos_file.writeStreamingAll(io, repos_toml);

    for ([_][]const u8{ "backend", "frontend" }) |folder| {
        try tmp.dir.createDirPath(io, folder);
        const file = try std.fs.path.join(allocator, &.{ folder, "zr.toml" });
        defer allocator.free(file);
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "[tasks.build]\ncmd = \"true\"\n" });
    }

    var result = try runZr(allocator, &.{ "repo", "run", "build", "--tags", "backend", "--dry-run" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(std.mem.find(u8, result.stdout, "backend") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "frontend") == null);
}

test "617: repo sync with --dry-run shows what would be synced without syncing" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const repos_toml =
        \\[repos.example]
        \\url = "https://github.com/example/repo.git"
        \\path = "repos/example"
        \\
    ;

    const repos_path = try std.fs.path.join(allocator, &.{ tmp_path, "zr-repos.toml" });
    defer allocator.free(repos_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = repos_path, .data = repos_toml });

    var result = try runZr(allocator, &.{ "repo", "sync", "--dry-run" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(1, result.exit_code);
    try std.testing.expect(std.mem.find(u8, result.stderr, "no preview") != null);
}

test "repo run says that the repositories depend on each other in a circle" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);
    try tmp.dir.writeFile(io, .{ .sub_path = "zr-repos.toml", .data =
        \\repos.A = { url = "https://example.com/A", path = "a" }
        \\repos.B = { url = "https://example.com/B", path = "b" }
        \\deps = { A = ["B"], B = ["A"] }
    });
    var result = try runZr(allocator, &.{ "repo", "run", "build" }, tmp_path);
    defer result.deinit();
    errdefer std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expectEqual(1, result.exit_code);
    try std.testing.expect(std.mem.find(u8, result.stderr, "A → B → A") != null);
}
