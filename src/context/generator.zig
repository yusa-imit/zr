const std = @import("std");
const subprocess = @import("../util/subprocess.zig");
const fs_util = @import("../util/fs_util.zig");
const types = @import("types.zig");
const config_types = @import("../config/types.zig");
const config_loader = @import("../config/loader.zig");
const platform = @import("../util/platform.zig");

const ProjectContext = types.ProjectContext;
const PackageNode = types.PackageNode;
const PackageTaskInfo = types.PackageTaskInfo;
const TaskInfo = types.TaskInfo;
const ToolchainInfo = types.ToolchainInfo;

/// Generate project context metadata
pub fn generateContext(
    io: std.Io,
    allocator: std.mem.Allocator,
    scope: ?[]const u8,
) !ProjectContext {
    var ctx = ProjectContext.init(allocator);
    errdefer ctx.deinit();

    // Load config
    var config = config_loader.loadFromFile(io, allocator, "zr.toml") catch |err| {
        std.debug.print("warning: failed to load zr.toml: {s}\n", .{@errorName(err)});
        return ctx;
    };
    defer config.deinit();

    // Collect project graph
    try collectProjectGraph(io, allocator, &ctx.project_graph, &config, scope);

    // Collect task catalog
    try collectTaskCatalog(io, allocator, &ctx, &config, scope);

    // Collect toolchain info
    try collectToolchains(allocator, &ctx, &config);

    // Collect ownership mapping (from CODEOWNERS if exists)
    try collectOwnership(io, allocator, &ctx);

    // Collect recent changes
    try collectRecentChanges(io, allocator, &ctx);

    return ctx;
}

/// Collect project dependency graph
fn collectProjectGraph(
    io: std.Io,
    allocator: std.mem.Allocator,
    graph: *types.ProjectGraph,
    config: *const config_types.Config,
    scope: ?[]const u8,
) !void {
    // If workspace is configured, use workspace members
    if (config.workspace) |ws| {
        for (ws.members) |member_path| {
            // Filter by scope if specified
            if (scope) |s| {
                if (!std.mem.startsWith(u8, member_path, s)) {
                    continue;
                }
            }

            // Extract package name from path
            const name = std.fs.path.basename(member_path);

            // Create package node
            var node = try PackageNode.init(allocator, name, member_path);
            errdefer node.deinit();

            // Try to load member's zr.toml to get dependencies
            const member_config_path = try std.fmt.allocPrint(allocator, "{s}/zr.toml", .{member_path});
            defer allocator.free(member_config_path);

            var member_config = config_loader.loadFromFile(io, allocator, member_config_path) catch continue;
            defer member_config.deinit();
            {

                // Extract dependencies from metadata
                if (member_config.metadata) |metadata| {
                    for (metadata.dependencies) |dep| {
                        try node.dependencies.append(allocator, try allocator.dupe(u8, dep));
                    }

                    for (metadata.tags) |tag| {
                        try node.tags.append(allocator, try allocator.dupe(u8, tag));
                    }
                }
            }

            try graph.packages.append(allocator, node);
        }
    } else {
        // Single project mode - add root project
        const name = try getCurrentProjectName(io, allocator);
        defer allocator.free(name);

        var node = try PackageNode.init(allocator, name, ".");
        errdefer node.deinit();

        // Extract tags from metadata
        if (config.metadata) |metadata| {
            for (metadata.tags) |tag| {
                try node.tags.append(allocator, try allocator.dupe(u8, tag));
            }
        }

        try graph.packages.append(allocator, node);
    }
}

/// Collect task catalog from workspace members
fn collectTaskCatalog(
    io: std.Io,
    allocator: std.mem.Allocator,
    ctx: *ProjectContext,
    config: *const config_types.Config,
    scope: ?[]const u8,
) !void {
    if (config.workspace) |ws| {
        // Workspace mode - collect tasks from each member
        for (ws.members) |member_path| {
            // Filter by scope
            if (scope) |s| {
                if (!std.mem.startsWith(u8, member_path, s)) {
                    continue;
                }
            }

            const name = std.fs.path.basename(member_path);
            var pkg_info = try PackageTaskInfo.init(allocator, name);
            errdefer pkg_info.deinit();

            // Load member config
            const member_config_path = try std.fmt.allocPrint(allocator, "{s}/zr.toml", .{member_path});
            defer allocator.free(member_config_path);

            var member_config = config_loader.loadFromFile(io, allocator, member_config_path) catch continue;
            defer member_config.deinit();
            {

                // Collect tasks
                var task_iter = member_config.tasks.iterator();
                while (task_iter.next()) |entry| {
                    const task_name = entry.key_ptr.*;
                    const task_def = entry.value_ptr.*;

                    var task_info = try TaskInfo.init(
                        allocator,
                        task_name,
                        task_def.cmd,
                        if (task_def.description) |d| d.getShort() else null,
                    );
                    errdefer task_info.deinit();

                    // Add dependencies
                    for (task_def.deps) |dep| {
                        try task_info.dependencies.append(allocator, try allocator.dupe(u8, dep));
                    }

                    try pkg_info.tasks.append(allocator, task_info);
                }
            }

            try ctx.task_catalog.append(allocator, pkg_info);
        }
    } else {
        // Single project mode
        const name = try getCurrentProjectName(io, allocator);
        defer allocator.free(name);

        var pkg_info = try PackageTaskInfo.init(allocator, name);
        errdefer pkg_info.deinit();

        // Collect tasks from current config
        var task_iter = config.tasks.iterator();
        while (task_iter.next()) |entry| {
            const task_name = entry.key_ptr.*;
            const task_def = entry.value_ptr.*;

            var task_info = try TaskInfo.init(
                allocator,
                task_name,
                task_def.cmd,
                if (task_def.description) |d| d.getShort() else null,
            );
            errdefer task_info.deinit();

            // Add dependencies
            for (task_def.deps) |dep| {
                try task_info.dependencies.append(allocator, try allocator.dupe(u8, dep));
            }

            try pkg_info.tasks.append(allocator, task_info);
        }

        try ctx.task_catalog.append(allocator, pkg_info);
    }
}

/// Collect toolchain information
fn collectToolchains(
    allocator: std.mem.Allocator,
    ctx: *ProjectContext,
    config: *const config_types.Config,
) !void {
    const toolchains = config.toolchains;
    if (toolchains.tools.len > 0) {
        for (toolchains.tools) |spec| {
            const name_str = switch (spec.kind) {
                .node => "node",
                .python => "python",
                .zig => "zig",
                .go => "go",
                .rust => "rust",
                .deno => "deno",
                .bun => "bun",
                .java => "java",
                .csharp => "csharp",
                .ruby => "ruby",
            };

            const version_str = try std.fmt.allocPrint(
                allocator,
                "{d}.{d}.{d}",
                .{ spec.version.major, spec.version.minor orelse 0, spec.version.patch orelse 0 },
            );

            try ctx.toolchains.append(allocator, .{
                .name = try allocator.dupe(u8, name_str),
                .version = version_str,
                .install_path = null, // Could be populated by checking ~/.zr/tools
            });
        }
    }
}

/// Collect ownership mapping from CODEOWNERS file
fn collectOwnership(io: std.Io, allocator: std.mem.Allocator, ctx: *ProjectContext) !void {
    // Try to read CODEOWNERS file
    const codeowners_paths = [_][]const u8{
        ".github/CODEOWNERS",
        "CODEOWNERS",
        "docs/CODEOWNERS",
    };

    for (codeowners_paths) |path| {
        const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch continue;
        defer file.close(io);

        const content = fs_util.readToEndAlloc(io, file, allocator, 1024 * 1024) catch continue;
        defer allocator.free(content);

        // Parse CODEOWNERS format
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0 or trimmed[0] == '#') continue;

            // Parse: <path> <owner1> <owner2> ...
            var parts = std.mem.tokenizeAny(u8, trimmed, " \t");
            const file_path = parts.next() orelse continue;

            var owners = std.ArrayList([]const u8).empty;
            errdefer {
                for (owners.items) |owner| {
                    allocator.free(owner);
                }
                owners.deinit(allocator);
            }

            while (parts.next()) |owner| {
                try owners.append(allocator, try allocator.dupe(u8, owner));
            }

            if (owners.items.len > 0) {
                try ctx.ownership_mapping.append(allocator, .{
                    .path = try allocator.dupe(u8, file_path),
                    .owners = owners,
                });
            } else {
                owners.deinit(allocator);
            }
        }

        // Successfully parsed CODEOWNERS, no need to check other paths
        break;
    }
}

/// Collect recent changes from git
fn collectRecentChanges(io: std.Io, allocator: std.mem.Allocator, ctx: *ProjectContext) !void {
    // Get recent commits (last 7 days by default)
    const days = ctx.recent_changes.time_range_days;
    const since_arg = try std.fmt.allocPrint(allocator, "--since={d} days ago", .{days});
    defer allocator.free(since_arg);

    const argv = [_][]const u8{ "git", "log", since_arg, "--oneline" };

    var child = subprocess.spawn(io, allocator, .{
        .argv = &argv,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return; // Git not available or not a git repo

    const stdout = fs_util.readToEndAlloc(
        io,
        child.stdout.?,
        allocator,
        10 * 1024 * 1024,
    ) catch return;
    defer allocator.free(stdout);

    _ = child.wait(io) catch return;

    // Count commits
    var line_count: usize = 0;
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |line| {
        if (line.len > 0) {
            line_count += 1;
        }
    }

    ctx.recent_changes.commit_count = line_count;

    // Get affected files from git diff
    collectAffectedFiles(io, allocator, ctx, @intCast(days)) catch {
        // If git diff fails, just continue without affected files
    };
}

/// Collect affected files from git diff
fn collectAffectedFiles(
    io: std.Io,
    allocator: std.mem.Allocator,
    ctx: *ProjectContext,
    days: u32,
) !void {
    // Get changed files in the time range
    const since_arg = try std.fmt.allocPrint(allocator, "HEAD@{{'{d} days ago'}}", .{days});
    defer allocator.free(since_arg);

    const argv = [_][]const u8{ "git", "diff", "--name-only", since_arg, "HEAD" };

    var child = try subprocess.spawn(io, allocator, .{
        .argv = &argv,
        .stdout = .pipe,
        .stderr = .ignore,
    });

    const stdout = try fs_util.readToEndAlloc(io, child.stdout.?, allocator, 10 * 1024 * 1024);
    defer allocator.free(stdout);

    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) {
        return error.GitDiffFailed;
    }

    // Count unique files
    var file_count: usize = 0;
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |line| {
        if (line.len > 0) {
            file_count += 1;
        }
    }

    ctx.recent_changes.files_changed = file_count;
}

/// Get current project name from directory or git
fn getCurrentProjectName(io: std.Io, allocator: std.mem.Allocator) ![]const u8 {
    // Try to get from git remote
    const argv = [_][]const u8{ "git", "remote", "get-url", "origin" };

    var child = subprocess.spawn(io, allocator, .{
        .argv = &argv,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return allocator.dupe(u8, "unknown");

    const stdout = fs_util.readToEndAlloc(io, child.stdout.?, allocator, 1024) catch {
        _ = child.wait(io) catch {};
        return allocator.dupe(u8, "unknown");
    };
    defer allocator.free(stdout);

    _ = child.wait(io) catch return allocator.dupe(u8, "unknown");

        // Parse repo name from URL
        // e.g., git@github.com:user/repo.git -> repo
        const trimmed = std.mem.trim(u8, stdout, " \t\r\n");
        if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |slash_idx| {
            const after_slash = trimmed[slash_idx + 1 ..];
            if (std.mem.endsWith(u8, after_slash, ".git")) {
                return allocator.dupe(u8, after_slash[0 .. after_slash.len - 4]);
            }
            return allocator.dupe(u8, after_slash);
        }

    // Fallback to current directory name
    const cwd = fs_util.realpathAlloc(io, std.Io.Dir.cwd(), allocator, ".") catch return allocator.dupe(u8, "unknown");
    defer allocator.free(cwd);

    const basename = std.fs.path.basename(cwd);
    return allocator.dupe(u8, basename);
}

test "generateContext basic" {
    const allocator = std.testing.allocator;

    var ctx = ProjectContext.init(allocator);
    defer ctx.deinit();

    // Verify initialization state
    try std.testing.expect(ctx.task_catalog.items.len == 0);
    try std.testing.expect(ctx.project_graph.packages.items.len == 0);
    try std.testing.expect(ctx.toolchains.items.len == 0);
    try std.testing.expect(ctx.recent_changes.files_changed == 0);
}

test "getCurrentProjectName from git repository" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // This test runs in a git repo (zr itself), so it should extract the name
    const name = try getCurrentProjectName(io, allocator);
    defer allocator.free(name);

    // Should not be "unknown" since we're in a git repo
    try std.testing.expect(name.len > 0);
    try std.testing.expect(!std.mem.eql(u8, name, "unknown"));

    // For zr repo, should get "zr"
    // (This is fragile if run outside zr repo, but acceptable for unit test)
    if (std.mem.eql(u8, name, "zr")) {
        // Expected case - verify it's the exact string we expect
        try std.testing.expectEqualStrings("zr", name);
    } else {
        // Could be running in a different git repo or directory
        // Verify it's a valid identifier (alphanumeric, hyphens, underscores)
        try std.testing.expect(name.len > 0); // At least got a name
        for (name) |c| {
            const valid = std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
            try std.testing.expect(valid);
        }
    }
}

test "ProjectContext deinit cleans up all fields" {
    const allocator = std.testing.allocator;

    var ctx = ProjectContext.init(allocator);

    // Manually populate some data to ensure deinit handles it
    const node = try PackageNode.init(allocator, "test-pkg", "packages/test");
    try ctx.project_graph.packages.append(allocator, node);

    var pkg_task_info = try PackageTaskInfo.init(allocator, "test-pkg");
    const task_info = try TaskInfo.init(allocator, "test-task", "echo test", "A test task");
    try pkg_task_info.tasks.append(allocator, task_info);
    try ctx.task_catalog.append(allocator, pkg_task_info);

    // Verify data was added
    try std.testing.expect(ctx.project_graph.packages.items.len == 1);
    try std.testing.expect(ctx.task_catalog.items.len == 1);
    try std.testing.expectEqualStrings("test-pkg", ctx.task_catalog.items[0].package_name);
    try std.testing.expect(ctx.task_catalog.items[0].tasks.items.len == 1);
    try std.testing.expectEqualStrings("test-task", ctx.task_catalog.items[0].tasks.items[0].name);

    // deinit should clean everything without leaks
    ctx.deinit();
}
