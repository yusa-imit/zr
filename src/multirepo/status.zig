//! What git says of a repository.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../config/types.zig");
const git = @import("git.zig");

pub const Status = struct {
    name: []const u8,
    path: []const u8,
    state: enum { unknown, clean, changed } = .unknown,
    /// Why the state is unknown.
    problem: ?[]const u8 = null,
    /// Null if a commit is checked out and no branch.
    branch: ?[]const u8 = null,
    /// How many commits only this copy has, and how many only the one that it follows.
    ahead: u32 = 0,
    behind: u32 = 0,
    modified: u32 = 0,
    untracked: u32 = 0,
};

/// Everything in the result belongs to `arena` or to `repo`.
pub fn read(io: std.Io, arena: Allocator, repo: *const types.RepoConfig) !Status {
    var status: Status = .{ .name = repo.name, .path = repo.path };
    std.Io.Dir.cwd().access(io, repo.path, .{}) catch {
        status.problem = "not found";
        return status;
    };
    if (!git.isRepository(io, repo.path)) {
        status.problem = "no git repository";
        return status;
    }
    const args = [_][]const u8{ "status", "--porcelain=v2", "--branch" };
    switch (try git.run(io, arena, repo.path, &args)) {
        .problem => |problem| status.problem = problem,
        .output => |output| parse(output, &status),
    }
    return status;
}

fn parse(output: []const u8, status: *Status) void {
    var lines = std.mem.tokenizeScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (after(line, "# branch.head ")) |branch| {
            if (!std.mem.eql(u8, branch, "(detached)")) status.branch = branch;
        } else if (after(line, "# branch.ab +")) |counts| {
            const ahead, const behind = std.mem.cutScalar(u8, counts, ' ') orelse continue;
            status.ahead = std.fmt.parseInt(u32, ahead, 10) catch 0;
            status.behind = std.fmt.parseInt(u32, behind[1..], 10) catch 0;
        } else if (line[0] == '?') {
            status.untracked += 1;
        } else if (line[0] != '#') {
            status.modified += 1;
        }
    }
    const is_clean = status.modified == 0 and status.untracked == 0;
    status.state = if (is_clean) .clean else .changed;
}

fn after(line: []const u8, start: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, line, start)) line[start.len..] else null;
}

test "parse" {
    var status: Status = .{ .name = "lib", .path = "lib" };
    parse(
        \\# branch.oid 0123
        \\# branch.head main
        \\# branch.upstream origin/main
        \\# branch.ab +2 -13
        \\1 .M N... 100644 100644 100644 0123 4567 a
        \\u UU N... 100644 100644 100644 100644 0 1 2 b
        \\? c
    , &status);
    try std.testing.expectEqualDeep(Status{
        .name = "lib",
        .path = "lib",
        .state = .changed,
        .branch = "main",
        .ahead = 2,
        .behind = 13,
        .modified = 2,
        .untracked = 1,
    }, status);

    var detached: Status = .{ .name = "lib", .path = "lib" };
    parse("# branch.oid 0123\n# branch.head (detached)", &detached);
    try std.testing.expectEqual(null, detached.branch);
    try std.testing.expectEqual(.clean, detached.state);
}
