//! `zr cd`: prints where a member of the workspace is.

const std = @import("std");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const levenshtein = @import("../util/levenshtein.zig");
const options = @import("options.zig");
const workspace = @import("workspace.zig");

pub const SYNTAX: options.Syntax = .{
    .command = "cd",
    .help =
    \\Usage: zr cd <member>
    \\
    \\Prints the path of a workspace member. A program cannot change the folder of its shell, so
    \\let the shell do it.
    \\
    \\Options:
    \\  -h, --help    Show this help
    \\
    \\Examples:
    \\  cd "$(zr cd frontend)"
    \\
    ,
    .words = &.{"workspace member"},
};

pub fn run(
    io: std.Io,
    gpa: std.mem.Allocator,
    args: []const []const u8,
    config_path: []const u8,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
    use_color: bool,
) !u8 {
    var given: options.Args(SYNTAX) = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    const wanted = given.word(0).?;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var config = try common.loadConfig(io, gpa, config_path, null, ew, use_color) orelse return 1;
    defer config.deinit();
    const members = if (config.workspace) |own|
        try workspace.resolveWorkspaceMembers(io, arena, own, common.CONFIG_FILE)
    else
        &.{};
    if (members.len == 0) {
        const text = "cd: no members in the [workspace] of {s}\n\n" ++
            "  Hint: Name them there, for example members = [\"packages/*\"]\n";
        try color.printError(ew, use_color, text, .{config_path});
        return 1;
    }

    // The path from the project, or the last name of it.
    var fitting: std.ArrayList([]const u8) = .empty;
    for (members) |member| {
        if (std.mem.eql(u8, member, wanted)) {
            fitting.items.len = 0;
            try fitting.append(arena, member);
            break;
        }
        const is_name = std.mem.eql(u8, std.fs.path.basename(member), wanted);
        if (is_name) try fitting.append(arena, member);
    }
    if (fitting.items.len == 1) {
        const path = try std.Io.Dir.cwd().realPathFileAlloc(io, fitting.items[0], arena);
        try w.print("{s}\n", .{path});
        return 0;
    }
    if (fitting.items.len > 1) {
        const all = try std.mem.join(arena, " or ", fitting.items);
        try color.printError(ew, use_color, "cd: '{s}' can be {s}\n", .{ wanted, all });
        return 1;
    }

    try color.printError(ew, use_color, "cd: no member '{s}'\n", .{wanted});
    const names = try arena.alloc([]const u8, members.len);
    for (names, members) |*name, member| name.* = std.fs.path.basename(member);
    const like = try levenshtein.findClosestMatches(arena, wanted, names, 3, 3);
    if (like.len > 0) try ew.writeAll("\n  Did you mean?\n");
    for (like) |name| try ew.print("    {s}\n", .{name.name});
    try ew.writeAll("\n  Members:\n");
    for (members) |member| try ew.print("    {s}\n", .{member});
    return 1;
}
