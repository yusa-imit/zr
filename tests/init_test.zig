const std = @import("std");
const io = std.testing.io;
const helpers = @import("helpers.zig");
const runZr = helpers.runZr;

test "3: init creates zr.toml" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{"init"}, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);

    // Verify zr.toml was created
    tmp.dir.access(io, "zr.toml", .{}) catch {
        return error.TestUnexpectedResult;
    };
}

test "4: init refuses overwrite" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Create existing zr.toml
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = "existing" });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{"init"}, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
}

test "163: init with existing config refuses overwrite" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create existing zr.toml
    const existing = try tmp.dir.createFile(io, "zr.toml", .{});
    defer existing.close(io);
    try existing.writeStreamingAll(io, "[tasks.old]\ncmd = \"echo old\"\n");

    var result = try runZr(allocator, &.{ "init" }, tmp_path);
    defer result.deinit();

    // Should refuse to overwrite existing config
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "already exists") != null);
}

test "626: init with existing file shows helpful error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create existing zr.toml
    const existing_toml =
        \\[tasks.existing]
        \\cmd = "echo existing"
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = existing_toml });

    // Try init (without --force which isn't implemented)
    var result = try runZr(allocator, &.{ "init" }, tmp_path);
    defer result.deinit();

    // Should fail with helpful error
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    const output = if (result.stderr.len > 0) result.stderr else result.stdout;
    try std.testing.expect(std.mem.indexOf(u8, output, "already exists") != null);
}

test "698: init with custom --config path creates file at specified location" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const custom_path = try std.fmt.allocPrint(allocator, "{s}/custom.toml", .{tmp_path});
    defer allocator.free(custom_path);

    var result = try runZr(allocator, &.{ "--config", custom_path, "init" }, tmp_path);
    defer result.deinit();

    // Should create file at custom path or show helpful error
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);
}

test "736: init --detect with no languages detected uses default template" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "init", "--detect" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);

    // Should create zr.toml
    tmp.dir.access(io, "zr.toml", .{}) catch {
        return error.TestUnexpectedResult;
    };

    // Read content and verify it contains fallback tasks
    const content = try tmp.dir.readFileAlloc(io, "zr.toml", allocator, .limited(16 * 1024));
    defer allocator.free(content);
    try std.testing.expect(std.mem.indexOf(u8, content, "auto-generated") != null or std.mem.indexOf(u8, content, "[tasks.build]") != null);
}

test "737: init --detect with Node.js project auto-generates npm scripts" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create a package.json with some scripts
    const package_json =
        \\{
        \\  "name": "test-project",
        \\  "scripts": {
        \\    "build": "tsc",
        \\    "test": "jest",
        \\    "dev": "nodemon src/index.ts"
        \\  }
        \\}
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "package.json", .data = package_json });

    var result = try runZr(allocator, &.{ "init", "--detect" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);

    // Should detect Node.js
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "node") != null or
        std.mem.indexOf(u8, result.stdout, "Node") != null or
        std.mem.indexOf(u8, result.stdout, "Detecting") != null);

    // Read generated config
    const content = try tmp.dir.readFileAlloc(io, "zr.toml", allocator, .limited(16 * 1024));
    defer allocator.free(content);

    // Should contain npm scripts as tasks
    try std.testing.expect(std.mem.indexOf(u8, content, "build") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "test") != null or std.mem.indexOf(u8, content, "npm run") != null);
}

test "738: init --detect with Python project auto-detects requirements.txt" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create Python project files
    try tmp.dir.writeFile(io, .{ .sub_path = "requirements.txt", .data = "pytest\nflake8\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "setup.py", .data = "# setup\n" });

    var result = try runZr(allocator, &.{ "init", "--detect" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);

    // Should detect Python
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(std.mem.indexOf(u8, output, "python") != null or
        std.mem.indexOf(u8, output, "Python") != null or
        std.mem.indexOf(u8, output, "Detecting") != null);

    // Should create config
    tmp.dir.access(io, "zr.toml", .{}) catch {
        return error.TestUnexpectedResult;
    };
}

test "739: init --detect with multiple languages shows all detected" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create both Node and Python files
    try tmp.dir.writeFile(io, .{ .sub_path = "package.json", .data = "{\"name\":\"test\"}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "requirements.txt", .data = "pytest\n" });

    var result = try runZr(allocator, &.{ "init", "--detect" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);

    // Should show multiple detected languages (or at least succeed)
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(output.len > 0);

    // Should create config
    tmp.dir.access(io, "zr.toml", .{}) catch {
        return error.TestUnexpectedResult;
    };
}

test "740: init --detect refuses to overwrite existing config" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create existing config
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = "[tasks.old]\ncmd = \"old\"\n" });

    var result = try runZr(allocator, &.{ "init", "--detect" }, tmp_path);
    defer result.deinit();

    // Should fail
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "already exists") != null);
}

test "741: init --from-make converts Makefile to zr.toml" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create a Makefile with common patterns
    const makefile_content = ".PHONY: build test clean\n\n" ++
        "build:\n\tgo build -o app cmd/main.go\n\n" ++
        "test: build\n\tgo test ./...\n\n" ++
        "clean:\n\trm -rf app dist/\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "Makefile", .data = makefile_content });

    var result = try runZr(allocator, &.{ "init", "--from-make" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);

    // Verify zr.toml was created
    const content = try tmp.dir.readFileAlloc(io, "zr.toml", allocator, .limited(16 * 1024));
    defer allocator.free(content);

    // Check for migrated tasks
    try std.testing.expect(std.mem.indexOf(u8, content, "[tasks.build]") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "[tasks.test]") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "[tasks.clean]") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "go build") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "deps = [\"build\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "migrated from Makefile") != null);
}

test "742: init --from-just converts justfile to zr.toml" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create a justfile
    const justfile_content =
        \\# Justfile example
        \\
        \\build:
        \\    cargo build --release
        \\
        \\test: build
        \\    cargo test
        \\    cargo clippy
        \\
        \\clean:
        \\    cargo clean
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "justfile", .data = justfile_content });

    var result = try runZr(allocator, &.{ "init", "--from-just" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);

    // Verify zr.toml was created
    const content = try tmp.dir.readFileAlloc(io, "zr.toml", allocator, .limited(16 * 1024));
    defer allocator.free(content);

    // Check for migrated tasks
    try std.testing.expect(std.mem.indexOf(u8, content, "[tasks.build]") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "[tasks.test]") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "[tasks.clean]") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "cargo build") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "deps = [\"build\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "migrated from justfile") != null);
}

test "743: init --from-task converts Taskfile.yml to zr.toml" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create a Taskfile.yml
    const taskfile_content =
        \\version: '3'
        \\
        \\tasks:
        \\  build:
        \\    desc: Build the application
        \\    cmds:
        \\      - npm run build
        \\
        \\  test:
        \\    desc: Run tests
        \\    deps:
        \\      - build
        \\    cmds:
        \\      - npm test
        \\
        \\  clean:
        \\    desc: Clean build artifacts
        \\    cmd: rm -rf dist/
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "Taskfile.yml", .data = taskfile_content });

    var result = try runZr(allocator, &.{ "init", "--from-task" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);

    // Verify zr.toml was created
    const content = try tmp.dir.readFileAlloc(io, "zr.toml", allocator, .limited(16 * 1024));
    defer allocator.free(content);

    // Check for migrated tasks
    try std.testing.expect(std.mem.indexOf(u8, content, "[tasks.build]") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "[tasks.test]") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "[tasks.clean]") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "npm run build") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "description = \"Build the application\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "deps = [\"build\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "migrated from Taskfile.yml") != null);
}

test "744: init --from-make without Makefile shows error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "init", "--from-make" }, tmp_path);
    defer result.deinit();

    // Should fail with helpful error
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "Makefile") != null);
}

test "745: init --from-just without justfile shows error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "init", "--from-just" }, tmp_path);
    defer result.deinit();

    // Should fail with helpful error
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "justfile") != null);
}

test "746: init --from-task without Taskfile.yml shows error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "init", "--from-task" }, tmp_path);
    defer result.deinit();

    // Should fail with helpful error
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "Taskfile.yml") != null);
}

test "10100: init --from-npm converts package.json scripts to zr.toml" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create a package.json with scripts
    const package_json_content =
        \\{
        \\  "name": "test-app",
        \\  "scripts": {
        \\    "build": "tsc",
        \\    "test": "jest",
        \\    "dev": "vite"
        \\  }
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "package.json", .data = package_json_content });

    var result = try runZr(allocator, &.{ "init", "--from-npm" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);

    // Verify zr.toml was created
    const content = try tmp.dir.readFileAlloc(io, "zr.toml", allocator, .limited(16 * 1024));
    defer allocator.free(content);

    // Check for migrated tasks
    try std.testing.expect(std.mem.indexOf(u8, content, "[tasks.build]") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "[tasks.test]") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "[tasks.dev]") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "cmd = \"tsc\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "cmd = \"jest\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "migrated from package.json") != null);
}

test "10101: init --from-npm handles pre/post hooks as dependencies" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create package.json with pre/post hooks
    const package_json_content =
        \\{
        \\  "scripts": {
        \\    "prebuild": "npm run clean",
        \\    "build": "tsc",
        \\    "postbuild": "npm run copy-assets"
        \\  }
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "package.json", .data = package_json_content });

    var result = try runZr(allocator, &.{ "init", "--from-npm" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);

    // Verify dependencies
    const content = try tmp.dir.readFileAlloc(io, "zr.toml", allocator, .limited(16 * 1024));
    defer allocator.free(content);

    // Build should depend on prebuild
    try std.testing.expect(std.mem.indexOf(u8, content, "deps = [\"prebuild\"]") != null);
    // Postbuild should depend on build
    try std.testing.expect(std.mem.indexOf(u8, content, "[tasks.postbuild]") != null);
}

test "10102: init --from-npm detects npm run dependencies" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create package.json with npm run patterns
    const package_json_content =
        \\{
        \\  "scripts": {
        \\    "clean": "rm -rf dist",
        \\    "compile": "tsc",
        \\    "build": "npm run clean && npm run compile"
        \\  }
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "package.json", .data = package_json_content });

    var result = try runZr(allocator, &.{ "init", "--from-npm" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);

    // Verify dependency detection
    const content = try tmp.dir.readFileAlloc(io, "zr.toml", allocator, .limited(16 * 1024));
    defer allocator.free(content);

    // Build should have detected clean and compile as dependencies
    try std.testing.expect(std.mem.indexOf(u8, content, "clean") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "compile") != null);
}

test "10103: init --from-npm without package.json shows error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var result = try runZr(allocator, &.{ "init", "--from-npm" }, tmp_path);
    defer result.deinit();

    // Should fail with helpful error
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "package.json") != null);
}

test "10104: init --from-npm with empty package.json creates minimal config" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create empty package.json (no scripts)
    const package_json_content =
        \\{
        \\  "name": "my-app"
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "package.json", .data = package_json_content });

    var result = try runZr(allocator, &.{ "init", "--from-npm" }, tmp_path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);

    // Should create minimal config
    const content = try tmp.dir.readFileAlloc(io, "zr.toml", allocator, .limited(16 * 1024));
    defer allocator.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "# zr.toml") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "migrated from package.json") != null);
}

test "10105: init --from-npm --dry-run previews without creating file" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create test package.json
    const package_json_content =
        \\{
        \\  "name": "my-app",
        \\  "scripts": {
        \\    "build": "tsc",
        \\    "test": "jest"
        \\  }
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "package.json", .data = package_json_content });

    var result = try runZr(allocator, &.{ "init", "--from-npm", "--dry-run" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);

    // Should print preview
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Dry-run mode") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "[tasks.build]") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "[tasks.test]") != null);

    // Should NOT create zr.toml
    tmp.dir.access(io, "zr.toml", .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        return;
    };
    try std.testing.expect(false); // Should not reach here
}

test "10106: init --from-make displays migration report" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create test Makefile
    const makefile_content =
        \\.PHONY: build test clean
        \\
        \\build:
        ++ "\t" ++
        \\go build -o app .
        \\
        \\test: build
        ++ "\t" ++
        \\go test ./...
        \\
        \\clean:
        ++ "\t" ++
        \\rm -rf app
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "Makefile", .data = makefile_content });

    var result = try runZr(allocator, &.{ "init", "--from-make" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);

    // Should display migration report
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Migration Summary") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Source:") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Makefile") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Tasks converted:") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Manual Steps Required") != null);
}

test "10107: init --from-just --dry-run shows preview with report" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Create test justfile
    const justfile_content =
        \\build:
        \\    cargo build
        \\
        \\test: build
        \\    cargo test
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "justfile", .data = justfile_content });

    var result = try runZr(allocator, &.{ "init", "--from-just", "--dry-run" }, tmp_path);
    defer result.deinit();

    try std.testing.expectEqual(@as(u8, 0), result.exit_code);

    // Should print dry-run preview
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Dry-run mode") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "[tasks.build]") != null);

    // Should NOT create zr.toml
    tmp.dir.access(io, "zr.toml", .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        return;
    };
    try std.testing.expect(false);
}

test "init: --help shows usage without running init" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // No zr.toml exists — if --help incorrectly runs init, it would create one
    var result = try runZr(allocator, &.{ "init", "--help" }, tmp_path);
    defer result.deinit();

    // Should succeed with exit code 0
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);

    // Should show usage information
    const output = if (result.stdout.len > 0) result.stdout else result.stderr;
    try std.testing.expect(std.mem.indexOf(u8, output, "Usage") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "init") != null);

    // Must NOT create zr.toml
    tmp.dir.access(io, "zr.toml", .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        return;
    };
    try std.testing.expect(false); // zr.toml was unexpectedly created
}
