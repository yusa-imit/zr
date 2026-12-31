const std = @import("std");
const io = std.testing.io;
const helpers = @import("helpers.zig");

test "cd: requires member argument" {
    var result = try helpers.runZr(std.testing.allocator, &.{"cd"}, null);
    defer result.deinit();

    try std.testing.expect(result.exit_code != 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "member") != null or
        std.mem.indexOf(u8, result.stderr, "required") != null);
}

test "cd: fails without zr.toml" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);

    var result = try helpers.runZr(std.testing.allocator, &.{ "cd", "member1" }, tmp_path);
    defer result.deinit();

    try std.testing.expect(result.exit_code != 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "zr.toml") != null);
}

test "cd: fails without workspace config" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data =
        \\[tasks.build]
        \\cmd = "echo build"
    });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);

    var result = try helpers.runZr(std.testing.allocator, &.{ "cd", "member1" }, tmp_path);
    defer result.deinit();

    try std.testing.expect(result.exit_code != 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "workspace") != null);
}

test "cd: fails for nonexistent member" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data =
        \\[workspace]
        \\members = ["packages/*"]
    });

    try tmp.dir.createDirPath(io, "packages/member1");
    try tmp.dir.writeFile(io, .{ .sub_path = "packages/member1/zr.toml", .data =
        \\[tasks.test]
        \\cmd = "echo test"
    });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);

    var result = try helpers.runZr(std.testing.allocator, &.{ "cd", "nonexistent" }, tmp_path);
    defer result.deinit();

    try std.testing.expect(result.exit_code != 0);
}

test "cd: fails for empty workspace members" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data =
        \\[workspace]
        \\members = ["packages/*"]
    });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);

    var result = try helpers.runZr(std.testing.allocator, &.{ "cd", "member1" }, tmp_path);
    defer result.deinit();

    try std.testing.expect(result.exit_code != 0);
}

test "cd: ignores directories without zr.toml" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data =
        \\[workspace]
        \\members = ["packages/*"]
    });

    try tmp.dir.createDirPath(io, "packages/valid");
    try tmp.dir.createDirPath(io, "packages/invalid");

    try tmp.dir.writeFile(io, .{ .sub_path = "packages/valid/zr.toml", .data =
        \\[tasks.test]
        \\cmd = "echo test"
    });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);

    // Should find valid
    var result1 = try helpers.runZr(std.testing.allocator, &.{ "cd", "valid" }, tmp_path);
    defer result1.deinit();
    try std.testing.expectEqual(@as(u8, 0), result1.exit_code);

    // Should NOT find invalid
    var result2 = try helpers.runZr(std.testing.allocator, &.{ "cd", "invalid" }, tmp_path);
    defer result2.deinit();
    try std.testing.expect(result2.exit_code != 0);
}

test "cd: the whole path, from any folder of the project" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const settings = "[workspace]\nmembers = [\"packages/*\", \"apps/*\"]\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "zr.toml", .data = settings });
    try tmp.dir.createDirPath(io, "docs/deep");
    const members = [_][]const u8{ "packages/web", "packages/both", "apps/both" };
    for (members) |member| {
        var folder = try tmp.dir.createDirPathOpen(io, member, .{});
        defer folder.close(io);
        try folder.writeFile(io, .{ .sub_path = "zr.toml", .data = "[tasks.t]\ncmd = \"make\"\n" });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const elsewhere = try tmp.dir.realPathFileAlloc(io, "docs/deep", gpa);
    defer gpa.free(elsewhere);
    const file = try std.fs.path.join(gpa, &.{ root, "zr.toml" });
    defer gpa.free(file);
    const parent = std.fs.path.dirname(root).?;

    const cases = [_]struct { []const u8, []const []const u8, []const u8 }{
        .{ root, &.{ "cd", "web" }, "packages/web" },
        .{ elsewhere, &.{ "cd", "web" }, "packages/web" },
        .{ parent, &.{ "--config", file, "cd", "web" }, "packages/web" },
        .{ root, &.{ "cd", "apps/both" }, "apps/both" },
    };
    for (cases) |case| {
        var result = try helpers.runZr(gpa, case[1], case[0]);
        defer result.deinit();
        errdefer std.debug.print("{s}|{s}\n", .{ result.stdout, result.stderr });
        const wanted = try std.fmt.allocPrint(gpa, "{s}/{s}\n", .{ root, case[2] });
        defer gpa.free(wanted);
        std.mem.replaceScalar(u8, wanted, '/', std.fs.path.sep);
        try std.testing.expectEqualStrings(wanted, result.stdout);
        try std.testing.expectEqualStrings("", result.stderr);
    }

    var result = try helpers.runZr(gpa, &.{ "cd", "both" }, root);
    defer result.deinit();
    try std.testing.expectEqual(1, result.exit_code);
    const text = "cd: 'both' can be apps/both or packages/both\n";
    try std.testing.expect(std.mem.find(u8, result.stderr, text) != null);
}
