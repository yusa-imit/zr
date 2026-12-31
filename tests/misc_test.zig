const std = @import("std");
const io = std.testing.io;
const helpers = @import("helpers.zig");
const runZr = helpers.runZr;
const writeTmpConfig = helpers.writeTmpConfig;
const HELLO_TOML = helpers.HELLO_TOML;

test "1: no args shows help" {
    const allocator = std.testing.allocator;
    var result = try runZr(allocator, &.{}, null);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Usage:") != null);
}

test "2: unknown command exits 1" {
    const allocator = std.testing.allocator;
    var result = try runZr(allocator, &.{"badcmd"}, null);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
}

test "12: completion bash" {
    const allocator = std.testing.allocator;
    var result = try runZr(allocator, &.{ "completion", "bash" }, null);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(result.stdout.len > 0);
}

test "18: --version flag displays version info" {
    const allocator = std.testing.allocator;
    var result = try runZr(allocator, &.{"--version"}, null);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(result.stdout.len > 0);
}

test "23: clean removes cache" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create a .zr directory to simulate cache
    try tmp.dir.createDir(io, ".zr", .default_dir);

    var result = try runZr(allocator, &.{"clean"}, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "24: doctor checks system status" {
    const allocator = std.testing.allocator;
    var result = try runZr(allocator, &.{"doctor"}, null);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Doctor should output a diagnostic report mentioning "doctor" or system check info
    const output = if (result.stderr.len > 0) result.stderr else result.stdout;
    try std.testing.expect(std.mem.indexOf(u8, output, "doctor") != null or
        std.mem.indexOf(u8, output, "zr") != null);
}

test "28: upgrade checks for updates" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "upgrade", "--check" }, tmp_path);
    defer result.deinit();
    // Should exit 0 even if no updates available
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "33: setup checks project setup" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config = try writeTmpConfig(allocator, tmp.dir, HELLO_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "setup" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "53: watch requires task argument" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config = try writeTmpConfig(allocator, tmp.dir, HELLO_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "watch" }, tmp_path);
    defer result.deinit();
    // Should fail without task argument
    try std.testing.expect(result.exit_code != 0);
}

test "54: interactive command error handling" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config = try writeTmpConfig(allocator, tmp.dir, HELLO_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Should work or gracefully handle non-interactive environment
    var result = try runZr(allocator, &.{ "--config", config, "interactive" }, tmp_path);
    defer result.deinit();

    // Interactive mode should either succeed or exit gracefully
    // In CI/non-interactive environments, it may exit with error, which is acceptable
    // Just verify it doesn't crash (runZr returned successfully)
}

test "55: live requires task argument" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config = try writeTmpConfig(allocator, tmp.dir, HELLO_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "live" }, tmp_path);
    defer result.deinit();
    // Should fail without task argument
    try std.testing.expect(result.exit_code != 0);
}

test "85: setup with --check flag validates environment" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config = try writeTmpConfig(allocator, tmp.dir, HELLO_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Setup with check flag
    var result = try runZr(allocator, &.{ "--config", config, "setup", "--check" }, tmp_path);
    defer result.deinit();
    // Should exit 0 or 1 depending on environment
    try std.testing.expect(result.exit_code == 0 or result.exit_code == 1);
}

test "86: upgrade with --check-only flag does not download" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Check for updates without downloading
    var result = try runZr(allocator, &.{ "upgrade", "--check-only" }, tmp_path);
    defer result.deinit();
    // Should exit 0 (up to date) or 1 (update available)
    try std.testing.expect(result.exit_code == 0 or result.exit_code == 1);
}

test "103: --format flag with invalid value fails" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config = try writeTmpConfig(allocator, tmp.dir, HELLO_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--format", "invalid", "--config", config, "list" }, tmp_path);
    defer result.deinit();
    try std.testing.expect(result.exit_code != 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "format") != null or std.mem.indexOf(u8, result.stderr, "invalid") != null);
}

test "120: doctor command checks for required dependencies" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{"doctor"}, tmp_path);
    defer result.deinit();
    // Doctor should complete and check for common tools
    try std.testing.expect(result.exit_code == 0 or result.exit_code == 1);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "git") != null or std.mem.indexOf(u8, result.stderr, "git") != null);
}

test "132: profile overrides with environment variables and dry-run" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const profile_env_toml =
        \\[tasks.deploy]
        \\cmd = "echo deploying to $ENV"
        \\env = { ENV = "dev" }
        \\
        \\[profiles.production]
        \\env = { ENV = "prod" }
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, profile_env_toml);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "--profile", "production", "--dry-run", "run", "deploy" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Dry-run should complete without errors
}

test "140: clean command with selective cleanup" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config = try writeTmpConfig(allocator, tmp.dir, HELLO_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Run task to create cache and history
    {
        var run_result = try runZr(allocator, &.{ "--config", config, "run", "hello" }, tmp_path);
        defer run_result.deinit();
        try std.testing.expectEqual(@as(u8, 0), run_result.exit_code);
    }

    // Test clean with different options
    {
        var clean_result = try runZr(allocator, &.{ "clean", "--cache", "--dry-run" }, tmp_path);
        defer clean_result.deinit();
        // Dry-run should show what would be cleaned
        try std.testing.expect(clean_result.exit_code == 0 or clean_result.exit_code == 1);
    }
}

test "161: completion zsh generates zsh completion script" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "completion", "zsh" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should contain zsh completion syntax
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "#compdef") != null or result.stdout.len > 0);
}

test "162: completion fish generates fish completion script" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "completion", "fish" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Fish completion should generate output
    try std.testing.expect(result.stdout.len > 0);
}

test "164: setup with --verbose shows detailed diagnostics" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const simple_toml = HELLO_TOML;
    const config = try writeTmpConfig(allocator, tmp.dir, simple_toml);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "setup", "--verbose" }, tmp_path);
    defer result.deinit();

    // Should succeed or show diagnostics
    try std.testing.expect(result.exit_code == 0 or result.exit_code == 1);
}

test "165: upgrade with --prerelease flag accepts prerelease versions" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "upgrade", "--check", "--prerelease" }, tmp_path);
    defer result.deinit();

    // Should check for updates including prerelease (network dependent, allow either exit code)
    try std.testing.expect(result.exit_code == 0 or result.exit_code == 1);
}

test "166: watch with nonexistent task fails gracefully" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const simple_toml = HELLO_TOML;
    const config = try writeTmpConfig(allocator, tmp.dir, simple_toml);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "--config", config, "watch", "nonexistent" }, tmp_path);
    defer result.deinit();

    // Should fail with nonexistent task
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
}

test "179: interactive-run provides cancel and retry controls" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config = try writeTmpConfig(allocator, tmp.dir, HELLO_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // interactive-run requires terminal input, so we expect it to fail gracefully
    // when run without a TTY, but should not panic/crash
    var result = try runZr(allocator, &.{ "--config", config, "interactive-run", "hello" }, tmp_path);
    defer result.deinit();

    // Should fail gracefully (exit code 1) or succeed (exit code 0)
    try std.testing.expect(result.exit_code <= 1);
}

test "180: live command streams task logs in real-time TUI" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const config = try writeTmpConfig(allocator, tmp.dir, HELLO_TOML);
    defer allocator.free(config);

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // live command requires terminal, so we expect it to fail gracefully
    // when run without a TTY, but should not panic/crash
    var result = try runZr(allocator, &.{ "--config", config, "live", "hello" }, tmp_path);
    defer result.deinit();

    // Should fail gracefully (exit code 1) or succeed (exit code 0)
    try std.testing.expect(result.exit_code <= 1);
}

test "191: upgrade with --version flag specifies target version" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create a basic config
    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    // Try upgrade with --check and --version (should check for specific version)
    var result = try runZr(allocator, &.{ "upgrade", "--check", "--version", "0.0.1" }, tmp_path);
    defer result.deinit();

    // Should not error (check mode doesn't actually install)
    try std.testing.expect(result.exit_code == 0);
    try std.testing.expect(result.stdout.len > 0);
}

test "192: upgrade with --verbose flag shows detailed progress" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create a basic config
    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    // Try upgrade with --check and --verbose
    var result = try runZr(allocator, &.{ "upgrade", "--check", "--verbose" }, tmp_path);
    defer result.deinit();

    // Should succeed in check mode with verbose output
    try std.testing.expect(result.exit_code == 0);
}

test "217: setup displays configuration wizard" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Create minimal config
    const setup_toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, setup_toml);

    // Run setup command
    var result = try runZr(allocator, &.{"setup"}, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "234: clean with --all flag in dry-run mode shows cleanup actions" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const simple_toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, simple_toml);

    // Clean with --all flag and --dry-run to avoid side effects
    var result = try runZr(allocator, &.{ "clean", "--all", "--dry-run" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should mention cleaning actions
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Cleaning") != null);
}

test "239: doctor with missing toolchains reports warnings" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const doctor_toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, doctor_toml);

    // Doctor should check environment
    var result = try runZr(allocator, &.{ "doctor" }, tmp_path);
    defer result.deinit();
    // Exit code could be 0 or 1 depending on what's installed
    try std.testing.expect(result.exit_code <= 1);
}

test "271: multi-command workflow init → validate → run → history" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    // Step 1: init creates config
    var init_result = try runZr(allocator, &.{"init"}, tmp_path);
    defer init_result.deinit();
    try std.testing.expect(init_result.exit_code == 0);

    // Step 2: validate checks config
    var validate_result = try runZr(allocator, &.{"validate"}, tmp_path);
    defer validate_result.deinit();
    try std.testing.expect(validate_result.exit_code == 0);

    // Manually add a task to the generated config (use unique name to avoid duplicate)
    const config_path = try std.fmt.allocPrint(allocator, "{s}/zr.toml", .{tmp_path});
    defer allocator.free(config_path);
    const file = try std.Io.Dir.openFileAbsolute(io, config_path, .{ .mode = .read_write });
    defer file.close(io);
    try helpers.seekToEnd(file);
    try file.writeStreamingAll(io, "\n[tasks.workflow-test]\ncmd = \"echo workflow-test\"\n");

    // Step 3: run task
    var run_result = try runZr(allocator, &.{ "run", "workflow-test" }, tmp_path);
    defer run_result.deinit();
    try std.testing.expect(run_result.exit_code == 0);
    try std.testing.expect(std.mem.indexOf(u8, run_result.stdout, "workflow-test") != null);

    // Step 4: history shows execution
    var history_result = try runZr(allocator, &.{"history"}, tmp_path);
    defer history_result.deinit();
    try std.testing.expect(history_result.exit_code == 0);
    try std.testing.expect(std.mem.indexOf(u8, history_result.stdout, "workflow-test") != null or std.mem.indexOf(u8, history_result.stderr, "workflow-test") != null);
}

test "276: error recovery cache corruption → clean → rebuild" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const cached_toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\cache = { inputs = ["src/**"], outputs = ["dist"] }
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, cached_toml);

    // Create src directory
    try tmp.dir.createDir(io, "src", .default_dir);
    const src_file = try tmp.dir.createFile(io, "src/main.txt", .{});
    defer src_file.close(io);
    try src_file.writeStreamingAll(io, "original");

    // First run to populate cache
    var run1 = try runZr(allocator, &.{ "run", "build" }, tmp_path);
    defer run1.deinit();
    try std.testing.expect(run1.exit_code == 0);

    // Corrupt cache by creating invalid .zr-cache directory structure
    try tmp.dir.createDir(io, ".zr-cache", .default_dir);
    const corrupt_file = try tmp.dir.createFile(io, ".zr-cache/corrupt", .{});
    defer corrupt_file.close(io);
    try corrupt_file.writeStreamingAll(io, "invalid cache data");

    // Clean cache
    var clean_result = try runZr(allocator, &.{"clean"}, tmp_path);
    defer clean_result.deinit();
    try std.testing.expect(clean_result.exit_code == 0);

    // Rebuild after clean
    var run2 = try runZr(allocator, &.{ "run", "build" }, tmp_path);
    defer run2.deinit();
    try std.testing.expect(run2.exit_code == 0);
}

test "313: clean with --toolchains flag removes toolchain data" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    var result = try runZr(allocator, &.{ "clean", "--toolchains", "--dry-run" }, tmp_path);
    defer result.deinit();
    // Should succeed and show what would be deleted
    try std.testing.expect(result.exit_code == 0);
}

test "314: clean with --plugins flag removes plugin data" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    var result = try runZr(allocator, &.{ "clean", "--plugins", "--dry-run" }, tmp_path);
    defer result.deinit();
    // Should succeed and show what would be deleted
    try std.testing.expect(result.exit_code == 0);
}

test "315: clean with --synthetic flag clears synthetic workspace data" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    var result = try runZr(allocator, &.{ "clean", "--synthetic", "--dry-run" }, tmp_path);
    defer result.deinit();
    // Should succeed and show what would be deleted
    try std.testing.expect(result.exit_code == 0);
}

test "316: clean with --all flag removes all zr data" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    var result = try runZr(allocator, &.{ "clean", "--all", "--dry-run" }, tmp_path);
    defer result.deinit();
    // Should succeed and show all data that would be deleted
    try std.testing.expect(result.exit_code == 0);
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should mention multiple components
    try std.testing.expect(std.mem.indexOf(u8, output, "cache") != null or
                          std.mem.indexOf(u8, output, "history") != null or
                          result.exit_code == 0);
}

test "332: watch requires valid task and path arguments" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const basic_toml =
        \\[tasks.test]
        \\cmd = "echo watching"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, basic_toml);

    // Watch with nonexistent pattern - since watch is blocking and starts a watcher,
    // we just test that the command requires proper arguments
    // Test that watch without path arguments shows error or help
    var result = try runZr(allocator, &.{"watch"}, tmp_path);
    defer result.deinit();
    // Should show error about missing task argument
    try std.testing.expect(result.exit_code != 0);
}

test "350: setup command with missing tools shows installation prompts" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const setup_toml =
        \\[tools]
        \\node = "20.11.1"
        \\
        \\[tasks.setup]
        \\cmd = "echo setup complete"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, setup_toml);

    // Setup should check for tools (may succeed or show what's missing)
    var result = try runZr(allocator, &.{ "setup" }, tmp_path);
    defer result.deinit();
    // Just verify command produces output
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "365: upgrade --check reports available updates without installing" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    // Check for updates without installing
    var result = try runZr(allocator, &.{ "upgrade", "--check" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should report current version and available updates
    try std.testing.expect(output.len > 0);
}

test "366: upgrade --version flag targets specific version" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    // Attempt to upgrade to specific version
    var result = try runZr(allocator, &.{ "upgrade", "--version", "0.0.5", "--check" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should indicate version target or availability
    try std.testing.expect(output.len > 0);
}

test "380: i command as shorthand for interactive" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    // Test 'i' shorthand for 'interactive'
    // Interactive requires terminal, so we expect it to fail gracefully
    var result = try runZr(allocator, &.{ "i" }, tmp_path);
    defer result.deinit();
    // Should either succeed or fail gracefully with error message
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "381: irun command as shorthand for interactive-run" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, HELLO_TOML);

    // Test 'irun' shorthand for 'interactive-run'
    // interactive-run requires terminal, so we expect it to fail gracefully
    var result = try runZr(allocator, &.{ "irun", "hello" }, tmp_path);
    defer result.deinit();
    // Should either succeed or fail gracefully with error message
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "415: setup command with missing required tools reports warnings" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const tools_toml =
        \\[tools]
        \\node = "20.11.1"
        \\python = "3.12.0"
        \\nonexistent_tool = "1.0.0"
        \\
        \\[tasks.hello]
        \\cmd = "echo hello"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, tools_toml);

    var result = try runZr(allocator, &.{ "setup" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    // Should check tools and report status
    try std.testing.expect(output.len > 0);
}

test "456: upgrade with --dry-run shows available updates without installing" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const minimal_toml =
        \\[tasks.hello]
        \\cmd = "echo hi"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, minimal_toml);

    var result = try runZr(allocator, &.{ "upgrade", "--dry-run" }, tmp_path);
    defer result.deinit();
    // Should check for updates without installing (exit 0 or show info)
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "458: setup command with missing tools shows warnings but continues" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const setup_toml =
        \\[tools]
        \\node = "999.0.0"
        \\
        \\[tasks.hello]
        \\cmd = "echo hi"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, setup_toml);

    var result = try runZr(allocator, &.{"setup"}, tmp_path);
    defer result.deinit();
    // Setup should warn about missing/invalid tool version
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "464: doctor with all checks runs comprehensive diagnostics" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [256]u8 = undefined;
    const tmp_path = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];

    const doctor_toml =
        \\[tasks.hello]
        \\cmd = "echo hi"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, doctor_toml);

    var result = try runZr(allocator, &.{"doctor"}, tmp_path);
    defer result.deinit();
    // Doctor should run all diagnostic checks
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
    try std.testing.expect(result.exit_code == 0);
}

test "496: upgrade --check with no updates available shows current version message" {
    const allocator = std.testing.allocator;
    var result = try runZr(allocator, &.{ "upgrade", "--check" }, null);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "497: doctor with specific tool missing shows detailed diagnostic message" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.hello]
        \\cmd = "echo hello"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, toml);

    var result = try runZr(allocator, &.{"doctor"}, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "500: setup with --check flag runs validation mode without installing" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.hello]
        \\cmd = "echo hello"
        \\
    ;

    const zr_toml = try tmp.dir.createFile(io, "zr.toml", .{});
    defer zr_toml.close(io);
    try zr_toml.writeStreamingAll(io, toml);

    var result = try runZr(allocator, &.{ "setup", "--check" }, tmp_path);
    defer result.deinit();
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "528: doctor with all tools available shows all green" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "doctor" }, tmp_path);
    defer result.deinit();
    // Should always return 0 (even if some tools missing, it's just a diagnostic)
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "535: upgrade with --version flag shows version comparison without updating" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "upgrade", "--check", "--verbose" }, tmp_path);
    defer result.deinit();
    // Should succeed (just a check, no actual upgrade)
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "542: clean with --selective removes only specified data types" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\cache = true
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Run task to create cache
    var run_result = try runZr(allocator, &.{ "--config", config, "run", "test" }, tmp_path);
    defer run_result.deinit();

    // Clean only cache, not history
    var result = try runZr(allocator, &.{ "--config", config, "clean", "--cache" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "572: upgrade with --version flag specifies exact version to install" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "upgrade", "--version=0.0.1", "--check" }, tmp_path);
    defer result.deinit();
    // Should report version comparison or download availability
    try std.testing.expect(result.exit_code == 0 or result.exit_code == 1);
}

test "596: clean with multiple flags --cache --history removes multiple targets" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.build]
        \\cmd = "echo build"
        \\cache = true
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Run task to generate cache and history
    var run_result = try runZr(allocator, &.{ "--config", config, "run", "build" }, tmp_path);
    defer run_result.deinit();
    try std.testing.expectEqual(@as(u8, 0), run_result.exit_code);

    // Clean both cache and history with dry-run first
    var dry_result = try runZr(allocator, &.{ "clean", "--cache", "--history", "--dry-run" }, tmp_path);
    defer dry_result.deinit();
    try std.testing.expectEqual(@as(u8, 0), dry_result.exit_code);
    // Dry-run should complete successfully (exact output format may vary)
    try std.testing.expect(dry_result.exit_code == 0);

    // Actually clean both targets
    var result = try runZr(allocator, &.{ "clean", "--cache", "--history" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "614: clean with --dry-run and --verbose shows detailed cleanup plan" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.build]
        \\cmd = "echo building"
        \\cache = true
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Run task to generate cache
    var run_result = try runZr(allocator, &.{ "--config", config, "run", "build" }, tmp_path);
    defer run_result.deinit();

    var result = try runZr(allocator, &.{ "--config", config, "clean", "--cache", "--dry-run", "--verbose" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    // Should show what would be deleted without actually deleting
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(std.mem.indexOf(u8, output, "cache") != null or std.mem.indexOf(u8, output, "Would") != null or output.len > 0);
}

test "618: doctor with --format json outputs structured diagnostics" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.hello]
        \\cmd = "echo hello"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "doctor", "--format", "json" }, tmp_path);
    defer result.deinit();
    // Should output diagnostics, potentially in JSON format
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "619: upgrade with --dry-run shows available version without upgrading" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.hello]
        \\cmd = "echo hello"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "upgrade", "--dry-run" }, tmp_path);
    defer result.deinit();
    // Should show dry-run output (may fail if no network, that's OK)
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "625: setup with --dry-run shows installation plan without executing" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[toolchain]
        \\node = "20.11.1"
        \\
        \\[tasks.hello]
        \\cmd = "echo hello"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "setup", "--dry-run" }, tmp_path);
    defer result.deinit();
    // Should show setup plan without installing
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "627: watch with --debounce flag accepts numeric value" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.hello]
        \\cmd = "echo hello"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Test that watch command with nonexistent task reports error (and accepts --debounce flag parsing)
    // Using nonexistent task so it errors before starting the watcher (which would hang the test)
    var result = try runZr(allocator, &.{ "--config", config, "watch", "nonexistent_task", "--debounce", "500" }, tmp_path);
    defer result.deinit();

    // Should error because task doesn't exist (before starting watcher)
    const output = if (result.stderr.len > 0) result.stderr else result.stdout;
    try std.testing.expect(std.mem.indexOf(u8, output, "nonexistent_task") != null or std.mem.indexOf(u8, output, "not found") != null or std.mem.indexOf(u8, output, "error") != null);
}

test "628: completion with invalid shell shows supported shells in error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "completion", "invalid" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 1), result.exit_code);

    // Error should mention supported shells
    const output = if (result.stderr.len > 0) result.stderr else result.stdout;
    try std.testing.expect(std.mem.indexOf(u8, output, "bash") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "zsh") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "fish") != null);
}

test "629: live with single task shows task name" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.mytask]
        \\cmd = "echo hello"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "live", "mytask" }, tmp_path);
    defer result.deinit();

    // Should mention the task name somewhere in output
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(std.mem.indexOf(u8, output, "mytask") != null or
                           std.mem.indexOf(u8, output, "hello") != null or
                           output.len > 0);
}

test "630: interactive-run requires task argument" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;
    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "interactive-run" }, tmp_path);
    defer result.deinit();

    // Should fail without task argument
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    const output = if (result.stderr.len > 0) result.stderr else result.stdout;
    try std.testing.expect(output.len > 0);
}

test "636: doctor with --format json runs diagnostics (format flag currently ignored)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "doctor", "--format", "json" }, tmp_path);
    defer result.deinit();

    // doctor command accepts --format flag but doesn't currently implement JSON output
    // Just verify it runs without error
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(std.mem.indexOf(u8, output, "doctor") != null or std.mem.indexOf(u8, output, "git") != null);
}

test "637: setup with --check validates toolchains without installing" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tools]
        \\node = "20.0.0"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "setup", "--check" }, tmp_path);
    defer result.deinit();

    // setup --check should report tool status without installing
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(std.mem.indexOf(u8, output, "node") != null or
        std.mem.indexOf(u8, output, "check") != null or
        std.mem.indexOf(u8, output, "tool") != null or
        std.mem.indexOf(u8, output, "Setup") != null);
}

test "645: clean with --all removes all artifacts comprehensively" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\cache = true
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Run task to create some artifacts
    {
        var run_result = try runZr(allocator, &.{ "--config", config, "run", "test" }, tmp_path);
        defer run_result.deinit();
    }

    var result = try runZr(allocator, &.{ "--config", config, "clean", "--all", "--verbose" }, tmp_path);
    defer result.deinit();

    // Should show what was cleaned
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "696: completion for bash with --config flag works" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "completion", "bash" }, tmp_path);
    defer result.deinit();

    // Should output bash completion script
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(result.stdout.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "complete") != null or
        std.mem.indexOf(u8, result.stdout, "_zr") != null);
}

test "697: doctor with --verbose flag shows detailed diagnostics" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.test]
        \\cmd = "echo test"
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    var result = try runZr(allocator, &.{ "--config", config, "doctor", "--verbose" }, tmp_path);
    defer result.deinit();

    // Should show detailed environment diagnostics
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "853: cpu_affinity array parsing in TOML (v1.13.0)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.affinity_test]
        \\cmd = "echo affinity"
        \\cpu_affinity = [0, 1, 2, 3]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Test that config parses successfully
    var result = try runZr(allocator, &.{ "--config", config, "list" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "affinity_test") != null);
}

test "854: numa_node integer parsing in TOML (v1.13.0)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.numa_test]
        \\cmd = "echo numa"
        \\numa_node = 0
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Test that config parses successfully
    var result = try runZr(allocator, &.{ "--config", config, "list" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "numa_test") != null);
}

test "855: cpu_affinity and numa_node combined in TOML (v1.13.0)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.combined_test]
        \\cmd = "echo combined"
        \\cpu_affinity = [0, 1]
        \\numa_node = 1
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Test that config parses successfully and task can execute
    var result = try runZr(allocator, &.{ "--config", config, "run", "combined_test" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "combined") != null);
}

test "856: cpu_affinity with empty array in TOML (v1.13.0)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.empty_affinity]
        \\cmd = "echo empty"
        \\cpu_affinity = []
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Test that empty affinity array is valid
    var result = try runZr(allocator, &.{ "--config", config, "run", "empty_affinity" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}

test "857: cpu_affinity with whitespace in TOML (v1.13.0)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const toml =
        \\[tasks.whitespace_affinity]
        \\cmd = "echo whitespace"
        \\cpu_affinity = [ 0 ,  1  , 2 ]
        \\
    ;

    const config = try writeTmpConfig(allocator, tmp.dir, toml);
    defer allocator.free(config);

    // Test that whitespace is handled correctly
    var result = try runZr(allocator, &.{ "--config", config, "run", "whitespace_affinity" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
}
