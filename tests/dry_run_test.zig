//! `--dry-run` must change nothing. Each test runs a real `zr` in a home and a project of its own
//! and compares every file (and the git tags) before and after, not only the exit code.

const std = @import("std");
const io = std.testing.io;
const helpers = @import("helpers.zig");

const allocator = std.testing.allocator;

const PROJECT_TOML =
    \\[tasks.build]
    \\cmd = "echo ran >> ran.txt"
    \\
    \\[workspace]
    \\members = ["packages/*"]
    \\
    \\[versioning]
    \\mode = "independent"
    \\convention = "manual"
    \\
;

const REPOS_TOML =
    \\[workspace]
    \\name = "both"
    \\
    \\[repos.alpha]
    \\url = "https://example.com/alpha.git"
    \\path = "repos/alpha"
    \\
    \\[repos.beta]
    \\url = "https://example.com/beta.git"
    \\path = "repos/beta"
    \\
;

const ALPHA_ONLY_TOML =
    \\[workspace]
    \\name = "alpha-only"
    \\
    \\[repos.alpha]
    \\url = "https://example.com/alpha.git"
    \\path = "repos/alpha"
    \\
;

/// A scratch directory with `home/` and `project/`. Every `zr` it starts sees only that home.
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,
    project: []const u8,

    fn init() !Sandbox {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "home");
        try tmp.dir.createDirPath(io, "project");
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const root = buffer[0..try tmp.dir.realPathFile(io, ".", &buffer)];
        const project = try std.fs.path.join(allocator, &.{ root, "project" });
        errdefer allocator.free(project);
        var sandbox: Sandbox = .{
            .tmp = tmp,
            .root = try allocator.dupe(u8, root),
            .project = project,
        };
        errdefer allocator.free(sandbox.root);
        try sandbox.write("project/zr.toml", PROJECT_TOML);
        return sandbox;
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
        allocator.free(self.root);
        allocator.free(self.project);
    }

    fn write(self: *Sandbox, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent| try self.tmp.dir.createDirPath(io, parent);
        try self.tmp.dir.writeFile(io, .{ .sub_path = path, .data = data });
    }

    fn exists(self: *Sandbox, path: []const u8) bool {
        self.tmp.dir.access(io, path, .{}) catch return false;
        return true;
    }

    fn environ(self: *Sandbox) !std.process.Environ.Map {
        var env_map = try std.testing.environ.createMap(allocator);
        errdefer env_map.deinit();
        const home = try std.fs.path.join(allocator, &.{ self.root, "home" });
        defer allocator.free(home);
        try env_map.put("HOME", home);
        try env_map.put("USERPROFILE", home);
        return env_map;
    }

    fn zr(self: *Sandbox, args: []const []const u8) !helpers.ZrResult {
        var env_map = try self.environ();
        defer env_map.deinit();
        return helpers.runZrEnv(allocator, args, self.project, &env_map);
    }

    fn git(self: *Sandbox, sub_path: []const u8, args: []const []const u8) ![]const u8 {
        const cwd = try std.fs.path.join(allocator, &.{ self.root, sub_path });
        defer allocator.free(cwd);
        var argv = std.ArrayList([]const u8).empty;
        defer argv.deinit(allocator);
        try argv.appendSlice(allocator, &.{
            "git", "-c", "user.name=test", "-c", "user.email=test@example.com",
        });
        try argv.appendSlice(allocator, args);
        const result = try helpers.runCommand(allocator, argv.items, cwd);
        defer allocator.free(result.stderr);
        errdefer allocator.free(result.stdout);
        try std.testing.expectEqual(@as(u8, 0), result.exit_code);
        return result.stdout;
    }

    /// Turns `sub_path` into a git repository whose files are all committed.
    fn commitAll(self: *Sandbox, sub_path: []const u8) !void {
        allocator.free(try self.git(sub_path, &.{ "init", "--quiet" }));
        allocator.free(try self.git(sub_path, &.{ "add", "--all" }));
        allocator.free(try self.git(sub_path, &.{ "commit", "--quiet", "--message", "initial" }));
    }

    /// Two repositories, both listed in zr-repos.toml. Their `build` task leaves a `ran.txt`.
    fn addRepos(self: *Sandbox) !void {
        const task = "[tasks.build]\ncmd = \"echo ran >> ran.txt\"\n";
        try self.write("project/zr-repos.toml", REPOS_TOML);
        try self.write("project/alpha-only.toml", ALPHA_ONLY_TOML);
        try self.write("project/repos/alpha/zr.toml", task);
        try self.write("project/repos/beta/zr.toml", task);
        try self.commitAll("project/repos/alpha");
        try self.commitAll("project/repos/beta");
    }

    fn expectRan(self: *Sandbox, alpha: bool, beta: bool) !void {
        try std.testing.expectEqual(alpha, self.exists("project/repos/alpha/ran.txt"));
        try std.testing.expectEqual(beta, self.exists("project/repos/beta/ran.txt"));
    }

    /// One line per directory and file, with a hash of the content. Leaves out what git keeps for
    /// itself: compare tags with `git`.
    fn snapshot(self: *Sandbox) ![]const u8 {
        var lines = std.ArrayList([]const u8).empty;
        defer {
            for (lines.items) |line| allocator.free(line);
            lines.deinit(allocator);
        }
        var walker = try self.tmp.dir.walk(allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (std.mem.indexOf(u8, entry.path, ".git") != null) continue;
            const hash = if (entry.kind == .file) blk: {
                const limit: std.Io.Limit = .limited(1024 * 1024);
                const data = try self.tmp.dir.readFileAlloc(io, entry.path, allocator, limit);
                defer allocator.free(data);
                break :blk std.hash.Wyhash.hash(0, data);
            } else 0;
            const line = try std.fmt.allocPrint(allocator, "{s} {x}", .{ entry.path, hash });
            try lines.append(allocator, line);
        }
        std.mem.sort([]const u8, lines.items, {}, lessThan);
        return std.mem.join(allocator, "\n", lines.items);
    }

    /// Runs `zr` and fails if any file or directory differs afterwards.
    fn zrChangesNothing(self: *Sandbox, args: []const []const u8) !helpers.ZrResult {
        const before = try self.snapshot();
        defer allocator.free(before);
        var result = try self.zr(args);
        errdefer result.deinit();
        const after = try self.snapshot();
        defer allocator.free(after);
        std.testing.expectEqualStrings(before, after) catch |err| {
            std.debug.print("changed by: zr", .{});
            for (args) |arg| std.debug.print(" {s}", .{arg});
            std.debug.print("\n", .{});
            return err;
        };
        return result;
    }
};

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("expected \"{s}\" in:\n{s}\n", .{ needle, haystack });
    return error.TestExpectedText;
}

fn addHomeData(sandbox: *Sandbox) !void {
    try sandbox.write("home/.zr/toolchains/node-20/bin/node", "node");
    try sandbox.write("home/.zr/plugins/demo/plugin.toml", "name = \"demo\"\n");
    try sandbox.write("home/.zr/cache/0123456789abcdef.ok", "");
}

test "dry-run: clean --all deletes nothing and lists what it would delete" {
    const variants = [_][]const []const u8{
        &.{ "clean", "--all", "--dry-run" },
        &.{ "clean", "-n", "--all" },
        &.{ "--dry-run", "clean", "--all" },
    };
    for (variants) |args| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        try addHomeData(&sandbox);
        try sandbox.write("home/.zr_history", "1\tbuild\tok\t1\t1\t0\t0\t0.00\t\t\n");

        var preview = try sandbox.zrChangesNothing(args);
        defer preview.deinit();
        try std.testing.expectEqual(@as(u8, 0), preview.exit_code);
        try expectContains(preview.stdout, "Would remove 1 cache entries");
        try expectContains(preview.stdout, "Would remove history file");
        try expectContains(preview.stdout, "Would remove 1 toolchain(s)");
        try expectContains(preview.stdout, "Would remove 1 plugin(s)");

        // The same command without the flag does delete, so the preview above was not idle.
        var real = try sandbox.zr(&.{ "clean", "--all" });
        defer real.deinit();
        try std.testing.expect(!sandbox.exists("home/.zr/toolchains"));
        try std.testing.expect(!sandbox.exists("home/.zr/plugins"));
    }
}

test "dry-run: clean --all goes on after a target that does not exist" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try addHomeData(&sandbox); // No history file.

    var result = try sandbox.zrChangesNothing(&.{ "clean", "--all", "--dry-run" });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try expectContains(result.stdout, "No history file found");
    try expectContains(result.stdout, "Would remove 1 toolchain(s)");
    try expectContains(result.stdout, "Would remove 1 plugin(s)");
}

test "dry-run: clean --all creates nothing in an empty home" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    var result = try sandbox.zrChangesNothing(&.{ "clean", "--all", "--dry-run" });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try expectContains(result.stdout, "No toolchains directory found");
    try expectContains(result.stdout, "No plugins directory found");
}

test "dry-run: publish changes no file and creates no git tag" {
    const variants = [_][]const []const u8{
        &.{ "publish", "--bump", "minor", "--dry-run" },
        &.{ "publish", "-n", "--bump", "minor" },
        &.{ "--dry-run", "publish", "--bump", "minor" },
    };
    for (variants) |args| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        try sandbox.write("project/package.json", "{\"name\": \"a\", \"version\": \"1.0.0\"}\n");
        try sandbox.commitAll("project");

        var preview = try sandbox.zrChangesNothing(args);
        defer preview.deinit();
        try std.testing.expectEqual(@as(u8, 0), preview.exit_code);
        try expectContains(preview.stdout, "1.1.0");
        const no_tags = try sandbox.git("project", &.{ "tag", "--list" });
        defer allocator.free(no_tags);
        try std.testing.expectEqualStrings("", no_tags);

        // The same command without the flag does create the tag.
        var real = try sandbox.zr(&.{ "publish", "--bump", "minor" });
        defer real.deinit();
        const tags = try sandbox.git("project", &.{ "tag", "--list" });
        defer allocator.free(tags);
        try std.testing.expectEqualStrings("v1.1.0\n", tags);
    }
}

test "dry-run: an option without its value does not take the flag for it" {
    const variants = [_][]const []const u8{
        &.{ "publish", "--bump", "minor", "--changelog", "--dry-run" },
        &.{ "publish", "--bump", "minor", "--since", "-n" },
        &.{ "codeowners", "generate", "--output", "--dry-run" },
    };
    for (variants) |args| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        try sandbox.write("project/package.json", "{\"name\": \"a\", \"version\": \"1.0.0\"}\n");
        try sandbox.commitAll("project");

        var result = try sandbox.zrChangesNothing(args);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 1), result.exit_code);
        const tags = try sandbox.git("project", &.{ "tag", "--list" });
        defer allocator.free(tags);
        try std.testing.expectEqualStrings("", tags);
    }
}

test "dry-run: codeowners generate prints the file instead of writing it" {
    const variants = [_][]const []const u8{
        &.{ "codeowners", "generate", "--dry-run" },
        &.{ "codeowners", "--dry-run", "generate" },
        &.{ "--dry-run", "codeowners", "generate" },
    };
    for (variants) |args| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        try sandbox.write("project/packages/one/zr.toml", "");
        try sandbox.write("project/CODEOWNERS", "* @someone\n");

        var result = try sandbox.zrChangesNothing(args);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 0), result.exit_code);
        try expectContains(result.stdout, "Output: CODEOWNERS");
    }
}

test "dry-run: repo run shows the order and runs the task in no repository" {
    const variants = [_][]const []const u8{
        &.{ "repo", "run", "build", "--dry-run" },
        &.{ "repo", "run", "-n", "build" },
        &.{ "--dry-run", "repo", "run", "build" },
    };
    for (variants) |args| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        try sandbox.addRepos();

        var result = try sandbox.zrChangesNothing(args);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 0), result.exit_code);
        try expectContains(result.stdout, "Execution order (2 repositories)");
    }
}

test "repo run --affected runs only in the repositories that changed" {
    const variants = [_][]const []const u8{
        &.{ "repo", "run", "build", "--affected", "HEAD" },
        &.{ "repo", "run", "build", "--affected=HEAD" },
        &.{ "repo", "run", "--affected", "HEAD", "build" },
        &.{ "--affected", "HEAD", "repo", "run", "build" },
    };
    for (variants) |args| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        try sandbox.addRepos();
        const changed = "# changed\n[tasks.build]\ncmd = \"echo ran >> ran.txt\"\n";
        try sandbox.write("project/repos/alpha/zr.toml", changed);

        var result = try sandbox.zr(args);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 0), result.exit_code);
        try sandbox.expectRan(true, false);
    }
}

test "repo run --affected without a ref does not take the next flag as one" {
    const variants = [_][]const []const u8{
        &.{ "repo", "run", "build", "--affected", "--dry-run" },
        &.{ "repo", "run", "build", "--affected", "-n" },
        &.{ "repo", "run", "build", "--dry-run", "--affected" },
        &.{ "repo", "run", "build", "--affected", "--repos", "alpha", "-n" },
    };
    for (variants) |args| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        try sandbox.addRepos();
        try sandbox.write("project/repos/alpha/zr.toml", "[tasks.build]\ncmd = \"true\"\n");

        var result = try sandbox.zrChangesNothing(args);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 0), result.exit_code);
        try expectContains(result.stdout, "Execution order (1 repositories)");
        try expectContains(result.stdout, "alpha");
    }
}

test "repo run --config runs only in the repositories of that file" {
    const variants = [_][]const []const u8{
        &.{ "repo", "run", "build", "--config", "alpha-only.toml" },
        &.{ "repo", "run", "build", "--config=alpha-only.toml" },
    };
    for (variants) |args| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        try sandbox.addRepos();

        var result = try sandbox.zr(args);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 0), result.exit_code);
        try sandbox.expectRan(true, false);
    }
}

test "dry-run: a command without a preview refuses and changes nothing" {
    const commands = [_][]const []const u8{
        &.{ "version", "--bump", "minor", "--dry-run" },
        &.{ "alias", "add", "x", "run build", "--dry-run" },
        &.{ "plugin", "remove", "demo", "--dry-run" },
        &.{ "plugin", "create", "scaffold", "--dry-run" },
        &.{ "ci", "generate", "github", "--dry-run" },
        &.{ "deps", "lock", "--dry-run" },
        &.{ "schedule", "add", "build", "* * * * *", "--dry-run" },
        &.{ "cache", "clear", "--dry-run" },
        &.{ "history", "clear", "--dry-run" },
        &.{ "workspace", "sync", "--dry-run" },
        &.{ "repo", "sync", "--dry-run" },
        &.{ "bench", "build", "--dry-run" },
        &.{ "irun", "build", "--dry-run" },
        &.{ "watch", "build", "--dry-run" },
        &.{ "upgrade", "--dry-run" },
        &.{ "setup", "--dry-run" },
        &.{ "--dry-run", "bench", "build" },
    };
    for (commands) |args| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        try addHomeData(&sandbox);
        try sandbox.addRepos();
        try sandbox.write("project/package.json", "{\"name\": \"a\", \"version\": \"1.0.0\"}\n");

        var result = try sandbox.zrChangesNothing(args);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 1), result.exit_code);
        try expectContains(result.stderr, "has no preview");
    }
}

test "dry-run: a command that only reads ignores the flag" {
    const commands = [_][]const []const u8{
        &.{ "list", "--dry-run" },
        &.{ "graph", "--dry-run" },
        &.{ "validate", "--dry-run" },
        &.{ "show", "build", "--dry-run" },
        &.{ "workspace", "list", "--dry-run" },
    };
    for (commands) |args| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();

        var result = try sandbox.zrChangesNothing(args);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    }
}

test "dry-run: reaches the command behind an alias or an abbreviation" {
    const commands = [_][]const []const u8{
        &.{ "b", "--dry-run" },
        &.{ "--dry-run", "b" },
        &.{ "short", "-n" },
        &.{ "args", "--dry-run" },
        &.{ "wipe", "--dry-run" },
        &.{"run build --dry-run"},
    };
    for (commands) |args| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        try addHomeData(&sandbox);
        try sandbox.write("home/.zrconfig", "[alias]\nshort = \"run build\"\n");
        try sandbox.write("home/.zr/aliases.toml",
            \\[aliases]
            \\b = "run build"
            \\args = "run build -- --fast"
            \\wipe = "clean --all"
            \\
        );

        var result = try sandbox.zrChangesNothing(args);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 0), result.exit_code);
        try std.testing.expect(result.stdout.len > 0);
    }
}

test "bench -n is the number of iterations, not a dry run" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    var result = try sandbox.zr(&.{ "bench", "build", "-n", "2", "--warmup=0" });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try expectContains(result.stdout, "2 total");
}
