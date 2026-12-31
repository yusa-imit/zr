//! Reads the words and options after `zr run`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sailor = @import("sailor");
const color = @import("../output/color.zig");
const FilterOptions = @import("../output/filter.zig").FilterOptions;
const options = @import("options.zig");
const project = @import("project.zig");
const shell_words = @import("../util/shell_words.zig");

const List = std.ArrayList([]const u8);
const Pairs = std.StringHashMapUnmanaged([]const u8);

pub const RunOptions = struct {
    // Every command has these.
    config_path: []const u8,
    /// The path after `--config`, for a command whose settings are not in a zr.toml.
    given_config: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    /// Only the members that have changed since this commit or branch.
    affected: ?[]const u8 = null,
    is_verbose: bool = false,
    /// 0 stands for one on each processor.
    max_jobs: u32 = 0,
    is_dry: bool = false,
    force: bool = false,
    as_json: bool = false,
    use_color: bool,
    filter: FilterOptions = .{},
    silent: bool = false,
    show_env: bool = false,
    show_outputs: bool = false,

    /// The first word: a task, several with commas between them, or a pattern.
    target: ?[]const u8 = null,
    /// The words after it, for the parameters of the task in their order.
    values: List = .empty,
    /// The parameters that are given with their names.
    params: Pairs = .empty,
    /// The answers to the questions of the tasks.
    inputs: Pairs = .empty,
    /// Whether some of `inputs` may be for other tasks, which run before or after these.
    are_inputs_shared: bool = false,
    env: Pairs = .empty,
    env_files: List = .empty,

    /// A task has to have all of these.
    tags: List = .empty,
    tags_excluded: List = .empty,
    /// What the folder of a task starts with.
    folder: ?[]const u8 = null,
    skip: List = .empty,
    /// Tags that the tasks get for this run.
    tags_added: List = .empty,
    /// Where a report in the format of JUnit goes.
    junit: ?[]const u8 = null,

    only: bool = false,
    explain: bool = false,
    retry_failed: bool = false,
    fail_fast: bool = false,
    notify: bool = false,
    non_interactive: bool = false,
    yes: bool = false,
    output_on_failure: bool = false,
    summary: bool = false,
    help: bool = false,

    pub fn hasFilter(self: *const RunOptions) bool {
        return self.tags.items.len > 0 or self.tags_excluded.items.len > 0 or self.folder != null;
    }
};

pub const flags = [_]sailor.arg.FlagDef{
    .{ .name = "tag", .type = .string },
    .{ .name = "exclude-tag", .type = .string },
    .{ .name = "add-tag", .type = .string },
    .{ .name = "dir", .type = .string },
    .{ .name = "skip", .type = .string },
    .{ .name = "param", .type = .string },
    .{ .name = "input", .type = .string },
    .{ .name = "env", .type = .string },
    .{ .name = "env-file", .type = .string },
    .{ .name = "junit", .type = .string },
    .{ .name = "only", .type = .bool },
    .{ .name = "explain", .type = .bool },
    .{ .name = "retry-failed", .type = .bool },
    .{ .name = "fail-fast", .type = .bool },
    .{ .name = "notify", .type = .bool },
    .{ .name = "non-interactive", .type = .bool },
    .{ .name = "yes", .type = .bool },
    .{ .name = "no-confirm", .type = .bool },
    .{ .name = "output-on-failure", .type = .bool },
    .{ .name = "summary", .type = .bool },
    .{ .name = "json", .type = .bool },
    .{ .name = "help", .short = 'h', .type = .bool },
};

const Parser = parser: {
    @setEvalBranchQuota(10_000);
    // The global ones never get here. They are for the hint after a typing error.
    break :parser sailor.arg.Parser(&(options.global_flags ++ flags));
};

/// Reads `args` into `result`. If something is wrong, says what and returns false. All that is in
/// `result` then lives as long as `arena` and `args`.
pub fn read(
    arena: Allocator,
    args: []const []const u8,
    result: *RunOptions,
    ew: *std.Io.Writer,
) !bool {
    var index: usize = 0;
    while (index < args.len) {
        const word = args[index];
        if (std.mem.eql(u8, word, "--")) {
            try result.env.put(arena, "ZR_ARGS", try shell_words.join(arena, args[index + 1 ..]));
            return true;
        }
        if (!isOption(word)) {
            try keepWord(arena, word, result);
            index += 1;
            continue;
        }
        // One option at a time, because most of them can be repeated.
        const option = args[index..][0..try countWords(arena, args[index..])];
        var parser: Parser = .init(arena);
        if (!try options.read(&parser, option, "run", ew, result.use_color)) return false;
        if (!try keep(arena, &parser, result, ew)) return false;
        index += option.len;
    }
    return true;
}

/// A negative number is a value, and so is a dash alone.
fn isOption(word: []const u8) bool {
    if (word.len < 2 or word[0] != '-') return false;
    return !std.ascii.isDigit(word[1]) and word[1] != '.';
}

/// How many words belong to the option at the start of `args`: 2 if its value stands apart.
fn countWords(arena: Allocator, args: []const []const u8) error{OutOfMemory}!usize {
    var parser: Parser = .init(arena);
    parser.parse(args[0..1]) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.MissingValue => return @min(2, args.len),
        else => {},
    };
    return 1;
}

fn keepWord(arena: Allocator, word: []const u8, result: *RunOptions) error{OutOfMemory}!void {
    if (std.mem.findScalar(u8, word, '=')) |at| {
        try result.params.put(arena, word[0..at], word[at + 1 ..]);
    } else if (result.target == null) {
        result.target = word;
    } else {
        try result.values.append(arena, word);
    }
}

fn keep(
    arena: Allocator,
    parser: *const Parser,
    result: *RunOptions,
    ew: *std.Io.Writer,
) !bool {
    const switches = .{
        .{ "only", &result.only },
        .{ "explain", &result.explain },
        .{ "retry-failed", &result.retry_failed },
        .{ "fail-fast", &result.fail_fast },
        .{ "notify", &result.notify },
        .{ "non-interactive", &result.non_interactive },
        .{ "yes", &result.yes },
        .{ "no-confirm", &result.yes },
        .{ "output-on-failure", &result.output_on_failure },
        .{ "summary", &result.summary },
        .{ "json", &result.as_json },
        .{ "help", &result.help },
    };
    inline for (switches) |entry| {
        if (parser.getBool(entry[0], false)) entry[1].* = true;
    }

    const lists = .{
        .{ "tag", &result.tags },           .{ "exclude-tag", &result.tags_excluded },
        .{ "add-tag", &result.tags_added },
    };
    inline for (lists) |entry| {
        if (parser.get(entry[0])) |value| try entry[1].append(arena, value.string);
    }
    if (parser.get("skip")) |value| {
        try result.skip.appendSlice(arena, try split(arena, value.string));
    }
    if (parser.get("dir")) |value| result.folder = value.string;
    if (parser.get("env-file")) |value| {
        try result.env_files.append(arena, try project.pathOfArgument(arena, value.string));
    }
    if (parser.get("junit")) |value| {
        result.junit = try project.pathOfArgument(arena, value.string);
    }

    const pairs = .{
        .{ "param", &result.params }, .{ "input", &result.inputs }, .{ "env", &result.env },
    };
    inline for (pairs) |entry| if (parser.get(entry[0])) |value| {
        const at = std.mem.findScalar(u8, value.string, '=') orelse 0;
        if (at == 0) {
            const text = "run: --" ++ entry[0] ++ " needs name=value, not '{s}'\n";
            try color.printError(ew, result.use_color, text, .{value.string});
            return false;
        }
        try entry[1].put(arena, value.string[0..at], value.string[at + 1 ..]);
    };
    return true;
}

/// The names in `list`, which has commas between them.
pub fn split(arena: Allocator, list: []const u8) error{OutOfMemory}![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, list, ',');
    while (parts.next()) |part| {
        const name = std.mem.trim(u8, part, " \t");
        if (name.len > 0) try names.append(arena, name);
    }
    return names.items;
}

test "read: words, options and what is after --" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [256]u8 = undefined;
    var ew: std.Io.Writer = .fixed(&buffer);

    var result: RunOptions = .{ .config_path = "zr.toml", .use_color = false };
    const args = [_][]const u8{
        "--tag", "a",     "move",    "-5", "--tag=b", "x=1=2", "-",    "--skip=c d, e,", "--only",
        "--env", "K=v=w", "--param", "y=", "--",      "--tag", "it's",
    };
    try std.testing.expect(try read(arena, &args, &result, &ew));
    try std.testing.expectEqualStrings("move", result.target.?);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "-5", "-" }), result.values.items);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "a", "b" }), result.tags.items);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "c d", "e" }), result.skip.items);
    try std.testing.expectEqualStrings("1=2", result.params.get("x").?);
    try std.testing.expectEqualStrings("", result.params.get("y").?);
    try std.testing.expectEqualStrings("v=w", result.env.get("K").?);
    try std.testing.expectEqualStrings("--tag 'it'\\''s'", result.env.get("ZR_ARGS").?);
    try std.testing.expect(result.only and !result.notify);
}
