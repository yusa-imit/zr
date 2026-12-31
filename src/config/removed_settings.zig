//! The sections and settings of zr.toml that zr had up to 1.114.0. Going on without one could do
//! something else than what the file asks for, so it is an error. See
//! docs/adr/0001-zr-runs-tasks.md.

const std = @import("std");

const sections = [_][]const u8{
    "cache.remote",
    "conformance",
    "constraints",
    "metadata",
    "plugins",
    "tools",
    "versioning",
};

const task_settings = [_][]const u8{
    "artifact_retention",
    "artifacts",
    "compress_artifacts",
    "cpu_affinity",
    "max_cpu",
    "max_memory",
    "numa_node",
    "remote",
    "remote_cwd",
    "remote_env",
    "requires",
    "toolchain",
};

/// Logs a setting of a task that was removed.
pub fn checkTask(task: []const u8, key: []const u8) error{RemovedSetting}!void {
    for (task_settings) |setting| {
        if (!std.mem.eql(u8, key, setting)) continue;
        std.log.err("the task '{s}' uses {s}, which was removed in 2.0.0. " ++
            "zr 1.114.0 is the last version that has it", .{ task, key });
        return error.RemovedSetting;
    }
}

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
    var in_text = false; // Between two """.
    while (lines.next()) |text| {
        line += 1;
        const was_in_text = in_text;
        if (std.mem.count(u8, text, "\"\"\"") % 2 == 1) in_text = !in_text;
        if (was_in_text) continue;
        const header = std.mem.trimStart(u8, text, " \t");
        if (!std.mem.startsWith(u8, header, "[")) continue;
        const start = std.mem.trimStart(u8, header, "[");
        const name = start[0 .. std.mem.findScalar(u8, start, ']') orelse continue];
        const task_name = std.mem.cutPrefix(u8, name, "tasks.") orelse "";
        if (std.mem.endsWith(u8, task_name, ".toolchain")) return .{ .name = name, .line = line };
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
    try std.testing.expectEqual(2, find("[tasks.a]\n[tasks.a.toolchain]\n").?.line);
    try std.testing.expectEqual(null, find("[tasks.toolchain]\n"));
    const found = find("[tasks.a]\n  [plugins.env] # was one\n").?;
    try std.testing.expectEqualStrings("plugins.env", found.name);
    try std.testing.expectEqual(2, found.line);
    try std.testing.expectEqual(1, find("[[plugins]]").?.line);
    const text = "cmd = \"\"\"\n[plugins]\n\"\"\"\na = \"\"\"b\"\"\"\n";
    try std.testing.expectEqual(null, find(text));
    try std.testing.expectEqual(6, find(text ++ "\n[plugins]\n").?.line);
}
