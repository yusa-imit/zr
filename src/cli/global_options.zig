//! Reads the options that every command has. They can stand in front of the command or after it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const sailor = @import("sailor");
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
    const place = try findCommand(arena, args);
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
        const found = try Option.allIn(arena, word);
        const is_own = index > place and for (found) |option| {
            if (has(syntax, @tagName(option.name))) break true;
        } else false;
        if (found.len == 0 or is_own) {
            try words.append(arena, word);
            continue;
        }
        for (found) |option| {
            var value = option.value orelse "";
            if (option.needsMore()) {
                index += 1;
                if (index == args.len) {
                    try explainGap(option.name, use_color, ew);
                    return null;
                }
                value = args[index];
            }
            if (!try set(&given, option.name, value, ew)) return null;
        }
    }
    given.words = words.items;
    return given;
}

/// Where the command stands, which is the first word that is no option of all commands and no value
/// of one.
fn findCommand(arena: Allocator, args: Texts) error{OutOfMemory}!usize {
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const found = try Option.allIn(arena, args[index]);
        if (found.len == 0) return index;
        if (found[found.len - 1].needsMore()) index += 1;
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

    /// The options of all commands that `word` stands for. That can be several, as in `-qn`, and
    /// the last of these can have its value right behind it, as in `-j4`. If a part of `word` is
    /// something else, there are none.
    fn allIn(arena: Allocator, word: Text) error{OutOfMemory}![]const Option {
        var found: std.ArrayList(Option) = .empty;
        if (std.mem.cutPrefix(u8, word, "--")) |long| {
            const cut = std.mem.cutScalar(u8, long, '=');
            const name, const value: ?Text = cut orelse .{ long, null };
            const flag = for (&options.global_flags) |*flag| {
                if (std.mem.eql(u8, name, flag.name)) break flag;
            } else return &.{};
            // A switch has no value.
            if (flag.type == .bool and value != null) return &.{};
            try found.append(arena, .of(flag, value));
            return found.items;
        }
        if (!std.mem.startsWith(u8, word, "-")) return &.{};
        for (word[1..], 2..) |letter, end| {
            const flag = for (&options.global_flags) |*flag| {
                if (flag.short == letter) break flag;
            } else return &.{};
            const rest = word[end..];
            const has_value = flag.type != .bool and rest.len > 0;
            try found.append(arena, .of(flag, if (has_value) rest else null));
            if (has_value) break;
        }
        return found.items;
    }

    fn of(flag: *const sailor.arg.FlagDef, value: ?Text) Option {
        const name = std.meta.stringToEnum(Name, flag.name).?;
        return .{ .name = name, .is_switch = flag.type == .bool, .value = value };
    }

    /// Whether the next word is its value.
    fn needsMore(option: Option) bool {
        return !option.is_switch and option.value == null;
    }
};

fn explainGap(option: Name, use_color: bool, ew: *Io.Writer) !void {
    const name = @tagName(option);
    const text = "--{s}: missing value\n\n  Hint: zr --{s} {s} <command>\n";
    try color.printError(ew, use_color, text, .{ name, name, options.valueOf(name) });
}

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
