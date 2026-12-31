//! What zr keeps in the home folder, and what it does without one.

const std = @import("std");
const helpers = @import("helpers.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

const Text = []const u8;
const Texts = []const Text;

/// A folder with an empty project and an empty home.
const Sandbox = struct {
    tmp: std.testing.TmpDir,

    fn init() !Sandbox {
        const tmp = std.testing.tmpDir(.{});
        try tmp.dir.createDir(io, "home", .default_dir);
        try tmp.dir.createDir(io, "project", .default_dir);
        const repositories = "[workspace]\nname = \"none\"\n";
        try tmp.dir.writeFile(io, .{ .sub_path = "project/zr-repos.toml", .data = repositories });
        return .{ .tmp = tmp };
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }

    /// Runs zr with `variables` and without the usual ones for the home.
    fn run(self: *Sandbox, args: Texts, variables: Texts) !helpers.ZrResult {
        const project = try self.tmp.dir.realPathFileAlloc(io, "project", gpa);
        defer gpa.free(project);
        const home = try self.tmp.dir.realPathFileAlloc(io, "home", gpa);
        defer gpa.free(home);
        var env = try std.testing.environ.createMap(gpa);
        defer env.deinit();
        for ([_]Text{ "HOME", "USERPROFILE" }) |name| _ = env.swapRemove(name);
        for (variables) |name| {
            const is_empty = std.mem.endsWith(u8, name, "=");
            try env.put(std.mem.trimEnd(u8, name, "="), if (is_empty) "" else home);
        }
        return helpers.runZrEnv(gpa, args, project, &env);
    }

    fn has(self: *Sandbox, path: Text) bool {
        return if (self.tmp.dir.access(io, path, .{})) true else |_| false;
    }
};

test "without a home folder" {
    const missing = "there is no home folder, because HOME is not set\n";
    const cases = [_]struct { Texts, u8, Text }{
        .{ &.{ "clean", "--cache" }, 0, "" },
        .{ &.{ "clean", "--all" }, 0, "" },
        .{ &.{ "alias", "add", "x", "list" }, 1, "✗ alias: " ++ missing },
        .{ &.{ "completion", "bash", "--install" }, 1, "✗ completion --install: " ++ missing },
        .{ &.{ "workspace", "sync" }, 1, "✗ workspace sync: " ++ missing },
    };
    for ([_]Texts{ &.{}, &.{"HOME="} }) |variables| for (cases) |case| {
        var sandbox: Sandbox = try .init();
        defer sandbox.deinit();
        var result = try sandbox.run(case[0], variables);
        defer result.deinit();
        errdefer std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expectEqualStrings(case[2], result.stderr);
        try std.testing.expectEqual(case[1], result.exit_code);
        try std.testing.expect(!sandbox.has("project/.zr"));
        try std.testing.expect(!sandbox.has("project/.bashrc"));
    };
}

test "USERPROFILE is the home where there is no HOME, as on Windows" {
    const cases = [_]struct { Texts, Text }{
        .{ &.{ "alias", "add", "x", "list" }, "home/.zr/aliases.toml" },
        .{ &.{ "completion", "bash", "--install" }, "home/.bashrc" },
        .{ &.{ "workspace", "sync" }, "home/.zr/synthetic-workspace/metadata.json" },
    };
    for (cases) |case| {
        var sandbox: Sandbox = try .init();
        defer sandbox.deinit();
        var result = try sandbox.run(case[0], &.{"USERPROFILE"});
        defer result.deinit();
        errdefer std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expectEqual(0, result.exit_code);
        try std.testing.expect(sandbox.has(case[1]));
    }
}
