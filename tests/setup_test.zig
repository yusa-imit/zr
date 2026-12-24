const std = @import("std");
const io = std.testing.io;
const helpers = @import("helpers.zig");
const runZr = helpers.runZr;
const writeTmpConfig = helpers.writeTmpConfig;

test "setup: runs successfully with basic config" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config_toml =
        \\[tasks.hello]
        \\cmd = "echo hello"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "setup" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Setup command writes status messages to stdout
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "setup") != null or
        std.mem.indexOf(u8, result.stdout, "Configuration loaded") != null);
}

test "setup: detects and runs setup task" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config_toml =
        \\[tasks.setup]
        \\cmd = "echo running setup"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "setup" }, tmp_path);
    defer result.deinit();

    // Setup command should execute the setup task successfully
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "running setup") != null);
}

test "setup: handles missing config file" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{"setup"}, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code != 0);
    // Should report missing config file
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "zr.toml") != null or
        std.mem.indexOf(u8, result.stderr, "config") != null);
}

test "setup: works without setup task" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config_toml =
        \\[tasks.hello]
        \\cmd = "echo hello"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, config_toml);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "setup" }, tmp_path);
    defer result.deinit();
    // Should succeed even without setup task (no-op or informational message)
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should not error when no setup task defined
    try std.testing.expect(result.stderr.len == 0 or
        std.mem.indexOf(u8, result.stderr, "error") == null);
}

test "setup: --help shows usage without running setup" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // No zr.toml — if --help incorrectly runs setup, it would fail with config error
    var result = try runZr(allocator, &.{ "setup", "--help" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(std.mem.indexOf(u8, output, "Usage") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "setup") != null);
}
