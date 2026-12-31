//! What `zr init --detect` knows about a language: whether a directory holds a project of it, and
//! which tasks such a project has. The caller owns what the functions return.

const std = @import("std");

/// Project detection result
pub const ProjectInfo = struct {
    detected: bool,
    confidence: u8, // 0-100
    files_found: []const []const u8, // e.g., ["package.json", "node_modules/"]
};

/// Language-specific toolchain provider interface
pub const LanguageProvider = struct {
    /// Name of the language/toolchain (e.g., "node", "python")
    name: []const u8,

    /// Detect if this language is used in a project directory
    detectProject: *const fn (io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) anyerror!ProjectInfo,

    /// Extract common tasks from project (e.g., npm scripts, Makefile targets)
    /// Returns null if not implemented
    extractTasks: ?*const fn (io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) anyerror![]TaskSuggestion,

    /// Suggested task for auto-generation
    pub const TaskSuggestion = struct {
        name: []const u8,
        command: []const u8,
        description: []const u8,
    };
};
