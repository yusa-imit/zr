//! What `zr --help` prints: all commands and the options that each of them has.

const std = @import("std");
const color = @import("../output/color.zig");
const commands = @import("commands.zig");
const options = @import("options.zig");
const CURRENT_VERSION = @import("../upgrade/checker.zig").CURRENT_VERSION;

const Writer = std.Io.Writer;

/// Where the text begins that says what something does.
const column = 30;

pub fn printVersion(w: *Writer, use_color: bool) Writer.Error!void {
    try color.printBold(w, use_color, "zr v" ++ CURRENT_VERSION ++ "\n", .{});
}

pub fn print(w: *Writer, use_color: bool) !void {
    try printVersion(w, use_color);
    try w.writeAll("\nRuns the tasks in a zr.toml.\n\n");
    try color.printBold(w, use_color, "Usage:\n", .{});
    try w.writeAll("  zr [options] <command> [arguments]\n");
    try w.writeAll("  zr             Run the task `default`, or the only one\n");
    try w.writeAll("  zr <alias>     Run what `zr alias` has a short name for\n");
    try w.writeAll("  zr w/<name>    Short for zr workflow <name>\n");
    try w.writeAll("  zr !!, zr !-2  Run the last task again, or the one before it\n");
    var group: ?commands.Group = null;
    for (&commands.top) |*command| {
        if (group != command.group) {
            group = command.group;
            try color.printBold(w, use_color, "\n{s}:\n", .{command.group.title()});
        }
        var buffer: [2 * column]u8 = undefined;
        var usage: Writer = .fixed(&buffer);
        try writeUsage(command.name, &usage);
        const syntax = commands.find(command.name).?;
        try printLine(w, usage.buffered(), commands.summarize(syntax));
    }
    try color.printBold(w, use_color, "\nOptions of all commands:\n", .{});
    for (options.global_flags) |flag| {
        var buffer: [column]u8 = undefined;
        var name: Writer = .fixed(&buffer);
        if (flag.short) |letter| try name.print("-{c}, ", .{letter});
        try name.print("--{s}", .{flag.name});
        if (flag.type != .bool) try name.print(" {s}", .{options.valueOf(flag.name)});
        try printLine(w, name.buffered(), flag.help);
    }
    try printLine(w, "-h, --help", "Show this help, or the one of a command");
    try printLine(w, "--version", "Show the version of zr");
    try w.writeAll("\nThe variable ZR_PROFILE names a profile too.\n");
}

/// A command and its words, or the commands that belong to it.
fn writeUsage(name: []const u8, w: *Writer) Writer.Error!void {
    const syntax = commands.find(name).?;
    const usage = std.mem.cut(u8, syntax.help, "\n").?[0];
    const words = std.mem.cutPrefix(u8, usage, "Usage: zr ").?;
    if (syntax.words.len > 0) {
        return w.writeAll(std.mem.cutSuffix(u8, words, " [options]") orelse words);
    }
    try w.writeAll(name);
    var before: []const u8 = " ";
    for (&commands.all) |*other| {
        const rest = std.mem.cutPrefix(u8, other.command, name) orelse continue;
        const own = std.mem.cutPrefix(u8, rest, " ") orelse continue;
        try w.print("{s}{s}", .{ before, own });
        before = "|";
    }
}

fn printLine(w: *Writer, name: []const u8, text: []const u8) Writer.Error!void {
    try w.print("  {s}", .{name});
    if (name.len + 3 >= column) try w.writeByte('\n');
    const start = if (name.len + 3 < column) name.len + 2 else 0;
    try w.splatByteAll(' ', column - start);
    try w.print("{s}\n", .{std.mem.trimEnd(u8, text, ".")});
}
