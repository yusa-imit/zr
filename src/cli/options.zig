//! Reads the options of a command and says what is wrong with them.

const std = @import("std");
const sailor = @import("sailor");
const color = @import("../output/color.zig");
const levenshtein = @import("../util/levenshtein.zig");

pub const Flag = sailor.arg.FlagDef;

pub fn isHelp(word: []const u8) bool {
    return std.mem.eql(u8, word, "--help") or std.mem.eql(u8, word, "-h");
}

/// The options that every command has. main.zig reads them before the command gets its own.
pub const global_flags = [_]sailor.arg.FlagDef{
    .{ .name = "profile", .short = 'p', .type = .string, .help = "Use the settings of a profile" },
    .{ .name = "dry-run", .short = 'n', .type = .bool, .help = "Show what would run" },
    .{ .name = "force", .type = .bool, .help = "Run tasks that are up to date too" },
    .{ .name = "no-color", .type = .bool, .help = "Print no colors" },
    .{ .name = "quiet", .short = 'q', .type = .bool, .help = "Print only errors" },
    .{
        .name = "verbose",
        .short = 'v',
        .type = .bool,
        .help = "Show more, such as each command that runs",
    },
    .{ .name = "silent", .short = 's', .type = .bool, .help = "Show only the output of failures" },
    .{
        .name = "format",
        .short = 'f',
        .type = .string,
        .default = "text",
        .help = "Print text or JSON",
    },
    .{ .name = "jobs", .short = 'j', .type = .int, .help = "Run at most n tasks at once" },
    .{ .name = "config", .type = .string, .help = "Read the settings from this file" },
    .{ .name = "affected", .type = .string, .help = "Only members changed since this commit" },
    .{ .name = "show-env", .type = .bool, .help = "Show the variables of each task" },
    .{ .name = "show-outputs", .type = .bool, .help = "Show the outputs that tasks share" },
    .{ .name = "grep", .type = .string, .help = "Show only lines with this" },
    .{ .name = "grep-v", .type = .string, .help = "Show only lines without this" },
    .{ .name = "highlight", .type = .string, .help = "Mark this in the output" },
    .{ .name = "context", .short = 'C', .type = .int, .help = "Show n lines around these" },
};

/// What stands for the value of one of these in a help.
pub fn valueOf(name: []const u8) []const u8 {
    const values = [_][2][]const u8{
        .{ "profile", "<name>" },    .{ "format", "<text|json>" }, .{ "config", "<path>" },
        .{ "affected", "<ref>" },    .{ "grep", "<regex>" },       .{ "grep-v", "<regex>" },
        .{ "highlight", "<regex>" },
    };
    for (values) |value| if (std.mem.eql(u8, value[0], name)) return value[1];
    return "<n>";
}

/// Lets `parser`, one of sailor, read `args`. If something is wrong, says what and returns false.
pub fn read(
    parser: anytype,
    args: []const []const u8,
    command: []const u8,
    ew: *std.Io.Writer,
    use_color: bool,
) !bool {
    const err = if (parser.parse(args)) return true else |err| err;
    const text = switch (err) {
        error.OutOfMemory => |e| return e,
        error.UnknownFlag => "unknown option",
        error.MissingValue => "missing value after",
        else => "wrong value",
    };
    const wrong = try findWrong(@TypeOf(parser.*), parser.allocator, args);
    try color.printError(ew, use_color, "{s}: {s} {s}\n", .{ command, text, wrong });
    if (parser.suggestion) |name| if (try isTypingError(parser.allocator, wrong, name)) {
        try ew.print("\n  Hint: did you mean --{s}?\n", .{name});
        return false;
    };
    try ew.print("\n  Hint: zr {s} --help\n", .{command});
    return false;
}

/// Whether at least half of `option` is as in `name`. The parser suggests `json` for `--wrong`.
fn isTypingError(gpa: std.mem.Allocator, option: []const u8, name: []const u8) !bool {
    const end = std.mem.findScalar(u8, option, '=') orelse option.len;
    const given = std.mem.trimStart(u8, option[0..end], "-");
    const distance = try levenshtein.distance(gpa, given, name);
    return distance * 2 <= @max(given.len, name.len);
}

/// The argument that the parser stumbles over.
fn findWrong(
    comptime Parser: type,
    gpa: std.mem.Allocator,
    args: []const []const u8,
) error{OutOfMemory}![]const u8 {
    for (1..args.len) |count| {
        var parser: Parser = .init(gpa);
        defer parser.deinit();
        parser.parse(args[0..count]) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            // The value is the next one.
            error.MissingValue => {},
            else => return args[count - 1],
        };
    }
    return args[args.len - 1];
}

/// What a command takes after its name.
pub const Syntax = struct {
    /// As it stands after `zr`.
    command: []const u8,
    help: []const u8,
    /// A number cannot be negative.
    flags: []const sailor.arg.FlagDef = &.{},
    /// The options that can only be one of a few words.
    choices: []const struct { flag: []const u8, names: []const [:0]const u8 } = &.{},
    /// Pairs of an option and what it is short for.
    short: []const [2][]const u8 = &.{},
    /// What its words are, such as "task name".
    words: []const []const u8 = &.{},
    /// How many of them can be missing, the last ones first.
    optional: usize = 0,
    /// Whether more words can follow them.
    takes_more: bool = false,
};

/// The options and words of the command with this syntax.
pub fn Args(comptime syntax: Syntax) type {
    @setEvalBranchQuota(20_000);
    const flags = syntax.flags ++ .{sailor.arg.FlagDef{ .name = "help", .type = .bool }};
    return struct {
        const Given = @This();
        const Parser = sailor.arg.Parser(flags);

        parser: Parser,

        pub fn init(gpa: std.mem.Allocator) Given {
            return .{ .parser = .init(gpa) };
        }

        pub fn deinit(given: *Given) void {
            given.parser.deinit();
        }

        /// Returns the exit code when the command is over: after the help, or after a mistake,
        /// which it names. What it has read lives as long as `args`.
        pub fn read(
            given: *Given,
            args: []const []const u8,
            w: *std.Io.Writer,
            ew: *std.Io.Writer,
            use_color: bool,
        ) !?u8 {
            for (args) |arg| if (isHelp(arg)) {
                try w.writeAll(syntax.help);
                return 0;
            };
            return if (try readChecked(syntax, &given.parser, args, ew, use_color)) null else 1;
        }

        pub fn has(given: *const Given, comptime flag: []const u8) bool {
            return given.parser.getBool(flag, false);
        }

        pub fn text(given: *const Given, comptime flag: []const u8) ?[]const u8 {
            return if (given.parser.get(flag)) |value| value.string else null;
        }

        pub fn number(given: *const Given, comptime flag: []const u8) ?usize {
            return if (given.parser.get(flag)) |value| @intCast(value.int) else null;
        }

        pub fn choice(given: *const Given, comptime T: type, comptime flag: []const u8) ?T {
            return std.meta.stringToEnum(T, given.text(flag) orelse return null);
        }

        pub fn word(given: *const Given, index: usize) ?[]const u8 {
            const all = given.parser.positional.items;
            return if (index < all.len) all[index] else null;
        }
    };
}

/// `read`, and then checks numbers, choices and the count of words.
fn readChecked(
    comptime syntax: Syntax,
    parser: anytype,
    args: []const []const u8,
    ew: *std.Io.Writer,
    use_color: bool,
) !bool {
    const gpa = parser.allocator;
    const all = try gpa.dupe([]const u8, args);
    defer gpa.free(all);
    for (all) |*arg| for (syntax.short) |pair| {
        if (std.mem.eql(u8, arg.*, pair[0])) arg.* = pair[1];
    };
    if (!try read(parser, all, syntax.command, ew, use_color)) return false;

    const wrong = syntax.command ++ ": wrong value --";
    inline for (syntax.flags) |flag| if (flag.type == .int) {
        const number = if (parser.get(flag.name)) |value| value.int else 0;
        if (number < 0) {
            try color.printError(ew, use_color, wrong ++ flag.name ++ "={d}\n", .{number});
            return false;
        }
    };
    inline for (syntax.choices) |choice| if (parser.get(choice.flag)) |value| {
        const is_known = for (choice.names) |name| {
            if (std.mem.eql(u8, name, value.string)) break true;
        } else false;
        if (!is_known) {
            const names = comptime listNames(choice.names);
            const text = wrong ++ choice.flag ++ "={s}\n\n  Hint: " ++ names ++ "\n";
            try color.printError(ew, use_color, text, .{value.string});
            return false;
        }
    };

    const hint = "\n\n  Hint: zr " ++ syntax.command ++ " --help\n";
    const words = parser.positional.items;
    if (words.len + syntax.optional < syntax.words.len) {
        const text = syntax.command ++ ": missing {s}" ++ hint;
        try color.printError(ew, use_color, text, .{syntax.words[words.len]});
        return false;
    }
    if (words.len > syntax.words.len and !syntax.takes_more) {
        const text = syntax.command ++ ": unexpected argument '{s}'" ++ hint;
        try color.printError(ew, use_color, text, .{words[syntax.words.len]});
        return false;
    }
    return true;
}

/// As in "a, b or c".
fn listNames(comptime names: []const [:0]const u8) []const u8 {
    var text: []const u8 = "";
    for (names, 0..) |name, i| {
        const between = if (i == 0) "" else if (i + 1 == names.len) " or " else ", ";
        text = text ++ between ++ name;
    }
    return text;
}

test "read: names what is wrong" {
    const Parser = sailor.arg.Parser(&.{
        .{ .name = "tags", .type = .string },
        .{ .name = "jobs", .short = 'j', .type = .int },
    });
    const cases = [_]struct { []const []const u8, []const u8 }{
        .{ &.{ "build", "--tags=a", "-j", "2" }, "" },
        .{ &.{ "build", "--tag=a" }, "run: unknown option --tag=a\n\n  Hint: did you mean --tags" },
        .{ &.{ "build", "--bags", "a" }, "--bags\n\n  Hint: did you mean --tags?" },
        .{ &.{ "build", "--bugs", "a" }, "--bugs\n\n  Hint: did you mean --tags?" },
        .{ &.{ "build", "--burn", "a" }, "--burn\n\n  Hint: zr run --help" },
        .{ &.{ "--tags", "a", "-x", "build" }, "run: unknown option -x" },
        .{ &.{ "--tags", "a", "--jobs", "many", "b" }, "run: wrong value many" },
        .{ &.{ "--tags", "a", "--jobs" }, "run: missing value after --jobs" },
    };
    for (cases) |case| {
        const args, const expected = case;
        var parser: Parser = .init(std.testing.allocator);
        defer parser.deinit();
        var buffer: [256]u8 = undefined;
        var ew: std.Io.Writer = .fixed(&buffer);
        try std.testing.expectEqual(expected.len == 0, try read(&parser, args, "run", &ew, false));
        try std.testing.expect(std.mem.find(u8, ew.buffered(), expected) != null);
    }
}

test "Args: options, words and what is wrong with them" {
    const Order = enum { name, size, age };
    const syntax: Syntax = comptime .{
        .command = "find",
        .help = "Usage: zr find\n",
        .flags = &.{
            .{ .name = "all", .type = .bool },
            .{ .name = "limit", .type = .int },
            .{ .name = "sort", .type = .string },
        },
        .choices = &.{.{ .flag = "sort", .names = std.meta.fieldNames(Order) }},
        .short = &.{.{ "--first", "--limit=1" }},
        .words = &.{ "text", "folder" },
        .optional = 1,
    };
    const cases = [_]struct { []const []const u8, ?u8, []const u8 }{
        .{ &.{"a"}, null, "" },
        .{ &.{ "--sort", "age", "a", "--first", "b" }, null, "" },
        .{ &.{ "a", "--wrong", "-h" }, 0, "Usage: zr find" },
        .{ &.{"--all"}, 1, "find: missing text\n\n  Hint: zr find --help\n" },
        .{ &.{ "a", "b", "c" }, 1, "find: unexpected argument 'c'\n\n  Hint: zr find --help\n" },
        .{ &.{ "a", "--al" }, 1, "find: unknown option --al\n\n  Hint: did you mean --all?\n" },
        .{ &.{ "a", "--limit=-2" }, 1, "find: wrong value --limit=-2\n" },
        .{ &.{ "a", "--sort=x" }, 1, "find: wrong value --sort=x\n\n  Hint: name, size or age\n" },
    };
    for (cases) |case| {
        const args, const code, const text = case;
        var given: Args(syntax) = .init(std.testing.allocator);
        defer given.deinit();
        var buffer: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        try std.testing.expectEqual(code, try given.read(args, &w, &w, false));
        try std.testing.expect(std.mem.find(u8, w.buffered(), text) != null);
        if (args.len != 5) continue;
        try std.testing.expectEqual(Order.age, given.choice(Order, "sort").?);
        try std.testing.expectEqual(1, given.number("limit").?);
        try std.testing.expectEqualStrings("b", given.word(1).?);
        try std.testing.expect(given.word(2) == null and !given.has("all"));
    }
}
