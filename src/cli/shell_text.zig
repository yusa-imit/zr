//! Variables as commands for a shell.

const std = @import("std");
const environ = @import("../util/environ.zig");

const Io = std.Io;

pub const Shell = enum { bash, zsh, fish, powershell };

/// The one that `SHELL` names, or else bash.
pub fn current(arena: std.mem.Allocator) error{OutOfMemory}!Shell {
    const path = environ.getOwned(arena, "SHELL") catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.EnvironmentVariableNotFound, error.InvalidWtf8 => return .bash,
    };
    const shell = std.meta.stringToEnum(Shell, std.fs.path.basenamePosix(path)) orelse .bash;
    return shell;
}

/// The command that sets a variable. Nothing for a name that no shell takes, such as the one under
/// which bash hands on a function.
pub fn writeVariable(
    w: *Io.Writer,
    shell: Shell,
    name: []const u8,
    value: []const u8,
) Io.Writer.Error!void {
    if (!isName(name)) return;
    switch (shell) {
        .bash, .zsh => try w.print("export {s}=\"", .{name}),
        .fish => try w.print("set -gx {s} \"", .{name}),
        .powershell => try w.print("$env:{s} = \"", .{name}),
    }
    const special, const escape: u8 = switch (shell) {
        .bash, .zsh => .{ "\"\\$`", '\\' },
        .fish => .{ "\"\\$", '\\' },
        .powershell => .{ "\"`$", '`' },
    };
    for (value) |byte| {
        if (std.mem.findScalar(u8, special, byte) != null) try w.writeByte(escape);
        try w.writeByte(byte);
    }
    try w.writeAll("\"\n");
}

fn isName(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    return true;
}

test "writeVariable" {
    const value = "a\"b'\\c $d `e`";
    for ([_]struct { Shell, []const u8 }{
        .{ .bash, "export A_1=\"a\\\"b'\\\\c \\$d \\`e\\`\"\n" },
        .{ .zsh, "export A_1=\"a\\\"b'\\\\c \\$d \\`e\\`\"\n" },
        .{ .fish, "set -gx A_1 \"a\\\"b'\\\\c \\$d `e`\"\n" },
        .{ .powershell, "$env:A_1 = \"a`\"b'\\c `$d ``e``\"\n" },
    }) |case| {
        var buffer: [64]u8 = undefined;
        var w: Io.Writer = .fixed(&buffer);
        try writeVariable(&w, case[0], "A_1", value);
        for ([_][]const u8{ "", "1A", "A-B", "BASH_FUNC_x%%" }) |name| {
            try writeVariable(&w, case[0], name, value);
        }
        try std.testing.expectEqualStrings(case[1], w.buffered());
    }
}
