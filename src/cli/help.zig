//! `zr help <task>` and `zr man <task>`: what a task does.

const std = @import("std");
const common = @import("common.zig");
const options = @import("options.zig");
const overview = @import("overview.zig");
const run_command = @import("run_command.zig");
const Page = @import("../output/page.zig");
const RunOptions = @import("run_options.zig").RunOptions;

const Io = std.Io;

pub const Command = enum { help, man };

pub fn syntaxOf(comptime command: Command) options.Syntax {
    const what = if (command == .help) "Shows what a task does" else "Prints a man page for a task";
    const name = @tagName(command);
    return .{
        .command = name,
        .help = "Usage: zr " ++ name ++ " <task>\n\n" ++ what ++
            ", with parameters and examples.\n",
        .words = &.{"task name"},
    };
}

/// `zr help`.
pub fn run(
    io: Io,
    gpa: std.mem.Allocator,
    args: []const []const u8,
    settings: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    if (args.len > 0) return document(io, gpa, .help, args, settings, w, ew);
    try overview.print(w, settings.use_color);
    return 0;
}

/// `zr man`.
pub fn runMan(
    io: Io,
    gpa: std.mem.Allocator,
    args: []const []const u8,
    settings: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    return document(io, gpa, .man, args, settings, w, ew);
}

fn document(
    io: Io,
    gpa: std.mem.Allocator,
    comptime command: Command,
    args: []const []const u8,
    settings: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    const use_color = settings.use_color;
    var given: options.Args(syntaxOf(command)) = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var config = try common.loadConfig(io, gpa, settings, ew) orelse return 1;
    defer config.deinit();
    const word = given.word(0).?;
    const as = @tagName(command);
    const name = try run_command.findOne(arena, &config, word, as, use_color, ew) orelse
        return 1;
    const page: Page = try .of(arena, config.tasks.getPtr(name).?);
    try if (command == .man) page.writeMan(w) else page.write(w, use_color);
    return 0;
}
