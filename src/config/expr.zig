const std = @import("std");
const environ = @import("../util/environ.zig");
const fs_util = @import("../util/fs_util.zig");
const subprocess = @import("../util/subprocess.zig");
const builtin = @import("builtin");
const semver_util = @import("../util/semver.zig");
const expr_diagnostics = @import("expr_diagnostics.zig");

pub const EvalError = error{ OutOfMemory, InvalidExpression };
pub const DiagContext = expr_diagnostics.DiagContext;
pub const StackFrame = expr_diagnostics.StackFrame;
pub const DiagnosticError = expr_diagnostics.DiagnosticError;

/// Runtime execution state for tasks and stages.
/// Used to evaluate expressions like stages['name'].success or tasks['name'].duration.
pub const RuntimeState = struct {
    /// Results from completed tasks (task_name -> TaskState).
    tasks: std.StringHashMap(TaskState),
    /// Results from completed workflow stages (stage_name -> StageState).
    stages: std.StringHashMap(StageState),

    pub const TaskState = struct {
        success: bool,
        duration_ms: u64,
    };

    pub const StageState = struct {
        success: bool,
    };

    pub fn init(allocator: std.mem.Allocator) RuntimeState {
        return .{
            .tasks = std.StringHashMap(TaskState).init(allocator),
            .stages = std.StringHashMap(StageState).init(allocator),
        };
    }

    pub fn deinit(self: *RuntimeState) void {
        self.tasks.deinit();
        self.stages.deinit();
    }
};

const ExprContext = struct {
    allocator: std.mem.Allocator,
    task_env: ?[]const [2][]const u8,
    runtime_state: ?*const RuntimeState,
    diag: ?*DiagContext,
    task_params: ?*std.StringHashMap([]const u8),
    task_tags: ?[]const []const u8,
    /// When true, an expression that matches no known pattern is a syntax
    /// error rather than the runtime fail-open default. Only set by
    /// `checkExpressionSyntax` (static validation, e.g. `zr validate`).
    strict: bool = false,
};

/// Evaluate a condition expression string.
/// `task_env` contains per-task env overrides (checked first before process env).
/// `runtime_state` contains task/stage execution results for runtime references.
/// Returns true if the condition passes (task should run), false if skipped.
/// On parse error or unknown expression, returns true (fail-open: run the task).
pub fn evalCondition(
    io: std.Io,
    allocator: std.mem.Allocator,
    expr: []const u8,
    task_env: ?[]const [2][]const u8,
) EvalError!bool {
    return evalConditionWithDiag(io, allocator, expr, task_env, null, null);
}

/// Evaluate a condition with optional runtime state (legacy, no diagnostics).
pub fn evalConditionWithState(
    io: std.Io,
    allocator: std.mem.Allocator,
    expr: []const u8,
    task_env: ?[]const [2][]const u8,
    runtime_state: ?*const RuntimeState,
) EvalError!bool {
    return evalConditionWithDiag(io, allocator, expr, task_env, runtime_state, null);
}

/// Evaluate a condition with optional diagnostic context.
/// If `diag` is provided, stack traces will be collected for error reporting.
pub fn evalConditionWithDiag(
    io: std.Io,
    allocator: std.mem.Allocator,
    expr: []const u8,
    task_env: ?[]const [2][]const u8,
    runtime_state: ?*const RuntimeState,
    diag: ?*DiagContext,
) EvalError!bool {
    const ctx = ExprContext{
        .allocator = allocator,
        .task_env = task_env,
        .runtime_state = runtime_state,
        .diag = diag,
        .task_params = null,
        .task_tags = null,
    };
    return evalOr(io, &ctx, expr) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidExpression => return true, // fail-open
    };
}

/// Validate expression syntax without the fail-open behavior of `evalConditionWithDiag`.
/// `evalConditionWithDiag` treats `error.InvalidExpression` as "condition passes" so that
/// runtime task execution never blocks on a malformed condition. Static validators (e.g.
/// `zr validate`) need the opposite: they must surface parse errors to the caller so they
/// can be reported. This function calls the same parser but propagates the error instead
/// of swallowing it.
pub fn checkExpressionSyntax(
    io: std.Io,
    allocator: std.mem.Allocator,
    expr: []const u8,
    diag: ?*DiagContext,
) EvalError!void {
    const ctx = ExprContext{
        .allocator = allocator,
        .task_env = null,
        .runtime_state = null,
        .diag = diag,
        .task_params = null,
        .task_tags = null,
        .strict = true,
    };
    _ = try evalOr(io, &ctx, expr);
}

/// Evaluate a conditional dependency expression with full context.
/// This is the primary entry point for evaluating deps_if conditions in the scheduler.
/// Supports params.param_name, has_tag('tag'), and all other expression features.
pub fn evalConditionalDep(
    io: std.Io,
    allocator: std.mem.Allocator,
    expr: []const u8,
    task_env: ?[]const [2][]const u8,
    task_params: ?[]const [2][]const u8,
    task_tags: ?[]const []const u8,
) EvalError!bool {
    // Convert params array to HashMap for faster lookup
    var params_map: ?std.StringHashMap([]const u8) = null;
    if (task_params) |params_arr| {
        var map = std.StringHashMap([]const u8).init(allocator);
        for (params_arr) |kv| {
            try map.put(kv[0], kv[1]);
        }
        params_map = map;
    }
    defer if (params_map) |*map| map.deinit();

    const ctx = ExprContext{
        .allocator = allocator,
        .task_env = task_env,
        .runtime_state = null,
        .diag = null,
        .task_params = if (params_map) |*map| map else null,
        .task_tags = task_tags,
    };
    return evalOr(io, &ctx, expr) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidExpression => return true, // fail-open
    };
}

/// Parse OR expression (lowest precedence)
fn evalOr(io: std.Io, ctx: *const ExprContext, expr: []const u8) !bool {
    const trimmed = std.mem.trim(u8, expr, " \t\r\n");

    if (ctx.diag) |diag| {
        try diag.push(.{ .expr = trimmed, .expr_type = "OR" });
        defer diag.pop();
    }

    // Find || operator (must scan for it outside of quotes/parens)
    if (std.mem.indexOf(u8, trimmed, "||")) |pos| {
        const left = trimmed[0..pos];
        const right = trimmed[pos + 2 ..];
        const left_val = try evalAnd(io, ctx, left);
        if (left_val) return true; // Short-circuit
        return evalAnd(io, ctx, right);
    }

    return evalAnd(io, ctx, trimmed);
}

/// Parse AND expression
fn evalAnd(io: std.Io, ctx: *const ExprContext, expr: []const u8) !bool {
    const trimmed = std.mem.trim(u8, expr, " \t\r\n");

    if (ctx.diag) |diag| {
        try diag.push(.{ .expr = trimmed, .expr_type = "AND" });
        defer diag.pop();
    }

    // Find && operator
    if (std.mem.indexOf(u8, trimmed, "&&")) |pos| {
        const left = trimmed[0..pos];
        const right = trimmed[pos + 2 ..];
        const left_val = try evalPrimary(io, ctx, left);
        if (!left_val) return false; // Short-circuit
        return evalPrimary(io, ctx, right);
    }

    return evalPrimary(io, ctx, trimmed);
}

/// Parse primary expression (literals, function calls, env vars, platform checks)
fn evalPrimary(io: std.Io, ctx: *const ExprContext, expr: []const u8) !bool {
    const trimmed = std.mem.trim(u8, expr, " \t\r\n");

    // Negation operator: !(expr)
    if (trimmed.len > 0 and trimmed[0] == '!') {
        const rest = std.mem.trim(u8, trimmed[1..], " \t");
        // Handle parentheses: !(expr) should strip outer parens
        if (rest.len >= 2 and rest[0] == '(' and rest[rest.len - 1] == ')') {
            const negated = try evalPrimary(io, ctx, rest[1 .. rest.len - 1]);
            return !negated;
        } else {
            const negated = try evalPrimary(io, ctx, rest);
            return !negated;
        }
    }

    // Literal booleans
    if (std.mem.eql(u8, trimmed, "true")) return true;
    if (std.mem.eql(u8, trimmed, "false")) return false;

    // Platform check: platform == "linux"
    if (std.mem.startsWith(u8, trimmed, "platform")) {
        return evalPlatformCheck(ctx, trimmed);
    }

    // Arch check: arch == "x86_64"
    if (std.mem.startsWith(u8, trimmed, "arch")) {
        return evalArchCheck(ctx, trimmed);
    }

    // File functions
    if (std.mem.startsWith(u8, trimmed, "file.exists(")) {
        return evalFileExists(io, ctx, trimmed);
    }
    if (std.mem.startsWith(u8, trimmed, "file.changed(")) {
        return evalFileChanged(io, ctx, trimmed);
    }
    if (std.mem.startsWith(u8, trimmed, "file.newer(")) {
        return evalFileNewer(io, ctx, trimmed);
    }
    if (std.mem.startsWith(u8, trimmed, "file.hash(")) {
        return evalFileHash(io, ctx, trimmed);
    }

    // Shell command execution
    if (std.mem.startsWith(u8, trimmed, "shell(")) {
        return evalShell(io, ctx, trimmed);
    }

    // Semver comparison
    if (std.mem.startsWith(u8, trimmed, "semver.gte(")) {
        return evalSemverGte(ctx, trimmed);
    }

    // Git predicates
    if (std.mem.startsWith(u8, trimmed, "git.branch")) {
        return evalGitBranch(io, ctx, trimmed);
    }
    if (std.mem.startsWith(u8, trimmed, "git.tag")) {
        return evalGitTag(io, ctx, trimmed);
    }
    if (std.mem.eql(u8, trimmed, "git.dirty")) {
        return evalGitDirty(io, ctx);
    }

    // Environment variable check
    if (std.mem.startsWith(u8, trimmed, "env.")) {
        return evalEnvCheck(ctx, trimmed);
    }

    // Parameter check: params.param_name [operator "value"]
    if (std.mem.startsWith(u8, trimmed, "params.")) {
        return evalParamCheck(ctx, trimmed);
    }

    // Tag-based condition: has_tag('tag-name')
    if (std.mem.startsWith(u8, trimmed, "has_tag(")) {
        return evalHasTag(ctx, trimmed);
    }

    // Runtime state references: stages['name'].success
    if (std.mem.startsWith(u8, trimmed, "stages[")) {
        return evalStageRef(ctx, trimmed);
    }

    // Runtime state references: tasks['name'].duration
    if (std.mem.startsWith(u8, trimmed, "tasks[")) {
        return evalTaskRef(ctx, trimmed);
    }

    // Unknown expression: fail-open at runtime, but a syntax error under
    // strict (static) validation — see `ExprContext.strict`.
    if (ctx.strict) return error.InvalidExpression;
    return true;
}

/// Evaluate platform == "linux" | "darwin" | "windows"
fn evalPlatformCheck(ctx: *const ExprContext, expr: []const u8) !bool {
    if (ctx.diag) |diag| {
        try diag.push(.{ .expr = expr, .expr_type = "platform" });
        defer diag.pop();
    }

    const after_platform = std.mem.trim(u8, expr["platform".len..], " \t");

    const current_os = switch (builtin.os.tag) {
        .linux => "linux",
        .macos => "darwin",
        .windows => "windows",
        else => "unknown",
    };

    // Boolean property form: platform.is_linux | platform.is_macos | platform.is_windows
    if (std.mem.eql(u8, after_platform, ".is_linux")) return std.mem.eql(u8, current_os, "linux");
    if (std.mem.eql(u8, after_platform, ".is_macos")) return std.mem.eql(u8, current_os, "darwin");
    if (std.mem.eql(u8, after_platform, ".is_windows")) return std.mem.eql(u8, current_os, "windows");

    if (!std.mem.startsWith(u8, after_platform, "==")) {
        return error.InvalidExpression;
    }

    const rhs_raw = std.mem.trim(u8, after_platform["==".len..], " \t");
    const rhs = stripQuotes(rhs_raw);

    return std.mem.eql(u8, current_os, rhs);
}

/// Evaluate arch == "x86_64" | "aarch64"
fn evalArchCheck(ctx: *const ExprContext, expr: []const u8) !bool {
    if (ctx.diag) |diag| {
        try diag.push(.{ .expr = expr, .expr_type = "arch" });
        defer diag.pop();
    }

    const after_arch = std.mem.trim(u8, expr["arch".len..], " \t");

    const current_arch = switch (builtin.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        else => "unknown",
    };

    // Boolean property form: arch.is_x86_64 | arch.is_aarch64
    if (std.mem.eql(u8, after_arch, ".is_x86_64")) return std.mem.eql(u8, current_arch, "x86_64");
    if (std.mem.eql(u8, after_arch, ".is_aarch64")) return std.mem.eql(u8, current_arch, "aarch64");

    if (!std.mem.startsWith(u8, after_arch, "==")) {
        return error.InvalidExpression;
    }

    const rhs_raw = std.mem.trim(u8, after_arch["==".len..], " \t");
    const rhs = stripQuotes(rhs_raw);

    return std.mem.eql(u8, current_arch, rhs);
}

/// Evaluate file.exists("path")
fn evalFileExists(io: std.Io, ctx: *const ExprContext, expr: []const u8) !bool {
    if (ctx.diag) |diag| {
        try diag.push(.{ .expr = expr, .expr_type = "file.exists" });
        defer diag.pop();
    }

    const start_paren = std.mem.indexOf(u8, expr, "(") orelse return error.InvalidExpression;
    const end_paren = std.mem.lastIndexOf(u8, expr, ")") orelse return error.InvalidExpression;

    const arg_raw = expr[start_paren + 1 .. end_paren];
    const arg = stripQuotes(std.mem.trim(u8, arg_raw, " \t"));

    // Check if file exists
    std.Io.Dir.cwd().access(io, arg, .{}) catch return false;
    return true;
}

/// Evaluate file.changed("glob") - checks git diff
fn evalFileChanged(io: std.Io, ctx: *const ExprContext, expr: []const u8) !bool {
    if (ctx.diag) |diag| {
        try diag.push(.{ .expr = expr, .expr_type = "file.changed" });
        defer diag.pop();
    }

    const start_paren = std.mem.indexOf(u8, expr, "(") orelse return error.InvalidExpression;
    const end_paren = std.mem.lastIndexOf(u8, expr, ")") orelse return error.InvalidExpression;

    const glob_raw = expr[start_paren + 1 .. end_paren];
    const glob = stripQuotes(std.mem.trim(u8, glob_raw, " \t"));

    // Execute git diff to check for changes using Child.run
    const result = subprocess.run(io, ctx.allocator, .{
        .argv = &[_][]const u8{
            "git",
            "diff",
            "--name-only",
            "HEAD",
            "--",
            glob,
        },
    }) catch return false; // Not a git repo or git not available

    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);

    // If any files match the glob pattern in the diff, return true
    return result.stdout.len > 0;
}

/// Evaluate env.VAR_NAME [operator "value"]
fn evalEnvCheck(ctx: *const ExprContext, expr: []const u8) !bool {
    if (ctx.diag) |diag| {
        try diag.push(.{ .expr = expr, .expr_type = "env" });
        defer diag.pop();
    }

    // Extract variable name: chars up to space, '=', '!', or end of string
    const after_prefix = expr["env.".len..];
    const var_name_end = blk: {
        for (after_prefix, 0..) |c, i| {
            if (c == ' ' or c == '\t' or c == '=' or c == '!') break :blk i;
        }
        break :blk after_prefix.len;
    };

    if (var_name_end == 0) {
        return error.InvalidExpression;
    }

    const var_name = after_prefix[0..var_name_end];
    const rest = std.mem.trim(u8, after_prefix[var_name_end..], " \t");

    // Look up the env value (task_env first, then process env)
    const env_value = try lookupEnv(ctx.allocator, var_name, ctx.task_env);
    defer if (env_value) |v| ctx.allocator.free(v);

    const value_str = if (env_value) |v| v else "";

    if (rest.len == 0) {
        // Truthy check: non-empty value
        return value_str.len > 0;
    }

    // Parse operator: "==" or "!="
    if (std.mem.startsWith(u8, rest, "==")) {
        const rhs_raw = std.mem.trim(u8, rest["==".len..], " \t");
        const rhs = stripQuotes(rhs_raw);
        return std.mem.eql(u8, value_str, rhs);
    }

    if (std.mem.startsWith(u8, rest, "!=")) {
        const rhs_raw = std.mem.trim(u8, rest["!=".len..], " \t");
        const rhs = stripQuotes(rhs_raw);
        return !std.mem.eql(u8, value_str, rhs);
    }

    return error.InvalidExpression;
}

/// Evaluate params.param_name [operator "value"]
fn evalParamCheck(ctx: *const ExprContext, expr: []const u8) !bool {
    if (ctx.diag) |diag| {
        try diag.push(.{ .expr = expr, .expr_type = "params" });
        defer diag.pop();
    }

    // Extract parameter name: chars up to space, '=', '!', or end of string
    const after_prefix = expr["params.".len..];
    const param_name_end = blk: {
        for (after_prefix, 0..) |c, i| {
            if (c == ' ' or c == '\t' or c == '=' or c == '!') break :blk i;
        }
        break :blk after_prefix.len;
    };

    if (param_name_end == 0) {
        return error.InvalidExpression;
    }

    const param_name = after_prefix[0..param_name_end];
    const rest = std.mem.trim(u8, after_prefix[param_name_end..], " \t");

    // Look up the parameter value
    const param_value = if (ctx.task_params) |params| params.get(param_name) else null;
    const value_str = if (param_value) |v| v else "";

    if (rest.len == 0) {
        // Truthy check: non-empty value
        return value_str.len > 0;
    }

    // Parse operator: "==" or "!="
    if (std.mem.startsWith(u8, rest, "==")) {
        const rhs_raw = std.mem.trim(u8, rest["==".len..], " \t");
        const rhs = stripQuotes(rhs_raw);
        return std.mem.eql(u8, value_str, rhs);
    }

    if (std.mem.startsWith(u8, rest, "!=")) {
        const rhs_raw = std.mem.trim(u8, rest["!=".len..], " \t");
        const rhs = stripQuotes(rhs_raw);
        return !std.mem.eql(u8, value_str, rhs);
    }

    return error.InvalidExpression;
}

/// Evaluate has_tag('tag-name') or has_tag("tag-name")
fn evalHasTag(ctx: *const ExprContext, expr: []const u8) !bool {
    if (ctx.diag) |diag| {
        try diag.push(.{ .expr = expr, .expr_type = "has_tag" });
        defer diag.pop();
    }

    const start_paren = std.mem.indexOf(u8, expr, "(") orelse return error.InvalidExpression;
    const end_paren = std.mem.lastIndexOf(u8, expr, ")") orelse return error.InvalidExpression;

    const tag_raw = expr[start_paren + 1 .. end_paren];
    const tag_name = stripQuotes(std.mem.trim(u8, tag_raw, " \t"));

    // If no tags are available, return false
    if (ctx.task_tags == null) {
        return false;
    }

    // Search for the tag in the tags array
    for (ctx.task_tags.?) |tag| {
        if (std.mem.eql(u8, tag, tag_name)) {
            return true;
        }
    }

    return false;
}

/// Evaluate file.newer("target", "source")
/// Returns true if target file is newer than source file (or directory).
/// For directories, compares against the newest file in the directory tree.
fn evalFileNewer(io: std.Io, ctx: *const ExprContext, expr: []const u8) !bool {
    if (ctx.diag) |diag| {
        try diag.push(.{ .expr = expr, .expr_type = "file.newer" });
        defer diag.pop();
    }

    const start_paren = std.mem.indexOf(u8, expr, "(") orelse return error.InvalidExpression;
    const end_paren = std.mem.lastIndexOf(u8, expr, ")") orelse return error.InvalidExpression;

    const args_raw = expr[start_paren + 1 .. end_paren];

    // Find the comma separating the two arguments
    const comma_idx = std.mem.indexOf(u8, args_raw, ",") orelse return error.InvalidExpression;

    const target_raw = std.mem.trim(u8, args_raw[0..comma_idx], " \t");
    const source_raw = std.mem.trim(u8, args_raw[comma_idx + 1..], " \t");

    const target = stripQuotes(target_raw);
    const source = stripQuotes(source_raw);

    // Get modification time for target
    const target_stat = std.Io.Dir.cwd().statFile(io, target, .{}) catch return false;
    const target_mtime = target_stat.mtime.nanoseconds;

    // Get modification time for source (could be file or directory)
    const source_stat = std.Io.Dir.cwd().statFile(io, source, .{}) catch |err| {
        // If source is a directory, we need to find the newest file in it
        if (err == error.IsDir) {
            const newest_mtime = try findNewestFileInDir(io, ctx.allocator, source);
            return target_mtime > newest_mtime;
        }
        return false;
    };

    return target_mtime > source_stat.mtime.nanoseconds;
}

/// Find the newest file modification time in a directory tree
fn findNewestFileInDir(io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) !i128 {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);

    var newest: i128 = 0;
    var walker = dir.walk(allocator) catch return 0;
    defer walker.deinit();

    while (walker.next(io) catch null) |entry| {
        if (entry.kind == .file) {
            const stat = entry.dir.statFile(io, entry.basename, .{}) catch continue;
            if (stat.mtime.nanoseconds > newest) {
                newest = stat.mtime.nanoseconds;
            }
        }
    }

    return newest;
}

/// Evaluate file.hash("path")
/// Returns the hash of the file content as a hex string.
/// Currently uses Wyhash for speed. Always returns true (used for change detection).
fn evalFileHash(io: std.Io, ctx: *const ExprContext, expr: []const u8) !bool {
    if (ctx.diag) |diag| {
        try diag.push(.{ .expr = expr, .expr_type = "file.hash" });
        defer diag.pop();
    }

    const start_paren = std.mem.indexOf(u8, expr, "(") orelse return error.InvalidExpression;
    const end_paren = std.mem.lastIndexOf(u8, expr, ")") orelse return error.InvalidExpression;

    const arg_raw = expr[start_paren + 1 .. end_paren];
    const arg = stripQuotes(std.mem.trim(u8, arg_raw, " \t"));

    // Read file content
    const file = std.Io.Dir.cwd().openFile(io, arg, .{}) catch return false;
    defer file.close(io);

    const content = fs_util.readToEndAlloc(io, file, ctx.allocator, 100 * 1024 * 1024) catch return false; // 100MB max
    defer ctx.allocator.free(content);

    // Compute hash (we return true since this is typically used in comparisons)
    _ = std.hash.Wyhash.hash(0, content);

    // Note: In a real implementation, this would store/compare the hash
    // For now, we just return true to indicate the file was readable
    return true;
}

/// Evaluate shell("command")
/// Executes a shell command and checks if it succeeds (exit code 0).
/// Security: This is intentionally limited to checking success/failure only.
fn evalShell(io: std.Io, ctx: *const ExprContext, expr: []const u8) !bool {
    if (ctx.diag) |diag| {
        try diag.push(.{ .expr = expr, .expr_type = "shell" });
        defer diag.pop();
    }

    const start_paren = std.mem.indexOf(u8, expr, "(") orelse return error.InvalidExpression;
    const end_paren = std.mem.lastIndexOf(u8, expr, ")") orelse return error.InvalidExpression;

    const cmd_raw = expr[start_paren + 1 .. end_paren];
    const cmd = stripQuotes(std.mem.trim(u8, cmd_raw, " \t"));

    // Execute command via shell
    const shell_cmd = if (builtin.os.tag == .windows) "cmd.exe" else "sh";
    const shell_flag = if (builtin.os.tag == .windows) "/C" else "-c";

    const result = subprocess.run(io, ctx.allocator, .{
        .argv = &[_][]const u8{ shell_cmd, shell_flag, cmd },
    }) catch return false;

    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);

    // Return true if command succeeded
    return switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
}

/// Evaluate semver.gte("version1", "version2")
/// Returns true if version1 >= version2 (semantic versioning comparison).
fn evalSemverGte(ctx: *const ExprContext, expr: []const u8) !bool {
    if (ctx.diag) |diag| {
        try diag.push(.{ .expr = expr, .expr_type = "semver.gte" });
        defer diag.pop();
    }

    const start_paren = std.mem.indexOf(u8, expr, "(") orelse return error.InvalidExpression;
    const end_paren = std.mem.lastIndexOf(u8, expr, ")") orelse return error.InvalidExpression;

    const args_raw = expr[start_paren + 1 .. end_paren];

    // Find the comma separating the two arguments
    const comma_idx = std.mem.indexOf(u8, args_raw, ",") orelse return error.InvalidExpression;

    const v1_raw = std.mem.trim(u8, args_raw[0..comma_idx], " \t");
    const v2_raw = std.mem.trim(u8, args_raw[comma_idx + 1..], " \t");

    const v1_str = stripQuotes(v1_raw);
    const v2_str = stripQuotes(v2_raw);

    const v1 = semver_util.Version.parse(v1_str) catch return false;
    const v2 = semver_util.Version.parse(v2_str) catch return false;

    return v1.gte(v2);
}

/// Evaluate git.branch == "main" | "develop" | "feature/*" | != "main"
/// Returns true if the current git branch matches the specified pattern (or doesn't match for !=).
/// Supports exact match or glob patterns (e.g., "feature/*").
fn evalGitBranch(io: std.Io, ctx: *const ExprContext, expr: []const u8) !bool {
    if (ctx.diag) |diag| {
        try diag.push(.{ .expr = expr, .expr_type = "git.branch" });
        defer diag.pop();
    }

    const after_branch = std.mem.trim(u8, expr["git.branch".len..], " \t");

    // Check for == or != operator
    const is_not_equal = std.mem.startsWith(u8, after_branch, "!=");
    const is_equal = std.mem.startsWith(u8, after_branch, "==");

    if (!is_equal and !is_not_equal) {
        return error.InvalidExpression;
    }

    const op_len: usize = if (is_not_equal) 2 else 2;  // Both are 2 chars
    const rhs_raw = std.mem.trim(u8, after_branch[op_len..], " \t");
    const rhs = stripQuotes(rhs_raw);

    // Get current branch using git
    const result = subprocess.run(io, ctx.allocator, .{
        .argv = &[_][]const u8{ "git", "rev-parse", "--abbrev-ref", "HEAD" },
    }) catch return false; // Not a git repo or git not available

    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);

    // Check if command succeeded
    const success = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!success) return false;

    // Trim newline from branch name
    const current_branch = std.mem.trim(u8, result.stdout, " \t\r\n");

    // Check for glob pattern (contains * or ?)
    const matches = if (std.mem.indexOfAny(u8, rhs, "*?")) |_|
        matchGlob(current_branch, rhs)
    else
        std.mem.eql(u8, current_branch, rhs);

    // Return result based on operator
    return if (is_not_equal) !matches else matches;
}

/// Evaluate git.tag == "v1.0.0" | "v*" | != "v*"
/// Returns true if the current commit has a tag matching the specified pattern (or doesn't match for !=).
fn evalGitTag(io: std.Io, ctx: *const ExprContext, expr: []const u8) !bool {
    if (ctx.diag) |diag| {
        try diag.push(.{ .expr = expr, .expr_type = "git.tag" });
        defer diag.pop();
    }

    const after_tag = std.mem.trim(u8, expr["git.tag".len..], " \t");

    // Check for == or != operator
    const is_not_equal = std.mem.startsWith(u8, after_tag, "!=");
    const is_equal = std.mem.startsWith(u8, after_tag, "==");

    if (!is_equal and !is_not_equal) {
        return error.InvalidExpression;
    }

    const op_len: usize = 2;  // Both == and != are 2 chars
    const rhs_raw = std.mem.trim(u8, after_tag[op_len..], " \t");
    const rhs = stripQuotes(rhs_raw);

    // Get tags for current commit using git
    const result = subprocess.run(io, ctx.allocator, .{
        .argv = &[_][]const u8{ "git", "tag", "--points-at", "HEAD" },
    }) catch return false; // Not a git repo or git not available

    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);

    // Check if command succeeded
    const success = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!success) return false;

    // Parse tags (one per line)
    var found_match = false;
    var lines = std.mem.tokenizeScalar(u8, result.stdout, '\n');
    while (lines.next()) |tag| {
        const trimmed_tag = std.mem.trim(u8, tag, " \t\r");

        // Check for glob pattern
        const matches = if (std.mem.indexOfAny(u8, rhs, "*?")) |_|
            matchGlob(trimmed_tag, rhs)
        else
            std.mem.eql(u8, trimmed_tag, rhs);

        if (matches) {
            found_match = true;
            break;
        }
    }

    // Return result based on operator
    return if (is_not_equal) !found_match else found_match;
}

/// Evaluate git.dirty
/// Returns true if the working directory has uncommitted changes.
fn evalGitDirty(io: std.Io, ctx: *const ExprContext) !bool {
    if (ctx.diag) |diag| {
        try diag.push(.{ .expr = "git.dirty", .expr_type = "git.dirty" });
        defer diag.pop();
    }

    // Use git status --porcelain to check for changes
    const result = subprocess.run(io, ctx.allocator, .{
        .argv = &[_][]const u8{ "git", "status", "--porcelain" },
    }) catch return false; // Not a git repo or git not available

    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);

    // Check if command succeeded
    const success = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!success) return false;

    // If output is non-empty, there are changes
    return result.stdout.len > 0;
}

/// Simple glob matching - supports * wildcard only (not full glob spec).
/// Returns true if str matches the pattern.
fn matchGlob(str: []const u8, pattern: []const u8) bool {
    // Find the * position
    const star_pos = std.mem.indexOf(u8, pattern, "*") orelse {
        // No wildcard - exact match
        return std.mem.eql(u8, str, pattern);
    };

    const prefix = pattern[0..star_pos];
    const suffix = pattern[star_pos + 1 ..];

    // Check prefix
    if (!std.mem.startsWith(u8, str, prefix)) return false;

    // Check suffix
    if (!std.mem.endsWith(u8, str, suffix)) return false;

    // Ensure the middle part doesn't contain path separators if pattern is path-like
    // For now, simple implementation - just check prefix and suffix
    return true;
}

/// Evaluate stages['name'].success
/// Returns true if the named stage exists in runtime state and succeeded.
/// If runtime_state is null or stage not found, returns true (fail-open).
fn evalStageRef(ctx: *const ExprContext, expr: []const u8) !bool {
    if (ctx.diag) |diag| {
        try diag.push(.{ .expr = expr, .expr_type = "stages" });
        defer diag.pop();
    }

    // Parse: stages['name'].success
    const start_bracket = std.mem.indexOf(u8, expr, "[") orelse return error.InvalidExpression;
    const end_bracket = std.mem.indexOf(u8, expr[start_bracket..], "]") orelse return error.InvalidExpression;
    const bracket_end = start_bracket + end_bracket;

    // Extract stage name from brackets
    const name_raw = expr[start_bracket + 1 .. bracket_end];
    const stage_name = stripQuotes(std.mem.trim(u8, name_raw, " \t"));

    // Parse the property after the brackets
    const after_bracket = std.mem.trim(u8, expr[bracket_end + 1 ..], " \t");
    if (!std.mem.startsWith(u8, after_bracket, ".success")) {
        return error.InvalidExpression;
    }

    // Look up stage in runtime state
    const runtime_state = ctx.runtime_state orelse return true; // No state available, fail-open
    const stage_state = runtime_state.stages.get(stage_name) orelse return true; // Stage not found, fail-open

    return stage_state.success;
}

/// Evaluate tasks['name'].duration [operator value]
/// Examples:
///   tasks['test'].duration < 60  -> true if test task duration < 60 seconds
///   tasks['build'].duration      -> true if task duration > 0 (truthy check)
/// If runtime_state is null or task not found, returns true (fail-open).
fn evalTaskRef(ctx: *const ExprContext, expr: []const u8) !bool {
    if (ctx.diag) |diag| {
        try diag.push(.{ .expr = expr, .expr_type = "tasks" });
        defer diag.pop();
    }

    // Parse: tasks['name'].duration [< > <= >= == !=] [value]
    const start_bracket = std.mem.indexOf(u8, expr, "[") orelse return error.InvalidExpression;
    const end_bracket = std.mem.indexOf(u8, expr[start_bracket..], "]") orelse return error.InvalidExpression;
    const bracket_end = start_bracket + end_bracket;

    // Extract task name from brackets
    const name_raw = expr[start_bracket + 1 .. bracket_end];
    const task_name = stripQuotes(std.mem.trim(u8, name_raw, " \t"));

    // Parse the property after the brackets
    const after_bracket = std.mem.trim(u8, expr[bracket_end + 1 ..], " \t");
    if (!std.mem.startsWith(u8, after_bracket, ".duration")) {
        return error.InvalidExpression;
    }

    // Look up task in runtime state
    const runtime_state = ctx.runtime_state orelse return true; // No state available, fail-open
    const task_state = runtime_state.tasks.get(task_name) orelse return true; // Task not found, fail-open

    const duration_sec = task_state.duration_ms / 1000;

    // Check if there's a comparison operator after .duration
    const after_duration = std.mem.trim(u8, after_bracket[".duration".len..], " \t");

    if (after_duration.len == 0) {
        // Truthy check: duration > 0
        return duration_sec > 0;
    }

    // Parse comparison operator
    if (std.mem.startsWith(u8, after_duration, "<=")) {
        const rhs_str = std.mem.trim(u8, after_duration["<=".len..], " \t");
        const rhs = std.fmt.parseInt(u64, rhs_str, 10) catch return error.InvalidExpression;
        return duration_sec <= rhs;
    }

    if (std.mem.startsWith(u8, after_duration, ">=")) {
        const rhs_str = std.mem.trim(u8, after_duration[">=".len..], " \t");
        const rhs = std.fmt.parseInt(u64, rhs_str, 10) catch return error.InvalidExpression;
        return duration_sec >= rhs;
    }

    if (std.mem.startsWith(u8, after_duration, "<")) {
        const rhs_str = std.mem.trim(u8, after_duration["<".len..], " \t");
        const rhs = std.fmt.parseInt(u64, rhs_str, 10) catch return error.InvalidExpression;
        return duration_sec < rhs;
    }

    if (std.mem.startsWith(u8, after_duration, ">")) {
        const rhs_str = std.mem.trim(u8, after_duration[">".len..], " \t");
        const rhs = std.fmt.parseInt(u64, rhs_str, 10) catch return error.InvalidExpression;
        return duration_sec > rhs;
    }

    if (std.mem.startsWith(u8, after_duration, "==")) {
        const rhs_str = std.mem.trim(u8, after_duration["==".len..], " \t");
        const rhs = std.fmt.parseInt(u64, rhs_str, 10) catch return error.InvalidExpression;
        return duration_sec == rhs;
    }

    if (std.mem.startsWith(u8, after_duration, "!=")) {
        const rhs_str = std.mem.trim(u8, after_duration["!=".len..], " \t");
        const rhs = std.fmt.parseInt(u64, rhs_str, 10) catch return error.InvalidExpression;
        return duration_sec != rhs;
    }

    return error.InvalidExpression;
}

// --- Private helpers ---

/// Look up an environment variable value.
/// Checks task_env pairs first (by key), then the process environment.
/// Returns an owned slice (caller must free), or null if not found.
fn lookupEnv(
    allocator: std.mem.Allocator,
    key: []const u8,
    task_env: ?[]const [2][]const u8,
) EvalError!?[]u8 {
    // Check task_env overrides first
    if (task_env) |pairs| {
        for (pairs) |pair| {
            if (std.mem.eql(u8, pair[0], key)) {
                return try allocator.dupe(u8, pair[1]);
            }
        }
    }

    // Fall back to process environment
    const val = environ.getOwned(allocator, key) catch |err| switch (err) {
        error.EnvironmentVariableNotFound => return null,
        error.OutOfMemory => return error.OutOfMemory,
        // InvalidWtf8 can occur on Windows; treat as not found
        else => return null,
    };
    return val;
}

/// Strip matching single or double quotes from a value string.
/// Returns the inner content, or the original string if no quotes.
fn stripQuotes(s: []const u8) []const u8 {
    if (s.len >= 2) {
        if ((s[0] == '"' and s[s.len - 1] == '"') or
            (s[0] == '\'' and s[s.len - 1] == '\''))
        {
            return s[1 .. s.len - 1];
        }
    }
    return s;
}

// --- Tests ---

test "evalCondition: literals" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    try std.testing.expect(try evalCondition(io, allocator, "true", null));
    try std.testing.expect(!try evalCondition(io, allocator, "false", null));

    // Whitespace trimming
    try std.testing.expect(try evalCondition(io, allocator, "  true  ", null));
    try std.testing.expect(!try evalCondition(io, allocator, "  false  ", null));
}

test "evalCondition: unknown expression returns true" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    try std.testing.expect(try evalCondition(io, allocator, "some_unknown_expr", null));
    try std.testing.expect(try evalCondition(io, allocator, "", null));
    try std.testing.expect(try evalCondition(io, allocator, "env.", null));
    try std.testing.expect(try evalCondition(io, allocator, "env.VAR >=< 42", null));
}

test "evalCondition: env truthy check" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Set value via task_env — non-empty is truthy
    const env_set = [_][2][]const u8{.{ "MY_FLAG", "1" }};
    try std.testing.expect(try evalCondition(io, allocator, "env.MY_FLAG", &env_set));

    // Empty value is falsy
    const env_empty = [_][2][]const u8{.{ "MY_FLAG", "" }};
    try std.testing.expect(!try evalCondition(io, allocator, "env.MY_FLAG", &env_empty));

    // Variable not present in task_env and not in process env (very unlikely name)
    try std.testing.expect(!try evalCondition(
        io,
        allocator,
        "env.ZR_NONEXISTENT_VAR_9f3a2b",
        null,
    ));
}

test "evalCondition: env equality" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const pairs = [_][2][]const u8{
        .{ "NODE_ENV", "production" },
        .{ "DEBUG", "false" },
    };

    // Double-quoted rhs
    try std.testing.expect(try evalCondition(
        io,
        allocator,
        "env.NODE_ENV == \"production\"",
        &pairs,
    ));
    try std.testing.expect(!try evalCondition(
        io,
        allocator,
        "env.NODE_ENV == \"staging\"",
        &pairs,
    ));

    // Single-quoted rhs
    try std.testing.expect(try evalCondition(io, allocator, "env.DEBUG == 'false'", &pairs));
    try std.testing.expect(!try evalCondition(io, allocator, "env.DEBUG == 'true'", &pairs));

    // Missing variable: value is "" — equality with empty string
    try std.testing.expect(try evalCondition(
        io,
        allocator,
        "env.ZR_MISSING_ABC == \"\"",
        &pairs,
    ));
}

test "evalCondition: env inequality" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const pairs = [_][2][]const u8{.{ "STAGE", "dev" }};

    try std.testing.expect(try evalCondition(io, allocator, "env.STAGE != \"production\"", &pairs));
    try std.testing.expect(!try evalCondition(io, allocator, "env.STAGE != \"dev\"", &pairs));

    // Single-quoted
    try std.testing.expect(try evalCondition(io, allocator, "env.STAGE != 'prod'", &pairs));
    try std.testing.expect(!try evalCondition(io, allocator, "env.STAGE != 'dev'", &pairs));
}

test "evalCondition: task_env overrides process env" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Use PATH which is virtually always set in process env
    // Override it via task_env and verify our value wins
    const override = [_][2][]const u8{.{ "PATH", "my_custom_path" }};

    try std.testing.expect(try evalCondition(
        io,
        allocator,
        "env.PATH == \"my_custom_path\"",
        &override,
    ));

    // Without override, PATH almost certainly != "my_custom_path"
    try std.testing.expect(!try evalCondition(
        io,
        allocator,
        "env.PATH == \"my_custom_path\"",
        null,
    ));
}

test "evalCondition: logical OR operator" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // true || false -> true
    try std.testing.expect(try evalCondition(io, allocator, "true || false", null));

    // false || true -> true
    try std.testing.expect(try evalCondition(io, allocator, "false || true", null));

    // false || false -> false
    try std.testing.expect(!try evalCondition(io, allocator, "false || false", null));

    // true || true -> true
    try std.testing.expect(try evalCondition(io, allocator, "true || true", null));

    // With env vars
    const env = [_][2][]const u8{.{ "CI", "true" }};
    try std.testing.expect(try evalCondition(
        io,
        allocator,
        "env.CI == \"true\" || env.LOCAL == \"true\"",
        &env,
    ));
}

test "evalCondition: logical AND operator" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // true && true -> true
    try std.testing.expect(try evalCondition(io, allocator, "true && true", null));

    // true && false -> false
    try std.testing.expect(!try evalCondition(io, allocator, "true && false", null));

    // false && true -> false
    try std.testing.expect(!try evalCondition(io, allocator, "false && true", null));

    // false && false -> false
    try std.testing.expect(!try evalCondition(io, allocator, "false && false", null));

    // With env vars
    const env = [_][2][]const u8{
        .{ "CI", "true" },
        .{ "DEPLOY", "yes" },
    };
    try std.testing.expect(try evalCondition(
        io,
        allocator,
        "env.CI == \"true\" && env.DEPLOY == \"yes\"",
        &env,
    ));

    // One fails
    try std.testing.expect(!try evalCondition(
        io,
        allocator,
        "env.CI == \"true\" && env.DEPLOY == \"no\"",
        &env,
    ));
}

test "evalCondition: platform check" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Check current platform
    const current_os = switch (builtin.os.tag) {
        .linux => "linux",
        .macos => "darwin",
        .windows => "windows",
        else => "unknown",
    };

    // Should match current platform
    const expr = try std.fmt.allocPrint(
        allocator,
        "platform == \"{s}\"",
        .{current_os},
    );
    defer allocator.free(expr);
    try std.testing.expect(try evalCondition(io, allocator, expr, null));

    // Should not match a different platform
    const wrong_platform = if (builtin.os.tag == .linux) "darwin" else "linux";
    const wrong_expr = try std.fmt.allocPrint(
        allocator,
        "platform == \"{s}\"",
        .{wrong_platform},
    );
    defer allocator.free(wrong_expr);
    try std.testing.expect(!try evalCondition(io, allocator, wrong_expr, null));
}

test "evalCondition: arch check" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Check current architecture
    const current_arch = switch (builtin.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        else => "unknown",
    };

    // Should match current architecture
    const expr = try std.fmt.allocPrint(
        allocator,
        "arch == \"{s}\"",
        .{current_arch},
    );
    defer allocator.free(expr);
    try std.testing.expect(try evalCondition(io, allocator, expr, null));

    // Should not match a different architecture
    const wrong_arch = if (builtin.cpu.arch == .x86_64) "aarch64" else "x86_64";
    const wrong_expr = try std.fmt.allocPrint(
        allocator,
        "arch == \"{s}\"",
        .{wrong_arch},
    );
    defer allocator.free(wrong_expr);
    try std.testing.expect(!try evalCondition(io, allocator, wrong_expr, null));
}

test "evalCondition: platform.is_linux/is_macos/is_windows boolean properties" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const expect_linux = builtin.os.tag == .linux;
    const expect_macos = builtin.os.tag == .macos;
    const expect_windows = builtin.os.tag == .windows;

    try std.testing.expectEqual(expect_linux, try evalCondition(io, allocator, "platform.is_linux", null));
    try std.testing.expectEqual(expect_macos, try evalCondition(io, allocator, "platform.is_macos", null));
    try std.testing.expectEqual(expect_windows, try evalCondition(io, allocator, "platform.is_windows", null));
}

test "evalCondition: checkExpressionSyntax accepts platform.is_linux without fail-open" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var diag_ctx = DiagContext.init(allocator);
    defer diag_ctx.deinit();

    // Before the fix this dotted form was unrecognized by evalPlatformCheck and
    // only appeared valid because evalConditionWithDiag fails open (returns true
    // on error.InvalidExpression). checkExpressionSyntax must not swallow errors,
    // so a real parse failure here would surface instead of being masked.
    try checkExpressionSyntax(io, allocator, "platform.is_linux && arch.is_x86_64 || arch.is_aarch64", &diag_ctx);
}

test "evalCondition: arch.is_x86_64/is_aarch64 boolean properties" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const expect_x86_64 = builtin.cpu.arch == .x86_64;
    const expect_aarch64 = builtin.cpu.arch == .aarch64;

    try std.testing.expectEqual(expect_x86_64, try evalCondition(io, allocator, "arch.is_x86_64", null));
    try std.testing.expectEqual(expect_aarch64, try evalCondition(io, allocator, "arch.is_aarch64", null));
}

test "evalCondition: platform.is_unknown_property is still a syntax error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var diag_ctx = DiagContext.init(allocator);
    defer diag_ctx.deinit();

    try std.testing.expectError(
        error.InvalidExpression,
        checkExpressionSyntax(io, allocator, "platform.is_bogus", &diag_ctx),
    );
}

test "evalCondition: file.exists" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Create a temporary file
    var temp_dir = std.testing.tmpDir(.{});
    defer temp_dir.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const temp_path = buf[0..try temp_dir.dir.realPathFile(io, ".", &buf)];

    // Create a test file
    const test_file_name = "test_exists.txt";
    const test_file = try temp_dir.dir.createFile(io, test_file_name, .{});
    test_file.close(io);

    const full_path = try std.fs.path.join(allocator, &[_][]const u8{ temp_path, test_file_name });
    defer allocator.free(full_path);

    // File should exist
    const expr_exists = try std.fmt.allocPrint(
        allocator,
        "file.exists(\"{s}\")",
        .{full_path},
    );
    defer allocator.free(expr_exists);
    try std.testing.expect(try evalCondition(io, allocator, expr_exists, null));

    // Non-existent file should return false
    const expr_missing = try std.fmt.allocPrint(
        allocator,
        "file.exists(\"{s}/nonexistent.txt\")",
        .{temp_path},
    );
    defer allocator.free(expr_missing);
    try std.testing.expect(!try evalCondition(io, allocator, expr_missing, null));
}

test "evalCondition: complex expressions" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const env = [_][2][]const u8{
        .{ "CI", "true" },
        .{ "NODE_ENV", "production" },
    };

    // Complex AND + OR
    try std.testing.expect(try evalCondition(
        io,
        allocator,
        "env.CI == \"true\" && env.NODE_ENV == \"production\"",
        &env,
    ));

    // Platform combined with env
    const current_os = switch (builtin.os.tag) {
        .linux => "linux",
        .macos => "darwin",
        .windows => "windows",
        else => "unknown",
    };
    const complex_expr = try std.fmt.allocPrint(
        allocator,
        "platform == \"{s}\" && env.CI == \"true\"",
        .{current_os},
    );
    defer allocator.free(complex_expr);
    try std.testing.expect(try evalCondition(io, allocator, complex_expr, &env));
}

test "evalCondition: file.newer" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Create temporary directory with two files
    var temp_dir = std.testing.tmpDir(.{});
    defer temp_dir.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const temp_path = buf[0..try temp_dir.dir.realPathFile(io, ".", &buf)];

    // Create old file
    const old_file = try temp_dir.dir.createFile(io, "old.txt", .{});
    old_file.close(io);

    // Sleep briefly to ensure different timestamps
    try io.sleep(.fromNanoseconds(10 * std.time.ns_per_ms), .awake);

    // Create new file
    const new_file = try temp_dir.dir.createFile(io, "new.txt", .{});
    new_file.close(io);

    const old_path = try std.fs.path.join(allocator, &[_][]const u8{ temp_path, "old.txt" });
    defer allocator.free(old_path);
    const new_path = try std.fs.path.join(allocator, &[_][]const u8{ temp_path, "new.txt" });
    defer allocator.free(new_path);

    // new.txt should be newer than old.txt
    const expr_newer = try std.fmt.allocPrint(
        allocator,
        "file.newer(\"{s}\", \"{s}\")",
        .{ new_path, old_path },
    );
    defer allocator.free(expr_newer);
    try std.testing.expect(try evalCondition(io, allocator, expr_newer, null));

    // old.txt should NOT be newer than new.txt
    const expr_older = try std.fmt.allocPrint(
        allocator,
        "file.newer(\"{s}\", \"{s}\")",
        .{ old_path, new_path },
    );
    defer allocator.free(expr_older);
    try std.testing.expect(!try evalCondition(io, allocator, expr_older, null));
}

test "evalCondition: file.hash" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Create a temporary file with content
    var temp_dir = std.testing.tmpDir(.{});
    defer temp_dir.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const temp_path = buf[0..try temp_dir.dir.realPathFile(io, ".", &buf)];

    const test_file = try temp_dir.dir.createFile(io, "test.txt", .{});
    try test_file.writeStreamingAll(io, "test content");
    test_file.close(io);

    const full_path = try std.fs.path.join(allocator, &[_][]const u8{ temp_path, "test.txt" });
    defer allocator.free(full_path);

    // file.hash should return true for existing file
    const expr = try std.fmt.allocPrint(
        allocator,
        "file.hash(\"{s}\")",
        .{full_path},
    );
    defer allocator.free(expr);
    try std.testing.expect(try evalCondition(io, allocator, expr, null));

    // Non-existent file should return false
    const expr_missing = try std.fmt.allocPrint(
        allocator,
        "file.hash(\"{s}/missing.txt\")",
        .{temp_path},
    );
    defer allocator.free(expr_missing);
    try std.testing.expect(!try evalCondition(io, allocator, expr_missing, null));
}

test "evalCondition: shell command" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Simple command that should succeed
    try std.testing.expect(try evalCondition(io, allocator, "shell(\"echo hello\")", null));

    // Command that should fail
    try std.testing.expect(!try evalCondition(io, allocator, "shell(\"exit 1\")", null));

    // Cross-platform test: check if a directory exists
    if (builtin.os.tag != .windows) {
        try std.testing.expect(try evalCondition(io, allocator, "shell(\"test -d /tmp\")", null));
        try std.testing.expect(!try evalCondition(io, allocator, "shell(\"test -d /nonexistent_dir_xyz\")", null));
    }
}

test "evalCondition: semver.gte" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Equal versions
    try std.testing.expect(try evalCondition(
        io,
        allocator,
        "semver.gte(\"1.2.3\", \"1.2.3\")",
        null,
    ));

    // Greater major version
    try std.testing.expect(try evalCondition(
        io,
        allocator,
        "semver.gte(\"2.0.0\", \"1.9.9\")",
        null,
    ));
    try std.testing.expect(!try evalCondition(
        io,
        allocator,
        "semver.gte(\"1.0.0\", \"2.0.0\")",
        null,
    ));

    // Greater minor version
    try std.testing.expect(try evalCondition(
        io,
        allocator,
        "semver.gte(\"1.5.0\", \"1.2.3\")",
        null,
    ));
    try std.testing.expect(!try evalCondition(
        io,
        allocator,
        "semver.gte(\"1.2.0\", \"1.5.0\")",
        null,
    ));

    // Greater patch version
    try std.testing.expect(try evalCondition(
        io,
        allocator,
        "semver.gte(\"1.2.5\", \"1.2.3\")",
        null,
    ));
    try std.testing.expect(!try evalCondition(
        io,
        allocator,
        "semver.gte(\"1.2.1\", \"1.2.3\")",
        null,
    ));

    // With single quotes
    try std.testing.expect(try evalCondition(io, allocator, "semver.gte('2.0.0', '1.0.0')", null));
}

test "RuntimeState: basic usage" {
    const allocator = std.testing.allocator;

    var state = RuntimeState.init(allocator);
    defer state.deinit();

    // Add task state
    try state.tasks.put("test", .{ .success = true, .duration_ms = 5000 });
    try state.tasks.put("build", .{ .success = false, .duration_ms = 120000 });

    // Add stage state
    try state.stages.put("prepare", .{ .success = true });
    try state.stages.put("deploy", .{ .success = false });

    // Verify
    const test_state = state.tasks.get("test").?;
    try std.testing.expect(test_state.success);
    try std.testing.expectEqual(@as(u64, 5000), test_state.duration_ms);

    const deploy_state = state.stages.get("deploy").?;
    try std.testing.expect(!deploy_state.success);
}

test "evalConditionWithState: stages['name'].success" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var state = RuntimeState.init(allocator);
    defer state.deinit();

    try state.stages.put("build", .{ .success = true });
    try state.stages.put("test", .{ .success = false });

    // Successful stage
    try std.testing.expect(try evalConditionWithState(
        io,
        allocator,
        "stages['build'].success",
        null,
        &state,
    ));

    // Failed stage
    try std.testing.expect(!try evalConditionWithState(
        io,
        allocator,
        "stages['test'].success",
        null,
        &state,
    ));

    // Double quotes
    try std.testing.expect(try evalConditionWithState(
        io,
        allocator,
        "stages[\"build\"].success",
        null,
        &state,
    ));

    // Stage not found: fail-open returns true
    try std.testing.expect(try evalConditionWithState(
        io,
        allocator,
        "stages['nonexistent'].success",
        null,
        &state,
    ));

    // No runtime state: fail-open returns true
    try std.testing.expect(try evalConditionWithState(
        io,
        allocator,
        "stages['build'].success",
        null,
        null,
    ));
}

test "evalConditionWithState: tasks['name'].duration comparisons" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var state = RuntimeState.init(allocator);
    defer state.deinit();

    // 5 seconds = 5000ms
    try state.tasks.put("fast", .{ .success = true, .duration_ms = 5000 });
    // 120 seconds = 120000ms
    try state.tasks.put("slow", .{ .success = true, .duration_ms = 120000 });
    // 0 seconds
    try state.tasks.put("instant", .{ .success = true, .duration_ms = 0 });

    // Less than
    try std.testing.expect(try evalConditionWithState(
        io,
        allocator,
        "tasks['fast'].duration < 10",
        null,
        &state,
    ));
    try std.testing.expect(!try evalConditionWithState(
        io,
        allocator,
        "tasks['slow'].duration < 10",
        null,
        &state,
    ));

    // Greater than
    try std.testing.expect(try evalConditionWithState(
        io,
        allocator,
        "tasks['slow'].duration > 60",
        null,
        &state,
    ));
    try std.testing.expect(!try evalConditionWithState(
        io,
        allocator,
        "tasks['fast'].duration > 60",
        null,
        &state,
    ));

    // Less than or equal
    try std.testing.expect(try evalConditionWithState(
        io,
        allocator,
        "tasks['fast'].duration <= 5",
        null,
        &state,
    ));
    try std.testing.expect(try evalConditionWithState(
        io,
        allocator,
        "tasks['fast'].duration <= 10",
        null,
        &state,
    ));

    // Greater than or equal
    try std.testing.expect(try evalConditionWithState(
        io,
        allocator,
        "tasks['slow'].duration >= 120",
        null,
        &state,
    ));
    try std.testing.expect(try evalConditionWithState(
        io,
        allocator,
        "tasks['slow'].duration >= 100",
        null,
        &state,
    ));

    // Equality
    try std.testing.expect(try evalConditionWithState(
        io,
        allocator,
        "tasks['fast'].duration == 5",
        null,
        &state,
    ));
    try std.testing.expect(!try evalConditionWithState(
        io,
        allocator,
        "tasks['fast'].duration == 10",
        null,
        &state,
    ));

    // Inequality
    try std.testing.expect(try evalConditionWithState(
        io,
        allocator,
        "tasks['fast'].duration != 10",
        null,
        &state,
    ));
    try std.testing.expect(!try evalConditionWithState(
        io,
        allocator,
        "tasks['fast'].duration != 5",
        null,
        &state,
    ));

    // Truthy check (duration > 0)
    try std.testing.expect(try evalConditionWithState(
        io,
        allocator,
        "tasks['fast'].duration",
        null,
        &state,
    ));
    try std.testing.expect(!try evalConditionWithState(
        io,
        allocator,
        "tasks['instant'].duration",
        null,
        &state,
    ));

    // Task not found: fail-open returns true
    try std.testing.expect(try evalConditionWithState(
        io,
        allocator,
        "tasks['nonexistent'].duration < 10",
        null,
        &state,
    ));

    // No runtime state: fail-open returns true
    try std.testing.expect(try evalConditionWithState(
        io,
        allocator,
        "tasks['fast'].duration < 10",
        null,
        null,
    ));
}

test "evalConditionWithState: combined with logical operators" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var state = RuntimeState.init(allocator);
    defer state.deinit();

    try state.stages.put("build", .{ .success = true });
    try state.tasks.put("test", .{ .success = true, .duration_ms = 30000 }); // 30 sec

    const env = [_][2][]const u8{.{ "CI", "true" }};

    // AND: stage success AND task duration
    try std.testing.expect(try evalConditionWithState(
        io,
        allocator,
        "stages['build'].success && tasks['test'].duration < 60",
        &env,
        &state,
    ));

    // OR: stage success OR env check
    try std.testing.expect(try evalConditionWithState(
        io,
        allocator,
        "stages['build'].success || env.CI == \"false\"",
        &env,
        &state,
    ));

    // Complex: platform + stage + task
    const current_os = switch (builtin.os.tag) {
        .linux => "linux",
        .macos => "darwin",
        .windows => "windows",
        else => "unknown",
    };
    const complex = try std.fmt.allocPrint(
        allocator,
        "platform == \"{s}\" && stages['build'].success && tasks['test'].duration < 60",
        .{current_os},
    );
    defer allocator.free(complex);
    try std.testing.expect(try evalConditionWithState(
        io,
        allocator,
        complex,
        null,
        &state,
    ));
}

// ============================================================================
// FEATURE 1: Parameter condition expressions (params.param_name)
// ============================================================================

test "evalCondition: params.param_name equality check" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Create task parameters with their runtime values
    var params = std.StringHashMap([]const u8).init(allocator);
    defer {
        var it = params.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        params.deinit();
    }

    try params.put(try allocator.dupe(u8, "env"), try allocator.dupe(u8, "production"));
    try params.put(try allocator.dupe(u8, "region"), try allocator.dupe(u8, "us-east-1"));
    try params.put(try allocator.dupe(u8, "skip_tests"), try allocator.dupe(u8, "false"));

    // Test: params.env == "production" should be true
    const result1 = try evalConditionWithParams(
        io,
        allocator,
        "params.env == \"production\"",
        null,
        &params,
    );
    try std.testing.expect(result1);

    // Test: params.env == "staging" should be false
    const result2 = try evalConditionWithParams(
        io,
        allocator,
        "params.env == \"staging\"",
        null,
        &params,
    );
    try std.testing.expect(!result2);

    // Test: params.region == "us-east-1" should be true
    const result3 = try evalConditionWithParams(
        io,
        allocator,
        "params.region == \"us-east-1\"",
        null,
        &params,
    );
    try std.testing.expect(result3);
}

test "evalCondition: params.param_name inequality check" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var params = std.StringHashMap([]const u8).init(allocator);
    defer {
        var it = params.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        params.deinit();
    }

    try params.put(try allocator.dupe(u8, "skip_tests"), try allocator.dupe(u8, "true"));

    // Test: params.skip_tests != "false" should be true
    const result1 = try evalConditionWithParams(
        io,
        allocator,
        "params.skip_tests != \"false\"",
        null,
        &params,
    );
    try std.testing.expect(result1);

    // Test: params.skip_tests != "true" should be false
    const result2 = try evalConditionWithParams(
        io,
        allocator,
        "params.skip_tests != \"true\"",
        null,
        &params,
    );
    try std.testing.expect(!result2);
}

test "evalCondition: params.param_name truthy check" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var params = std.StringHashMap([]const u8).init(allocator);
    defer {
        var it = params.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        params.deinit();
    }

    try params.put(try allocator.dupe(u8, "port"), try allocator.dupe(u8, "8080"));
    try params.put(try allocator.dupe(u8, "empty_param"), try allocator.dupe(u8, ""));

    // Test: params.port should be truthy (non-empty)
    const result1 = try evalConditionWithParams(
        io,
        allocator,
        "params.port",
        null,
        &params,
    );
    try std.testing.expect(result1);

    // Test: params.empty_param should be falsy (empty string)
    const result2 = try evalConditionWithParams(
        io,
        allocator,
        "params.empty_param",
        null,
        &params,
    );
    try std.testing.expect(!result2);
}

test "evalCondition: params.missing_param should be falsy" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var params = std.StringHashMap([]const u8).init(allocator);
    defer {
        var it = params.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        params.deinit();
    }

    try params.put(try allocator.dupe(u8, "existing"), try allocator.dupe(u8, "value"));

    // Test: params.missing_param should be falsy when param doesn't exist
    const result = try evalConditionWithParams(
        io,
        allocator,
        "params.missing_param",
        null,
        &params,
    );
    try std.testing.expect(!result);
}

test "evalCondition: params with logical operators" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var params = std.StringHashMap([]const u8).init(allocator);
    defer {
        var it = params.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        params.deinit();
    }

    try params.put(try allocator.dupe(u8, "env"), try allocator.dupe(u8, "production"));
    try params.put(try allocator.dupe(u8, "debug"), try allocator.dupe(u8, "false"));

    // Test: params.env == "production" && params.debug != "true"
    const result1 = try evalConditionWithParams(
        io,
        allocator,
        "params.env == \"production\" && params.debug != \"true\"",
        null,
        &params,
    );
    try std.testing.expect(result1);

    // Test: params.env == "staging" || params.debug == "false"
    const result2 = try evalConditionWithParams(
        io,
        allocator,
        "params.env == \"staging\" || params.debug == \"false\"",
        null,
        &params,
    );
    try std.testing.expect(result2);
}

// ============================================================================
// FEATURE 2: has_tag('tag-name') function for tag-based conditions
// ============================================================================

test "evalCondition: has_tag() returns true for existing tag" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const tags = [_][]const u8{ "docker", "linux", "ci-ready" };

    // Test: has_tag('docker') should be true
    const result = try evalConditionWithTags(
        io,
        allocator,
        "has_tag('docker')",
        null,
        &tags,
    );
    try std.testing.expect(result);
}

test "evalCondition: has_tag() returns false for missing tag" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const tags = [_][]const u8{ "docker", "linux" };

    // Test: has_tag('slow') should be false
    const result = try evalConditionWithTags(
        io,
        allocator,
        "has_tag('slow')",
        null,
        &tags,
    );
    try std.testing.expect(!result);
}

test "evalCondition: has_tag() with multiple tag checks" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const tags = [_][]const u8{ "docker", "linux", "parallel" };

    // Test: has_tag('docker') && has_tag('linux') should be true
    const result1 = try evalConditionWithTags(
        io,
        allocator,
        "has_tag('docker') && has_tag('linux')",
        null,
        &tags,
    );
    try std.testing.expect(result1);

    // Test: has_tag('docker') && has_tag('windows') should be false
    const result2 = try evalConditionWithTags(
        io,
        allocator,
        "has_tag('docker') && has_tag('windows')",
        null,
        &tags,
    );
    try std.testing.expect(!result2);

    // Test: has_tag('slow') || has_tag('parallel') should be true
    const result3 = try evalConditionWithTags(
        io,
        allocator,
        "has_tag('slow') || has_tag('parallel')",
        null,
        &tags,
    );
    try std.testing.expect(result3);
}

test "evalCondition: has_tag() with no tags" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const tags: [0][]const u8 = .{};

    // Test: has_tag('any_tag') should be false with empty tags
    const result = try evalConditionWithTags(
        io,
        allocator,
        "has_tag('any_tag')",
        null,
        &tags,
    );
    try std.testing.expect(!result);
}

test "evalCondition: has_tag() case sensitivity" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const tags = [_][]const u8{ "Docker", "Linux" };

    // Test: has_tag('docker') should be false (different case)
    const result1 = try evalConditionWithTags(
        io,
        allocator,
        "has_tag('docker')",
        null,
        &tags,
    );
    try std.testing.expect(!result1);

    // Test: has_tag('Docker') should be true
    const result2 = try evalConditionWithTags(
        io,
        allocator,
        "has_tag('Docker')",
        null,
        &tags,
    );
    try std.testing.expect(result2);
}

// ============================================================================
// FEATURE 3: Negation operator (!)
// ============================================================================

test "evalCondition: negation operator with boolean literals" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Test: !false should be true
    const result1 = try evalCondition(io, allocator, "!false", null);
    try std.testing.expect(result1);

    // Test: !true should be false
    const result2 = try evalCondition(io, allocator, "!true", null);
    try std.testing.expect(!result2);
}

test "evalCondition: negation operator with environment checks" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const env = [_][2][]const u8{.{ "CI", "true" }};

    // Test: !(env.CI == "false") should be true
    const result1 = try evalCondition(
        io,
        allocator,
        "!(env.CI == \"false\")",
        &env,
    );
    try std.testing.expect(result1);

    // Test: !(env.CI == "true") should be false
    const result2 = try evalCondition(
        io,
        allocator,
        "!(env.CI == \"true\")",
        &env,
    );
    try std.testing.expect(!result2);
}

test "evalCondition: negation with parameter checks" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var params = std.StringHashMap([]const u8).init(allocator);
    defer {
        var it = params.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        params.deinit();
    }

    try params.put(try allocator.dupe(u8, "skip_tests"), try allocator.dupe(u8, "true"));

    // Test: !params.skip_tests should be false (param exists and non-empty)
    const result1 = try evalConditionWithParams(
        io,
        allocator,
        "!params.skip_tests",
        null,
        &params,
    );
    try std.testing.expect(!result1);

    // Test: !params.missing_param should be true (param doesn't exist)
    const result2 = try evalConditionWithParams(
        io,
        allocator,
        "!params.missing_param",
        null,
        &params,
    );
    try std.testing.expect(result2);
}

test "evalCondition: negation with has_tag()" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const tags = [_][]const u8{ "docker", "ci-ready" };

    // Test: !has_tag('slow') should be true
    const result1 = try evalConditionWithTags(
        io,
        allocator,
        "!has_tag('slow')",
        null,
        &tags,
    );
    try std.testing.expect(result1);

    // Test: !has_tag('docker') should be false
    const result2 = try evalConditionWithTags(
        io,
        allocator,
        "!has_tag('docker')",
        null,
        &tags,
    );
    try std.testing.expect(!result2);
}

test "evalCondition: complex negation with logical operators" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var params = std.StringHashMap([]const u8).init(allocator);
    defer {
        var it = params.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        params.deinit();
    }

    try params.put(try allocator.dupe(u8, "build_type"), try allocator.dupe(u8, "release"));

    // Test: !(params.build_type == "debug") && env.BUILD == "release"
    const env = [_][2][]const u8{.{ "BUILD", "release" }};

    const result = try evalConditionWithParamsAndEnv(
        io,
        allocator,
        "!(params.build_type == \"debug\") && env.BUILD == \"release\"",
        &env,
        &params,
    );
    try std.testing.expect(result);
}

test "evalCondition: negation with platform checks" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const current_os = switch (builtin.os.tag) {
        .linux => "linux",
        .macos => "darwin",
        .windows => "windows",
        else => "unknown",
    };

    // Test: !(platform == "windows") should be true on non-Windows
    if (!std.mem.eql(u8, current_os, "windows")) {
        const result = try evalCondition(io, allocator, "!(platform == \"windows\")", null);
        try std.testing.expect(result);
    }
}

// ============================================================================
// INTEGRATION TESTS: All three features combined
// ============================================================================

test "evalCondition: params + has_tag() + negation combined" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var params = std.StringHashMap([]const u8).init(allocator);
    defer {
        var it = params.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        params.deinit();
    }

    try params.put(try allocator.dupe(u8, "env"), try allocator.dupe(u8, "production"));

    const tags = [_][]const u8{ "docker", "critical" };

    // Complex expression: (params.env == "production" && has_tag('docker')) || !has_tag('slow')
    const result = try evalConditionWithParamsAndTags(
        io,
        allocator,
        "(params.env == \"production\" && has_tag('docker')) || !has_tag('slow')",
        null,
        &params,
        &tags,
    );
    try std.testing.expect(result);
}

test "evalCondition: error handling for malformed has_tag()" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const tags = [_][]const u8{ "docker" };

    // Malformed: missing closing quote in tag name
    const result1 = try evalConditionWithTags(
        io,
        allocator,
        "has_tag('docker",
        null,
        &tags,
    );
    // Should fail-open and return true
    try std.testing.expect(result1);

    // Malformed: missing closing paren
    const result2 = try evalConditionWithTags(
        io,
        allocator,
        "has_tag('docker'",
        null,
        &tags,
    );
    try std.testing.expect(result2);
}

// ============================================================================
// HELPER FUNCTIONS FOR TESTS (to be implemented by zig-developer)
// ============================================================================

/// Helper: Evaluate condition with task parameters
fn evalConditionWithParams(
    io: std.Io,
    allocator: std.mem.Allocator,
    expr: []const u8,
    task_env: ?[]const [2][]const u8,
    task_params: ?*std.StringHashMap([]const u8),
) !bool {
    const ctx = ExprContext{
        .allocator = allocator,
        .task_env = task_env,
        .runtime_state = null,
        .diag = null,
        .task_params = task_params,
        .task_tags = null,
    };
    return evalOr(io, &ctx, expr) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidExpression => return true, // fail-open
    };
}

/// Helper: Evaluate condition with task tags
fn evalConditionWithTags(
    io: std.Io,
    allocator: std.mem.Allocator,
    expr: []const u8,
    task_env: ?[]const [2][]const u8,
    task_tags: ?[]const []const u8,
) !bool {
    const ctx = ExprContext{
        .allocator = allocator,
        .task_env = task_env,
        .runtime_state = null,
        .diag = null,
        .task_params = null,
        .task_tags = task_tags,
    };
    return evalOr(io, &ctx, expr) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidExpression => return true, // fail-open
    };
}

/// Helper: Evaluate condition with both params and tags
fn evalConditionWithParamsAndTags(
    io: std.Io,
    allocator: std.mem.Allocator,
    expr: []const u8,
    task_env: ?[]const [2][]const u8,
    task_params: ?*std.StringHashMap([]const u8),
    task_tags: ?[]const []const u8,
) !bool {
    const ctx = ExprContext{
        .allocator = allocator,
        .task_env = task_env,
        .runtime_state = null,
        .diag = null,
        .task_params = task_params,
        .task_tags = task_tags,
    };
    return evalOr(io, &ctx, expr) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidExpression => return true, // fail-open
    };
}

/// Helper: Evaluate condition with params and env
fn evalConditionWithParamsAndEnv(
    io: std.Io,
    allocator: std.mem.Allocator,
    expr: []const u8,
    task_env: ?[]const [2][]const u8,
    task_params: ?*std.StringHashMap([]const u8),
) !bool {
    const ctx = ExprContext{
        .allocator = allocator,
        .task_env = task_env,
        .runtime_state = null,
        .diag = null,
        .task_params = task_params,
        .task_tags = null,
    };
    return evalOr(io, &ctx, expr) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidExpression => return true, // fail-open
    };
}
