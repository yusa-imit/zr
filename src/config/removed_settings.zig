//! The sections and settings of zr.toml that zr had up to 1.114.0. Going on without one could do
//! something else than what the file asks for, so it is an error. See
//! docs/adr/0001-zr-runs-tasks.md.

const std = @import("std");
const values = @import("file_values.zig");

/// What no version ever used. `zr init` wrote `global` into every file, and the documents told of
/// the others.
const without_effect = [_][]const u8{
    "aliases", "circuit_breaker", "global", "local_dir", "mode", "project",
};

pub const of_file = [_][]const u8{
    "aliases", "conformance", "constraints", "global",     "metadata",
    "plugins", "project",     "tools",       "versioning",
};

pub const of_cache = [_][]const u8{ "local_dir", "remote" };

pub const of_watch = [_][]const u8{"mode"};

pub const of_task = [_][]const u8{
    "artifact_retention",
    "artifacts",
    "circuit_breaker",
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

/// Fails if a key of `map` is one of `names`.
pub fn refuse(
    context: *values.Context,
    map: @FieldType(values.Value, "map"),
    names: []const []const u8,
) values.ParseError!void {
    for (map.items()) |entry| {
        for (names) |name| if (std.mem.eql(u8, entry.key, name)) return refuseOne(context, name);
    }
}

fn refuseOne(context: *values.Context, name: []const u8) values.ParseError {
    const removed = "\"{s}\" was removed in 2.0.0. zr 1.114.0 is the last version that has it";
    const useless = "\"{s}\" never had an effect. Take it out";
    for (without_effect) |other| {
        if (!std.mem.eql(u8, name, other)) continue;
        return context.fail_entry(error.UnknownField, .{ .key = name }, useless, .{name});
    }
    return context.fail_entry(error.UnknownField, .{ .key = name }, removed, .{name});
}
