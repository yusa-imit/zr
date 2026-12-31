//! The sections of zr.toml that zr had up to 1.114.0. Going on without one could do something else
//! than what the file asks for, so it is an error. See docs/adr/0001-zr-runs-tasks.md.

const std = @import("std");

const sections = [_][]const u8{
    "plugins",
};

/// Logs the first section that was removed.
pub fn check(path: []const u8, content: []const u8) error{RemovedSection}!void {
    const found = find(content) orelse return;
    std.log.err("{s}:{d}: the section [{s}] was removed in 2.0.0. " ++
        "zr 1.114.0 is the last version that has it", .{ path, found.line, found.name });
    return error.RemovedSection;
}

const Found = struct { name: []const u8, line: usize };

fn find(content: []const u8) ?Found {
    var lines = std.mem.splitScalar(u8, content, '\n');
    var line: usize = 0;
    while (lines.next()) |text| {
        line += 1;
        const header = std.mem.trimStart(u8, text, " \t");
        if (!std.mem.startsWith(u8, header, "[")) continue;
        const start = std.mem.trimStart(u8, header, "[");
        const name = start[0 .. std.mem.findScalar(u8, start, ']') orelse continue];
        for (sections) |section| {
            const rest = std.mem.cutPrefix(u8, name, section) orelse continue;
            if (rest.len == 0 or rest[0] == '.') return .{ .name = name, .line = line };
        }
    }
    return null;
}

test find {
    try std.testing.expectEqual(null, find("[tasks.plugins]\ncmd = \"[plugins.x]\"\n[plugin]\n"));
    try std.testing.expectEqual(null, find("[plugins.x\n"));
    const found = find("[tasks.a]\n  [plugins.env] # was one\n").?;
    try std.testing.expectEqualStrings("plugins.env", found.name);
    try std.testing.expectEqual(2, found.line);
    try std.testing.expectEqual(1, find("[[plugins]]").?.line);
}
