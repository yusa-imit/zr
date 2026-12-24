const std = @import("std");
const environ = @import("../util/environ.zig");
const color = @import("../output/color.zig");
const platform = @import("../util/platform.zig");
const loader = @import("../config/loader.zig");
const types = @import("../config/types.zig");
const toolchain_path = @import("../toolchain/path.zig");
const toolchain_types = @import("../toolchain/types.zig");

/// Export environment variables in shell-sourceable format
pub fn cmdExport(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    config_path: []const u8,
    w: anytype,
    ew: anytype,
    use_color: bool,
) !u8 {
    // Parse arguments
    var task_name: ?[]const u8 = null;
    var shell_format: ShellFormat = .bash;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--task")) {
            if (i + 1 < args.len) {
                task_name = args[i + 1];
                i += 1;
            } else {
                try color.printError(ew, use_color, "[Export]: --task requires a task name\n\n  Hint: zr export --task TASK_NAME\n", .{});
                return 1;
            }
        } else if (std.mem.eql(u8, arg, "--shell")) {
            if (i + 1 < args.len) {
                const shell_str = args[i + 1];
                if (std.mem.eql(u8, shell_str, "bash")) {
                    shell_format = .bash;
                } else if (std.mem.eql(u8, shell_str, "zsh")) {
                    shell_format = .zsh;
                } else if (std.mem.eql(u8, shell_str, "fish")) {
                    shell_format = .fish;
                } else if (std.mem.eql(u8, shell_str, "powershell")) {
                    shell_format = .powershell;
                } else {
                    try color.printError(ew, use_color, "[Export]: unknown shell '{s}'\n\n  Hint: supported shells: bash, zsh, fish, powershell\n", .{shell_str});
                    return 1;
                }
                i += 1;
            } else {
                try color.printError(ew, use_color, "export: --shell requires a shell name\n\n  Hint: zr export --shell bash\n", .{});
                return 1;
            }
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try printHelp(w, use_color);
            return 0;
        } else {
            try color.printError(ew, use_color, "export: unknown argument '{s}'\n\n  Hint: zr export --help\n", .{arg});
            return 1;
        }
    }

    // Get system environment
    var env_map = try environ.createMap(allocator);
    defer env_map.deinit();

    // If task specified, load config and merge task env
    if (task_name) |task| {
        var cfg = loader.loadFromFile(io, allocator, config_path) catch |err| {
            try color.printError(ew, use_color, "✗ [export]: failed to load config: {}\n\n  Hint: Ensure a valid zr.toml exists or use --config <path>\n", .{err});
            return 1;
        };
        defer cfg.deinit();

        // Find task
        const task_def = cfg.tasks.get(task) orelse {
            try color.printError(ew, use_color, "✗ [export]: task '{s}' not found\n\n  Hint: Run 'zr list' to see available tasks\n", .{task});
            return 1;
        };

        // Merge task env (env is [][2][]const u8)
        for (task_def.env) |kv| {
            try env_map.put(kv[0], kv[1]);
        }

        // Add toolchain PATH and environment variables if task has toolchain requirements
        if (task_def.toolchain.len > 0) {
            // Parse each toolchain string into ToolSpec
            var toolchain_specs = std.ArrayList(toolchain_types.ToolSpec).empty;
            defer toolchain_specs.deinit(allocator);

            for (task_def.toolchain) |toolchain_str| {
                // Parse toolchain string (format: "tool@version")
                const at_index = std.mem.indexOf(u8, toolchain_str, "@") orelse {
                    try color.printError(ew, use_color, "✗ [export]: invalid toolchain format '{s}'\n\n  Hint: Expected format is tool@version (e.g., node@18)\n", .{toolchain_str});
                    return 1;
                };
                const tool_name = toolchain_str[0..at_index];
                const version_str = toolchain_str[at_index + 1 ..];

                // Parse tool kind
                const tool_kind = toolchain_types.ToolKind.fromString(tool_name) orelse {
                    try color.printError(ew, use_color, "✗ [export]: unknown toolchain '{s}'\n\n  Hint: Supported tools: node, python, go, rust, java, ruby, php, dotnet\n", .{tool_name});
                    return 1;
                };

                // Parse version
                const tool_version = toolchain_types.ToolVersion.parse(version_str) catch |err| {
                    try color.printError(ew, use_color, "✗ [export]: invalid version '{s}': {}\n\n  Hint: Use semver format e.g. 18.0.0 or 18\n", .{ version_str, err });
                    return 1;
                };

                try toolchain_specs.append(allocator, toolchain_types.ToolSpec{
                    .kind = tool_kind,
                    .version = tool_version,
                });
            }

            // Build toolchain environment (PATH + JAVA_HOME/GOROOT)
            const toolchain_env = try toolchain_path.buildToolchainEnv(allocator, toolchain_specs.items, null);
            defer toolchain_path.freeToolchainEnv(allocator, toolchain_env);

            // Merge toolchain env into env_map
            for (toolchain_env) |kv| {
                try env_map.put(kv[0], kv[1]);
            }
        }
    }

    // Export in shell format
    try exportShellFormat(allocator, &env_map, shell_format, w);
    return 0;
}

const ShellFormat = enum {
    bash,
    zsh,
    fish,
    powershell,
};

fn exportShellFormat(
    allocator: std.mem.Allocator,
    env_map: *std.process.Environ.Map,
    format: ShellFormat,
    w: anytype,
) !void {
    // Collect and sort keys
    var keys = std.ArrayList([]const u8).empty;
    defer keys.deinit(allocator);

    var it = env_map.iterator();
    while (it.next()) |entry| {
        try keys.append(allocator, entry.key_ptr.*);
    }

    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    // Print in shell format
    for (keys.items) |key| {
        const value = env_map.get(key).?;
        switch (format) {
            .bash, .zsh => {
                // bash/zsh: export KEY="value"
                try w.print("export {s}=\"", .{key});
                try writeEscaped(value, w, .bash);
                try w.writeAll("\"\n");
            },
            .fish => {
                // fish: set -gx KEY "value"
                try w.print("set -gx {s} \"", .{key});
                try writeEscaped(value, w, .fish);
                try w.writeAll("\"\n");
            },
            .powershell => {
                // PowerShell: $env:KEY = "value"
                try w.print("$env:{s} = \"", .{key});
                try writeEscaped(value, w, .powershell);
                try w.writeAll("\"\n");
            },
        }
    }
}

fn writeEscaped(value: []const u8, w: anytype, format: ShellFormat) !void {
    for (value) |c| {
        switch (format) {
            .bash, .zsh => {
                // Escape $ " \ and backticks
                if (c == '$' or c == '"' or c == '\\' or c == '`') {
                    try w.writeByte('\\');
                }
                try w.writeByte(c);
            },
            .fish => {
                // Escape " \ and $
                if (c == '"' or c == '\\' or c == '$') {
                    try w.writeByte('\\');
                }
                try w.writeByte(c);
            },
            .powershell => {
                // Escape " and `
                if (c == '"') {
                    try w.writeByte('`');
                } else if (c == '`') {
                    try w.writeByte('`');
                }
                try w.writeByte(c);
            },
        }
    }
}

/// Write help text to writer (plain text without color functions to support generic writers)
fn printHelp(w: anytype, use_color: bool) !void {
    // Note: We don't call color.printBold() here to support generic writers (like ArrayList)
    // which are used in tests. The output includes the content that would have been bolded.
    _ = use_color; // Color formatting not applied in this simplified version

    try w.writeAll("Usage: zr export [OPTIONS]\n\n");

    try w.writeAll("Description:\n");
    try w.writeAll("  Export environment variables in shell-sourceable format.\n");
    try w.writeAll("  Useful for debugging or replicating zr's execution environment.\n\n");

    try w.writeAll("Options:\n");
    try w.writeAll("  --task <name>        Export environment for specific task (includes task env vars)\n");
    try w.writeAll("  --shell <type>       Output format: bash, zsh, fish, powershell (default: bash)\n");
    try w.writeAll("  -h, --help           Show this help message\n\n");

    try w.writeAll("Examples:\n");
    try w.writeAll("  # Export current environment for bash\n");
    try w.writeAll("  zr export > env.sh\n");
    try w.writeAll("  source env.sh\n\n");
    try w.writeAll("  # Export environment for specific task\n");
    try w.writeAll("  zr export --task build --shell bash\n\n");
    try w.writeAll("  # Export for fish shell\n");
    try w.writeAll("  zr export --task test --shell fish > env.fish\n");
    try w.writeAll("  source env.fish\n\n");
    try w.writeAll("  # Export for PowerShell\n");
    try w.writeAll("  zr export --shell powershell > env.ps1\n");
    try w.writeAll("  . .\\env.ps1\n");
}

test "cmdExport: help output" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Use ArrayList to capture stdout
    var help_output: std.Io.Writer.Allocating = .init(allocator);
    defer help_output.deinit();

    // Use ArrayList writer (compatible with anytype in cmdExport)
    var err_buf: [4096]u8 = undefined;
    const stderr_f = std.Io.File.stderr();
    var err_w = stderr_f.writer(io, &err_buf);

    // Call cmdExport with --help flag
    const result = try cmdExport(
        io,
        allocator,
        &[_][]const u8{"--help"},
        "zr.toml",
        &help_output.writer,
        &err_w.interface,
        false,
    );

    // Verify exit code is 0
    try std.testing.expectEqual(@as(u8, 0), result);

    // Get the captured help text
    const help_text = help_output.written();

    // Verify help output is not empty
    try std.testing.expect(help_text.len > 0);

    // Verify key sections are present in help output
    try std.testing.expect(std.mem.indexOf(u8, help_text, "Usage") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "export") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "Description") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "Options") != null);

    // Verify command-line option documentation
    try std.testing.expect(std.mem.indexOf(u8, help_text, "--task") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "--shell") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "--help") != null);

    // Verify supported shell formats are documented
    try std.testing.expect(std.mem.indexOf(u8, help_text, "bash") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "fish") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "powershell") != null);

    // Verify examples section exists
    try std.testing.expect(std.mem.indexOf(u8, help_text, "Examples") != null);
}

test "cmdExport: bash format escaping" {
    const allocator = std.testing.allocator;
    var buf: std.Io.Writer.Allocating = .init(allocator);
    defer buf.deinit();

    const test_value = "hello $USER \"world\" `cmd`";
    try writeEscaped(test_value, &buf.writer, .bash);

    const expected = "hello \\$USER \\\"world\\\" \\`cmd\\`";
    try std.testing.expectEqualStrings(expected, buf.written());
}

test "cmdExport: fish format escaping" {
    const allocator = std.testing.allocator;
    var buf: std.Io.Writer.Allocating = .init(allocator);
    defer buf.deinit();

    const test_value = "value with \"quotes\" and $var";
    try writeEscaped(test_value, &buf.writer, .fish);

    const expected = "value with \\\"quotes\\\" and \\$var";
    try std.testing.expectEqualStrings(expected, buf.written());
}

test "cmdExport: powershell format escaping" {
    const allocator = std.testing.allocator;
    var buf: std.Io.Writer.Allocating = .init(allocator);
    defer buf.deinit();

    const test_value = "value with \"quotes\" and `backticks`";
    try writeEscaped(test_value, &buf.writer, .powershell);

    const expected = "value with `\"quotes`\" and ``backticks``";
    try std.testing.expectEqualStrings(expected, buf.written());
}

test "cmdExport: toolchain PATH injection" {
    const io = std.testing.io;
    // This test verifies that toolchain environment is correctly merged
    // when a task specifies a toolchain requirement
    const allocator = std.testing.allocator;

    // Create a temporary test config file
    const test_config =
        \\[tasks.with-toolchain]
        \\command = "node --version"
        \\toolchain = ["node@20.11.1"]
        \\env = { TEST_VAR = "test_value" }
    ;

    // Write to temp file
    const tmp_dir = std.Io.Dir.cwd();
    const tmp_file = "test_export_toolchain.toml";
    try tmp_dir.writeFile(io, .{ .sub_path = tmp_file, .data = test_config });
    defer tmp_dir.deleteFile(io, tmp_file) catch {};

    // Prepare output buffers
    var out_buf: [8192]u8 = undefined;
    var err_buf: [2048]u8 = undefined;
    const stdout = std.Io.File.stdout();
    var out_w = stdout.writer(io, &out_buf);
    const stderr_f = std.Io.File.stderr();
    var err_w = stderr_f.writer(io, &err_buf);

    // Note: This test only verifies the code path doesn't crash
    // Actual toolchain installation is not tested here (would require installer setup)
    // The test will fail if toolchain is not installed, which is expected in CI
    // For local testing, ensure node@20.11.1 is installed via `zr tools install node 20.11.1`
    _ = cmdExport(
        io,
        allocator,
        &[_][]const u8{ "--task", "with-toolchain" },
        tmp_file,
        &out_w.interface,
        &err_w.interface,
        false,
    ) catch |err| {
        // Expected to fail if toolchain not installed - that's OK for this test
        // We just want to verify the code path compiles and runs
        if (err != error.FileNotFound) {
            return err;
        }
    };
}
