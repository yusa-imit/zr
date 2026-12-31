//! `zr show TASK --output`: the lines of a file, all of them or some, and those that come.

const std = @import("std");
const environ = @import("../util/environ.zig");
const subprocess = @import("../util/subprocess.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;

pub const Options = struct {
    /// Only lines with this text.
    filter: []const u8 = "",
    /// Only lines with this text, and it is marked.
    search: []const u8 = "",
    /// Of those lines only the first.
    head: ?usize = null,
    /// Of those only the last.
    tail: ?usize = null,
    /// Whether to go on while the file grows.
    follow: bool = false,
    has_pager: bool = true,
    use_color: bool = false,
};

/// A longer line is read in pieces.
const piece_size_max = 1 << 20;
const pause: Io.Duration = .fromMilliseconds(100);

pub fn show(io: Io, gpa: Allocator, path: []const u8, options: *const Options, w: *Writer) !void {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const buffer = try gpa.alloc(u8, piece_size_max);
    defer gpa.free(buffer);
    var lines: Lines = .{ .io = io, .file = file, .buffer = buffer, .options = options };
    if (options.tail) |tail| {
        try lines.read(null);
        const count = lines.count;
        lines = .{ .io = io, .file = file, .buffer = buffer, .options = options };
        lines.skip = count -| tail;
    }
    if (options.follow) return lines.follow(w);
    const is_paged = options.has_pager and try Io.File.stdout().isTty(io);
    if (is_paged and try page(io, gpa, &lines)) return;
    try lines.read(w);
}

const Lines = struct {
    io: Io,
    file: Io.File,
    buffer: []u8,
    options: *const Options,
    /// Where to read on.
    pos: u64 = 0,
    /// Of those that are wanted, how many have been read.
    count: usize = 0,
    /// How many of them are not shown, from the first one on.
    skip: usize = 0,

    /// Reads to the end of the file, and shows the lines that are wanted.
    fn read(self: *Lines, w: ?*Writer) !void {
        var reader = self.file.reader(self.io, self.buffer);
        try reader.seekTo(self.pos);
        defer self.pos = reader.logicalPos();
        var is_start = true;
        var is_wanted = false;
        while (try self.next(&reader.interface)) |piece| {
            if (is_start) {
                if (self.isDone()) return;
                is_wanted = self.isWanted(piece);
                if (is_wanted) self.count += 1;
            }
            is_start = piece[piece.len - 1] == '\n';
            if (is_wanted and self.count > self.skip) try self.write(w orelse continue, piece);
        }
        if (is_wanted and !is_start and self.count > self.skip) if (w) |out| {
            try out.writeByte('\n');
        };
    }

    /// The next line with its end, or a piece of a long one.
    fn next(self: *const Lines, reader: *Io.Reader) error{ReadFailed}!?[]const u8 {
        return reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.ReadFailed => |e| return e,
            error.StreamTooLong => rest(reader),
            // While the file grows, the last line may not be whole yet.
            error.EndOfStream => if (self.options.follow) null else rest(reader),
        };
    }

    fn rest(reader: *Io.Reader) ?[]const u8 {
        const all = reader.buffered();
        reader.tossBuffered();
        return if (all.len > 0) all else null;
    }

    fn isDone(self: *const Lines) bool {
        return self.count == self.options.head;
    }

    fn isWanted(self: *const Lines, line: []const u8) bool {
        return std.mem.find(u8, line, self.options.filter) != null and
            std.mem.find(u8, line, self.options.search) != null;
    }

    fn write(self: *const Lines, w: *Writer, text: []const u8) Writer.Error!void {
        const word = self.options.search;
        var left = text;
        while (self.options.use_color and word.len > 0) {
            const at = std.mem.find(u8, left, word) orelse break;
            try w.print("{s}\x1b[1;33m{s}\x1b[0m", .{ left[0..at], word });
            left = left[at + word.len ..];
        }
        try w.writeAll(left);
    }

    /// Shows what is there and what comes, until nobody reads it any more.
    fn follow(self: *Lines, w: *Writer) !void {
        // top-level loop: it ends with the program, or with a closed output.
        while (true) {
            try self.read(w);
            try w.flush();
            if (self.isDone()) return;
            try self.io.sleep(pause, .awake);
            // The task has started again.
            if (try self.file.length(self.io) < self.pos) self.pos = 0;
        }
    }
};

/// Shows the lines in the program of `ZR_PAGER` or `PAGER`, or in less. False if there is none.
fn page(io: Io, gpa: Allocator, lines: *Lines) !bool {
    var env = try environ.createMap(gpa);
    defer env.deinit();
    const command = env.get("ZR_PAGER") orelse env.get("PAGER") orelse "less";
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    var words = std.mem.tokenizeScalar(u8, command, ' ');
    while (words.next()) |word| try argv.append(gpa, word);
    if (argv.items.len == 0) return false;
    // As git does it: colors, and no pager for a text that fits on the screen.
    if (env.get("LESS") == null) try env.put("LESS", "FRX");
    var child = subprocess.spawn(io, gpa, .{
        .argv = argv.items,
        .env_map = &env,
        .stdin = .pipe,
    }) catch return false;
    var buffer: [4096]u8 = undefined;
    var writer = child.stdin.?.writerStreaming(io, &buffer);
    const result = lines.read(&writer.interface);
    const is_open = if (result) |_| true else |err| switch (err) {
        // The pager is closed before the end of the text.
        error.WriteFailed => false,
        else => |e| return e,
    };
    if (is_open) writer.interface.flush() catch {
        // The same.
    };
    child.stdin.?.close(io);
    child.stdin = null;
    _ = try child.wait(io);
    return true;
}

test "Lines: marks each of the words" {
    var buffer: [100]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const options: Options = .{ .search = "ab", .use_color = true };
    const lines: Lines = .{
        .io = std.testing.io,
        .file = .stdout(),
        .buffer = &.{},
        .options = &options,
    };
    try lines.write(&w, "abcab d\n");
    const mark = "\x1b[1;33mab\x1b[0m";
    try std.testing.expectEqualStrings(mark ++ "c" ++ mark ++ " d\n", w.buffered());
}
