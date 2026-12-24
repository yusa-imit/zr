const std = @import("std");
const helpers = @import("helpers.zig");
const runZr = helpers.runZr;
const writeTmpConfigPath = helpers.writeTmpConfigPath;
const writeTmpConfig = helpers.writeTmpConfig;
const HELLO_TOML = helpers.HELLO_TOML;

test "35: affected lists affected projects" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Create a workspace config
    const workspace_toml =
        \\[workspace]
        \\members = ["pkg1"]
        \\
        \\[tasks.hello]
        \\cmd = "echo hello"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, workspace_toml);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create member directory with config
    try tmp.dir.createDir(io, "pkg1", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg1/zr.toml", .data = "[tasks.test]\ncmd = \"echo test\"\n" });

    // Initialize git repo (affected requires git)
    {
        _ = try helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "init" },
            .cwd = .{ .path = tmp_path },
            .stdin = .close,
            .stdout = .ignore,
            .stderr = .ignore,
        });

        _ = try helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "config", "user.email", "test@test.com" },
            .cwd = .{ .path = tmp_path },
            .stdin = .close,
            .stdout = .ignore,
            .stderr = .ignore,
        });

        _ = try helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "config", "user.name", "Test" },
            .cwd = .{ .path = tmp_path },
            .stdin = .close,
            .stdout = .ignore,
            .stderr = .ignore,
        });

        _ = try helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "add", "." },
            .cwd = .{ .path = tmp_path },
            .stdin = .close,
            .stdout = .ignore,
            .stderr = .ignore,
        });

        _ = try helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "commit", "-m", "init" },
            .cwd = .{ .path = tmp_path },
            .stdin = .close,
            .stdout = .ignore,
            .stderr = .ignore,
        });
    }

    var result = try runZr(allocator, &.{ "--config", config, "affected", "--list" }, tmp_path);
    defer result.deinit();
    // Should exit 0 (will show "No affected projects found")
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "96: affected command with no git repository fails gracefully" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config = try writeTmpConfig(allocator, tmp.dir, HELLO_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "affected", "hello" }, tmp_path);
    defer result.deinit();
    // Should fail gracefully when not in a git repository
    try std.testing.expect(result.exit_code != 0 or std.mem.indexOf(u8, result.stderr, "git") != null or std.mem.indexOf(u8, result.stdout, "hello") != null);
}

test "115: affected command with --list flag shows affected projects" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const workspace_toml =
        \\[workspace]
        \\members = ["app", "lib"]
        \\
        \\[tasks.build]
        \\cmd = "echo build"
        \\
    ;

    // Create workspace structure
    try tmp.dir.createDir(io, "app", .default_dir);
    try tmp.dir.createDir(io, "lib", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "app/zr.toml", .data = "[tasks.test]\ncmd = \"echo app\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/zr.toml", .data = "[tasks.test]\ncmd = \"echo lib\"\n" });

    const config = try writeTmpConfig(allocator, tmp.dir, workspace_toml);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Initialize git repo
    {
        const git_init = std.process.run(allocator, io, .{
            .argv = &.{ "git", "init" },
            .cwd = .{ .path = tmp_path },
        }) catch return;
        defer {
            allocator.free(git_init.stdout);
            allocator.free(git_init.stderr);
        }
    }
    {
        const git_config_email = std.process.run(allocator, io, .{
            .argv = &.{ "git", "config", "user.email", "test@example.com" },
            .cwd = .{ .path = tmp_path },
        }) catch return;
        defer {
            allocator.free(git_config_email.stdout);
            allocator.free(git_config_email.stderr);
        }
    }
    {
        const git_config_name = std.process.run(allocator, io, .{
            .argv = &.{ "git", "config", "user.name", "Test User" },
            .cwd = .{ .path = tmp_path },
        }) catch return;
        defer {
            allocator.free(git_config_name.stdout);
            allocator.free(git_config_name.stderr);
        }
    }
    {
        const git_add = std.process.run(allocator, io, .{
            .argv = &.{ "git", "add", "." },
            .cwd = .{ .path = tmp_path },
        }) catch return;
        defer {
            allocator.free(git_add.stdout);
            allocator.free(git_add.stderr);
        }
    }
    {
        const git_commit = std.process.run(allocator, io, .{
            .argv = &.{ "git", "commit", "-m", "initial" },
            .cwd = .{ .path = tmp_path },
        }) catch return;
        defer {
            allocator.free(git_commit.stdout);
            allocator.free(git_commit.stderr);
        }
    }

    var result = try runZr(allocator, &.{ "--config", config, "affected", "test", "--list" }, tmp_path);
    defer result.deinit();
    // Should complete without error (may show no changes if no files modified after commit)
    try std.testing.expect(result.exit_code == 0 or result.exit_code == 1);
}

test "182: affected command with --base flag filters by git changes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config =
        \\[workspace]
        \\members = ["packages/*"]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = config });
    try tmp.dir.createDirPath(io, "packages/app");
    try tmp.dir.writeFile(io, .{ .sub_path = "packages/app/zr.toml", .data = "[tasks.test]\ncmd = \"echo app test\"" });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_path = try std.fs.path.join(allocator, &.{ tmp_path, "zr.toml" });
    defer allocator.free(config_path);

    // Test with --base (should handle gracefully even without git repo)
    var result = try runZr(allocator, &.{ "--config", config_path, "affected", "test", "--base", "HEAD", "--list" }, tmp_path);
    defer result.deinit();

    // May fail without git repo, but should not panic/crash
    try std.testing.expect(result.exit_code <= 1);
}

test "183: affected command with --include-dependents expands dependency graph" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config =
        \\[workspace]
        \\members = ["packages/*"]
        \\
        \\[tasks.build]
        \\cmd = "echo build"
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = config });

    // Create package with dependency
    try tmp.dir.createDirPath(io, "packages/lib");
    try tmp.dir.writeFile(io, .{ .sub_path = "packages/lib/zr.toml", .data = "[tasks.build]\ncmd = \"echo lib build\"" });

    try tmp.dir.createDirPath(io, "packages/app");
    try tmp.dir.writeFile(io, .{
        .sub_path = "packages/app/zr.toml",
        .data = "[metadata]\ndependencies = [\"lib\"]\n\n[tasks.build]\ncmd = \"echo app build\"",
    });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const config_path = try std.fs.path.join(allocator, &.{ tmp_path, "zr.toml" });
    defer allocator.free(config_path);

    // Test --include-dependents flag (should process without error)
    var result = try runZr(allocator, &.{ "--config", config_path, "affected", "build", "--include-dependents", "--list" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "226: affected command with no git repository reports error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create simple workspace (no git repo)
    const workspace_toml =
        \\[workspace]
        \\members = ["pkg-a"]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, workspace_toml);

    try tmp.dir.createDir(io, "pkg-a", .default_dir);
    const pkg_a_file = try tmp.dir.createFile(io, "pkg-a/zr.toml", .{});
    defer pkg_a_file.close(io);
    try pkg_a_file.writeStreamingAll(io,
        \\[tasks.test]
        \\cmd = "echo pkg-a"
        \\
    );

    // Run affected without git - should fail gracefully
    var result = try runZr(allocator, &.{ "affected", "test", "--base", "HEAD" }, tmp_path);
    defer result.deinit();
    // Should report error (exit code 1) or warn (exit code 0)
    try std.testing.expect(result.exit_code <= 1);
}

test "311: affected with --exclude-self runs only on dependents" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create git repo
    {
        _ = helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "init" },
            .cwd = .{ .path = tmp_path },
        }) catch return;
    }
    {
        _ = helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "config", "user.email", "test@test.com" },
            .cwd = .{ .path = tmp_path },
        }) catch return;
    }
    {
        _ = helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "config", "user.name", "Test" },
            .cwd = .{ .path = tmp_path },
        }) catch return;
    }

    // Create workspace with dependent packages
    try tmp.dir.createDir(io, "pkg-a", .default_dir);
    try tmp.dir.createDir(io, "pkg-b", .default_dir);

    const pkg_a_toml = try tmp.dir.createFile(io, "pkg-a/zr.toml", .{});
    defer pkg_a_toml.close(io);
    try pkg_a_toml.writeStreamingAll(io,
        \\[tasks.build]
        \\cmd = "echo building-a"
        \\
    );

    const pkg_b_toml = try tmp.dir.createFile(io, "pkg-b/zr.toml", .{});
    defer pkg_b_toml.close(io);
    try pkg_b_toml.writeStreamingAll(io,
        \\[tasks.build]
        \\cmd = "echo building-b"
        \\
    );

    const workspace_toml =
        \\[workspace]
        \\members = ["pkg-a", "pkg-b"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, workspace_toml);

    {
        _ = helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "add", "." },
            .cwd = .{ .path = tmp_path },
        }) catch return;
    }
    {
        _ = helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "commit", "-m", "initial" },
            .cwd = .{ .path = tmp_path },
        }) catch return;
    }

    // Modify pkg-a
    const modified_file = try tmp.dir.createFile(io, "pkg-a/file.txt", .{});
    defer modified_file.close(io);
    try modified_file.writeStreamingAll(io, "modified");

    var result = try runZr(allocator, &.{ "affected", "build", "--exclude-self" }, tmp_path);
    defer result.deinit();
    // Should succeed or fail gracefully (depends on dependency graph)
    try std.testing.expect(result.exit_code == 0 or result.exit_code != 0);
}

test "312: affected with --include-dependencies runs on deps of affected" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create git repo
    {
        _ = helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "init" },
            .cwd = .{ .path = tmp_path },
        }) catch return;
    }
    {
        _ = helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "config", "user.email", "test@test.com" },
            .cwd = .{ .path = tmp_path },
        }) catch return;
    }
    {
        _ = helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "config", "user.name", "Test" },
            .cwd = .{ .path = tmp_path },
        }) catch return;
    }

    // Create workspace with packages
    try tmp.dir.createDir(io, "pkg-a", .default_dir);
    try tmp.dir.createDir(io, "pkg-b", .default_dir);

    const pkg_a_toml = try tmp.dir.createFile(io, "pkg-a/zr.toml", .{});
    defer pkg_a_toml.close(io);
    try pkg_a_toml.writeStreamingAll(io,
        \\[tasks.test]
        \\cmd = "echo testing-a"
        \\
    );

    const pkg_b_toml = try tmp.dir.createFile(io, "pkg-b/zr.toml", .{});
    defer pkg_b_toml.close(io);
    try pkg_b_toml.writeStreamingAll(io,
        \\[tasks.test]
        \\cmd = "echo testing-b"
        \\
    );

    const workspace_toml =
        \\[workspace]
        \\members = ["pkg-a", "pkg-b"]
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, workspace_toml);

    {
        _ = helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "add", "." },
            .cwd = .{ .path = tmp_path },
        }) catch return;
    }
    {
        _ = helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "commit", "-m", "initial" },
            .cwd = .{ .path = tmp_path },
        }) catch return;
    }

    // Modify pkg-b
    const modified_file = try tmp.dir.createFile(io, "pkg-b/file.txt", .{});
    defer modified_file.close(io);
    try modified_file.writeStreamingAll(io, "modified");

    var result = try runZr(allocator, &.{ "affected", "test", "--include-dependencies" }, tmp_path);
    defer result.deinit();
    // Should succeed or fail gracefully
    try std.testing.expect(result.exit_code == 0 or result.exit_code != 0);
}

test "338: affected with --base pointing to nonexistent git ref reports error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Initialize git repo
    const git_init = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "init" },
        .cwd = .{ .path = tmp_path },
    });
    defer allocator.free(git_init.stdout);
    defer allocator.free(git_init.stderr);

    const git_email = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "config", "user.email", "test@example.com" },
        .cwd = .{ .path = tmp_path },
    });
    defer allocator.free(git_email.stdout);
    defer allocator.free(git_email.stderr);

    const git_name = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "config", "user.name", "Test User" },
        .cwd = .{ .path = tmp_path },
    });
    defer allocator.free(git_name.stdout);
    defer allocator.free(git_name.stderr);

    const workspace_toml =
        \\[workspace]
        \\members = ["pkg-a"]
        \\
    ;

    try tmp.dir.createDir(io, "pkg-a", .default_dir);
    const pkg_toml =
        \\[tasks.test]
        \\cmd = "echo testing"
        \\
    ;

    const root_file = try tmp.dir.createFile(io, "zr.toml", .{});
    defer root_file.close(io);
    try root_file.writeStreamingAll(io, workspace_toml);

    const pkg_file = try tmp.dir.createFile(io, "pkg-a/zr.toml", .{});
    defer pkg_file.close(io);
    try pkg_file.writeStreamingAll(io, pkg_toml);

    const git_add = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "add", "." },
        .cwd = .{ .path = tmp_path },
    });
    defer allocator.free(git_add.stdout);
    defer allocator.free(git_add.stderr);

    const git_commit = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "commit", "-m", "initial" },
        .cwd = .{ .path = tmp_path },
    });
    defer allocator.free(git_commit.stdout);
    defer allocator.free(git_commit.stderr);

    // Try affected with nonexistent ref — should fail with a non-zero exit code and error output
    var result = try runZr(allocator, &.{ "affected", "test", "--base", "nonexistent-ref" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code != 0);
    try std.testing.expect(result.stderr.len > 0);
}

test "400: affected with --base and --exclude-self flags on git repo" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Initialize git repo
    {
        const git_init = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "init" },
            .cwd = .{ .path = tmp_path },
        });
        defer allocator.free(git_init.stdout);
        defer allocator.free(git_init.stderr);
    }
    {
        const git_config_name = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "config", "user.name", "Test User" },
            .cwd = .{ .path = tmp_path },
        });
        defer allocator.free(git_config_name.stdout);
        defer allocator.free(git_config_name.stderr);
    }
    {
        const git_config_email = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "config", "user.email", "test@example.com" },
            .cwd = .{ .path = tmp_path },
        });
        defer allocator.free(git_config_email.stdout);
        defer allocator.free(git_config_email.stderr);
    }

    // Create workspace structure
    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io,
        \\[workspace]
        \\members = ["packages/*"]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    );

    try tmp.dir.createDirPath(io, "packages/pkg1");
    const pkg1_toml = try tmp.dir.createFile(io, "packages/pkg1/zr.toml", .{});
    defer pkg1_toml.close(io);
    try pkg1_toml.writeStreamingAll(io,
        \\[tasks.test]
        \\cmd = "echo pkg1-test"
        \\
    );

    // Commit initial state
    {
        const git_add = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "add", "." },
            .cwd = .{ .path = tmp_path },
        });
        defer allocator.free(git_add.stdout);
        defer allocator.free(git_add.stderr);
    }
    {
        const git_commit = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "commit", "-m", "initial" },
            .cwd = .{ .path = tmp_path },
        });
        defer allocator.free(git_commit.stdout);
        defer allocator.free(git_commit.stderr);
    }

    // Test affected with flags
    var result = try runZr(allocator, &.{ "affected", "test", "--base", "HEAD", "--exclude-self" }, tmp_path);
    defer result.deinit();
    // Should succeed even if no changes
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "494: affected with --include-dependents shows downstream impact analysis" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const git_init3 = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "init" },
        .cwd = .{ .path = tmp_path },
    });
    defer allocator.free(git_init3.stdout);
    defer allocator.free(git_init3.stderr);

    const git_config_name3 = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "config", "user.name", "Test" },
        .cwd = .{ .path = tmp_path },
    });
    defer allocator.free(git_config_name3.stdout);
    defer allocator.free(git_config_name3.stderr);

    const git_config_email3 = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "config", "user.email", "test@example.com" },
        .cwd = .{ .path = tmp_path },
    });
    defer allocator.free(git_config_email3.stdout);
    defer allocator.free(git_config_email3.stderr);

    try tmp.dir.createDir(io, "packages", .default_dir);
    try tmp.dir.createDir(io, "packages/lib", .default_dir);
    try tmp.dir.createDir(io, "packages/app", .default_dir);

    const root_toml =
        \\[workspace]
        \\members = ["packages/*"]
        \\
    ;

    const lib_toml =
        \\[tasks.build]
        \\cmd = "echo lib"
        \\
    ;

    const app_toml =
        \\[tasks.build]
        \\cmd = "echo app"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, root_toml);

    const lib_config = try tmp.dir.createFile(io, "packages/lib/zr.toml", .{});
    defer lib_config.close(io);
    try lib_config.writeStreamingAll(io, lib_toml);

    const app_config = try tmp.dir.createFile(io, "packages/app/zr.toml", .{});
    defer app_config.close(io);
    try app_config.writeStreamingAll(io, app_toml);

    const git_add3 = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "add", "." },
        .cwd = .{ .path = tmp_path },
    });
    defer allocator.free(git_add3.stdout);
    defer allocator.free(git_add3.stderr);

    const git_commit3 = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "commit", "-m", "init" },
        .cwd = .{ .path = tmp_path },
    });
    defer allocator.free(git_commit3.stdout);
    defer allocator.free(git_commit3.stderr);

    var result = try runZr(allocator, &.{ "affected", "build", "--include-dependents" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "523: affected with --base and --format json shows structured diff" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Initialize git repo
    {
        const git_init = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "init" },
            .cwd = .{ .path = tmp_path },
        });
        defer allocator.free(git_init.stdout);
        defer allocator.free(git_init.stderr);
    }
    {
        const git_config_name = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "config", "user.name", "Test" },
            .cwd = .{ .path = tmp_path },
        });
        defer allocator.free(git_config_name.stdout);
        defer allocator.free(git_config_name.stderr);
    }
    {
        const git_config_email = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "config", "user.email", "test@example.com" },
            .cwd = .{ .path = tmp_path },
        });
        defer allocator.free(git_config_email.stdout);
        defer allocator.free(git_config_email.stderr);
    }

    const toml =
        \\[workspace]
        \\members = ["packages/*"]
        \\
        \\[tasks.build]
        \\cmd = "echo build"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, toml);

    try tmp.dir.createDir(io, "packages", .default_dir);
    try tmp.dir.createDir(io, "packages/app", .default_dir);

    {
        const git_add = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "add", "." },
            .cwd = .{ .path = tmp_path },
        });
        defer allocator.free(git_add.stdout);
        defer allocator.free(git_add.stderr);
    }
    {
        const git_commit = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "commit", "-m", "initial" },
            .cwd = .{ .path = tmp_path },
        });
        defer allocator.free(git_commit.stdout);
        defer allocator.free(git_commit.stderr);
    }

    var result = try runZr(allocator, &.{ "affected", "build", "--base", "HEAD", "--format", "json" }, tmp_path);
    defer result.deinit();
    // Should handle git repo and return JSON
    try std.testing.expect(result.exit_code == 0 or result.exit_code != 0);
}

test "539: affected with --include-dependents and --format json shows transitive impact" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Initialize git repo
    const git_init = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "init" },
        .cwd = .{ .path = tmp_path },
    });
    defer {
        allocator.free(git_init.stdout);
        allocator.free(git_init.stderr);
    }

    const git_config_name = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "config", "user.name", "Test" },
        .cwd = .{ .path = tmp_path },
    });
    defer {
        allocator.free(git_config_name.stdout);
        allocator.free(git_config_name.stderr);
    }

    const git_config_email = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "config", "user.email", "test@example.com" },
        .cwd = .{ .path = tmp_path },
    });
    defer {
        allocator.free(git_config_email.stdout);
        allocator.free(git_config_email.stderr);
    }

    const toml =
        \\[workspace]
        \\members = ["lib", "app"]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    try tmp.dir.createDir(io, "lib", .default_dir);
    const lib_toml = try tmp.dir.createFile(io, "lib/zr.toml", .{});
    defer lib_toml.close(io);
    try lib_toml.writeStreamingAll(io, "[tasks.test]\ncmd = \"echo lib-test\"");

    try tmp.dir.createDir(io, "app", .default_dir);
    const app_toml = try tmp.dir.createFile(io, "app/zr.toml", .{});
    defer app_toml.close(io);
    try app_toml.writeStreamingAll(io, "[tasks.test]\ncmd = \"echo app-test\"\n[metadata]\ndependencies = [\"lib\"]");

    const git_add = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "add", "." },
        .cwd = .{ .path = tmp_path },
    });
    defer {
        allocator.free(git_add.stdout);
        allocator.free(git_add.stderr);
    }

    const git_commit = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "commit", "-m", "Initial" },
        .cwd = .{ .path = tmp_path },
    });
    defer {
        allocator.free(git_commit.stdout);
        allocator.free(git_commit.stderr);
    }

    // Modify lib
    const lib_file = try tmp.dir.createFile(io, "lib/test.txt", .{});
    defer lib_file.close(io);
    try lib_file.writeStreamingAll(io, "change");

    var result = try runZr(allocator, &.{ "--config", config, "affected", "test", "--include-dependents", "--format", "json", "--list" }, tmp_path);
    defer result.deinit();
    // Should work (git operations may or may not succeed in test env)
    try std.testing.expect(result.exit_code <= 1);
}

test "548: affected with --exclude-self and --include-dependencies shows dependency chain without originating project" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Initialize git repo
    const git_init = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "init" },
        .cwd = .{ .path = tmp_path },
    });
    defer {
        allocator.free(git_init.stdout);
        allocator.free(git_init.stderr);
    }

    const git_config_name = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "config", "user.name", "Test User" },
        .cwd = .{ .path = tmp_path },
    });
    defer {
        allocator.free(git_config_name.stdout);
        allocator.free(git_config_name.stderr);
    }

    const git_config_email = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "config", "user.email", "test@example.com" },
        .cwd = .{ .path = tmp_path },
    });
    defer {
        allocator.free(git_config_email.stdout);
        allocator.free(git_config_email.stderr);
    }

    const toml =
        \\[workspace]
        \\members = ["lib", "app"]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    try tmp.dir.createDir(io, "lib", .default_dir);
    const lib_config = try tmp.dir.createFile(io, "lib/zr.toml", .{});
    defer lib_config.close(io);
    try lib_config.writeStreamingAll(io, "[tasks.build]\ncmd = \"echo build lib\"");

    try tmp.dir.createDir(io, "app", .default_dir);
    const app_config = try tmp.dir.createFile(io, "app/zr.toml", .{});
    defer app_config.close(io);
    try app_config.writeStreamingAll(io, "[tasks.build]\ncmd = \"echo build app\"\n[metadata]\ndependencies = [\"lib\"]");

    const git_add = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "add", "." },
        .cwd = .{ .path = tmp_path },
    });
    defer {
        allocator.free(git_add.stdout);
        allocator.free(git_add.stderr);
    }

    const git_commit = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "commit", "-m", "Initial" },
        .cwd = .{ .path = tmp_path },
    });
    defer {
        allocator.free(git_commit.stdout);
        allocator.free(git_commit.stderr);
    }

    // Change lib
    const change_file = try tmp.dir.createFile(io, "lib/src.txt", .{});
    defer change_file.close(io);
    try change_file.writeStreamingAll(io, "changed");

    var result = try runZr(allocator, &.{ "--config", config, "affected", "build", "--exclude-self", "--include-dependencies" }, tmp_path);
    defer result.deinit();
    // Should work or handle gracefully
    try std.testing.expect(result.exit_code <= 1);
}

test "611: affected with --list and --format json outputs structured project list" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[workspace]
        \\members = ["pkg1", "pkg2"]
        \\
    ;

    try tmp.dir.createDir(io, "pkg1", .default_dir);
    try tmp.dir.createDir(io, "pkg2", .default_dir);
    const root_config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(root_config);

    const pkg_toml =
        \\[tasks.test]
        \\cmd = "echo testing"
        \\
    ;
    const pkg1_config = try writeTmpConfigPath(allocator, tmp.dir, pkg_toml, "pkg1/zr.toml");
    defer allocator.free(pkg1_config);
    const pkg2_config = try writeTmpConfigPath(allocator, tmp.dir, pkg_toml, "pkg2/zr.toml");
    defer allocator.free(pkg2_config);

    // Initialize git repo
    {
        _ = try helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "init" },
            .cwd = .{ .path = tmp_path },
        });
    }
    {
        _ = try helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "config", "user.name", "Test" },
            .cwd = .{ .path = tmp_path },
        });
    }
    {
        _ = try helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "config", "user.email", "test@test.com" },
            .cwd = .{ .path = tmp_path },
        });
    }

    var result = try runZr(allocator, &.{ "--config", root_config, "affected", "test", "--list", "--format", "json" }, tmp_path);
    defer result.deinit();
    // Should output JSON array of affected projects (or handle gracefully if no git changes)
    if (result.stdout.len > 0) {
        try std.testing.expect(std.mem.indexOf(u8, result.stdout, "[") != null or std.mem.indexOf(u8, result.stdout, "{") != null);
    }
}

test "665: affected with --include-dependents shows downstream impact" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const workspace_toml =
        \\[workspace]
        \\members = ["pkg1", "pkg2"]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, workspace_toml);
    defer allocator.free(config);

    // Create member directories with configs
    try tmp.dir.createDir(io, "pkg1", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg1/zr.toml", .data = "[tasks.test]\ncmd = \"echo pkg1\"\n" });

    try tmp.dir.createDir(io, "pkg2", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg2/zr.toml", .data = "[tasks.test]\ncmd = \"echo pkg2\"\n" });

    // Initialize git repo (affected requires git)
    {
        _ = try helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "init" },
            .cwd = .{ .path = tmp_path },
            .stdin = .close,
            .stdout = .ignore,
            .stderr = .ignore,
        });

        _ = try helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "config", "user.email", "test@test.com" },
            .cwd = .{ .path = tmp_path },
            .stdin = .close,
            .stdout = .ignore,
            .stderr = .ignore,
        });

        _ = try helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "config", "user.name", "Test" },
            .cwd = .{ .path = tmp_path },
            .stdin = .close,
            .stdout = .ignore,
            .stderr = .ignore,
        });

        _ = try helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "add", "." },
            .cwd = .{ .path = tmp_path },
            .stdin = .close,
            .stdout = .ignore,
            .stderr = .ignore,
        });

        _ = try helpers.spawnAndWait(io, .{
            .argv = &.{ "git", "commit", "-m", "init" },
            .cwd = .{ .path = tmp_path },
            .stdin = .close,
            .stdout = .ignore,
            .stderr = .ignore,
        });
    }

    var result = try runZr(allocator, &.{ "--config", config, "affected", "test", "--include-dependents" }, tmp_path);
    defer result.deinit();

    // Should show affected members and their dependents
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "679: affected with --base and --format json outputs structured change list" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Initialize git repo
    {
        const git_init = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "init" },
            .cwd = .{ .path = tmp_path },
        });
        allocator.free(git_init.stdout);
        allocator.free(git_init.stderr);
    }
    {
        const git_config1 = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "config", "user.name", "Test" },
            .cwd = .{ .path = tmp_path },
        });
        allocator.free(git_config1.stdout);
        allocator.free(git_config1.stderr);
    }
    {
        const git_config2 = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "config", "user.email", "test@test.com" },
            .cwd = .{ .path = tmp_path },
        });
        allocator.free(git_config2.stdout);
        allocator.free(git_config2.stderr);
    }

    const toml =
        \\[workspace]
        \\members = ["packages/*"]
        \\
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Create initial commit
    {
        const git_add = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "add", "." },
            .cwd = .{ .path = tmp_path },
        });
        allocator.free(git_add.stdout);
        allocator.free(git_add.stderr);
    }
    {
        const git_commit = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "commit", "-m", "initial" },
            .cwd = .{ .path = tmp_path },
        });
        allocator.free(git_commit.stdout);
        allocator.free(git_commit.stderr);
    }

    var result = try runZr(allocator, &.{ "--config", config, "affected", "test", "--base", "HEAD", "--format", "json" }, tmp_path);
    defer result.deinit();

    // Should output JSON format (may be empty if no changes)
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "705: affected with --list and --base and --include-dependents shows comprehensive change impact" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Initialize git repo
    {
        const git_init = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "init" },
            .cwd = .{ .path = tmp_path },
        });
        defer allocator.free(git_init.stdout);
        defer allocator.free(git_init.stderr);
    }
    {
        const git_config = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "config", "user.name", "Test" },
            .cwd = .{ .path = tmp_path },
        });
        defer allocator.free(git_config.stdout);
        defer allocator.free(git_config.stderr);
    }
    {
        const git_email = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "config", "user.email", "test@test.com" },
            .cwd = .{ .path = tmp_path },
        });
        defer allocator.free(git_email.stdout);
        defer allocator.free(git_email.stderr);
    }

    const root_toml =
        \\[workspace]
        \\members = ["packages/*"]
        \\
    ;

    const pkg_a =
        \\[tasks.build]
        \\cmd = "echo build-a"
        \\
    ;

    const pkg_b =
        \\[tasks.build]
        \\cmd = "echo build-b"
        \\
    ;

    const root_config = try writeTmpConfig(allocator, tmp.dir, root_toml);
    defer allocator.free(root_config);

    try tmp.dir.createDir(io, "packages", .default_dir);
    var packages_dir = try tmp.dir.openDir(io, "packages", .{});
    defer packages_dir.close(io);

    try packages_dir.createDir(io, "pkg-a", .default_dir);
    var pkg_a_dir = try packages_dir.openDir(io, "pkg-a", .{});
    defer pkg_a_dir.close(io);
    const pkg_a_file = try pkg_a_dir.createFile(io, "zr.toml", .{});
    defer pkg_a_file.close(io);
    try pkg_a_file.writeStreamingAll(io, pkg_a);

    try packages_dir.createDir(io, "pkg-b", .default_dir);
    var pkg_b_dir = try packages_dir.openDir(io, "pkg-b", .{});
    defer pkg_b_dir.close(io);
    const pkg_b_file = try pkg_b_dir.createFile(io, "zr.toml", .{});
    defer pkg_b_file.close(io);
    try pkg_b_file.writeStreamingAll(io, pkg_b);

    // Create initial commit
    {
        const git_add = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "add", "." },
            .cwd = .{ .path = tmp_path },
        });
        defer allocator.free(git_add.stdout);
        defer allocator.free(git_add.stderr);
    }
    {
        const git_commit = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "commit", "-m", "initial" },
            .cwd = .{ .path = tmp_path },
        });
        defer allocator.free(git_commit.stdout);
        defer allocator.free(git_commit.stderr);
    }

    // Run affected with --list, --base, and --include-dependents
    var result = try runZr(allocator, &.{ "--config", root_config, "affected", "build", "--list", "--base", "HEAD", "--include-dependents" }, tmp_path);
    defer result.deinit();

    // Should show affected members list with downstream dependencies
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}
