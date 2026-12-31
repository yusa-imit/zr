//! `zr env`: the variables of a task, for people and for a shell.

const std = @import("std");
const color = @import("../output/color.zig");
const common = @import("common.zig");
const environ = @import("../util/environ.zig");
const loader = @import("../config/loader.zig");
const options = @import("options.zig");
const shell_text = @import("shell_text.zig");
const stdx = @import("../stdx.zig");
const task_env = @import("../config/task_env.zig");
const task_output = @import("../exec/task_output.zig");
const RunOptions = @import("run_options.zig").RunOptions;
const TaskContext = @import("../exec/task_context.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const SYNTAX: options.Syntax = .{
    .command = "env",
    .help =
    \\Usage: zr env [options]
    \\       zr env --task <name> --export [bash|zsh|fish]
    \\       zr env --functions [bash|zsh|fish]
    \\
    \\Shows the environment that a task gets.
    \\
    \\Options:
    \\  --task <name>      With the variables of this task
    \\  --layers           Show where each variable comes from, with --task
    \\  --resolve <var>    Show the value of one variable
    \\  --export           Print commands for a shell, which sets the variables with them
    \\  --functions        Print a function zr_<task> for each task
    \\  -h, --help         Show this help
    \\
    \\Without the name of a shell it takes the one of $SHELL.
    \\
    \\Examples:
    \\  zr env --task test --resolve NODE_ENV
    \\  eval "$(zr env --task build --export)"
    \\  eval "$(zr env --functions)"
    \\
    ,
    .flags = &.{
        .{ .name = "task", .type = .string },
        .{ .name = "layers", .type = .bool },
        .{ .name = "resolve", .type = .string },
        .{ .name = "export", .type = .bool },
        .{ .name = "functions", .type = .bool },
    },
    .words = &.{"shell"},
    .optional = 1,
};

/// What `zr env` and `zr export` work with.
pub const Command = struct {
    io: Io,
    gpa: Allocator,
    settings: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,

    pub fn of(
        io: Io,
        gpa: Allocator,
        settings: *const RunOptions,
        w: *Io.Writer,
        ew: *Io.Writer,
    ) Command {
        return .{ .io = io, .gpa = gpa, .settings = settings, .w = w, .ew = ew };
    }

    pub fn loadConfig(command: Command) !?loader.Config {
        return common.loadConfig(command.io, command.gpa, command.settings, command.ew);
    }
};

pub fn run(
    io: std.Io,
    gpa: std.mem.Allocator,
    args: []const []const u8,
    settings: *const RunOptions,
    w: *std.Io.Writer,
    ew: *std.Io.Writer,
) !u8 {
    return print(.of(io, gpa, settings, w, ew), args);
}

fn print(command: Command, args: []const []const u8) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(command.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const w = command.w;
    const ew = command.ew;
    const use_color = command.settings.use_color;
    var given: options.Args(SYNTAX) = .init(command.gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;

    var shell = try shell_text.current(arena);
    if (given.word(0)) |word| {
        if (!given.has("export") and !given.has("functions")) {
            const text = "env: unexpected argument '{s}'\n\n  Hint: zr env --help\n";
            try color.printError(ew, use_color, text, .{word});
            return 1;
        }
        shell = std.meta.stringToEnum(shell_text.Shell, word) orelse .powershell;
        if (shell == .powershell) {
            const text = "env: unknown shell '{s}'\n\n  Hint: bash, zsh or fish\n";
            try color.printError(ew, use_color, text, .{word});
            return 1;
        }
    }
    if (given.has("functions")) return printFunctions(command, arena, shell);
    const name = given.text("task") orelse {
        if (given.has("layers")) {
            const text = "env: --layers needs --task\n\n  Hint: zr env --help\n";
            try color.printError(ew, use_color, text, .{});
            return 1;
        }
        if (given.has("export")) {
            const text = "env: --export needs --task\n\n  Hint: zr export prints all variables\n";
            try color.printError(ew, use_color, text, .{});
            return 1;
        }
        return printShell(command, arena, given.text("resolve"));
    };

    var config = try command.loadConfig() orelse return 1;
    defer config.deinit();
    const context = try contextOf(command, arena, &config, name) orelse return 1;
    if (given.text("resolve")) |wanted| {
        return printOne(command, arena, &context, wanted, given.has("layers"));
    }
    if (given.has("export")) {
        const variables = try variablesOf(command, arena, &context) orelse return 1;
        for (variables.keys(), variables.values()) |key, variable| {
            try shell_text.writeVariable(w, shell, key, variable.value);
        }
        return 0;
    }
    return if (try printTask(command, arena, &context, given.has("layers"))) 0 else 1;
}

/// What the task called `name` runs with. Says so if there is none.
pub fn contextOf(
    command: Command,
    arena: Allocator,
    config: *const loader.Config,
    name: []const u8,
) !?TaskContext {
    const task = config.tasks.getPtr(name) orelse {
        const text = "task '{s}' not found\n\n  Hint: use 'zr list' to see available tasks\n";
        try color.printError(command.ew, command.settings.use_color, text, .{name});
        return null;
    };
    const root = common.folderOf(command.settings.config_path);
    return try TaskContext.withDefaults(arena, config, task, root);
}

/// The variables of the task, without those of zr. Says what is wrong with them, and returns null
/// if the task can't run with them.
pub fn variablesOf(
    command: Command,
    arena: Allocator,
    context: *const TaskContext,
) !?task_env.Variables {
    var problem: task_env.Problem = .{};
    const variables = context.variables(command.io, arena, &problem) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.CircularReference => null,
    };
    try command.ew.print("{f}", .{&problem});
    return variables;
}

/// Prints all variables that the task gets, without its secrets, by their names or by the places
/// that they come from. False if the task can't run with them.
pub fn printTask(
    command: Command,
    arena: Allocator,
    context: *const TaskContext,
    is_by_place: bool,
) !bool {
    const w = command.w;
    const use_color = command.settings.use_color;
    const variables = try variablesOf(command, arena, context) orelse return false;
    const secrets = try context.secrets(arena, &variables);
    const shell = try environ.createMap(arena);
    var names: std.ArrayList([]const u8) = .empty;
    try names.appendSlice(arena, shell.keys());
    for (variables.keys()) |name| if (!shell.contains(name)) try names.append(arena, name);
    std.mem.sort([]const u8, names.items, {}, stdx.isBefore);

    try color.printBold(w, use_color, "Environment for task '{s}':\n", .{context.task.name});
    const places = [_]?task_env.Source{ null, .dotenv, .env_file, .task, .run };
    for (if (is_by_place) &places else places[0..1]) |place| {
        var has_title = !is_by_place;
        for (names.items) |name| {
            const variable = variables.get(name);
            const source = if (variable) |one| one.source else null;
            if (is_by_place and source != place) continue;
            if (!has_title) try color.printBold(w, use_color, "\n{s}:\n", .{labelOf(place)});
            has_title = true;
            const value = if (variable) |one| one.value else shell.get(name).?;
            try w.print("  {s}={s}", .{ name, try task_output.hidden(arena, value, secrets) });
            if (source != null and !is_by_place) {
                try color.printDim(w, use_color, " ({s})", .{labelOf(source)});
            }
            try w.writeByte('\n');
        }
    }
    return true;
}

fn labelOf(place: ?task_env.Source) []const u8 {
    return switch (place orelse return "shell") {
        .dotenv => ".env",
        .env_file => "env_file",
        .task => "env",
        .run => "this run",
    };
}

/// Prints the variable called `name` as the task gets it.
fn printOne(
    command: Command,
    arena: Allocator,
    context: *const TaskContext,
    name: []const u8,
    with_place: bool,
) !u8 {
    const variables = try variablesOf(command, arena, context) orelse return 1;
    const shell = try environ.createMap(arena);
    const variable = variables.get(name);
    const value = if (variable) |one| one.value else shell.get(name) orelse {
        const text = "Variable '{s}' not found in task '{s}' environment\n";
        const use_color = command.settings.use_color;
        try color.printError(command.ew, use_color, text, .{ name, context.task.name });
        return 1;
    };
    try command.w.print("{s}={s}\n", .{ name, value });
    if (with_place) {
        const label = labelOf(if (variable) |one| one.source else null);
        try color.printDim(command.w, command.settings.use_color, "  (from: {s})\n", .{label});
    }
    return 0;
}

/// Prints the variables of zr itself, or the one called `wanted`.
fn printShell(command: Command, arena: Allocator, wanted: ?[]const u8) !u8 {
    const w = command.w;
    const shell = try environ.createMap(arena);
    if (wanted) |name| {
        const value = shell.get(name) orelse {
            const text = "Variable '{s}' not found in environment\n";
            try color.printError(command.ew, command.settings.use_color, text, .{name});
            return 1;
        };
        try w.print("{s}={s}\n", .{ name, value });
        return 0;
    }
    const names = try arena.dupe([]const u8, shell.keys());
    std.mem.sort([]const u8, names, {}, stdx.isBefore);
    try color.printBold(w, command.settings.use_color, "Environment:\n\n", .{});
    for (names) |name| try w.print("  {s}={s}\n", .{ name, shell.get(name).? });
    return 0;
}

/// Prints a function `zr_NAME` for each task whose name can be in one.
fn printFunctions(command: Command, arena: Allocator, shell: shell_text.Shell) !u8 {
    var config = try command.loadConfig() orelse return 1;
    defer config.deinit();
    for (try stdx.sortedKeys(arena, config.tasks)) |name| {
        if (!isWord(name)) {
            const text = "env: a function can't have the name of the task '{s}'\n";
            try color.printWarning(command.ew, command.settings.use_color, text, .{name});
            continue;
        }
        switch (shell) {
            .fish => {
                const text = "function zr_{0s}; zr run {0s} $argv; end\n";
                try command.w.print(text, .{name});
            },
            else => try command.w.print("zr_{0s}() {{ zr run {0s} \"$@\"; }}\n", .{name}),
        }
    }
    return 0;
}

/// Whether no shell sees more in `name` than a word.
fn isWord(name: []const u8) bool {
    for (name) |byte| {
        const is_plain = std.ascii.isAlphanumeric(byte) or !std.ascii.isAscii(byte);
        if (!is_plain and std.mem.findScalar(u8, "_-.:", byte) == null) return false;
    }
    return true;
}
