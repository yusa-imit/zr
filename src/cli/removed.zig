//! The commands that zr had up to 1.114.0. See docs/adr/0001-zr-runs-tasks.md.

const std = @import("std");

const commands = [_][]const u8{
    "lsp",
    "mcp",
    "plugin",
    "registry",
};

/// Whether an older zr had this command.
pub fn isOne(command: []const u8) bool {
    for (commands) |one| {
        if (std.mem.eql(u8, command, one)) return true;
    }
    return false;
}

pub const hint =
    "It was removed in 2.0.0, since zr runs tasks and nothing else.\n" ++
    "zr 1.114.0 is the last version that has it.";

test isOne {
    try std.testing.expect(isOne("mcp"));
    try std.testing.expect(!isOne("run"));
}
