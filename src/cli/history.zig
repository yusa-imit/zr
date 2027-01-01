//! `zr history`: what has run in a project.

const std = @import("std");
const color = @import("../output/color.zig");
const columns = @import("../output/columns.zig");
const options = @import("options.zig");
const store = @import("../history/store.zig");
const Times = @import("../history/stats.zig").Times;
const RunOptions = @import("run_options.zig").RunOptions;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Text = []const u8;

pub const SYNTAX: options.Syntax = .{
    .command = "history",
    .help =
    \\Usage: zr history [stats|clear] [options]
    \\
    \\Shows what has run in this project.
    \\
    \\  stats          Show how often each task has run, and how long it took
    \\  clear          Delete the history
    \\
    \\Options:
    \\  --limit=<n>    Show the last n runs (default: 20)
    \\  --tag=<tag>    Show only runs with this tag, see `zr run --add-tag`
    \\  --json         Print JSON
    \\  -h, --help     Show this help
    \\
    ,
    .flags = &.{
        .{ .name = "limit", .type = .int },
        .{ .name = "tag", .type = .string },
        .{ .name = "json", .type = .bool },
    },
    .words = &.{"subcommand"},
    .optional = 1,
};

const EMPTY = "No history yet. Run a task with 'zr run <task>'.\n";

/// `zr history`.
pub fn run(
    io: Io,
    gpa: Allocator,
    args: []const Text,
    settings: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    const use_color = settings.use_color;
    var given: options.Args(SYNTAX) = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    const Subcommand = enum { runs, stats, clear };
    const word = given.word(0) orelse "runs";
    const subcommand = std.meta.stringToEnum(Subcommand, word) orelse {
        const text = "history: unexpected argument '{s}'\n\n  Hint: zr history --help\n";
        try color.printError(ew, use_color, text, .{word});
        return 1;
    };
    if (subcommand == .clear) {
        if (try store.clear(io)) {
            try color.printSuccess(w, use_color, "History cleared.\n", .{});
        } else {
            try color.printDim(w, use_color, "No history to clear.\n", .{});
        }
        return 0;
    }

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const count_default: usize = if (subcommand == .stats) std.math.maxInt(usize) else 20;
    const count_max = given.number("limit") orelse count_default;
    var records = try store.readLast(io, arena, std.math.maxInt(usize));
    const is_empty = records.len == 0;
    if (given.text("tag")) |tag| records = try withTag(arena, records, tag);
    records = records[records.len -| count_max..];

    const as_json = settings.as_json or given.has("json");
    const about: About = .{
        .arena = arena,
        .records = records,
        .if_none = if (is_empty) EMPTY else "No such runs.\n",
        .w = w,
        .use_color = use_color,
    };
    if (subcommand == .stats) {
        try about.writeStats(as_json);
    } else if (as_json) {
        try about.writeJson();
    } else {
        try about.writeRuns(Io.Timestamp.now(io, .real).toSeconds());
    }
    return 0;
}

fn withTag(arena: Allocator, records: []const store.Record, tag: Text) ![]const store.Record {
    var found: std.ArrayList(store.Record) = .empty;
    for (records) |record| {
        var tags = record.tags();
        while (tags.next()) |one| {
            if (!std.mem.eql(u8, one, tag)) continue;
            try found.append(arena, record);
            break;
        }
    }
    return found.items;
}

const About = struct {
    arena: Allocator,
    records: []const store.Record,
    if_none: Text,
    w: *Io.Writer,
    use_color: bool,

    fn writeRuns(self: *const About, now: i64) !void {
        const w = self.w;
        if (self.records.len == 0) return color.printDim(w, self.use_color, "{s}", .{self.if_none});
        try color.printHeader(w, self.use_color, "Recent Runs:\n", .{});
        for (self.records) |*record| {
            if (record.success) {
                try color.printSuccess(w, self.use_color, " ", .{});
            } else {
                try color.printError(w, self.use_color, " ", .{});
            }
            try color.printInfo(w, self.use_color, "{f}", .{columns.pad(record.task_name, 20)});
            const age: Age = .{ .seconds = now - record.timestamp };
            const text = "  {d}ms  ({f})  {f}";
            const values = .{ record.duration_ms, columns.counted(record.task_count, "task"), age };
            try color.printDim(w, self.use_color, text, values);
            const tags = record.runtime_tags;
            if (tags.len > 0) try color.printDim(w, self.use_color, "  [{s}]", .{tags});
            if (record.params) |params| {
                try color.printDim(w, self.use_color, "  ({s})", .{params});
            }
            try w.writeByte('\n');
        }
    }

    fn writeJson(self: *const About) !void {
        const Run = struct {
            task: Text,
            success: bool,
            duration_ms: u64,
            task_count: u32,
            timestamp: i64,
            tags: []const Text,
            params: ?Text,
        };
        const runs = try self.arena.alloc(Run, self.records.len);
        for (runs, self.records) |*one, *record| {
            var tags: std.ArrayList(Text) = .empty;
            var all = record.tags();
            while (all.next()) |tag| try tags.append(self.arena, tag);
            one.* = .{
                .task = record.task_name,
                .success = record.success,
                .duration_ms = record.duration_ms,
                .task_count = record.task_count,
                .timestamp = record.timestamp,
                .tags = tags.items,
                .params = record.params,
            };
        }
        const without_null: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
        try self.w.print("{f}\n", .{std.json.fmt(.{ .runs = runs }, without_null)});
    }

    const Task = struct {
        task: Text,
        runs: u64 = 0,
        successful_runs: u64 = 0,
        times: Times = undefined,

        fn isBefore(_: void, a: Task, b: Task) bool {
            return std.mem.lessThan(u8, a.task, b.task);
        }
    };

    fn writeStats(self: *const About, as_json: bool) !void {
        var found: std.StringArrayHashMapUnmanaged(Task) = .empty;
        for (self.records) |*record| {
            const name = record.task_name;
            const entry = try found.getOrPutValue(self.arena, name, .{ .task = name });
            entry.value_ptr.runs += 1;
            entry.value_ptr.successful_runs += @intFromBool(record.success);
        }
        const tasks = found.values();
        for (tasks) |*task| {
            task.times = (try Times.of(self.arena, self.records, task.task)).?;
        }
        std.mem.sort(Task, tasks, {}, Task.isBefore);

        const w = self.w;
        if (as_json) return w.print("{f}\n", .{std.json.fmt(.{ .tasks = tasks }, .{})});
        if (tasks.len == 0) return color.printDim(w, self.use_color, "{s}", .{self.if_none});
        const title = "Task Statistics ({d} total runs)\n";
        try color.printHeader(w, self.use_color, title, .{self.records.len});
        const head =
            \\  Task                   Runs  Success      Avg      P90      P99
            \\  --------------------  -----  -------  -------  -------  -------
            \\
        ;
        try color.printDim(w, self.use_color, head, .{});
        for (tasks) |*task| {
            const percent = task.successful_runs * 100 / task.runs;
            const values = .{ columns.pad(task.task, 20), task.runs, percent };
            try w.print("  {f}  {d:>5}  {d:>6}%", values);
            for ([_]u64{ task.times.avg_ms, task.times.p90_ms, task.times.p99_ms }) |ms| {
                try w.print("  {d:>5}ms", .{ms});
            }
            try w.writeByte('\n');
        }
    }
};

/// How long ago something was, such as `5m ago`.
pub const Age = struct {
    seconds: i64,

    pub fn format(age: Age, w: *Io.Writer) Io.Writer.Error!void {
        const units = [_]struct { i64, u8 }{
            .{ 7 * 24 * 3600, 'w' },
            .{ 24 * 3600, 'd' },
            .{ 3600, 'h' },
            .{ 60, 'm' },
        };
        for (units) |unit| {
            const seconds, const letter = unit;
            if (age.seconds < seconds) continue;
            return w.print("{d}{c} ago", .{ @divTrunc(age.seconds, seconds), letter });
        }
        try w.writeAll("just now");
    }
};
