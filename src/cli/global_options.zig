//! Reads the options that every command has. They can stand in front of the command or after it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const color = @import("../output/color.zig");
const commands = @import("commands.zig");
const options = @import("options.zig");
const RunOptions = @import("run_options.zig").RunOptions;

const Text = []const u8;
const Texts = []const Text;

pub const Given = struct {
    /// Without `config_path`, which depends on the command.
    settings: RunOptions,
    is_quiet: bool = false,
    /// What stands in front of the command.
    before: Texts = &.{},
    /// The command, and all after it that is for the command.
    words: Texts = &.{},
    /// All that stands after the command.
    after: Texts = &.{},
};

/// Reads the arguments of zr, without its own name. If one is wrong, says so and returns null. All
/// in the result lives as long as `arena` and `args`.
pub fn read(arena: Allocator, args: Texts, use_color: bool, ew: *Io.Writer) !?Given {
    const place = findCommand(args);
    if (place < args.len and std.mem.findScalar(u8, args[place], ' ') != null) {
        // A shell function with "$*" in place of "$@" makes one word of all.
        var parts = std.mem.tokenizeAny(u8, args[place], " \t");
        var words: std.ArrayList(Text) = .empty;
        while (parts.next()) |part| try words.append(arena, part);
        const all = .{ args[0..place], words.items, args[place + 1 ..] };
        return read(arena, try std.mem.concat(arena, Text, &all), use_color, ew);
    }
    var given: Given = .{ .settings = .{ .config_path = "", .use_color = use_color } };
    given.before = args[0..place];
    if (place < args.len) given.after = args[place + 1 ..];
    const syntax = try syntaxAt(arena, args, place);
    var words: std.ArrayList(Text) = .empty;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const word = args[index];
        if (std.mem.eql(u8, word, "--")) {
            // What follows is for a task.
            try words.appendSlice(arena, args[index..]);
            break;
        }
        const option = Option.of(word) orelse {
            try words.append(arena, word);
            continue;
        };
        const name = @tagName(option.name);
        if (index > place and has(syntax, name)) {
            try words.append(arena, word);
            continue;
        }
        var value = option.value orelse "";
        if (option.needsMore()) {
            index += 1;
            if (index == args.len) {
                const text = "--{s}: missing value\n\n  Hint: zr --{s} {s} <command>\n";
                try color.printError(ew, use_color, text, .{ name, name, options.valueOf(name) });
                return null;
            }
            value = args[index];
        }
        if (!try set(&given, option.name, value, ew)) return null;
    }
    given.words = words.items;
    return given;
}

/// Where the command stands, which is the first word that is no option of all commands and no value
/// of one.
fn findCommand(args: Texts) usize {
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const option = Option.of(args[index]) orelse return index;
        if (option.needsMore()) index += 1;
    }
    return args.len;
}

/// What the command at `place` can take. Null if there is no such command.
fn syntaxAt(arena: Allocator, args: Texts, place: usize) !?*const options.Syntax {
    if (place == args.len) return null;
    for (args[place + 1 ..]) |word| {
        if (std.mem.startsWith(u8, word, "-")) continue;
        const both = try std.mem.join(arena, " ", &.{ args[place], word });
        return commands.find(both) orelse break;
    }
    return commands.find(args[place]);
}

/// Whether a command has an option called `name` of its own.
fn has(syntax: ?*const options.Syntax, name: Text) bool {
    const own = syntax orelse return false;
    return for (own.flags) |flag| {
        if (std.mem.eql(u8, flag.name, name)) break true;
    } else false;
}

const Name = enum {
    profile,
    @"dry-run",
    force,
    @"no-color",
    quiet,
    verbose,
    silent,
    format,
    jobs,
    config,
    affected,
    @"show-env",
    @"show-outputs",
    grep,
    @"grep-v",
    highlight,
    context,
};

const Option = struct {
    name: Name,
    is_switch: bool,
    value: ?Text = null,

    /// Null if `word` is no option of all commands.
    fn of(word: Text) ?Option {
        const rest = std.mem.cutPrefix(u8, word, "--") orelse "";
        const name, const value: ?Text = std.mem.cutScalar(u8, rest, '=') orelse .{ rest, null };
        for (options.global_flags) |flag| {
            const is_short = word.len == 2 and word[0] == '-' and flag.short == word[1];
            if (!is_short and !std.mem.eql(u8, name, flag.name)) continue;
            const is_switch = flag.type == .bool;
            // A switch has no value.
            if (is_switch and value != null) return null;
            const known = std.meta.stringToEnum(Name, flag.name).?;
            return .{ .name = known, .is_switch = is_switch, .value = value };
        }
        return null;
    }

    /// Whether the next word is its value.
    fn needsMore(option: Option) bool {
        return !option.is_switch and option.value == null;
    }
};

/// Puts an option into `given`. If its value is wrong, says so and returns false.
fn set(given: *Given, name: Name, value: Text, ew: *Io.Writer) !bool {
    const settings = &given.settings;
    const use_color = settings.use_color;
    switch (name) {
        .profile => settings.profile = value,
        .@"dry-run" => settings.is_dry = true,
        .force => settings.force = true,
        .@"no-color" => settings.use_color = false,
        .quiet => given.is_quiet = true,
        .verbose => settings.is_verbose = true,
        .silent => settings.silent = true,
        .format => {
            settings.as_json = std.mem.eql(u8, value, "json");
            if (!settings.as_json and !std.mem.eql(u8, value, "text")) {
                const text = "--format: unknown format '{s}'\n\n  Hint: text or json\n";
                try color.printError(ew, use_color, text, .{value});
                return false;
            }
        },
        .jobs => {
            settings.max_jobs = std.fmt.parseInt(u32, value, 10) catch 0;
            if (settings.max_jobs == 0) {
                const text = "--jobs: it needs a number of 1 or more, not '{s}'\n";
                try color.printError(ew, use_color, text, .{value});
                return false;
            }
        },
        .config => settings.given_config = value,
        .affected => settings.affected = value,
        .@"show-env" => settings.show_env = true,
        .@"show-outputs" => settings.show_outputs = true,
        .grep => settings.filter.grep_pattern = value,
        .@"grep-v" => settings.filter.grep_v_pattern = value,
        .highlight => settings.filter.highlight_pattern = value,
        .context => {
            const count = std.fmt.parseInt(u8, value, 10) catch 255;
            if (count > context_max) {
                const text = "--context: it needs a number from 0 to {d}, not '{s}'\n";
                try color.printError(ew, use_color, text, .{ context_max, value });
                return false;
            }
            settings.filter.context_lines = count;
        },
    }
    return true;
}

const context_max = 100;
