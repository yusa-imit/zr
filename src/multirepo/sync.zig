//! Clones a repository, or takes what is new in it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../config/types.zig");
const git = @import("git.zig");

pub const Options = struct {
    /// Leaves alone what is there.
    only_missing: bool = false,
    should_pull: bool = true,
};

pub const Result = struct {
    name: []const u8,
    state: enum { cloned, pulled, unchanged, skipped, failed },
    message: []const u8,
};

/// Everything in the result belongs to `arena` or to `repo`.
pub fn sync(
    io: std.Io,
    arena: Allocator,
    repo: *const types.RepoConfig,
    options: Options,
) !Result {
    var result: Result = .{ .name = repo.name, .state = .failed, .message = "" };
    if (std.Io.Dir.cwd().access(io, repo.path, .{})) {
        if (options.only_missing) {
            result.state = .skipped;
            result.message = "already exists, skipped";
        } else if (!git.isRepository(io, repo.path)) {
            result.message = "no git repository";
        } else if (options.should_pull) {
            try pull(io, arena, repo, &result);
        } else {
            result.state = .unchanged;
            result.message = "no operation";
        }
    } else |_| {
        const args = [_][]const u8{ "clone", "-b", repo.branch, "--", repo.url, repo.path };
        if (outputOf(try git.run(io, arena, ".", &args), &result) == null) return result;
        result.state = .cloned;
        result.message = "cloned successfully";
    }
    return result;
}

/// Goes on to the newest commit, and only if nothing has to be merged for it.
fn pull(io: std.Io, arena: Allocator, repo: *const types.RepoConfig, result: *Result) !void {
    const show_branch = [_][]const u8{ "branch", "--show-current" };
    const branch = outputOf(try git.run(io, arena, repo.path, &show_branch), result) orelse return;
    if (!std.mem.eql(u8, branch, repo.branch)) {
        const current = if (branch.len == 0) "a commit" else branch;
        const other = "left as it is: {s} is checked out, not {s}";
        result.state = .skipped;
        result.message = try std.fmt.allocPrint(arena, other, .{ current, repo.branch });
        return;
    }
    const show_commit = [_][]const u8{ "rev-parse", "HEAD" };
    const old = outputOf(try git.run(io, arena, repo.path, &show_commit), result) orelse return;
    const args = [_][]const u8{ "pull", "--ff-only", "origin", repo.branch };
    _ = outputOf(try git.run(io, arena, repo.path, &args), result) orelse return;
    const new = outputOf(try git.run(io, arena, repo.path, &show_commit), result) orelse return;
    const is_same = std.mem.eql(u8, old, new);
    result.state = if (is_same) .unchanged else .pulled;
    result.message = if (is_same) "already up-to-date" else "pulled successfully";
}

/// Null if git failed. `result` says why then.
fn outputOf(outcome: git.Outcome, result: *Result) ?[]const u8 {
    switch (outcome) {
        .output => |output| return output,
        .problem => |problem| {
            result.message = problem;
            return null;
        },
    }
}
