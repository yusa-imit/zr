//! The commands that zr had up to 1.114.0. See docs/adr/0001-zr-runs-tasks.md.

const std = @import("std");

const commands = [_][]const u8{
    "add",
    "analytics",
    "artifacts",
    "bench",
    "ci",
    "codeowners",
    "conformance",
    "context",
    "deps",
    "doctor",
    "edit",
    "estimate",
    "failures",
    "interactive",
    "interactive-run",
    "irun",
    "lint",
    "live",
    "lsp",
    "mcp",
    "monitor",
    "plugin",
    "publish",
    "registry",
    "schedule",
    "secrets",
    "setup",
    "template",
    "tools",
};

/// Whether an older zr had this command.
pub fn isOne(command: []const u8) bool {
    for (commands) |one| {
        if (std.mem.eql(u8, command, one)) return true;
    }
    return false;
}

/// What to do instead of `zr command`.
pub fn writeHint(w: *std.Io.Writer, command: []const u8) !void {
    try w.print("\n  It was removed in 2.0.0, since zr runs tasks and nothing else.\n" ++
        "  zr 1.114.0 is the last version that has it.\n\n" ++
        "  Hint: To run a task of that name: zr run {s}\n", .{command});
}

test isOne {
    try std.testing.expect(isOne("mcp"));
    try std.testing.expect(!isOne("run"));
}
