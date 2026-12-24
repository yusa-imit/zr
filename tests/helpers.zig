const std = @import("std");
const io = std.testing.io;
const build_options = @import("build_options");

pub const ZR_BIN: []const u8 = build_options.zr_bin_path;

// ── TOML Fixtures ──────────────────────────────────────────────────────

pub const HELLO_TOML =
    \\[tasks.hello]
    \\description = "Say hello"
    \\cmd = "echo hello"
    \\
;

pub const FAIL_TOML =
    \\[tasks.hello]
    \\description = "Fail"
    \\cmd = "false"
    \\
;

pub const DEPS_TOML =
    \\[tasks.hello]
    \\cmd = "echo hello"
    \\
    \\[tasks.build]
    \\cmd = "echo building"
    \\deps = ["hello"]
    \\
;

pub const ENV_TOML =
    \\[tasks.hello]
    \\cmd = "echo $GREETING"
    \\env = { GREETING = "howdy" }
    \\
;

pub const DEPS_IF_TOML =
    \\[tasks.lint]
    \\cmd = "echo linting"
    \\
    \\[tasks.test]
    \\cmd = "echo testing"
    \\
    \\[tasks.build]
    \\cmd = "echo building"
    \\deps_if = [{ task = "lint", condition = "env.RUN_LINT == 'true'" }, { task = "test", condition = "env.RUN_TESTS == 'true'" }]
    \\
;

pub const DEPS_OPTIONAL_TOML =
    \\[tasks.format]
    \\cmd = "echo formatting"
    \\
    \\[tasks.build]
    \\cmd = "echo building"
    \\deps_optional = ["format", "nonexistent"]
    \\
;

pub const DEPS_COMBINED_TOML =
    \\[tasks.lint]
    \\cmd = "echo linting"
    \\
    \\[tasks.test]
    \\cmd = "echo testing"
    \\
    \\[tasks.format]
    \\cmd = "echo formatting"
    \\
    \\[tasks.build]
    \\cmd = "echo building"
    \\deps = ["lint"]
    \\deps_serial = ["test"]
    \\deps_if = [{ task = "format", condition = "env.WITH_FORMAT == 'yes'" }]
    \\deps_optional = ["nonexistent"]
    \\
;

// ── Helpers ────────────────────────────────────────────────────────────

pub const ZrResult = struct {
    exit_code: u8,
    stdout: []const u8,
    stderr: []const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ZrResult) void {
        self.allocator.free(self.stdout);
        self.allocator.free(self.stderr);
    }
};

/// Reads at the current position. Returns 0 at end of file.
pub fn read(file: std.Io.File, buffer: []u8) !usize {
    return file.readStreaming(io, &.{buffer}) catch |err| switch (err) {
        error.EndOfStream => 0,
        else => |e| e,
    };
}

/// Reads until `buffer` is full or the file ends. Returns the number of bytes read.
pub fn readAll(file: std.Io.File, buffer: []u8) !usize {
    var index: usize = 0;
    while (index < buffer.len) {
        const n = try read(file, buffer[index..]);
        if (n == 0) break;
        index += n;
    }
    return index;
}

/// Reads the rest of the file from the current position. Caller owns the returned memory.
pub fn readToEndAlloc(file: std.Io.File, allocator: std.mem.Allocator, max_bytes: usize) ![]u8 {
    var reader = file.readerStreaming(io, &.{});
    return reader.interface.allocRemaining(allocator, .limited(max_bytes));
}

/// Moves the position to the end of the file, so that the next streaming write appends.
pub fn seekToEnd(file: std.Io.File) !void {
    try io.vtable.fileSeekTo(io.userdata, file, try file.length(io));
}

pub fn spawnAndWait(options: std.process.SpawnOptions) !std.process.Child.Term {
    var child = try std.process.spawn(io, options);
    return child.wait(io);
}

/// Spawn the `zr` binary with the given arguments and optional cwd.
/// Returns captured stdout, stderr, and exit code.
pub fn runZr(allocator: std.mem.Allocator, args: []const []const u8, cwd: ?[]const u8) !ZrResult {
    // Resolve binary to absolute path so it works even with a different child cwd
    const resolved_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, ZR_BIN, allocator);
    defer allocator.free(resolved_bin);

    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, resolved_bin);
    for (args) |arg| {
        try argv.append(allocator, arg);
    }

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdout = .pipe,
        .stderr = .pipe,
        .stdin = .close,
        .cwd = if (cwd) |path| .{ .path = path } else .inherit,
    });

    // Read stdout/stderr BEFORE wait() — Zig 0.15 closes pipes in wait()
    var stdout_list = std.ArrayList(u8).empty;
    errdefer stdout_list.deinit(allocator);
    var stderr_list = std.ArrayList(u8).empty;
    errdefer stderr_list.deinit(allocator);

    if (child.stdout) |pipe| {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = read(pipe, &buf) catch break;
            if (n == 0) break;
            try stdout_list.appendSlice(allocator, buf[0..n]);
        }
    }
    if (child.stderr) |pipe| {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = read(pipe, &buf) catch break;
            if (n == 0) break;
            try stderr_list.appendSlice(allocator, buf[0..n]);
        }
    }

    const term = try child.wait(io);
    const exit_code: u8 = switch (term) {
        .exited => |code| code,
        .signal => 255,
        .stopped => 255,
        .unknown => 255,
    };

    return ZrResult{
        .exit_code = exit_code,
        .stdout = try stdout_list.toOwnedSlice(allocator),
        .stderr = try stderr_list.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

/// Spawn the `zr` binary with custom environment variables.
/// Returns captured stdout, stderr, and exit code.
pub fn runZrEnv(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    cwd: ?[]const u8,
    env_map: *std.process.Environ.Map,
) !ZrResult {
    // Resolve binary to absolute path so it works even with a different child cwd
    const resolved_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, ZR_BIN, allocator);
    defer allocator.free(resolved_bin);

    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, resolved_bin);
    for (args) |arg| {
        try argv.append(allocator, arg);
    }

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdout = .pipe,
        .stderr = .pipe,
        .stdin = .close,
        .cwd = if (cwd) |path| .{ .path = path } else .inherit,
        .environ_map = env_map,
    });

    // Read stdout/stderr BEFORE wait() — Zig 0.15 closes pipes in wait()
    var stdout_list = std.ArrayList(u8).empty;
    errdefer stdout_list.deinit(allocator);
    var stderr_list = std.ArrayList(u8).empty;
    errdefer stderr_list.deinit(allocator);

    if (child.stdout) |pipe| {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = read(pipe, &buf) catch break;
            if (n == 0) break;
            try stdout_list.appendSlice(allocator, buf[0..n]);
        }
    }
    if (child.stderr) |pipe| {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = read(pipe, &buf) catch break;
            if (n == 0) break;
            try stderr_list.appendSlice(allocator, buf[0..n]);
        }
    }

    const term = try child.wait(io);
    const exit_code: u8 = switch (term) {
        .exited => |code| code,
        .signal => 255,
        .stopped => 255,
        .unknown => 255,
    };

    return ZrResult{
        .exit_code = exit_code,
        .stdout = try stdout_list.toOwnedSlice(allocator),
        .stderr = try stderr_list.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

/// Spawn the `zr` binary with stdin input.
/// Returns captured stdout, stderr, and exit code.
pub fn runZrWithStdin(
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    args: []const []const u8,
    stdin_content: []const u8,
) !ZrResult {
    // Get directory path for cwd
    const cwd_path = try dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(cwd_path);

    // Resolve binary to absolute path
    const resolved_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, ZR_BIN, allocator);
    defer allocator.free(resolved_bin);

    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, resolved_bin);
    for (args) |arg| {
        try argv.append(allocator, arg);
    }

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdout = .pipe,
        .stderr = .pipe,
        .stdin = .pipe,
        .cwd = .{ .path = cwd_path },
    });

    // Write stdin content
    if (child.stdin) |stdin_pipe| {
        _ = try stdin_pipe.writeStreamingAll(io, stdin_content);
        stdin_pipe.close(io);
        child.stdin = null; // Mark as closed
    }

    // Read stdout/stderr BEFORE wait()
    var stdout_list = std.ArrayList(u8).empty;
    errdefer stdout_list.deinit(allocator);
    var stderr_list = std.ArrayList(u8).empty;
    errdefer stderr_list.deinit(allocator);

    if (child.stdout) |pipe| {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = read(pipe, &buf) catch break;
            if (n == 0) break;
            try stdout_list.appendSlice(allocator, buf[0..n]);
        }
    }
    if (child.stderr) |pipe| {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = read(pipe, &buf) catch break;
            if (n == 0) break;
            try stderr_list.appendSlice(allocator, buf[0..n]);
        }
    }

    const term = try child.wait(io);
    const exit_code: u8 = switch (term) {
        .exited => |code| code,
        .signal => 255,
        .stopped => 255,
        .unknown => 255,
    };

    return ZrResult{
        .exit_code = exit_code,
        .stdout = try stdout_list.toOwnedSlice(allocator),
        .stderr = try stderr_list.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

/// Write a zr.toml into the given directory and return its absolute path.
/// Caller must free the returned path.
pub fn writeTmpConfig(allocator: std.mem.Allocator, dir: std.Io.Dir, toml: []const u8) ![]const u8 {
    try dir.writeFile(io, .{ .sub_path = "zr.toml", .data = toml });
    const tmp_path = try dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);
    return std.fmt.allocPrint(allocator, "{s}/zr.toml", .{tmp_path});
}

pub fn writeTmpConfigPath(allocator: std.mem.Allocator, dir: std.Io.Dir, toml: []const u8, path: []const u8) ![]const u8 {
    try dir.writeFile(io, .{ .sub_path = path, .data = toml });
    const tmp_path = try dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ tmp_path, path });
}

/// Run an arbitrary command (not zr) in the specified directory.
/// Returns captured stdout, stderr, and exit code.
pub fn runCommand(allocator: std.mem.Allocator, argv: []const []const u8, cwd: []const u8) !ZrResult {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdout = .pipe,
        .stderr = .pipe,
        .stdin = .close,
        .cwd = if (cwd) |path| .{ .path = path } else .inherit,
    });

    // Read stdout/stderr BEFORE wait() — Zig 0.15 closes pipes in wait()
    var stdout_list = std.ArrayList(u8).empty;
    errdefer stdout_list.deinit(allocator);
    var stderr_list = std.ArrayList(u8).empty;
    errdefer stderr_list.deinit(allocator);

    if (child.stdout) |pipe| {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = read(pipe, &buf) catch break;
            if (n == 0) break;
            try stdout_list.appendSlice(allocator, buf[0..n]);
        }
    }
    if (child.stderr) |pipe| {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = read(pipe, &buf) catch break;
            if (n == 0) break;
            try stderr_list.appendSlice(allocator, buf[0..n]);
        }
    }

    const term = try child.wait(io);
    const exit_code: u8 = switch (term) {
        .exited => |code| code,
        .signal => 255,
        .stopped => 255,
        .unknown => 255,
    };

    return ZrResult{
        .exit_code = exit_code,
        .stdout = try stdout_list.toOwnedSlice(allocator),
        .stderr = try stderr_list.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

/// IsolatedTmpDir represents a temporary directory outside the project tree.
/// Guaranteed to not have any ancestor zr.toml files (safe for config-not-found tests).
pub const IsolatedTmpDir = struct {
    path: []const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *IsolatedTmpDir) void {
        std.Io.Dir.cwd().deleteTree(io, self.path) catch {};
        self.allocator.free(self.path);
    }
};

/// Create a temporary directory outside the project tree (guaranteed isolation from ancestor zr.toml).
/// Caller must call deinit() to clean up.
pub fn isolatedTmpDir(allocator: std.mem.Allocator) !IsolatedTmpDir {
    // Use /tmp by default (outside project tree, guaranteed no ancestor zr.toml)
    const tmp_base = "/tmp";

    // Create a unique subdirectory using current time and random bytes
    const timestamp = std.Io.Timestamp.now(io, .real).toMicroseconds();
    var random_buf: [8]u8 = undefined;
    var prng = std.Random.Xoroshiro128.init(@as(u64, @bitCast(timestamp)));
    const random = prng.random();
    random.bytes(&random_buf);

    // Convert random bytes to hex string
    const hex_buf = try allocator.alloc(u8, 16);
    defer allocator.free(hex_buf);
    const hex_chars = "0123456789abcdef";
    for (random_buf, 0..) |byte, i| {
        hex_buf[i * 2] = hex_chars[byte >> 4];
        hex_buf[i * 2 + 1] = hex_chars[byte & 0x0f];
    }

    const tmp_path = try std.fmt.allocPrint(allocator, "{s}/zr_test_{d}_{s}", .{
        tmp_base,
        timestamp,
        hex_buf,
    });
    errdefer allocator.free(tmp_path);

    // Create the directory
    std.Io.Dir.createDirAbsolute(io, tmp_path, .default_dir) catch |err| {
        allocator.free(tmp_path);
        return err;
    };

    return IsolatedTmpDir{
        .path = tmp_path,
        .allocator = allocator,
    };
}
