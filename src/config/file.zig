//! What a zr.toml may hold: a struct for each table and a field for each key. sigil fills them in
//! and refuses a key that has no field here, with its place in the file. `parser.zig` makes the
//! configuration of zr from them.

const std = @import("std");
const sigil = @import("sigil");
const removed = @import("removed_settings.zig");
const types = @import("types.zig");
const values = @import("file_values.zig");

const Backoff = values.Backoff;
const Codes = values.Codes;
const Context = values.Context;
const Duration = values.Duration;
const Matrix = values.Matrix;
const Pairs = values.Pairs;
const Variables = values.Variables;
const ParseError = values.ParseError;
const Scalar = values.Scalar;
const Value = values.Value;

const Text = []const u8;
const Texts = [][]const u8;

/// The tables of a file, with their names, in the order of the file.
pub fn Tables(comptime T: type) type {
    return std.array_hash_map.String(T);
}

/// A whole file.
pub const Document = Without(&removed.of_file, File);

pub const File = struct {
    include: Texts = &.{},
    load_dotenv: bool = true,
    imports: struct { files: Texts = &.{} } = .{},
    cache: Without(&removed.of_cache, types.CacheConfig) = .{ .table = .{} },
    settings: types.ProjectSettings = .{},
    vars: Tables(values.Var) = .empty,
    workspace: ?Workspace = null,
    concurrency_groups: Tables(struct { max_workers: ?u32 = null }) = .empty,
    profiles: Tables(Profile) = .empty,
    workflows: Tables(Workflow) = .empty,
    templates: Tables(Without(&removed.of_task, Template)) = .empty,
    mixins: Tables(Mixin) = .empty,
    tasks: Named(Task) = .{},
};

pub const Workspace = struct {
    members: Texts = &.{},
    ignore: Texts = &.{},
    dependencies: Texts = &.{},
    shared_tasks: Named(Task) = .{},
};

pub const Profile = struct {
    description: ?Text = null,
    env: Variables = .{},
    vars: Pairs = .{},
    tasks: Named(Override) = .{},

    pub const Override = struct {
        cmd: ?Text = null,
        cwd: ?Text = null,
        env: Variables = .{},

        const tables = [_]Text{"env"};
    };
};

pub const Workflow = struct {
    description: ?Text = null,
    retry_budget: ?u32 = null,
    /// For a workflow of one stage, or for the first one.
    tasks: []values.StageTask = &.{},
    stages: []Stage = &.{},
    matrix: Matrix = .{},

    pub const Stage = struct {
        name: ?Text = null,
        tasks: []const values.StageTask = &.{},
        parallel: bool = true,
        fail_fast: bool = false,
        condition: ?Text = null,
        approval: bool = false,
        on_failure: ?Text = null,
    };
};

pub const Template = struct {
    cmd: Text,
    cwd: ?Text = null,
    description: ?Text = null,
    condition: ?Text = null,
    timeout: ?Duration = null,
    timeout_ms: ?u64 = null,
    allow_failure: bool = false,
    deps: Texts = &.{},
    deps_serial: Texts = &.{},
    env: Variables = .{},
    retry: Retry = .{},
    max_concurrent: u32 = 0,
    cache: bool = false,
    params: Texts = &.{},
};

pub const Mixin = struct {
    env: Variables = .{},
    cmd: ?Text = null,
    cwd: ?Text = null,
    description: ?Text = null,
    deps: Texts = &.{},
    deps_serial: Texts = &.{},
    deps_optional: Texts = &.{},
    deps_if: []types.ConditionalDep = &.{},
    tags: Texts = &.{},
    timeout: ?Duration = null,
    timeout_ms: ?u64 = null,
    retry: @This().Retry = .{},
    hooks: []Hook = &.{},
    template: ?Text = null,
    mixins: Texts = &.{},

    const Retry = struct {
        max: u32 = 0,
        delay: ?Duration = null,
        delay_ms: ?u64 = null,
        backoff: Backoff = .{},
        backoff_multiplier: ?f64 = null,
        jitter: bool = false,
        max_backoff: ?Duration = null,
        max_backoff_ms: ?u64 = null,
    };
};

pub const Task = struct {
    cmd: Text = "",
    cwd: ?Text = null,
    description: ?values.Description = null,
    examples: ?Texts = null,
    outputs: Pairs = .{},
    see_also: ?Texts = null,
    deps: Texts = &.{},
    deps_serial: Texts = &.{},
    deps_if: []types.ConditionalDep = &.{},
    deps_optional: Texts = &.{},
    env: Variables = .{},
    env_file: values.OneOrMore = .{},
    required_env: Texts = &.{},
    secrets: Texts = &.{},
    redact: Texts = &.{},
    share_output: bool = false,
    timeout: ?Duration = null,
    timeout_ms: ?u64 = null,
    allow_failure: bool = false,
    retry: Retry = .{},
    retry_max: ?u32 = null,
    retry_delay_ms: ?u64 = null,
    retry_backoff: ?Backoff = null,
    retry_backoff_multiplier: ?f64 = null,
    retry_jitter: ?bool = null,
    max_backoff_ms: ?u64 = null,
    retry_on_codes: ?Codes = null,
    retry_on_patterns: ?Texts = null,
    condition: ?Text = null,
    skip_if: ?Text = null,
    output_if: ?Text = null,
    max_concurrent: u32 = 0,
    concurrency_group: ?Text = null,
    priority: i32 = 0,
    cache: bool = false,
    sources: Texts = &.{},
    /// Another name of `sources`.
    inputs: Texts = &.{},
    generates: Texts = &.{},
    matrix: Matrix = .{},
    tags: Texts = &.{},
    aliases: Texts = &.{},
    silent: bool = false,
    internal: bool = false,
    watch: ?Without(&removed.of_watch, Watch) = null,
    hooks: []Hook = &.{},
    template: ?Text = null,
    params: values.Params = .{},
    /// Another name of `params` with an array.
    task_params: []values.Params.Param = &.{},
    mixins: Texts = &.{},
    output_file: ?Text = null,
    output_mode: ?values.OneOf(types.OutputMode) = null,
    notify: bool = false,
    notify_on: values.OneOf(types.NotifyOn) = .{ .is = .always },
    notify_title: ?Text = null,
    input_prompt: []Prompt = &.{},
    confirm: values.Confirm = .{},
    confirm_if: ?Text = null,

    const tables = [_]Text{
        "description", "env", "matrix", "outputs", "params", "retry", "watch",
    };
};

pub const Retry = struct {
    max: u32 = 0,
    delay: ?Duration = null,
    delay_ms: ?u64 = null,
    backoff: Backoff = .{},
    backoff_multiplier: ?f64 = null,
    jitter: bool = false,
    max_backoff: ?Duration = null,
    max_backoff_ms: ?u64 = null,
    on_codes: Codes = .{},
    on_patterns: Texts = &.{},
};

pub const Watch = struct {
    debounce: ?Duration = null,
    debounce_ms: ?u64 = null,
    patterns: Texts = &.{},
    exclude_patterns: Texts = &.{},
};

pub const Hook = struct {
    cmd: Text,
    point: values.OneOf(types.HookPoint),
    failure_strategy: values.OneOf(types.HookFailureStrategy) = .{ .is = .continue_task },
    working_dir: ?Text = null,
    env: Variables = .{},
};

pub const Prompt = struct {
    name: Text,
    prompt: Text = "",
    default: ?Scalar = null,
    type: values.OneOf(enum { string, number, bool, secret }) = .{ .is = .string },
    choices: []Scalar = &.{},
    description: ?Text = null,
    secret: bool = false,
};

/// Tables with dots in their names: `[tasks.build.linux]` is the task "build.linux". In TOML it is
/// a table in the table "build", which may be a task too.
pub fn Named(comptime T: type) type {
    return struct {
        items: []Item = &.{},

        const Items = @This();
        /// For `schema.zig`.
        pub const Each = T;
        pub const Item = struct { name: Text, table: T };

        /// A table, and the ones in it that are no setting of `T`.
        const Node = struct {
            own: ?T,
            below: Tables(Node),

            pub fn sigilParse(context: *Context, value: Value) ParseError!Node {
                const map = try values.tableOf(context, value);
                try removed.refuse(context, map, &removed.of_task);
                var own = try context.tree.new_map(map.count);
                var below = try context.tree.new_map(map.count);
                for (map.items()) |entry| {
                    const is_below = entry.value == .map and !isTableOf(entry.key);
                    const part = if (is_below) &below else &own;
                    part.put(entry.key, entry.value) catch unreachable; // proof: each once
                }
                const has_own = own.count > 0 or below.count == 0;
                return .{
                    .own = if (has_own) try values.read(T, context, .{ .map = own }) else null,
                    .below = try values.read(Tables(Node), context, .{ .map = below }),
                };
            }

            pub const sigilStringify = values.neverWritten(Node);
        };

        fn isTableOf(key: Text) bool {
            for (T.tables) |name| {
                if (std.mem.eql(u8, name, key)) return true;
            }
            return false;
        }

        pub fn sigilParse(context: *Context, value: Value) ParseError!Items {
            const nodes = try values.read(Tables(Node), context, value);
            var items: std.ArrayList(Item) = .empty;
            try collect(context.tree.arena.allocator(), &items, "", &nodes);
            return .{ .items = items.items };
        }

        fn collect(
            arena: std.mem.Allocator,
            items: *std.ArrayList(Item),
            prefix: Text,
            nodes: *const Tables(Node),
        ) error{OutOfMemory}!void {
            for (nodes.keys(), nodes.values()) |key, *node| {
                const name = try std.mem.concat(arena, u8, &.{ prefix, key });
                if (node.own) |own| try items.append(arena, .{ .name = name, .table = own });
                const below = try std.mem.concat(arena, u8, &.{ name, "." });
                try collect(arena, items, below, &node.below);
            }
        }

        pub const sigilStringify = values.neverWritten(Items);
    };
}

/// `T`, with a message of its own for keys that older versions had.
fn Without(comptime keys: []const Text, comptime T: type) type {
    return struct {
        table: T,

        const Checked = @This();
        /// For `schema.zig`.
        pub const Table = T;

        pub fn sigilParse(context: *Context, value: Value) ParseError!Checked {
            try removed.refuse(context, try values.tableOf(context, value), keys);
            return .{ .table = try values.read(T, context, value) };
        }

        pub const sigilStringify = values.neverWritten(Checked);
    };
}
