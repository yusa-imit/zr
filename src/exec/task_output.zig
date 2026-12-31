//! What a task prints when zr reads it: hides the secrets in each line, shows it as it comes,
//! writes it to a file, and keeps what is needed later.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const LineFilter = @import("../output/filter.zig").LineFilter;
const FilterOptions = @import("../output/filter.zig").FilterOptions;

/// Of what is kept, the start goes once there is more than this.
const kept_size_max = 10 * 1024 * 1024;

pub const Options = struct {
    /// Whether the lines are shown as they come.
    is_shown: bool,
    /// Whether all of them go to stderr.
    keeps_stdout_clean: bool = false,
    /// For the lines that are shown.
    filter: FilterOptions = .{},
    use_color: bool = false,
    /// Where all lines go too.
    file: ?[]const u8 = null,
    /// Whether `writeKept`, `text` and `showKept` are needed.
    keeps: bool = false,
    /// What is replaced by `***`, from `secretsOf`.
    secrets: []const []const u8 = &.{},
};

pub const TaskOutput = struct {
    io: Io,
    gpa: Allocator,
    options: Options,
    /// The two streams of a task are read by a thread each.
    mutex: Io.Mutex = .init,
    filter: ?LineFilter = null,
    file: ?Io.File = null,
    /// Lines, each with the letter of its stream in front.
    kept: std.ArrayList(u8) = .empty,
    /// Whether something of `kept` is gone.
    is_cut: bool = false,
    /// Whether there was a secret in it.
    has_hidden: bool = false,
    /// The line that is written.
    line: std.ArrayList(u8) = .empty,
    shown: Io.Writer.Allocating,

    /// `options` has to live as long as the result.
    pub fn init(io: Io, gpa: Allocator, options: Options) !TaskOutput {
        var filter: ?LineFilter = null;
        if (options.filter.isEnabled()) {
            filter = try .init(gpa, options.filter, options.use_color);
        }
        errdefer if (filter) |*one| one.deinit();
        const file = if (options.file) |path| try Io.Dir.cwd().createFile(io, path, .{}) else null;
        return .{
            .io = io,
            .gpa = gpa,
            .options = options,
            .filter = filter,
            .file = file,
            .shown = .init(gpa),
        };
    }

    pub fn deinit(self: *TaskOutput) void {
        if (self.filter) |*filter| filter.deinit();
        if (self.file) |file| file.close(self.io);
        self.kept.deinit(self.gpa);
        self.line.deinit(self.gpa);
        self.shown.deinit();
    }

    /// An `OutputCallback`, with the output as its context.
    pub fn callback(line: []const u8, is_stderr: bool, context: ?*anyopaque) void {
        const self: *TaskOutput = @ptrCast(@alignCast(context.?));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // A closed terminal or a full disk is no reason to stop the task.
        self.write(line, if (is_stderr) .err else .out) catch {};
    }

    pub const Stream = enum(u8) { out = 'o', err = 'e' };

    fn write(self: *TaskOutput, given: []const u8, stream: Stream) !void {
        if (self.options.keeps) try self.keep(given, stream);
        const line = try self.hide(given);
        if (self.file) |file| try file.writeStreamingAll(self.io, line);
        if (self.options.is_shown) try self.show(line, stream);
    }

    /// `given` and a line feed, without the secrets. The next call overwrites the result.
    fn hide(self: *TaskOutput, given: []const u8) error{OutOfMemory}![]const u8 {
        self.line.clearRetainingCapacity();
        const has_secret = try appendHidden(self.gpa, &self.line, given, self.options.secrets);
        if (has_secret) self.has_hidden = true;
        try self.line.append(self.gpa, '\n');
        return self.line.items;
    }

    fn show(self: *TaskOutput, line: []const u8, stream: Stream) !void {
        const is_out = stream == .out and !self.options.keeps_stdout_clean;
        const file: Io.File = if (is_out) .stdout() else .stderr();
        const filter = if (self.filter) |*filter| filter else {
            return file.writeStreamingAll(self.io, line);
        };
        self.shown.clearRetainingCapacity();
        _ = try filter.filterLine(line[0 .. line.len - 1], &self.shown.writer);
        try file.writeStreamingAll(self.io, self.shown.written());
    }

    fn keep(self: *TaskOutput, line: []const u8, stream: Stream) error{OutOfMemory}!void {
        if (self.kept.items.len + line.len + 2 > kept_size_max) {
            const half = self.kept.items.len / 2;
            const end = std.mem.findScalarPos(u8, self.kept.items, half, '\n') orelse half;
            self.kept.replaceRangeAssumeCapacity(0, @min(end + 1, self.kept.items.len), "");
            self.is_cut = true;
        }
        try self.kept.ensureUnusedCapacity(self.gpa, line.len + 2);
        self.kept.appendAssumeCapacity(@backingInt(stream));
        self.kept.appendSliceAssumeCapacity(line);
        self.kept.appendAssumeCapacity('\n');
    }

    /// Forgets what is kept, before the task runs again.
    pub fn restart(self: *TaskOutput) void {
        self.kept.clearRetainingCapacity();
        self.is_cut = false;
    }

    /// What the task has printed, on one stream or on both. The secrets are in it. The caller
    /// frees it.
    pub fn text(self: *TaskOutput, only: ?Stream) error{OutOfMemory}![]u8 {
        var all: std.ArrayList(u8) = .empty;
        errdefer all.deinit(self.gpa);
        var lines = std.mem.tokenizeScalar(u8, self.kept.items, '\n');
        while (lines.next()) |line| {
            if (only) |stream| if (line[0] != @backingInt(stream)) continue;
            try all.appendSlice(self.gpa, line[1..]);
            try all.append(self.gpa, '\n');
        }
        return all.toOwnedSlice(self.gpa);
    }

    /// All that the task has printed, for `replay`, without the secrets. Null if it was too much to
    /// keep.
    pub fn saved(self: *TaskOutput, arena: Allocator) error{OutOfMemory}!?[]const u8 {
        if (self.is_cut) return null;
        var all: std.ArrayList(u8) = .empty;
        var lines = std.mem.tokenizeScalar(u8, self.kept.items, '\n');
        while (lines.next()) |line| {
            try all.append(arena, line[0]);
            try all.appendSlice(arena, try self.hide(line[1..]));
        }
        return all.items;
    }

    /// Treats what `saved` returned as if the task had just printed it.
    pub fn replay(self: *TaskOutput, all: []const u8) void {
        var lines = std.mem.tokenizeScalar(u8, all, '\n');
        while (lines.next()) |line| {
            const is_stderr = line[0] == @backingInt(Stream.err);
            callback(line[1..], is_stderr, self);
        }
    }

    /// Shows what is kept, for a task that failed without a word.
    pub fn showKept(self: *TaskOutput) !void {
        const stderr: Io.File = .stderr();
        if (self.is_cut) try stderr.writeStreamingAll(self.io, "(only the end of it)\n");
        var lines = std.mem.tokenizeScalar(u8, self.kept.items, '\n');
        while (lines.next()) |line| {
            try stderr.writeStreamingAll(self.io, try self.hide(line[1..]));
        }
    }
};

/// `text` with `***` in place of each of `secrets`, which are from `secretsOf`.
pub fn hidden(
    arena: Allocator,
    text: []const u8,
    secrets: []const []const u8,
) error{OutOfMemory}![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    _ = try appendHidden(arena, &result, text, secrets);
    return result.items;
}

/// Says whether there was a secret in `text`.
fn appendHidden(
    gpa: Allocator,
    result: *std.ArrayList(u8),
    text: []const u8,
    secrets: []const []const u8,
) error{OutOfMemory}!bool {
    if (secrets.len == 0) {
        try result.appendSlice(gpa, text);
        return false;
    }
    var has_secret = false;
    var rest = text;
    while (rest.len > 0) {
        const secret = for (secrets) |secret| {
            if (std.mem.startsWith(u8, rest, secret)) break secret;
        } else {
            try result.append(gpa, rest[0]);
            rest = rest[1..];
            continue;
        };
        has_secret = true;
        try result.appendSlice(gpa, "***");
        rest = rest[secret.len..];
    }
    return has_secret;
}

/// A shorter line of a value with several, such as `}`, tells nothing and stands everywhere.
const line_size_min = 4;

/// The texts to hide for `values`, the longest first. A value with several lines is hidden line by
/// line, because that is how a task prints it.
pub fn secretsOf(
    arena: Allocator,
    values: []const []const u8,
) error{OutOfMemory}![]const []const u8 {
    var secrets: std.ArrayList([]const u8) = .empty;
    for (values) |value| {
        const is_one_line = std.mem.findScalar(u8, value, '\n') == null;
        var lines = std.mem.tokenizeAny(u8, value, "\r\n");
        while (lines.next()) |line| {
            if (is_one_line or line.len >= line_size_min) try secrets.append(arena, line);
        }
    }
    std.mem.sort([]const u8, secrets.items, {}, isLonger);
    return secrets.items;
}

fn isLonger(_: void, a: []const u8, b: []const u8) bool {
    return a.len > b.len;
}

test "secretsOf" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const values = [_][]const u8{ "a", "", "BEGIN\n}\nabcdefg\n", "abc" };
    const expected = [_][]const u8{ "abcdefg", "BEGIN", "abc", "a" };
    const secrets = try secretsOf(arena.allocator(), &values);
    try std.testing.expectEqual(expected.len, secrets.len);
    for (expected, secrets) |one, secret| try std.testing.expectEqualStrings(one, secret);
}

test "TaskOutput: keeps the end, and hides the longest secret" {
    var output: TaskOutput = try .init(std.testing.io, std.testing.allocator, .{
        .is_shown = false,
        .keeps = true,
        .secrets = &.{ "abcd", "ab" },
    });
    defer output.deinit();
    try std.testing.expectEqualStrings("***-***c\n", try output.hide("abcd-abc"));
    TaskOutput.callback("first", false, &output);
    TaskOutput.callback("", true, &output);
    TaskOutput.callback("last", false, &output);
    const both = try output.text(null);
    defer std.testing.allocator.free(both);
    try std.testing.expectEqualStrings("first\n\nlast\n", both);

    const line: [1000]u8 = @splat('x');
    for (0..2 * kept_size_max / line.len) |_| TaskOutput.callback(&line, false, &output);
    TaskOutput.callback("last", false, &output);
    try std.testing.expect(output.is_cut);
    try std.testing.expect(output.kept.items.len <= kept_size_max);
    try std.testing.expect(std.mem.startsWith(u8, output.kept.items, "oxxx"));
    try std.testing.expect(std.mem.endsWith(u8, output.kept.items, "x\nolast\n"));
}
