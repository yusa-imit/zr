//! `zr list`: the tasks and workflows of a project.

const std = @import("std");
const color = @import("../output/color.zig");
const columns = @import("../output/columns.zig");
const common = @import("common.zig");
const cache = @import("../exec/cache.zig");
const env_cmd = @import("env.zig");
const members = @import("members.zig");
const graph_cmd = @import("graph.zig");
const Times = @import("../history/stats.zig").Times;
const history_store = @import("../history/store.zig");
const levenshtein = @import("../util/levenshtein.zig");
const options = @import("options.zig");
const scheduler = @import("../exec/scheduler.zig");
const stdx = @import("../stdx.zig");
const task_env = @import("../config/task_env.zig");
const types = @import("../config/types.zig");
const Plan = @import("../exec/plan.zig");
const RunOptions = @import("run_options.zig").RunOptions;
const Skipped = @import("../exec/worker.zig").Skipped;
const TaskContext = @import("../exec/task_context.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Record = history_store.Record;
const Text = []const u8;
const Texts = []const Text;

const Sort = enum { name, freq, time, recent, priority };

pub const SYNTAX: options.Syntax = .{
    .command = "list",
    .help =
    \\Usage: zr list [pattern] [options]
    \\
    \\Lists the tasks and workflows of the project.
    \\
    \\Which ones:
    \\  --fuzzy                 Names that are like the pattern
    \\  --search=<text>         With this text in the name, the description or the command
    \\  --tags=<tags>           With all of these tags, which have commas between them
    \\  --exclude-tags=<tags>   Without any of these tags
    \\  --group=<name>          In this group, as `build.debug` is in `build`
    \\  --recent[=<n>]          The n that ran last (default: 10)
    \\  --frequent[=<n>]        The n that ran most often (default: 10)
    \\  --slow[=<ms>]           Those that take longer than this (default: 30000)
    \\  -a, --all               Internal ones too
    \\
    \\What is shown:
    \\  --sort=<key>            By name (default), freq, time, recent or priority
    \\  --tree                  The dependencies as a tree
    \\  --group-by-tags         The tasks under each tag
    \\  --status                Whether a task is up to date
    \\  --show-cache            Whether there is a result in the cache
    \\  --show-env              The variables of each task
    \\  --source                The included file that a task comes from
    \\  --last-run-tags         The tags of the last run
    \\  -v, --verbose           Examples, parameters and dependencies
    \\  --json                  Print JSON
    \\
    \\Instead of tasks:
    \\  --profiles              The names of the profiles
    \\  --members               The folders of the workspace members
    \\  -h, --help              Show this help
    \\
    ,
    .flags = &.{
        .{ .name = "tree", .type = .bool },
        .{ .name = "profiles", .type = .bool },
        .{ .name = "members", .type = .bool },
        .{ .name = "fuzzy", .type = .bool },
        .{ .name = "group-by-tags", .type = .bool },
        .{ .name = "status", .type = .bool },
        .{ .name = "show-cache", .type = .bool },
        .{ .name = "all", .short = 'a', .type = .bool },
        .{ .name = "recent", .type = .int },
        .{ .name = "frequent", .type = .int },
        .{ .name = "slow", .type = .int },
        .{ .name = "search", .type = .string },
        .{ .name = "tags", .type = .string },
        .{ .name = "exclude-tags", .type = .string },
        .{ .name = "sort", .type = .string },
        .{ .name = "group", .type = .string },
        .{ .name = "source", .type = .bool },
        .{ .name = "last-run-tags", .type = .bool },
        .{ .name = "json", .type = .bool },
    },
    .choices = &.{.{ .flag = "sort", .names = std.meta.fieldNames(Sort) }},
    .short = &.{
        .{ "--recent", "--recent=10" },
        .{ "--frequent", "--frequent=10" },
        .{ "--slow", "--slow=30000" },
    },
    .words = &.{"pattern"},
    .optional = 1,
};

/// `zr list`.
pub fn run(
    io: Io,
    gpa: Allocator,
    args: Texts,
    settings: *const RunOptions,
    w: *Io.Writer,
    ew: *Io.Writer,
) !u8 {
    const use_color = settings.use_color;
    var given: Given = .init(gpa);
    defer given.deinit();
    if (try given.read(args, w, ew, use_color)) |code| return code;
    var config = try common.loadConfig(io, gpa, settings, ew) orelse return 1;
    defer config.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var list: List = .{
        .io = io,
        .gpa = gpa,
        .arena = arena_state.allocator(),
        .config = &config,
        .settings = settings,
        .given = &given,
        .w = w,
        .use_color = use_color,
    };
    const as_json = settings.as_json or given.has("json");
    if (given.has("profiles")) return list.writeProfiles();
    if (given.has("members")) return list.writeMembers();
    if (given.has("tree") and !as_json) return list.writeTree(ew);

    const records = history_store.readLast(io, list.arena, records_max) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        // One can list tasks without it
        else => &.{},
    };
    const names = try list.choose(records);
    if (given.has("status")) try list.findStates(names);
    if (as_json) return list.writeJson(names, records);
    if (given.has("group-by-tags")) {
        try list.writeByTags(names, records);
    } else {
        try color.printHeader(w, use_color, "Tasks:", .{});
        if (given.text("group")) |name| try list.writeGroup(name);
        for (names) |name| try list.writeTask(name, records, "  ");
    }
    try list.writeWorkflows();
    return if (settings.show_env) list.writeEnv(names, ew) else 0;
}

const Given = options.Args(SYNTAX);

const records_max = 1000;

/// Further away than that, a name is not like a pattern.
const distance_max = 3;

const List = struct {
    io: Io,
    gpa: Allocator,
    /// All that is found is in it.
    arena: Allocator,
    config: *const types.Config,
    settings: *const RunOptions,
    given: *Given,
    w: *Io.Writer,
    use_color: bool,
    /// Why a run would leave out a task, for `--status`.
    skipped: std.StringHashMapUnmanaged(Skipped) = .empty,

    fn findStates(self: *List, names: Texts) !void {
        const together = [_]scheduler.Step{.{ .names = names }};
        const alone = try self.arena.alloc(scheduler.Step, names.len);
        for (alone, 0..) |*step, index| step.* = .{ .names = names[index..][0..1] };
        const plan = self.planOf(&together, false) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            // Such as a circle. The files of each task still tell something.
            else => try self.planOf(alone, true),
        };
        for (plan.levels) |level| for (level) |task| {
            const reason = task.skipped orelse continue;
            try self.skipped.put(self.arena, task.name, reason);
        };
    }

    fn planOf(self: *const List, steps: []const scheduler.Step, only_mode: bool) !Plan {
        const root = common.folderOf(self.settings.config_path);
        const how: Plan.Options = .{ .root = root, .only_mode = only_mode };
        return .of(self.io, self.arena, self.config, steps, how);
    }

    /// Whether a run would find nothing to do, or null if only a run can tell.
    fn isDone(self: *const List, task: *const types.Task) ?bool {
        if (self.skipped.get(task.name)) |reason| switch (reason) {
            .up_to_date, .cached => return true,
            .left_out, .condition, .skip_if, .blocked => return null,
        };
        const has_cache = task.cache and self.config.cache.enabled and task.sources.len > 0;
        return if (task.generates.len > 0 or has_cache) false else null;
    }

    fn writeProfiles(self: *const List) !u8 {
        for (try stdx.sortedKeys(self.arena, &self.config.profiles)) |name| {
            try self.w.writeAll(name);
            const profile = self.config.profiles.getPtr(name).?;
            if (profile.description) |text| try self.w.print("  {s}", .{text});
            try self.w.writeByte('\n');
        }
        return 0;
    }

    fn writeMembers(self: *const List) !u8 {
        const workspace = self.config.workspace orelse return 0;
        const folders = try members.foldersOf(self.io, self.arena, workspace);
        for (folders) |folder| try self.w.print("{s}\n", .{folder});
        return 0;
    }

    fn writeTree(self: *const List, ew: *Io.Writer) !u8 {
        const folder = common.folderOf(self.settings.config_path);
        const graph = try graph_cmd.ofTasks(self.io, self.arena, self.config, folder);
        if (try graph.findCircle(self.arena)) |circle| {
            try common.printCircle(circle, "list", ew, self.use_color);
            return 1;
        }
        try graph.write(self.arena, .ascii, self.w, self.use_color);
        return 0;
    }

    /// The names in a map, in the order of the alphabet.
    // ---- which tasks ---------------------------------------------------------------------------

    /// A task with what counts for its place: more comes first, and null last.
    const Ranked = struct {
        name: Text,
        value: ?i64 = null,

        fn isFirst(_: void, a: Ranked, b: Ranked) bool {
            const least = std.math.minInt(i64);
            if (a.value != b.value) return (a.value orelse least) > (b.value orelse least);
            return stdx.isBefore({}, a.name, b.name);
        }
    };

    /// The names of the tasks to show, in their order.
    fn choose(self: *const List, records: []const Record) !Texts {
        var chosen: std.ArrayList(Ranked) = .empty;
        var tasks = self.config.tasks.iterator();
        while (tasks.next()) |entry| {
            const name = entry.key_ptr.*;
            if (!self.fits(name, entry.value_ptr)) continue;
            const distance = try self.distanceTo(name) orelse continue;
            try chosen.append(self.arena, .{ .name = name, .value = -distance });
        }
        std.mem.sort(Ranked, chosen.items, {}, Ranked.isFirst);

        const given = self.given;
        inline for (.{ "recent", "frequent" }, .{ Sort.recent, Sort.freq }) |option, sort| {
            if (given.number(option)) |count| {
                try self.rank(chosen.items, sort, records);
                dropNulls(&chosen);
                chosen.items.len = @min(chosen.items.len, count);
            }
        }
        if (given.number("slow")) |limit_ms| {
            var kept: usize = 0;
            for (chosen.items) |task| {
                const times = try self.timesOf(task.name, records) orelse continue;
                if (times.avg_ms < limit_ms) continue;
                chosen.items[kept] = task;
                kept += 1;
            }
            chosen.items.len = kept;
        }
        if (given.choice(Sort, "sort")) |sort| try self.rank(chosen.items, sort, records);

        const names = try self.arena.alloc(Text, chosen.items.len);
        for (names, chosen.items) |*name, task| name.* = task.name;
        return names;
    }

    fn dropNulls(ranked: *std.ArrayList(Ranked)) void {
        const end = for (ranked.items, 0..) |task, index| {
            if (task.value == null) break index;
        } else return;
        ranked.items.len = end;
    }

    /// Whether the options ask for the task, apart from the pattern.
    fn fits(self: *const List, name: Text, task: *const types.Task) bool {
        const given = self.given;
        if (task.internal and !given.has("all")) return false;
        if (given.text("tags")) |tags| {
            var wanted = std.mem.splitScalar(u8, tags, ',');
            while (wanted.next()) |tag| if (!hasTag(task, tag)) return false;
        }
        if (given.text("exclude-tags")) |tags| {
            var unwanted = std.mem.splitScalar(u8, tags, ',');
            while (unwanted.next()) |tag| if (hasTag(task, tag)) return false;
        }
        if (given.text("group")) |group| {
            const rest = std.mem.cutPrefix(u8, name, group) orelse return false;
            if (!std.mem.startsWith(u8, rest, ".")) return false;
        }
        const part = given.text("search") orelse return true;
        const description = if (task.description) |text| text.getShort() else "";
        return for ([_]Text{ name, description, task.cmd }) |text| {
            if (std.mem.find(u8, text, part) != null) break true;
        } else false;
    }

    fn hasTag(task: *const types.Task, name: Text) bool {
        const wanted = std.mem.trim(u8, name, " \t");
        return for (task.tags) |tag| {
            if (std.mem.eql(u8, tag, wanted)) break true;
        } else false;
    }

    /// How far a name is from the pattern, or null if it does not fit.
    fn distanceTo(self: *const List, name: Text) !?i64 {
        const pattern = self.given.word(0) orelse return 0;
        if (!self.given.has("fuzzy")) {
            return if (std.mem.find(u8, name, pattern) == null) null else 0;
        }
        const distance = try levenshtein.distance(self.arena, pattern, name);
        return if (distance <= distance_max) @intCast(distance) else null;
    }

    fn rank(self: *const List, tasks: []Ranked, sort: Sort, records: []const Record) !void {
        for (tasks) |*task| task.value = switch (sort) {
            .name, .freq, .recent => null,
            .priority => self.config.tasks.getPtr(task.name).?.priority,
            .time => if (try self.timesOf(task.name, records)) |times|
                std.math.lossyCast(i64, times.avg_ms)
            else
                null,
        };
        if (sort == .freq or sort == .recent) rankByRuns(tasks, sort, records);
        std.mem.sort(Ranked, tasks, {}, Ranked.isFirst);
    }

    fn rankByRuns(tasks: []Ranked, sort: Sort, records: []const Record) void {
        var place: i64 = 0;
        var index = records.len;
        while (index > 0) {
            index -= 1;
            // The one that ran last is the first
            var names = records[index].tasks();
            while (names.next()) |name| : (place -= 1) {
                const task = for (tasks) |*task| {
                    if (std.mem.eql(u8, task.name, name)) break task;
                } else continue;
                if (sort == .freq) {
                    task.value = (task.value orelse 0) + 1;
                } else if (task.value == null) {
                    task.value = place;
                }
            }
        }
    }

    fn timesOf(
        self: *const List,
        name: Text,
        records: []const Record,
    ) !?Times {
        return Times.of(self.arena, records, name);
    }

    // ---- what of them --------------------------------------------------------------------------

    fn writeJson(self: *const List, names: Texts, records: []const Record) !u8 {
        const Task = struct {
            name: Text,
            cmd: Text,
            description: ?Text,
            internal: bool,
            silent: bool,
            priority: i32,
            source_file: ?Text,
            aliases: Texts,
            tags: Texts,
            deps_count: usize,
            estimate: ?Times,
            /// For `--status`.
            is_done: ?bool,
        };
        const tasks = try self.arena.alloc(Task, names.len);
        for (tasks, names) |*row, name| {
            const task = self.config.tasks.getPtr(name).?;
            row.* = .{
                .name = name,
                .cmd = task.cmd,
                .description = if (task.description) |text| text.getShort() else null,
                .internal = task.internal,
                .silent = task.silent,
                .priority = task.priority,
                .source_file = task.source_file,
                .aliases = task.aliases,
                .tags = task.tags,
                .deps_count = task.deps.len,
                .estimate = try self.timesOf(name, records),
                .is_done = if (self.given.has("status")) self.isDone(task) else null,
            };
        }
        const Workflow = struct { name: Text, description: ?Text, stages: usize };
        const workflow_names = try self.workflowNames();
        const workflows = try self.arena.alloc(Workflow, workflow_names.len);
        for (workflows, workflow_names) |*row, name| {
            const workflow = self.config.workflows.getPtr(name).?;
            row.* = .{
                .name = name,
                .description = workflow.description,
                .stages = workflow.stages.len,
            };
        }
        const document = .{ .tasks = tasks, .workflows = workflows };
        try self.w.print("{f}\n", .{std.json.fmt(document, .{})});
        return 0;
    }

    fn workflowNames(self: *const List) error{OutOfMemory}!Texts {
        const all = try stdx.sortedKeys(self.arena, &self.config.workflows);
        const pattern = self.given.word(0) orelse return all;
        var names: std.ArrayList(Text) = .empty;
        for (all) |name| {
            if (std.mem.find(u8, name, pattern) != null) try names.append(self.arena, name);
        }
        return names.items;
    }

    fn writeWorkflows(self: *const List) !void {
        const names = try self.workflowNames();
        if (names.len == 0) return;
        try self.w.writeByte('\n');
        try color.printHeader(self.w, self.use_color, "Workflows:", .{});
        for (names) |name| {
            const workflow = self.config.workflows.getPtr(name).?;
            try self.w.writeAll("  ");
            try color.printInfo(self.w, self.use_color, "{f}", .{columns.pad(name, 20)});
            if (workflow.description) |text| try self.dim(" {s}", .{text});
            try self.dim(" ({f})\n", .{columns.counted(workflow.stages.len, "stage")});
        }
    }

    fn writeByTags(self: *const List, names: Texts, records: []const Record) !void {
        try color.printHeader(self.w, self.use_color, "Tasks (grouped by tags):", .{});
        var tags: std.StringHashMapUnmanaged(void) = .empty;
        var is_any_untagged = false;
        for (names) |name| {
            const task = self.config.tasks.getPtr(name).?;
            for (task.tags) |tag| try tags.put(self.arena, tag, {});
            if (task.tags.len == 0) is_any_untagged = true;
        }
        for (try stdx.sortedKeys(self.arena, &tags)) |tag| {
            try self.dim("\n  [{s}]\n", .{tag});
            for (names) |name| {
                if (!hasTag(self.config.tasks.getPtr(name).?, tag)) continue;
                try self.writeTask(name, records, "    ");
            }
        }
        if (!is_any_untagged) return;
        try self.dim("\n  [untagged]\n", .{});
        for (names) |name| {
            if (self.config.tasks.getPtr(name).?.tags.len > 0) continue;
            try self.writeTask(name, records, "    ");
        }
    }

    /// What the tasks of a group have in common.
    fn writeGroup(self: *const List, name: Text) !void {
        const group = self.config.group_configs.getPtr(name) orelse return;
        try self.w.writeAll("  ");
        try color.printInfo(self.w, self.use_color, "{f}", .{columns.pad(name, 20)});
        try self.dim(" (group)", .{});
        if (group.cwd) |cwd| try self.dim("  cwd: {s}", .{cwd});
        if (group.timeout_ms) |ms| try self.dim("  timeout: {d}s", .{ms / 1000});
        const variables = columns.counted(group.env.len, "variable");
        if (variables.count > 0) try self.dim("  env: {f}", .{variables});
        try self.w.writeByte('\n');
    }

    fn writeTask(self: *const List, name: Text, records: []const Record, indent: Text) !void {
        const w = self.w;
        const task = self.config.tasks.getPtr(name).?;
        try w.writeAll(indent);
        if (self.given.has("status")) {
            const is_done = self.isDone(task);
            if (is_done == null) {
                try self.dim("? ", .{});
            } else if (is_done.?) {
                try color.printSuccess(w, self.use_color, "", .{});
            } else {
                try color.printError(w, self.use_color, "", .{});
            }
        }
        return self.writeRest(name, task, records);
    }

    fn writeRest(
        self: *const List,
        name: Text,
        task: *const types.Task,
        records: []const Record,
    ) !void {
        const short = self.shortest(name);
        if (short.len < name.len) try self.dim("[{s}] ", .{short});
        var notes: Io.Writer.Allocating = .init(self.arena);
        try self.writeNotes(&notes.writer, name, task, records);
        if (notes.written().len == 0) {
            try color.printInfo(self.w, self.use_color, "{s}", .{name});
        } else {
            try color.printInfo(self.w, self.use_color, "{f}", .{columns.pad(name, 20)});
            try self.dim("{s}", .{notes.written()});
        }
        try self.w.writeByte('\n');
        if (self.settings.is_verbose) try self.writeDetails(task);
    }

    /// The shortest beginning of a name that `zr run` takes for it: no other task has it, nor one
    /// of its aliases.
    fn shortest(self: *const List, name: Text) Text {
        var shared_len: usize = 0;
        var others = self.config.tasks.iterator();
        while (others.next()) |other| {
            if (std.mem.eql(u8, other.key_ptr.*, name)) continue;
            shared_len = @max(shared_len, sharedLen(name, other.key_ptr.*));
            const aliases = other.value_ptr.aliases;
            for (aliases) |alias| shared_len = @max(shared_len, sharedLen(name, alias));
        }
        var end = @min(name.len, shared_len + 1);
        // Not in the middle of a letter such as 가, which has three bytes.
        while (end < name.len and name[end] & 0xc0 == 0x80) end += 1;
        return name[0..end];
    }

    /// How many bytes at the beginning are the same.
    fn sharedLen(a: Text, b: Text) usize {
        return std.mem.findDiff(u8, a, b) orelse a.len;
    }

    /// What stands behind the name.
    fn writeNotes(
        self: *const List,
        w: *Io.Writer,
        name: Text,
        task: *const types.Task,
        records: []const Record,
    ) !void {
        const given = self.given;
        if (given.has("source")) if (task.source_file) |path| try w.print(" [{s}]", .{path});
        if (task.task_params.len > 0) {
            try w.writeAll(" (");
            try writeParams(w, task.task_params);
            try w.writeByte(')');
        }
        if (task.description) |text| try w.print(" {s}", .{text.getShort()});
        for (task.aliases, 0..) |alias, index| {
            try w.print("{s}{s}", .{ if (index == 0) " [aliases: " else ", ", alias });
        }
        if (task.aliases.len > 0) try w.writeByte(']');
        if (task.inherited) try w.writeAll(" (inherited)");
        if (task.internal) try w.writeAll(" (internal)");
        if (task.priority != 0) try w.print(" [p:{d}]", .{task.priority});
        if (try self.timesOf(name, records)) |times| {
            try w.print("  [{f}]", .{times});
        }
        if (given.has("show-cache") and try self.isCached(task)) try w.writeAll("  [cached]");
        if (given.has("last-run-tags")) {
            var tags = std.mem.tokenizeScalar(u8, lastTags(name, records), ',');
            while (tags.next()) |tag| try w.print(" +{s}", .{tag});
        }
    }

    fn writeParams(w: *Io.Writer, params: []const types.TaskParam) !void {
        for (params, 0..) |param, index| {
            if (index > 0) try w.writeAll(", ");
            try w.writeAll(param.name);
            if (param.default) |default| try w.print("={s}", .{default});
        }
    }

    /// Those that `--add-tag` gave the last run of the task.
    fn lastTags(name: Text, records: []const Record) Text {
        var index = records.len;
        while (index > 0) {
            index -= 1;
            var tasks = records[index].tasks();
            while (tasks.next()) |task| {
                if (std.mem.eql(u8, task, name)) return records[index].runtime_tags;
            }
        }
        return "";
    }

    /// For `--verbose`: more lines below the one of the task.
    fn writeDetails(self: *const List, task: *const types.Task) !void {
        const w = self.w;
        const examples = task.examples orelse &.{};
        const outputs = if (task.outputs) |*map| try stdx.sortedKeys(self.arena, map) else &.{};
        const others_count =
            task.deps_serial.len + task.deps_if.len + task.deps_optional.len;
        if (task.task_params.len + examples.len + task.deps.len + others_count + outputs.len == 0) {
            return;
        }
        try w.writeByte('\n');
        if (task.task_params.len > 0) {
            try self.dim("      Params: ", .{});
            try writeParams(w, task.task_params);
            try w.writeByte('\n');
        }
        try self.writeSome("Examples", examples, 1, 0);
        try self.writeSome("Depends on", task.deps, 3, others_count);
        try self.writeSome("Outputs", outputs, 2, 0);
    }

    /// The first ones of `texts`, and how many more there are, with `others_count` that are not
    /// among them.
    fn writeSome(
        self: *const List,
        title: Text,
        texts: Texts,
        count_max: usize,
        others_count: usize,
    ) !void {
        if (texts.len + others_count == 0) return;
        try self.dim("      {s}: ", .{title});
        const shown = texts[0..@min(texts.len, count_max)];
        for (shown, 0..) |text, index| {
            if (index > 0) try self.w.writeAll(", ");
            try self.w.writeAll(text);
        }
        const more_count = texts.len - shown.len + others_count;
        if (more_count > 0) try self.dim(" (+{d} more)", .{more_count});
        try self.w.writeByte('\n');
    }

    /// Whether there is a result of the task for its sources as they are now.
    fn isCached(self: *const List, task: *const types.Task) error{OutOfMemory}!bool {
        if (!task.cache or !self.config.cache.enabled) return false;
        const context = try self.contextOf(task);
        var problem: task_env.Problem = .{};
        const variables = context.variables(self.io, self.arena, &problem) catch |err|
            switch (err) {
                error.OutOfMemory => |e| return e,
                error.CircularReference => return false,
            };
        const request = try context.cacheRequest(self.io, self.arena, &variables);
        return cache.hasResult(self.io, self.arena, request) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => false,
        };
    }

    fn contextOf(self: *const List, task: *const types.Task) error{OutOfMemory}!TaskContext {
        const folder = common.folderOf(self.settings.config_path);
        return .withDefaults(self.arena, self.config, task, folder);
    }

    /// The variables of the task, for `--show-env`.
    fn writeEnv(self: *const List, names: Texts, ew: *Io.Writer) !u8 {
        if (names.len == 0) {
            const text = "No tasks found to show environment for\n\n" ++
                "  Hint: Use filters to select a specific task\n";
            try color.printError(ew, self.use_color, text, .{});
            return 1;
        }
        if (names.len > 1) {
            try self.dim("\nHint: --show-env works best with a single task.\n" ++
                "      Use filters to narrow down to one task, or use " ++
                "'zr run <task> --show-env'\n", .{});
            return 0;
        }
        const command: env_cmd.Command = .of(self.io, self.gpa, self.settings, self.w, ew);
        const context =
            try env_cmd.contextOf(command, self.arena, self.config, names[0]) orelse return 1;
        try self.w.writeByte('\n');
        return @intFromBool(!try env_cmd.printTask(command, self.arena, &context, false));
    }

    fn dim(self: *const List, comptime format: Text, args: anytype) !void {
        try color.printDim(self.w, self.use_color, format, args);
    }
};
