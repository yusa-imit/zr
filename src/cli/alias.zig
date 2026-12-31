//! `zr alias`: lists the short names for commands, and changes those in `~/.zr/aliases.toml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const aliases = @import("../config/aliases.zig");
const Aliases = aliases.Aliases;
const color = @import("../output/color.zig");
const environ = @import("../util/environ.zig");
const commands = @import("commands.zig");
const options = @import("options.zig");
const RunOptions = @import("run_options.zig").RunOptions;

pub const HELP =
    \\Usage: zr alias <subcommand>
    \\
    \\Short names for commands of zr.
    \\
    \\Subcommands:
    \\  list, ls                     List all aliases
    \\  show, get <name>             Show one
    \\  add, set <name> <command>    Make one or change it
    \\  remove, rm <name>            Remove one
    \\
    \\Put the command in quotes. With `&&` it can be several, and `zr` in front of them is not
    \\needed. What stands after an alias goes to the last command.
    \\
    \\Aliases can also stand in the table `alias` of ~/.zrconfig. They come first.
    \\
    \\Examples:
    \\  zr alias add dev "run build && run test --only"
    \\  zr alias add prod "run build --profile=production"
    \\  zr dev
    \\
;

const Subcommand = enum { list, ls, show, get, add, set, remove, rm, delete };

pub fn run(
    io: Io,
    gpa: Allocator,
    args: []const []const u8,
    settings: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    const use_color = settings.use_color;
    if (args.len == 0 or options.isHelp(args[0])) {
        try w.writeAll(HELP);
        return 0;
    }
    const subcommand = std.meta.stringToEnum(Subcommand, args[0]) orelse {
        const text = "alias: unknown subcommand '{s}'\n\n  Hint: zr alias --help\n";
        try color.printError(ew, use_color, text, .{args[0]});
        return 1;
    };
    const usage, const count: usize = switch (subcommand) {
        .list, .ls => .{ "", 1 },
        .show, .get, .remove, .rm, .delete => .{ " <name>", 2 },
        .add, .set => .{ " <name> <command>, with the command in quotes", 3 },
    };
    if (args.len != count) {
        const text = "alias: wrong number of words\n\n  Hint: zr alias {s}{s}\n";
        try color.printError(ew, use_color, text, .{ args[0], usage });
        return 1;
    }

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // It has said itself what is wrong.
    var all = aliases.load(io, arena) catch return 1;
    const context: Context = .{ .io = io, .w = w, .ew = ew, .use_color = use_color };
    return switch (subcommand) {
        .list, .ls => list(arena, context, &all),
        .show, .get => show(context, &all, args[1]),
        .add, .set => add(arena, context, &all, args[1], args[2]),
        .remove, .rm, .delete => remove(arena, context, &all, args[1]),
    };
}

const Context = struct {
    io: Io,
    w: *Io.Writer,
    ew: *Io.Writer,
    use_color: bool,

    fn fail(self: *const Context, comptime text: []const u8, args: anytype) !u8 {
        try color.printError(self.ew, self.use_color, "alias: " ++ text ++ "\n", args);
        return 1;
    }
};

fn list(arena: Allocator, context: Context, all: *const Aliases) !u8 {
    var names: std.array_hash_map.String(void) = .empty;
    for ([_][]const []const u8{ all.written.keys(), all.added.keys() }) |some| {
        for (some) |name| try names.put(arena, name, {});
    }
    const w = context.w;
    if (names.count() == 0) {
        const text = "No aliases defined. Use 'zr alias add <name> <command>' to create one.\n";
        try color.printWarning(w, context.use_color, text, .{});
        return 0;
    }
    std.mem.sort([]const u8, names.keys(), {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    try color.printSuccess(w, context.use_color, "Defined aliases:\n", .{});
    for (names.keys()) |name| {
        try w.writeAll("  ");
        try print(context, name, all.get(name).?);
    }
    return 0;
}

fn print(context: Context, name: []const u8, command: []const u8) !void {
    try color.printBold(context.w, context.use_color, "{s}", .{name});
    try context.w.print(" -> {s}\n", .{command});
}

fn show(context: Context, all: *const Aliases, name: []const u8) !u8 {
    const command = all.get(name) orelse return context.fail("'{s}' not found", .{name});
    try print(context, name, command);
    return 0;
}

fn add(
    arena: Allocator,
    context: Context,
    all: *Aliases,
    name: []const u8,
    command: []const u8,
) !u8 {
    const is_plain = for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') break false;
    } else name.len > 0 and name[0] != '-';
    if (!is_plain) {
        return context.fail("a name has only letters, digits, - and _, not '{s}'", .{name});
    }
    if (commands.find(name) != null) {
        return context.fail("'{s}' is a command of zr", .{name});
    }
    if (all.written.contains(name)) return failWritten(context, name);
    _ = aliases.split(arena, command) catch |err| return switch (err) {
        error.OutOfMemory => |e| e,
        error.UnclosedQuote => context.fail("a quote has no end: {s}", .{command}),
        error.EmptyCommand => context.fail("there is no command in '{s}'", .{command}),
    };

    const entry = try all.added.getOrPut(arena, name);
    entry.value_ptr.* = command;
    aliases.save(context.io, arena, &all.added) catch |err| switch (err) {
        error.HomeNotFound => return context.fail(environ.no_home, .{}),
        else => |e| return e,
    };
    const verb = if (entry.found_existing) "Updated" else "Created";
    try color.printSuccess(context.w, context.use_color, "{s} alias ", .{verb});
    try print(context, name, command);
    return 0;
}

fn remove(arena: Allocator, context: Context, all: *Aliases, name: []const u8) !u8 {
    if (!all.added.orderedRemove(name)) {
        if (all.written.contains(name)) return failWritten(context, name);
        return context.fail("'{s}' not found", .{name});
    }
    try aliases.save(context.io, arena, &all.added);
    try color.printSuccess(context.w, context.use_color, "Removed alias '{s}'\n", .{name});
    return 0;
}

fn failWritten(context: Context, name: []const u8) !u8 {
    return context.fail("'{s}' stands in ~/.zrconfig. Change it there", .{name});
}
