const std = @import("std");
const subprocess = @import("../util/subprocess.zig");
const fs_util = @import("../util/fs_util.zig");
const semver = @import("../util/semver.zig");
const constraint_mod = @import("../config/constraint.zig");

const Version = semver.Version;
const VersionConstraint = constraint_mod.VersionConstraint;

/// Configuration for detecting tool version
pub const VersionDetectionConfig = struct {
    /// Tool name (e.g., "node", "python", "zig")
    tool_name: []const u8,
    /// Version command to run (e.g., "--version", "-v", "version")
    version_command: []const u8 = "--version",
    /// Whether to use a subcommand (e.g., "tool version" vs "tool --version")
    use_subcommand: bool = false,
};

/// Detect installed tool version by running version command.
/// Falls back to alternate binary names (see `aliasesFor`) if the canonical
/// tool name isn't found on PATH — e.g. many modern systems ship `python3`
/// but not a bare `python`.
/// Caller owns the returned Version
pub fn detectVersion(io: std.Io, allocator: std.mem.Allocator, config: VersionDetectionConfig) !Version {
    return detectVersionExact(io, allocator, config) catch |err| {
        if (err != error.ToolNotFound) return err;
        for (aliasesFor(config.tool_name)) |alias| {
            var alt_config = config;
            alt_config.tool_name = alias;
            return detectVersionExact(io, allocator, alt_config) catch continue;
        }
        return err;
    };
}

/// Alternate binary names to try when the canonical tool name isn't found on
/// PATH (e.g. `python`/`pip` are frequently only installed as `python3`/`pip3`).
fn aliasesFor(tool_name: []const u8) []const []const u8 {
    if (std.mem.eql(u8, tool_name, "python")) return &[_][]const u8{"python3"};
    if (std.mem.eql(u8, tool_name, "pip")) return &[_][]const u8{"pip3"};
    return &[_][]const u8{};
}

fn detectVersionExact(io: std.Io, allocator: std.mem.Allocator, config: VersionDetectionConfig) !Version {
    var child_process = subprocess.spawn(io, allocator, .{
        .argv = if (config.use_subcommand)
            &[_][]const u8{ config.tool_name, config.version_command }
        else
            &[_][]const u8{ config.tool_name, config.version_command },
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| {
        return switch (err) {
            error.FileNotFound => error.ToolNotFound,
            else => err,
        };
    };

    const stdout = try fs_util.readToEndAlloc(io, child_process.stdout.?, allocator, 8192);
    defer allocator.free(stdout);

    _ = child_process.wait(io) catch |err| {
        return switch (err) {
            error.FileNotFound => error.ToolNotFound,
            else => err,
        };
    };

    return parseVersionOutput(allocator, stdout);
}

/// Parse version string from tool output
/// Supported formats:
///   - "node v18.17.0" → 18.17.0
///   - "python 3.11.4" → 3.11.4
///   - "zig 0.15.2" → 0.15.2
///   - "rustc 1.71.0 (8ede3aae2 2023-07-12)" → 1.71.0
///   - "go version go1.21.0 linux/amd64" → 1.21.0
///   - "openjdk version \"17.0.2\"" → 17.0.2
///   - "(v5.36.0)" → 5.36.0
pub fn parseVersionOutput(allocator: std.mem.Allocator, output: []const u8) !Version {
    _ = allocator; // May be needed for future string processing

    // Take only the first line to avoid matching versions from dependencies
    const first_line = if (std.mem.indexOf(u8, output, "\n")) |newline_idx|
        output[0..newline_idx]
    else
        output;

    const trimmed = std.mem.trim(u8, first_line, " \t\n\r");

    var i: usize = 0;
    while (i < trimmed.len) : (i += 1) {
        // Skip non-version characters
        const c = trimmed[i];

        // Look for potential version start: digit, 'v', or opening paren/quote
        if (c != 'v' and c != 'V' and !std.ascii.isDigit(c) and c != '(' and c != '"') {
            continue;
        }

        // Extract potential version substring
        var start = i;
        var end = i;

        // Handle opening quotes or parens
        var in_quotes = false;
        var in_parens = false;
        if (c == '"') {
            in_quotes = true;
            start += 1;
        } else if (c == '(') {
            in_parens = true;
            start += 1;
        }

        // Find end of potential version string
        end = start;
        while (end < trimmed.len) : (end += 1) {
            const end_c = trimmed[end];
            if (in_quotes and end_c == '"') {
                break;
            } else if (in_parens and end_c == ')') {
                break;
            } else if (!in_quotes and !in_parens) {
                // Stop at invalid version characters
                // Valid: digits, dots, 'v'/'V' (for patterns like go1.21.0)
                // Invalid: everything else (including hyphens, which indicate pre-release)
                if (end_c != '.' and !std.ascii.isDigit(end_c) and end_c != 'v' and end_c != 'V') {
                    break;
                }
            }
        }

        if (end > start) {
            var candidate = trimmed[start..end];

            // Handle 'v' or 'V' prefix
            if (candidate.len > 0 and (candidate[0] == 'v' or candidate[0] == 'V')) {
                candidate = candidate[1..];
            }

            // Special case: extract version from patterns like "go1.21.0"
            // Look for a digit after a letter
            if (candidate.len > 2) {
                for (candidate, 0..) |ch, idx| {
                    if (std.ascii.isAlphabetic(ch) and idx + 1 < candidate.len and std.ascii.isDigit(candidate[idx + 1])) {
                        candidate = candidate[idx + 1 ..];
                        break;
                    }
                }
            }

            // Try to parse as version
            if (Version.parse(candidate)) |version| {
                // Validate that this is a complete version, not part of a larger invalid one
                // Check if there's a dot immediately before or after that would indicate
                // this is part of a longer version string like "1.2.3.4.5"

                // Check character before start (if not at beginning and not from quotes/parens)
                if (start > 0 and !in_quotes and !in_parens) {
                    const char_before = trimmed[start - 1];
                    if (char_before == '.' or std.ascii.isDigit(char_before)) {
                        // This is part of a larger version, skip it
                        if (in_quotes or in_parens) {
                            i = end;
                        }
                        continue;
                    }
                }

                // Check character after end
                if (end < trimmed.len) {
                    const char_after = trimmed[end];
                    // Reject if followed by dot or digit (part of larger version)
                    // or by hyphen (pre-release suffix like -rc1)
                    if (char_after == '.' or std.ascii.isDigit(char_after) or char_after == '-') {
                        // This is part of a larger/invalid version, skip it
                        if (in_quotes or in_parens) {
                            i = end;
                        }
                        continue;
                    }
                }

                return version;
            } else |_| {
                // Continue searching
            }
        }

        // Skip past the attempted parse to avoid re-parsing same content
        if (in_quotes or in_parens) {
            i = end;
        }
    }

    return error.NoVersionFound;
}

/// Check if installed tool version satisfies constraint
pub fn checkConstraint(io: std.Io, allocator: std.mem.Allocator, config: VersionDetectionConfig, constraint_str: []const u8) !bool {
    const version = try detectVersion(io, allocator, config);
    var constraint = try constraint_mod.parseConstraint(allocator, constraint_str);
    defer constraint.deinit(allocator);

    return constraint_mod.satisfies(version, constraint);
}

/// Error types for version operations
pub const VersionError = error{
    NoVersionFound,
    InvalidVersionFormat,
    ToolNotFound,
    CommandFailed,
};

// ───────────────────────────────────────────────────────────────────────────
// Tests
// ───────────────────────────────────────────────────────────────────────────

test "parseVersionOutput: extract version from node output" {
    const output = "v18.17.0";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 18), version.major);
    try std.testing.expectEqual(@as(u32, 17), version.minor);
    try std.testing.expectEqual(@as(u32, 0), version.patch);
}

test "parseVersionOutput: node output with whitespace" {
    const output = "v18.17.0\n";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 18), version.major);
}

test "parseVersionOutput: python output format" {
    const output = "Python 3.11.4";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 3), version.major);
    try std.testing.expectEqual(@as(u32, 11), version.minor);
    try std.testing.expectEqual(@as(u32, 4), version.patch);
}

test "parseVersionOutput: zig output format" {
    const output = "zig 0.15.2";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 0), version.major);
    try std.testing.expectEqual(@as(u32, 15), version.minor);
    try std.testing.expectEqual(@as(u32, 2), version.patch);
}

test "parseVersionOutput: rustc output with git hash" {
    const output = "rustc 1.71.0 (8ede3aae2 2023-07-12)";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 1), version.major);
    try std.testing.expectEqual(@as(u32, 71), version.minor);
    try std.testing.expectEqual(@as(u32, 0), version.patch);
}

test "parseVersionOutput: exact version without prefix" {
    const output = "1.2.3";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 1), version.major);
    try std.testing.expectEqual(@as(u32, 2), version.minor);
    try std.testing.expectEqual(@as(u32, 3), version.patch);
}

test "parseVersionOutput: version with leading 'v'" {
    const output = "v1.2.3";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 1), version.major);
}

test "parseVersionOutput: go output format" {
    const output = "go version go1.21.0 linux/amd64";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 1), version.major);
    try std.testing.expectEqual(@as(u32, 21), version.minor);
    try std.testing.expectEqual(@as(u32, 0), version.patch);
}

test "parseVersionOutput: java output format" {
    const output = "openjdk version \"17.0.2\" 2022-01-18";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 17), version.major);
    try std.testing.expectEqual(@as(u32, 0), version.minor);
    try std.testing.expectEqual(@as(u32, 2), version.patch);
}

test "parseVersionOutput: ruby output format" {
    const output = "ruby 3.2.1 (2023-02-08 revision 31819e82d8) [x86_64-linux]";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 3), version.major);
    try std.testing.expectEqual(@as(u32, 2), version.minor);
    try std.testing.expectEqual(@as(u32, 1), version.patch);
}

test "parseVersionOutput: with leading whitespace" {
    const output = "   v2.0.0   ";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 2), version.major);
}

test "parseVersionOutput: first version in multiline output" {
    const output = "Node.js v18.17.0\nBuilt for x64\nWith OpenSSL 3.0.0";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 18), version.major);
}

test "parseVersionOutput: version with rc suffix is not parsed" {
    const output = "1.0.0-rc1 development";
    const result = parseVersionOutput(std.testing.allocator, output);

    // Should fail because 1.0.0-rc1 is not a valid semver for our parser
    try std.testing.expectError(error.NoVersionFound, result);
}

test "parseVersionOutput: empty output returns error" {
    const output = "";
    const result = parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectError(error.NoVersionFound, result);
}

test "parseVersionOutput: whitespace only returns error" {
    const output = "   \n\t  ";
    const result = parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectError(error.NoVersionFound, result);
}

test "parseVersionOutput: no version string in output" {
    const output = "This tool has no version information";
    const result = parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectError(error.NoVersionFound, result);
}

test "parseVersionOutput: multiple versions picks first" {
    const output = "1.2.3 or later, compatible with 2.0.0";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 1), version.major);
    try std.testing.expectEqual(@as(u32, 2), version.minor);
    try std.testing.expectEqual(@as(u32, 3), version.patch);
}

test "parseVersionOutput: version after tool name" {
    const output = "gcc 11.2.0 (Ubuntu 11.2.0-19ubuntu1)";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 11), version.major);
}

test "parseVersionOutput: lowercase 'v' prefix" {
    const output = "v0.15.2";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 0), version.major);
    try std.testing.expectEqual(@as(u32, 15), version.minor);
}

test "parseVersionOutput: large version numbers" {
    const output = "999.888.777";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 999), version.major);
    try std.testing.expectEqual(@as(u32, 888), version.minor);
    try std.testing.expectEqual(@as(u32, 777), version.patch);
}

test "parseVersionOutput: zero version" {
    const output = "0.0.0";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 0), version.major);
    try std.testing.expectEqual(@as(u32, 0), version.minor);
    try std.testing.expectEqual(@as(u32, 0), version.patch);
}

test "parseVersionOutput: version with tabs and newlines" {
    const output = "v1.2.3\t\n";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 1), version.major);
}

test "VersionDetectionConfig: default values" {
    const config = VersionDetectionConfig{
        .tool_name = "node",
    };

    try std.testing.expectEqualStrings("--version", config.version_command);
    try std.testing.expectEqual(false, config.use_subcommand);
}

test "VersionDetectionConfig: custom version command" {
    const config = VersionDetectionConfig{
        .tool_name = "python",
        .version_command = "-V",
    };

    try std.testing.expectEqualStrings("-V", config.version_command);
}

test "VersionDetectionConfig: subcommand mode" {
    const config = VersionDetectionConfig{
        .tool_name = "git",
        .version_command = "version",
        .use_subcommand = true,
    };

    try std.testing.expect(config.use_subcommand);
}

test "parseVersionOutput: npm output format" {
    const output = "8.19.4";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 8), version.major);
    try std.testing.expectEqual(@as(u32, 19), version.minor);
    try std.testing.expectEqual(@as(u32, 4), version.patch);
}

test "parseVersionOutput: dotnet output" {
    const output = ".NET 7.0.0";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 7), version.major);
    try std.testing.expectEqual(@as(u32, 0), version.minor);
    try std.testing.expectEqual(@as(u32, 0), version.patch);
}

test "parseVersionOutput: perl output" {
    const output = "This is perl 5, version 36, subversion 0 (v5.36.0) built for x86_64";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 5), version.major);
    try std.testing.expectEqual(@as(u32, 36), version.minor);
    try std.testing.expectEqual(@as(u32, 0), version.patch);
}

test "parseVersionOutput: php output" {
    const output = "PHP 8.2.0 (cli) (built: Dec 22 2022 20:39:50)";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 8), version.major);
    try std.testing.expectEqual(@as(u32, 2), version.minor);
    try std.testing.expectEqual(@as(u32, 0), version.patch);
}

test "parseVersionOutput: cmake output" {
    const output = "cmake version 3.24.1";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 3), version.major);
    try std.testing.expectEqual(@as(u32, 24), version.minor);
    try std.testing.expectEqual(@as(u32, 1), version.patch);
}

test "parseVersionOutput: swift output" {
    const output = "swift-driver version: 1.75.0 Apple Swift version 5.8.0 (swiftlang- clang-1403.0.22.11.100)";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 1), version.major);
    try std.testing.expectEqual(@as(u32, 75), version.minor);
    try std.testing.expectEqual(@as(u32, 0), version.patch);
}

test "parseVersionOutput: with tabs between tool and version" {
    const output = "node\tv18.17.0";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 18), version.major);
}

test "parseVersionOutput: version with parentheses" {
    const output = "version (1.2.3)";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 1), version.major);
    try std.testing.expectEqual(@as(u32, 2), version.minor);
    try std.testing.expectEqual(@as(u32, 3), version.patch);
}

test "parseVersionOutput: version after equals sign" {
    const output = "GCC version = 11.3.0";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 11), version.major);
    try std.testing.expectEqual(@as(u32, 3), version.minor);
    try std.testing.expectEqual(@as(u32, 0), version.patch);
}

test "parseVersionOutput: invalid version format in output" {
    const output = "1.2.3.4.5";
    const result = parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectError(error.NoVersionFound, result);
}

test "parseVersionOutput: version with non-numeric components fails" {
    const output = "v1.2.x";
    const result = parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectError(error.NoVersionFound, result);
}

test "parseVersionOutput: multiple whitespace between parts" {
    const output = "python    3.11.4    (main)";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 3), version.major);
}

test "parseVersionOutput: quoted version string" {
    const output = "version: \"2.5.1\" (latest)";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 2), version.major);
    try std.testing.expectEqual(@as(u32, 5), version.minor);
    try std.testing.expectEqual(@as(u32, 1), version.patch);
}

test "parseVersionOutput: complex rustc output with date" {
    const output = "rustc 1.72.1 (d5c2e9c34 2023-09-13)";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 1), version.major);
    try std.testing.expectEqual(@as(u32, 72), version.minor);
    try std.testing.expectEqual(@as(u32, 1), version.patch);
}

test "parseVersionOutput: docker-style version" {
    const output = "Docker version 20.10.12, build e91ed57";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 20), version.major);
    try std.testing.expectEqual(@as(u32, 10), version.minor);
    try std.testing.expectEqual(@as(u32, 12), version.patch);
}

test "parseVersionOutput: kubernetes version" {
    const output = "Client Version: version.Info{Major:\"1\", Minor:\"27\", GitVersion:\"v1.27.0\"}";
    const version = try parseVersionOutput(std.testing.allocator, output);

    try std.testing.expectEqual(@as(u32, 1), version.major);
    try std.testing.expectEqual(@as(u32, 27), version.minor);
    try std.testing.expectEqual(@as(u32, 0), version.patch);
}

test "detectVersion: nonexistent tool returns error.ToolNotFound not error.NoVersionFound" {
    const io = std.testing.io;
    const config = VersionDetectionConfig{
        .tool_name = "zr-definitely-nonexistent-binary-xyz123",
        .version_command = "--version",
    };

    const result = detectVersion(io, std.testing.allocator, config);

    try std.testing.expectError(error.ToolNotFound, result);
}

test "aliasesFor: python maps to python3" {
    const aliases = aliasesFor("python");

    try std.testing.expectEqual(@as(usize, 1), aliases.len);
    try std.testing.expectEqualStrings("python3", aliases[0]);
}

test "aliasesFor: pip maps to pip3" {
    const aliases = aliasesFor("pip");

    try std.testing.expectEqual(@as(usize, 1), aliases.len);
    try std.testing.expectEqualStrings("pip3", aliases[0]);
}

test "aliasesFor: unrelated tool returns empty slice" {
    const aliases = aliasesFor("node");

    try std.testing.expectEqual(@as(usize, 0), aliases.len);
}

test "aliasesFor: rust returns empty slice" {
    const aliases = aliasesFor("rustc");

    try std.testing.expectEqual(@as(usize, 0), aliases.len);
}

test "aliasesFor: ruby returns empty slice" {
    const aliases = aliasesFor("ruby");

    try std.testing.expectEqual(@as(usize, 0), aliases.len);
}
