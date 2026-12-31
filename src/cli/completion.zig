//! `zr completion`: the scripts with which shells complete the commands of zr.
//!
//! A script knows nothing about zr. It asks `zr completion --word=<typed> -- <words before>` what
//! can stand there. The answer has a line for each word, with a tab and what the word means.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const sailor = @import("sailor");
const environ = @import("../util/environ.zig");
const fs_util = @import("../util/fs_util.zig");
const color = @import("../output/color.zig");
const stdx = @import("../stdx.zig");
const aliases = @import("../config/aliases.zig");
const loader = @import("../config/loader.zig");
const commands = @import("commands.zig");
const common = @import("common.zig");
const options = @import("options.zig");
const project = @import("project.zig");
const workspace = @import("workspace.zig");

const Shell = enum { bash, fish, powershell, zsh };

pub const SYNTAX: options.Syntax = .{
    .command = "completion",
    .help =
    \\Usage: zr completion <bash|zsh|fish|powershell> [options]
    \\
    \\Prints the script with which a shell completes the commands of zr.
    \\
    \\Options:
    \\  --install     Put it into the settings of bash, zsh or fish
    \\  -h, --help    Show this help
    \\
    \\Examples:
    \\  zr completion bash >> ~/.bashrc
    \\  zr completion zsh --install
    \\
    ,
    .flags = &.{.{ .name = "install", .type = .bool }},
    .words = &.{"shell"},
};

const BASH =
    \\_zr_completion() {
    \\    local line="${COMP_LINE:0:COMP_POINT}" words typed="" kept word
    \\    read -ra words <<< "$line"
    \\    if [[ "$line" != *[[:space:]] ]]; then
    \\        typed="${words[${#words[@]}-1]}"
    \\        unset "words[${#words[@]}-1]"
    \\    fi
    \\    # bash puts the answer in the place of what stands after the last of these.
    \\    kept="${typed%"${typed##*[=:]}"}"
    \\    COMPREPLY=()
    \\    while IFS= read -r word; do
    \\        word="${word%%$'\t'*}"
    \\        COMPREPLY+=("${word#"$kept"}")
    \\    done < <(zr completion --word="$typed" -- "${words[@]:1}" 2>/dev/null)
    \\}
    \\complete -o default -F _zr_completion zr
    \\
;

const ZSH =
    \\#compdef zr
    \\_zr() {
    \\    local line
    \\    local -a names texts
    \\    while IFS= read -r line; do
    \\        names+=("${line%%$'\t'*}")
    \\        texts+=("${line/$'\t'/  -- }")
    \\    done < <(zr completion --word="$PREFIX" -- "${(@)words[2,CURRENT-1]}" 2>/dev/null)
    \\    if (( $#names )); then compadd -l -d texts -a names; else _files; fi
    \\}
    \\if [[ "${funcstack[1]}" == "_zr" ]]; then
    \\    _zr "$@"
    \\else
    \\    (( $+functions[compdef] )) || { autoload -Uz compinit && compinit; }
    \\    compdef _zr zr
    \\fi
    \\
;

const FISH =
    \\function __zr_words
    \\    set -l typed (commandline -ct)
    \\    set -l before (commandline -opc)
    \\    set -e before[1]
    \\    set -l found (zr completion "--word=$typed" -- $before 2>/dev/null)
    \\    if set -q found[1]
    \\        printf '%s\n' $found
    \\    else
    \\        __fish_complete_path $typed
    \\    end
    \\end
    \\complete -c zr -f -a '(__zr_words)'
    \\
;

const POWERSHELL =
    \\Register-ArgumentCompleter -Native -CommandName zr -ScriptBlock {
    \\    param($typed, $line, $cursor)
    \\    $before = @($line.CommandElements | Select-Object -Skip 1 |
    \\        Where-Object { $_.Extent.EndOffset -lt $cursor } | ForEach-Object { "$_" })
    \\    zr completion "--word=$typed" -- @before 2>$null | ForEach-Object {
    \\        $name, $text = $_ -split "`t", 2
    \\        if (-not $text) { $text = $name }
    \\        [Management.Automation.CompletionResult]::new($name, $name, 'ParameterValue', $text)
    \\    }
    \\}
    \\
;

/// `zr completion`.
pub fn run(
    io: Io,
    gpa: Allocator,
    args: []const []const u8,
    w: *Io.Writer,
    ew: *Io.Writer,
    use_color: bool,
) !u8 {
    const question = "--word=";
    if (args.len > 1 and std.mem.startsWith(u8, args[0], question)) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const typed = args[0][question.len..];
        try answer(io, arena.allocator(), args[2..], typed, w);
        return 0;
    }

    var given: options.Args(SYNTAX) = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    const name = given.word(0).?;
    const is_other_name = std.mem.eql(u8, name, "pwsh");
    const known = if (is_other_name) .powershell else std.meta.stringToEnum(Shell, name);
    const shell = known orelse {
        const text = "completion: unknown shell '{s}'\n\n  Hint: bash, zsh, fish or powershell\n";
        try color.printError(ew, use_color, text, .{name});
        return 1;
    };
    if (given.has("install")) return install(io, gpa, shell, w, ew, use_color);
    try w.writeAll(switch (shell) {
        .bash => BASH,
        .zsh => ZSH,
        .fish => FISH,
        .powershell => POWERSHELL,
    });
    return 0;
}

/// Collects the words that can stand in one place.
const Answer = struct {
    arena: Allocator,
    /// What they have to start with.
    typed: []const u8,
    /// Stands in front of each, such as `--sort=`.
    front: []const u8 = "",
    /// Each with what it means.
    words: std.array_hash_map.String([]const u8) = .empty,

    fn add(self: *Answer, word: []const u8, meaning: []const u8) error{OutOfMemory}!void {
        const all = try std.mem.concat(self.arena, u8, &.{ self.front, word });
        if (!std.mem.startsWith(u8, all, self.typed)) return;
        const end = std.mem.findAny(u8, meaning, "\r\n\t") orelse meaning.len;
        const entry = try self.words.getOrPut(self.arena, all);
        if (!entry.found_existing) entry.value_ptr.* = meaning[0..end];
    }

    fn write(self: *Answer, w: *Io.Writer) !void {
        self.words.sortUnstable(struct {
            names: []const []const u8,

            pub fn lessThan(context: @This(), a: usize, b: usize) bool {
                return stdx.isBefore({}, context.names[a], context.names[b]);
            }
        }{ .names = self.words.keys() });
        for (self.words.keys(), self.words.values()) |word, meaning| {
            const tab = if (meaning.len > 0) "\t" else "";
            try w.print("{s}{s}{s}\n", .{ word, tab, meaning });
        }
    }
};

/// Writes the words that can stand after `before`, which is the line without `zr`.
fn answer(
    io: Io,
    arena: Allocator,
    before: []const []const u8,
    typed: []const u8,
    w: *Io.Writer,
) !void {
    const place = try findPlace(arena, before) orelse return;
    var found: Answer = .{ .arena = arena, .typed = typed };
    const equals = std.mem.findScalar(u8, typed, '=');
    var kind: ?Kind = null;
    if (place.flag) |flag| {
        kind = try addValues(&found, place.syntax, flag);
    } else if (std.mem.startsWith(u8, typed, "--") and equals != null) {
        const flag = findFlag(place.syntax, typed[0..equals.?]) orelse return;
        found.front = typed[0 .. equals.? + 1];
        kind = try addValues(&found, place.syntax, flag);
    } else if (std.mem.startsWith(u8, typed, "-")) {
        try addFlags(&found, place.syntax);
    } else if (place.syntax) |syntax| {
        if (place.count == 0) try addCommands(&found, syntax.command);
        kind = kindOfWord(syntax, place.count);
    } else if (std.mem.startsWith(u8, typed, "w/")) {
        found.front = "w/";
        kind = .@"workflow name";
    } else {
        try addCommands(&found, "");
        kind = .alias;
    }
    if (kind) |one| try addNames(io, &found, one, place.config);
    try found.write(w);
}

/// Where the line has got to.
const Place = struct {
    /// Null as long as there is no command.
    syntax: ?*const options.Syntax = null,
    /// How many words the command has.
    count: usize = 0,
    /// The option at the end that still needs its value.
    flag: ?sailor.arg.FlagDef = null,
    /// The value of `--config`.
    config: ?[]const u8 = null,
};

/// Null where zr does not know what can follow: after an alias, or in what goes to the task.
fn findPlace(arena: Allocator, before: []const []const u8) error{OutOfMemory}!?Place {
    var place: Place = .{};
    var waiting: ?sailor.arg.FlagDef = null;
    for (before) |word| {
        if (waiting) |flag| {
            if (std.mem.eql(u8, flag.name, "config")) place.config = word;
            waiting = null;
        } else if (std.mem.eql(u8, word, "--")) {
            return null;
        } else if (std.mem.startsWith(u8, word, "-")) {
            const end = std.mem.findScalar(u8, word, '=') orelse word.len;
            const flag = findFlag(place.syntax, word[0..end]) orelse continue;
            if (end == word.len) {
                if (flag.type != .bool) waiting = flag;
            } else if (std.mem.eql(u8, flag.name, "config")) {
                place.config = word[end + 1 ..];
            }
        } else if (place.syntax) |syntax| {
            const longer = try std.mem.join(arena, " ", &.{ syntax.command, word });
            const next = if (place.count == 0) commands.find(longer) else null;
            if (next) |one| place.syntax = one else place.count += 1;
        } else {
            place.syntax = commands.find(word) orelse return null;
        }
    }
    place.flag = waiting;
    return place;
}

/// `given` has its dashes.
fn findFlag(syntax: ?*const options.Syntax, given: []const u8) ?sailor.arg.FlagDef {
    const own = if (syntax) |one| one.flags else &.{};
    for ([_][]const sailor.arg.FlagDef{ own, &options.global_flags }) |flags| {
        for (flags) |flag| {
            const is_long = std.mem.startsWith(u8, given, "--");
            if (is_long and std.mem.eql(u8, given[2..], flag.name)) return flag;
            if (given.len == 2 and flag.short == given[1]) return flag;
        }
    }
    return null;
}

/// Adds the words that can follow `command`, or the first ones if it is empty.
fn addCommands(found: *Answer, command: []const u8) !void {
    for (&commands.all) |*one| {
        const start = std.mem.findScalarLast(u8, one.command, ' ') orelse 0;
        if (!std.mem.eql(u8, one.command[0..start], command)) continue;
        const word = std.mem.trimStart(u8, one.command[start..], " ");
        const own = if (start > 0) commands.describe(one, word) else null;
        try found.add(word, own orelse commands.summarize(one));
    }
}

fn addFlags(found: *Answer, syntax: ?*const options.Syntax) !void {
    const own = if (syntax) |one| one.flags else &.{};
    for ([_][]const sailor.arg.FlagDef{ own, &options.global_flags }) |flags| {
        for (flags) |flag| {
            const name = try std.mem.concat(found.arena, u8, &.{ "--", flag.name });
            const meaning = if (syntax) |one| commands.describe(one, name) else null;
            try found.add(name, meaning orelse flag.help);
        }
    }
    try found.add("--help", "Show the help");
}

/// What the settings, or the files of zr, have the names of.
const Kind = enum {
    alias,
    member,
    pattern,
    profile,
    shell,
    tag,
    @"task name",
    @"workflow name",
    @"workspace member",
};

fn kindOfWord(syntax: *const options.Syntax, index: usize) ?Kind {
    if (syntax.words.len == 0) {
        // Those of `cache clear` are the only ones without a name.
        return if (syntax.takes_more) .@"task name" else null;
    }
    const is_named = index < syntax.words.len;
    if (!is_named and !syntax.takes_more) return null;
    return std.meta.stringToEnum(Kind, syntax.words[@min(index, syntax.words.len - 1)]);
}

/// Adds the values that `flag` can have, or returns what they are.
fn addValues(found: *Answer, syntax: ?*const options.Syntax, flag: sailor.arg.FlagDef) !?Kind {
    if (syntax) |one| for (one.choices) |choice| {
        if (!std.mem.eql(u8, choice.flag, flag.name)) continue;
        for (choice.names) |name| try found.add(name, "");
        return null;
    };
    if (std.mem.eql(u8, flag.name, "format")) {
        for ([_][]const u8{ "json", "text" }) |name| try found.add(name, "");
        return null;
    }
    const kinds = [_]struct { Kind, []const []const u8 }{
        .{ .member, &.{"member"} },
        .{ .profile, &.{"profile"} },
        .{ .tag, &.{ "exclude-tag", "exclude-tags", "tag", "tags" } },
        .{ .@"task name", &.{ "from", "skip", "task", "to" } },
    };
    for (kinds) |one| {
        const kind, const flags = one;
        for (flags) |name| if (std.mem.eql(u8, name, flag.name)) return kind;
    }
    return null;
}

/// Adds the names of this kind. Without settings that zr can read there are none.
fn addNames(io: Io, found: *Answer, kind: Kind, given_config: ?[]const u8) !void {
    const arena = found.arena;
    if (kind == .shell) {
        for (std.meta.fieldNames(Shell)) |name| try found.add(name, "");
        return;
    }
    if (kind == .alias) {
        const all = aliases.load(io, arena) catch return;
        for ([_]aliases.Table{ all.written, all.added }) |table| {
            for (table.keys(), table.values()) |name, command| try found.add(name, command);
        }
        return;
    }
    const path = try project.enter(io, arena, given_config, common.CONFIG_FILE);
    const config = loader.loadFromFile(io, arena, path) catch return;
    switch (kind) {
        .alias, .shell => unreachable,
        .@"task name", .pattern => {
            var tasks = config.tasks.valueIterator();
            while (tasks.next()) |task| {
                if (task.internal) continue;
                try found.add(task.name, if (task.description) |text| text.getShort() else "");
            }
        },
        .tag => {
            var tasks = config.tasks.valueIterator();
            while (tasks.next()) |task| for (task.tags) |tag| try found.add(tag, "");
        },
        .@"workflow name" => {
            var names = config.workflows.keyIterator();
            while (names.next()) |name| try found.add(name.*, "");
        },
        .profile => {
            var names = config.profiles.keyIterator();
            while (names.next()) |name| try found.add(name.*, "");
        },
        .member, .@"workspace member" => {
            const all = config.workspace orelse return;
            const file = common.CONFIG_FILE;
            const folders = workspace.resolveWorkspaceMembers(io, arena, all, file) catch return;
            for (folders) |folder| {
                const is_path = kind == .member;
                try found.add(if (is_path) folder else std.fs.path.basename(folder), "");
            }
        },
    }
}

/// Puts the script into the settings of `shell`, which are in the home folder.
fn install(
    io: Io,
    gpa: Allocator,
    shell: Shell,
    w: *Io.Writer,
    ew: *Io.Writer,
    use_color: bool,
) !u8 {
    const home = environ.getOwned(gpa, "HOME") catch |err| switch (err) {
        error.EnvironmentVariableNotFound => {
            const text = "completion --install: HOME environment variable not set\n";
            try color.printError(ew, use_color, text, .{});
            return 1;
        },
        else => |e| return e,
    };
    defer gpa.free(home);
    if (shell == .powershell) {
        const text = "completion --install: only for bash, zsh and fish\n\n" ++
            "  Hint: zr completion powershell >> $PROFILE\n";
        try color.printError(ew, use_color, text, .{});
        return 1;
    }
    installIn(io, gpa, home, shell, w) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => |e| return e,
        else => {
            const text = "completion --install: {s}: {t}\n";
            try color.printError(ew, use_color, text, .{ home, err });
            return 1;
        },
    };
    return 0;
}

fn installIn(io: Io, gpa: Allocator, home: []const u8, shell: Shell, w: *Io.Writer) !void {
    var dir = try Io.Dir.cwd().openDir(io, home, .{});
    defer dir.close(io);
    switch (shell) {
        .bash => try installLine(io, gpa, dir, shell, ".bashrc", w),
        .zsh => try installLine(io, gpa, dir, shell, ".zshrc", w),
        .fish => {
            const path = ".config/fish/completions/zr.fish";
            try dir.createDirPath(io, std.fs.path.dirname(path).?);
            try dir.writeFile(io, .{ .sub_path = path, .data = FISH });
            try w.print("Installed fish completion to ~/{s}\n", .{path});
        },
        .powershell => unreachable, // proof: `install` has refused it.
    }
}

/// Adds the line that loads the script to a file in the home folder, unless it is there already.
fn installLine(
    io: Io,
    gpa: Allocator,
    home: Io.Dir,
    shell: Shell,
    file_name: []const u8,
    w: *Io.Writer,
) !void {
    // It belongs to the user, so what stands in it has to stay.
    const file = try home.createFile(io, file_name, .{ .read = true, .truncate = false });
    defer file.close(io);
    const content = try fs_util.readToEndAlloc(io, file, gpa, std.math.maxInt(u32));
    defer gpa.free(content);

    const name = @tagName(shell);
    var buffer: [64]u8 = undefined;
    const line = try std.fmt.bufPrint(&buffer, "\neval \"$(zr completion {s})\"\n", .{name});
    if (std.mem.find(u8, content, line[1 .. line.len - 1]) != null) {
        try w.print("Already installed {s} completion to ~/{s}\n", .{ name, file_name });
        return;
    }
    // Reading has moved the position to the end.
    const is_in_line = content.len > 0 and !std.mem.endsWith(u8, content, "\n");
    try file.writeStreamingAll(io, if (is_in_line) line else line[1..]);
    try w.print("Installed {s} completion to ~/{s}\n", .{ name, file_name });
}
