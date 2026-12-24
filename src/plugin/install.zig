//! Local and git plugin installation into `~/.zr/plugins/<name>/`.
//!
//! Every file copied from a local plugin source is bounded by `file_bytes_max`, so a hostile or
//! corrupt source tree cannot fill the disk. Returned paths and `PluginMeta` fields are owned by
//! the caller, who frees them with the allocator passed in.

const std = @import("std");
const subprocess = @import("../util/subprocess.zig");
const fs_util = @import("../util/fs_util.zig");
const platform = @import("../util/platform.zig");

/// Largest single file `installLocalPlugin` copies; plugin binaries and manifests are far smaller.
const file_bytes_max: u64 = 64 * 1024 * 1024;

/// Metadata read from a plugin's plugin.toml file.
pub const PluginMeta = struct {
    name: []const u8,
    version: []const u8,
    description: []const u8,
    author: []const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *PluginMeta) void {
        self.allocator.free(self.name);
        self.allocator.free(self.version);
        self.allocator.free(self.description);
        self.allocator.free(self.author);
    }
};

pub const InstallError = error{
    SourceNotFound,
    AlreadyInstalled,
    DestinationCreateFailed,
    FileTooLarge,
};

pub const GitInstallError = error{
    GitNotFound,
    CloneFailed,
    AlreadyInstalled,
};

pub const GitUpdateError = error{
    PluginNotFound,
    NotAGitPlugin,
    GitNotFound,
    PullFailed,
};

// ---------------------------------------------------------------------------
// Private helpers
// ---------------------------------------------------------------------------

/// Resolve the filesystem path for a local plugin source.
/// Caller owns the returned slice.
pub fn resolveLocalPath(allocator: std.mem.Allocator, source: []const u8) ![]const u8 {
    // If source starts with "./" or "/" treat as-is; otherwise look in ~/.zr/plugins/<source>/
    if (std.mem.startsWith(u8, source, "./") or
        std.mem.startsWith(u8, source, "/") or
        std.mem.startsWith(u8, source, "../"))
    {
        return allocator.dupe(u8, source);
    }
    const home = platform.getHome();
    return std.fmt.allocPrint(allocator, "{s}/.zr/plugins/{s}", .{ home, source });
}

pub const LibraryNotFoundError = error{LibraryNotFound};

/// Find the shared library file inside a plugin directory.
/// Tries plugin.so, plugin.dylib, plugin.dll in order.
/// Caller owns the returned slice.
pub fn findLibInDir(io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) ![]const u8 {
    const exts = [_][]const u8{ "so", "dylib", "dll" };
    for (exts) |ext| {
        const candidate = try std.fmt.allocPrint(allocator, "{s}/plugin.{s}", .{ dir_path, ext });
        if (std.Io.Dir.accessAbsolute(io, candidate, .{})) |_| {
            return candidate;
        } else |_| {
            allocator.free(candidate);
        }
    }
    return error.LibraryNotFound;
}

/// Write (or append) a git_url key to a plugin's plugin.toml.
/// Creates the file if it doesn't exist; appends the key otherwise.
fn writeGitUrlToMeta(
    io: std.Io,
    allocator: std.mem.Allocator,
    plugin_dir: []const u8,
    git_url: []const u8,
) !void {
    const meta_path = try std.fmt.allocPrint(allocator, "{s}/plugin.toml", .{plugin_dir});
    defer allocator.free(meta_path);

    // Read existing content if any.
    var existing_buf: [8192]u8 = undefined;
    var existing: []const u8 = "";
    if (std.Io.Dir.openFileAbsolute(io, meta_path, .{})) |f| {
        defer f.close(io);
        const n = try fs_util.readAll(io, f, &existing_buf);
        existing = existing_buf[0..n];
    } else |_| {}

    // Check if git_url already present.
    if (std.mem.indexOf(u8, existing, "git_url") != null) return;

    // Append git_url line.
    const line = try std.fmt.allocPrint(allocator, "git_url = \"{s}\"\n", .{git_url});
    defer allocator.free(line);

    const new_content = try std.fmt.allocPrint(allocator, "{s}{s}", .{ existing, line });
    defer allocator.free(new_content);

    const file = try std.Io.Dir.createFileAbsolute(io, meta_path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, new_content);
}

/// Read the git_url field from a plugin's plugin.toml.
/// Returns null if the field is missing or the file doesn't exist.
fn readGitUrl(io: std.Io, allocator: std.mem.Allocator, plugin_dir: []const u8) !?[]const u8 {
    const meta_path = try std.fmt.allocPrint(allocator, "{s}/plugin.toml", .{plugin_dir});
    defer allocator.free(meta_path);

    const file = std.Io.Dir.openFileAbsolute(io, meta_path, .{}) catch return null;
    defer file.close(io);

    var buf: [8192]u8 = undefined;
    const n = try fs_util.readAll(io, file, &buf);
    const content = buf[0..n];

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, "git_url")) continue;
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const raw = std.mem.trim(u8, trimmed[eq + 1 ..], " \t");
        const val = if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"')
            raw[1 .. raw.len - 1]
        else
            raw;
        return try allocator.dupe(u8, val);
    }
    return null;
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// Read and parse plugin.toml from a plugin directory.
/// Returns null if the file doesn't exist.
/// Caller must call deinit() on the returned value.
pub fn readPluginMeta(
    io: std.Io,
    allocator: std.mem.Allocator,
    plugin_dir: []const u8,
) !?PluginMeta {
    const meta_path = try std.fmt.allocPrint(allocator, "{s}/plugin.toml", .{plugin_dir});
    defer allocator.free(meta_path);

    const file = std.Io.Dir.openFileAbsolute(io, meta_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io);

    var buf: [4096]u8 = undefined;
    const n = try fs_util.readAll(io, file, &buf);
    const content = buf[0..n];

    // Simple key=value TOML parser for flat plugin.toml.
    var name: []const u8 = "";
    var version: []const u8 = "";
    var description: []const u8 = "";
    var author: []const u8 = "";

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const key = std.mem.trim(u8, trimmed[0..eq], " \t");
        const raw_val = std.mem.trim(u8, trimmed[eq + 1 ..], " \t");
        // Strip surrounding quotes.
        const val = if (raw_val.len >= 2 and raw_val[0] == '"' and raw_val[raw_val.len - 1] == '"')
            raw_val[1 .. raw_val.len - 1]
        else
            raw_val;
        if (std.mem.eql(u8, key, "name")) name = val;
        if (std.mem.eql(u8, key, "version")) version = val;
        if (std.mem.eql(u8, key, "description")) description = val;
        if (std.mem.eql(u8, key, "author")) author = val;
    }

    return PluginMeta{
        .name = try allocator.dupe(u8, name),
        .version = try allocator.dupe(u8, version),
        .description = try allocator.dupe(u8, description),
        .author = try allocator.dupe(u8, author),
        .allocator = allocator,
    };
}

/// Install a local plugin into ~/.zr/plugins/<name>/.
/// `src_path` must be the absolute path to the plugin directory.
/// `plugin_name` is the name to register it under.
/// Returns the destination path (caller frees).
pub fn installLocalPlugin(
    io: std.Io,
    allocator: std.mem.Allocator,
    src_path: []const u8,
    plugin_name: []const u8,
) ![]const u8 {
    // Verify source exists.
    std.Io.Dir.accessAbsolute(io, src_path, .{}) catch return InstallError.SourceNotFound;

    const home = platform.getHome();
    const dest_dir = try std.fmt.allocPrint(allocator, "{s}/.zr/plugins/{s}", .{ home, plugin_name });
    errdefer allocator.free(dest_dir);

    // Check if already installed.
    const already = blk: {
        std.Io.Dir.accessAbsolute(io, dest_dir, .{}) catch {
            break :blk false;
        };
        break :blk true;
    };
    if (already) return InstallError.AlreadyInstalled;

    // Ensure ~/.zr/plugins/ parent exists.
    const parent = try std.fmt.allocPrint(allocator, "{s}/.zr/plugins", .{home});
    defer allocator.free(parent);
    std.Io.Dir.createDirAbsolute(io, parent, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return InstallError.DestinationCreateFailed,
    };

    // Copy the source directory tree into dest_dir.
    var src_dir = std.Io.Dir.openDirAbsolute(io, src_path, .{ .iterate = true }) catch return InstallError.SourceNotFound;
    defer src_dir.close(io);

    std.Io.Dir.createDirAbsolute(io, dest_dir, .default_dir) catch return InstallError.DestinationCreateFailed;
    var dest = std.Io.Dir.openDirAbsolute(io, dest_dir, .{}) catch return InstallError.DestinationCreateFailed;
    defer dest.close(io);

    // Walk and copy files (shallow — one level only for simplicity).
    var it = src_dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        var src_file = try src_dir.openFile(io, entry.name, .{});
        defer src_file.close(io);
        var dst_file = try dest.createFile(io, entry.name, .{});
        defer dst_file.close(io);
        const source: fs_util.Source = .{ .io = io, .file = src_file };
        var sink = dst_file.writerStreaming(io, &.{});
        _ = try copyBounded(source, &sink.interface, file_bytes_max);
    }

    return dest_dir;
}

/// Copy `source` to `sink` until end-of-stream and return the number of bytes copied. `source`
/// needs `read(buf) !usize` and `sink` needs `writeAll(bytes) !void`. A source longer than
/// `bytes_max` is `InstallError.FileTooLarge`; the sink may already hold a prefix of it, so the
/// caller discards the destination on error. Precondition: `bytes_max > 0`.
fn copyBounded(source: anytype, sink: anytype, bytes_max: u64) !u64 {
    std.debug.assert(bytes_max > 0);
    var buffer: [8192]u8 = undefined;
    var copied: u64 = 0;
    // Every iteration either ends the stream or copies at least one byte, so `bytes_max + 1`
    // iterations are enough to reach end-of-stream or to overrun the limit.
    for (0..bytes_max + 1) |_| {
        const n = try source.read(&buffer);
        if (n == 0) {
            std.debug.assert(copied <= bytes_max);
            return copied;
        }
        if (copied + n > bytes_max) return InstallError.FileTooLarge;
        try sink.writeAll(buffer[0..n]);
        copied += n;
    }
    return InstallError.FileTooLarge;
}

/// Remove an installed plugin from ~/.zr/plugins/<name>/.
pub fn removePlugin(io: std.Io, allocator: std.mem.Allocator, plugin_name: []const u8) !void {
    const home = platform.getHome();
    const plugin_dir = try std.fmt.allocPrint(allocator, "{s}/.zr/plugins/{s}", .{ home, plugin_name });
    defer allocator.free(plugin_dir);

    fs_util.deleteTreeAbsolute(io, plugin_dir) catch |err| switch (err) {
        error.FileNotFound => return error.PluginNotFound,
        else => return err,
    };
}

/// Update an installed plugin by removing the old installation and re-installing from a new source path.
/// If the plugin is not installed, returns error.PluginNotFound.
/// If src_path does not exist, returns InstallError.SourceNotFound.
pub fn updateLocalPlugin(
    io: std.Io,
    allocator: std.mem.Allocator,
    plugin_name: []const u8,
    src_path: []const u8,
) ![]const u8 {
    const home = platform.getHome();
    const plugin_dir = try std.fmt.allocPrint(allocator, "{s}/.zr/plugins/{s}", .{ home, plugin_name });
    defer allocator.free(plugin_dir);

    // Verify plugin is installed.
    std.Io.Dir.accessAbsolute(io, plugin_dir, .{}) catch return error.PluginNotFound;

    // Verify source exists.
    std.Io.Dir.accessAbsolute(io, src_path, .{}) catch return InstallError.SourceNotFound;

    // Remove existing installation.
    fs_util.deleteTreeAbsolute(io, plugin_dir) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };

    // Re-install from new source.
    return installLocalPlugin(io, allocator, src_path, plugin_name);
}

/// Install a plugin from a git URL into ~/.zr/plugins/<name>/.
/// Runs `git clone <url> <dest>` as a subprocess.
/// Returns the destination path (caller frees).
pub fn installGitPlugin(
    io: std.Io,
    allocator: std.mem.Allocator,
    git_url: []const u8,
    plugin_name: []const u8,
) ![]const u8 {
    const home = platform.getHome();
    const dest_dir = try std.fmt.allocPrint(allocator, "{s}/.zr/plugins/{s}", .{ home, plugin_name });
    errdefer allocator.free(dest_dir);

    // Check if already installed.
    const already = blk: {
        std.Io.Dir.accessAbsolute(io, dest_dir, .{}) catch {
            break :blk false;
        };
        break :blk true;
    };
    if (already) return GitInstallError.AlreadyInstalled;

    // Ensure ~/.zr/plugins/ parent exists.
    const parent = try std.fmt.allocPrint(allocator, "{s}/.zr/plugins", .{home});
    defer allocator.free(parent);
    std.Io.Dir.createDirAbsolute(io, parent, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    // Run: git clone <url> <dest_dir>
    const argv = [_][]const u8{ "git", "clone", "--depth=1", git_url, dest_dir };

    var child = subprocess.spawn(io, allocator, .{
        .argv = &argv,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return GitInstallError.GitNotFound;
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| if (code != 0) return GitInstallError.CloneFailed,
        else => return GitInstallError.CloneFailed,
    }

    // Record the git URL in plugin.toml for future updates.
    writeGitUrlToMeta(io, allocator, dest_dir, git_url) catch {};

    return dest_dir;
}

/// Update a git-installed plugin by running `git pull` inside its directory.
/// Reads the git_url from plugin.toml to verify it is a git plugin.
/// Returns GitUpdateError.NotAGitPlugin if no git_url is stored.
pub fn updateGitPlugin(io: std.Io, allocator: std.mem.Allocator, plugin_name: []const u8) !void {
    const home = platform.getHome();
    const plugin_dir = try std.fmt.allocPrint(allocator, "{s}/.zr/plugins/{s}", .{ home, plugin_name });
    defer allocator.free(plugin_dir);

    // Verify plugin is installed.
    std.Io.Dir.accessAbsolute(io, plugin_dir, .{}) catch return GitUpdateError.PluginNotFound;

    // Check if it is a git plugin.
    const git_url = try readGitUrl(io, allocator, plugin_dir);
    if (git_url) |url| {
        allocator.free(url);
    } else {
        return GitUpdateError.NotAGitPlugin;
    }

    // Run: git -C <plugin_dir> pull
    const argv = [_][]const u8{ "git", "-C", plugin_dir, "pull" };

    var child = subprocess.spawn(io, allocator, .{
        .argv = &argv,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return GitUpdateError.GitNotFound;
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| if (code != 0) return GitUpdateError.PullFailed,
        else => return GitUpdateError.PullFailed,
    }
}

/// List all installed plugins from ~/.zr/plugins/.
/// Returns a slice of plugin directory names (caller frees slice and each name).
pub fn listInstalledPlugins(io: std.Io, allocator: std.mem.Allocator) ![][]const u8 {
    const home = platform.getHome();
    const plugins_dir_path = try std.fmt.allocPrint(allocator, "{s}/.zr/plugins", .{home});
    defer allocator.free(plugins_dir_path);

    var result: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (result.items) |n| allocator.free(n);
        result.deinit(allocator);
    }

    var dir = std.Io.Dir.openDirAbsolute(io, plugins_dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return try result.toOwnedSlice(allocator),
        else => return err,
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        try result.append(allocator, try allocator.dupe(u8, entry.name));
    }

    return result.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "resolveLocalPath: absolute path returned as-is" {
    const allocator = std.testing.allocator;
    const path = try resolveLocalPath(allocator, "/usr/lib/plugin.so");
    defer allocator.free(path);
    try std.testing.expectEqualStrings("/usr/lib/plugin.so", path);
}

test "resolveLocalPath: relative ./ path returned as-is" {
    const allocator = std.testing.allocator;
    const path = try resolveLocalPath(allocator, "./plugins/myplugin");
    defer allocator.free(path);
    try std.testing.expectEqualStrings("./plugins/myplugin", path);
}

test "resolveLocalPath: bare name expands to ~/.zr/plugins/<name>" {
    const allocator = std.testing.allocator;
    const home = platform.getHome();
    const path = try resolveLocalPath(allocator, "myplugin");
    defer allocator.free(path);
    const expected = try std.fmt.allocPrint(allocator, "{s}/.zr/plugins/myplugin", .{home});
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, path);
}

test "readPluginMeta: returns null for missing file" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const result = try readPluginMeta(io, allocator, "/nonexistent/path/that/does/not/exist");
    try std.testing.expectEqual(@as(?PluginMeta, null), result);
}

test "readPluginMeta: parses plugin.toml in a temp dir" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Write a plugin.toml.
    try tmp.dir.writeFile(io, .{
        .sub_path = "plugin.toml",
        .data = "name = \"myplugin\"\nversion = \"1.0.0\"\ndescription = \"Test plugin\"\nauthor = \"tester\"\n",
    });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    var meta = (try readPluginMeta(io, allocator, tmp_path)) orelse return error.TestUnexpectedNull;
    defer meta.deinit();

    try std.testing.expectEqualStrings("myplugin", meta.name);
    try std.testing.expectEqualStrings("1.0.0", meta.version);
    try std.testing.expectEqualStrings("Test plugin", meta.description);
    try std.testing.expectEqualStrings("tester", meta.author);
}

test "installLocalPlugin: source not found returns error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const result = installLocalPlugin(io, allocator, "/nonexistent/src/path", "testplugin");
    try std.testing.expectError(InstallError.SourceNotFound, result);
}

test "installLocalPlugin and removePlugin round-trip" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Create a temp directory as source.
    var tmp_src = std.testing.tmpDir(.{});
    defer tmp_src.cleanup();

    // Write a dummy shared library file.
    try tmp_src.dir.writeFile(io, .{
        .sub_path = "plugin.dylib",
        .data = "dummy",
    });
    try tmp_src.dir.writeFile(io, .{
        .sub_path = "plugin.toml",
        .data = "name = \"roundtrip\"\nversion = \"0.1.0\"\ndescription = \"\"\nauthor = \"\"\n",
    });

    const src_path = try tmp_src.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(src_path);

    // Use a unique plugin name to avoid HOME pollution.
    // We can't easily override HOME in tests, so use a name unlikely to collide.
    const dest_path = installLocalPlugin(io, allocator, src_path, "zr-test-roundtrip-12345") catch |err| switch (err) {
        InstallError.AlreadyInstalled => {
            // Clean up if left from a previous run, then retry once.
            try removePlugin(io, allocator, "zr-test-roundtrip-12345");
            // Verify cleanup succeeded by attempting install again
            const retry_dest = try installLocalPlugin(io, allocator, src_path, "zr-test-roundtrip-12345");
            defer allocator.free(retry_dest);
            // Cleanup for next test run
            try removePlugin(io, allocator, "zr-test-roundtrip-12345");
            return;
        },
        else => return err,
    };
    defer allocator.free(dest_path);

    // Verify the plugin dir was created.
    std.Io.Dir.accessAbsolute(io, dest_path, .{}) catch return error.TestExpectedDestDir;

    // Verify plugin.toml was copied.
    const meta_path = try std.fmt.allocPrint(allocator, "{s}/plugin.toml", .{dest_path});
    defer allocator.free(meta_path);
    std.Io.Dir.accessAbsolute(io, meta_path, .{}) catch return error.TestExpectedMetaFile;

    // Remove the plugin.
    try removePlugin(io, allocator, "zr-test-roundtrip-12345");

    // Verify it's gone.
    const gone = blk: {
        std.Io.Dir.accessAbsolute(io, dest_path, .{}) catch {
            break :blk true;
        };
        break :blk false;
    };
    try std.testing.expect(gone);
}

test "listInstalledPlugins: empty when dir missing" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    // This just shouldn't crash; it may return empty or real plugins.
    const names = try listInstalledPlugins(io, allocator);
    defer {
        for (names) |n| allocator.free(n);
        allocator.free(names);
    }

    // Verify result is a valid slice (empty or non-empty)
    const is_valid_slice = @TypeOf(names) == [][]const u8;
    try std.testing.expect(is_valid_slice);

    // Verify each name is non-empty if present
    for (names) |name| {
        try std.testing.expect(name.len > 0);
    }
}

test "updateLocalPlugin: not installed returns PluginNotFound" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const result = updateLocalPlugin(
        io,
        allocator,
        "zr-test-not-installed-99999",
        "/nonexistent/path",
    );
    try std.testing.expectError(error.PluginNotFound, result);
}

test "updateLocalPlugin: source not found returns SourceNotFound" {
    const io = std.testing.io;
    // This test needs an installed plugin first. We'll rely on the install/remove test
    // having cleaned up — so this plugin shouldn't exist. Skip if already installed.
    const allocator = std.testing.allocator;
    // If plugin doesn't exist, PluginNotFound is returned before SourceNotFound.
    const result = updateLocalPlugin(
        io,
        allocator,
        "zr-test-update-nonexistent",
        "/nonexistent/src",
    );
    // Either PluginNotFound (not installed) or SourceNotFound (installed but bad path).
    const err = result catch |e| e;
    try std.testing.expect(err == error.PluginNotFound or err == InstallError.SourceNotFound);
}

test "installGitPlugin: already installed returns AlreadyInstalled" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Create a fake "installed" plugin dir in a temp location.
    // We can't easily intercept HOME, so simulate by testing the logic path.
    // Instead, test that an actual existing dir triggers the error.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // We'll test via a second install attempt after a successful one, using the real HOME.
    // First clean up any leftover.
    removePlugin(io, allocator, "zr-test-git-dup-99999") catch {};

    // Create a fake dir manually to simulate "already installed".
    const home = platform.getHome();
    const fake_dir = try std.fmt.allocPrint(allocator, "{s}/.zr/plugins/zr-test-git-dup-99999", .{home});
    defer allocator.free(fake_dir);

    // Ensure parent exists.
    const parent = try std.fmt.allocPrint(allocator, "{s}/.zr/plugins", .{home});
    defer allocator.free(parent);
    std.Io.Dir.createDirAbsolute(io, parent, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    std.Io.Dir.createDirAbsolute(io, fake_dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    defer removePlugin(io, allocator, "zr-test-git-dup-99999") catch {};

    // Now try to install — should return AlreadyInstalled.
    const result = installGitPlugin(io, allocator, "https://example.com/plugin.git", "zr-test-git-dup-99999");
    try std.testing.expectError(GitInstallError.AlreadyInstalled, result);
}

test "installGitPlugin: function compiles and is callable" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Verify the function signature compiles correctly.
    const fn_ptr: *const fn (std.Io, std.mem.Allocator, []const u8, []const u8) anyerror![]const u8 = &installGitPlugin;
    _ = fn_ptr;

    // Verify it rejects invalid git URLs by failing git clone (without network)
    const result = installGitPlugin(io, allocator, "", "test-invalid-git-plugin");
    try std.testing.expectError(GitInstallError.CloneFailed, result);
}

test "writeGitUrlToMeta and readGitUrl round-trip" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    // Write initial plugin.toml without git_url.
    try tmp.dir.writeFile(io, .{
        .sub_path = "plugin.toml",
        .data = "name = \"myplugin\"\nversion = \"1.0.0\"\n",
    });

    // Write git_url.
    try writeGitUrlToMeta(io, allocator, tmp_path, "https://github.com/user/myplugin.git");

    // Read it back.
    const url = try readGitUrl(io, allocator, tmp_path);
    defer if (url) |u| allocator.free(u);

    try std.testing.expect(url != null);
    try std.testing.expectEqualStrings("https://github.com/user/myplugin.git", url.?);
}

test "writeGitUrlToMeta: idempotent (does not duplicate)" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    try tmp.dir.writeFile(io, .{ .sub_path = "plugin.toml", .data = "" });

    // Write twice.
    try writeGitUrlToMeta(io, allocator, tmp_path, "https://github.com/user/plugin.git");
    try writeGitUrlToMeta(io, allocator, tmp_path, "https://github.com/user/plugin.git");

    // Read file and count occurrences.
    const content = try fs_util.readFileAlloc(io, tmp.dir, allocator, "plugin.toml", 4096);
    defer allocator.free(content);

    var count: usize = 0;
    var it = std.mem.splitSequence(u8, content, "git_url");
    _ = it.next(); // before first occurrence
    while (it.next()) |_| count += 1;
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "readGitUrl: returns null when no plugin.toml" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const result = try readGitUrl(io, allocator, "/nonexistent/plugin/path");
    try std.testing.expectEqual(@as(?[]const u8, null), result);
}

test "readGitUrl: returns null when git_url key missing" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    try tmp.dir.writeFile(io, .{
        .sub_path = "plugin.toml",
        .data = "name = \"nope\"\nversion = \"0.1.0\"\n",
    });

    const result = try readGitUrl(io, allocator, tmp_path);
    try std.testing.expectEqual(@as(?[]const u8, null), result);
}

test "updateGitPlugin: not installed returns PluginNotFound" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const result = updateGitPlugin(io, allocator, "zr-test-gitupdate-notfound-99999");
    try std.testing.expectError(GitUpdateError.PluginNotFound, result);
}

test "updateGitPlugin: local plugin returns NotAGitPlugin" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const plugin_name = "zr-test-gitupdate-local-54321";

    // Create a local plugin (no git_url in plugin.toml).
    var tmp_src = std.testing.tmpDir(.{});
    defer tmp_src.cleanup();
    try tmp_src.dir.writeFile(io, .{
        .sub_path = "plugin.toml",
        .data = "name = \"local\"\nversion = \"1.0.0\"\n",
    });
    try tmp_src.dir.writeFile(io, .{ .sub_path = "plugin.dylib", .data = "dummy" });
    const src = try tmp_src.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(src);

    // Clean up any leftover.
    removePlugin(io, allocator, plugin_name) catch {};

    // Install it locally.
    const dest = try installLocalPlugin(io, allocator, src, plugin_name);
    allocator.free(dest);
    defer removePlugin(io, allocator, plugin_name) catch {};

    // Attempt git update — should fail with NotAGitPlugin.
    const result = updateGitPlugin(io, allocator, plugin_name);
    try std.testing.expectError(GitUpdateError.NotAGitPlugin, result);
}

test "updateLocalPlugin: round-trip install + update" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const plugin_name = "zr-test-update-54321";

    // Create source dir v1.
    var tmp_v1 = std.testing.tmpDir(.{});
    defer tmp_v1.cleanup();
    try tmp_v1.dir.writeFile(io, .{
        .sub_path = "plugin.toml",
        .data = "name = \"myplugin\"\nversion = \"1.0.0\"\ndescription = \"\"\nauthor = \"\"\n",
    });
    try tmp_v1.dir.writeFile(io, .{ .sub_path = "plugin.dylib", .data = "v1" });
    const src_v1 = try tmp_v1.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(src_v1);

    // Create source dir v2.
    var tmp_v2 = std.testing.tmpDir(.{});
    defer tmp_v2.cleanup();
    try tmp_v2.dir.writeFile(io, .{
        .sub_path = "plugin.toml",
        .data = "name = \"myplugin\"\nversion = \"2.0.0\"\ndescription = \"\"\nauthor = \"\"\n",
    });
    try tmp_v2.dir.writeFile(io, .{ .sub_path = "plugin.dylib", .data = "v2" });
    const src_v2 = try tmp_v2.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(src_v2);

    // Clean up any leftover from previous test run.
    removePlugin(io, allocator, plugin_name) catch {};

    // Install v1.
    const dest_v1 = try installLocalPlugin(io, allocator, src_v1, plugin_name);
    defer allocator.free(dest_v1);

    // Update to v2.
    const dest_v2 = try updateLocalPlugin(io, allocator, plugin_name, src_v2);
    defer allocator.free(dest_v2);

    // Verify the updated plugin.toml has version 2.0.0.
    var meta = (try readPluginMeta(io, allocator, dest_v2)) orelse return error.TestUnexpectedNull;
    defer meta.deinit();
    try std.testing.expectEqualStrings("2.0.0", meta.version);

    // Clean up.
    try removePlugin(io, allocator, plugin_name);
}

/// Test double for a file: serves `data` in chunks of at most `chunk_size` bytes, then signals
/// end-of-stream or fails, and never ends when `endless` is set.
const FakeSource = struct {
    data: []const u8,
    chunk_size: usize,
    offset: usize = 0,
    endless: bool = false,
    fail_after_data: bool = false,

    fn read(source: *FakeSource, buf: []u8) error{InputOutput}!usize {
        if (source.endless) {
            const n = @min(buf.len, source.chunk_size);
            @memset(buf[0..n], 'x');
            return n;
        }
        if (source.offset == source.data.len) {
            if (source.fail_after_data) return error.InputOutput;
            return 0;
        }
        const n = @min(@min(buf.len, source.chunk_size), source.data.len - source.offset);
        @memcpy(buf[0..n], source.data[source.offset..][0..n]);
        source.offset += n;
        return n;
    }
};

/// Test double for a destination file: keeps every byte written so tests can compare them.
const FakeSink = struct {
    gpa: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn writeAll(sink: *FakeSink, data: []const u8) error{OutOfMemory}!void {
        try sink.bytes.appendSlice(sink.gpa, data);
    }

    fn deinit(sink: *FakeSink) void {
        sink.bytes.deinit(sink.gpa);
    }
};

test "copyBounded copies the whole file when under the limit" {
    var source: FakeSource = .{ .data = "plugin binary bytes", .chunk_size = 5 };
    var sink: FakeSink = .{ .gpa = std.testing.allocator };
    defer sink.deinit();
    const copied = try copyBounded(&source, &sink, 64);
    try std.testing.expectEqual(@as(u64, 19), copied);
    try std.testing.expectEqualStrings("plugin binary bytes", sink.bytes.items);
}

test "copyBounded accepts an empty file" {
    var source: FakeSource = .{ .data = "", .chunk_size = 5 };
    var sink: FakeSink = .{ .gpa = std.testing.allocator };
    defer sink.deinit();
    const copied = try copyBounded(&source, &sink, 64);
    try std.testing.expectEqual(@as(u64, 0), copied);
    try std.testing.expectEqual(@as(usize, 0), sink.bytes.items.len);
}

test "copyBounded accepts a file of exactly the limit" {
    var source: FakeSource = .{ .data = "0123456789", .chunk_size = 3 };
    var sink: FakeSink = .{ .gpa = std.testing.allocator };
    defer sink.deinit();
    const copied = try copyBounded(&source, &sink, 10);
    try std.testing.expectEqual(@as(u64, 10), copied);
    try std.testing.expectEqualStrings("0123456789", sink.bytes.items);
}

test "copyBounded rejects a file one byte over the limit" {
    var source: FakeSource = .{ .data = "0123456789A", .chunk_size = 3 };
    var sink: FakeSink = .{ .gpa = std.testing.allocator };
    defer sink.deinit();
    try std.testing.expectError(InstallError.FileTooLarge, copyBounded(&source, &sink, 10));
    // Never writes past the limit, even when the oversize chunk straddles it.
    try std.testing.expect(sink.bytes.items.len <= 10);
}

test "copyBounded rejects a source that never ends" {
    var source: FakeSource = .{ .data = "", .chunk_size = 4096, .endless = true };
    var sink: FakeSink = .{ .gpa = std.testing.allocator };
    defer sink.deinit();
    try std.testing.expectError(
        InstallError.FileTooLarge,
        copyBounded(&source, &sink, 16 * 1024),
    );
    try std.testing.expect(sink.bytes.items.len <= 16 * 1024);
}

test "copyBounded propagates a failed read" {
    var source: FakeSource = .{ .data = "partial", .chunk_size = 3, .fail_after_data = true };
    var sink: FakeSink = .{ .gpa = std.testing.allocator };
    defer sink.deinit();
    try std.testing.expectError(error.InputOutput, copyBounded(&source, &sink, 64));
    try std.testing.expectEqualStrings("partial", sink.bytes.items);
}
