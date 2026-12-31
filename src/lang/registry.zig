//! The languages that `zr init --detect` knows.

const std = @import("std");
const provider = @import("provider.zig");
const LanguageProvider = provider.LanguageProvider;

// Import all language providers
const node = @import("node.zig");
const python = @import("python.zig");
const zig_lang = @import("zig.zig");
const go = @import("go.zig");
const rust = @import("rust.zig");
const deno = @import("deno.zig");
const bun = @import("bun.zig");
const java = @import("java.zig");
const csharp = @import("csharp.zig");
const ruby = @import("ruby.zig");

/// Get all registered providers
/// Returns a compile-time constant slice of all registered language providers
pub fn getAllProviders() []const *const LanguageProvider {
    const providers = &[_]*const LanguageProvider{
        &node.NodeProvider,
        &python.PythonProvider,
        &zig_lang.ZigProvider,
        &go.GoProvider,
        &rust.RustProvider,
        &deno.DenoProvider,
        &bun.BunProvider,
        &java.JavaProvider,
        &csharp.CSharpProvider,
        &ruby.RubyProvider,
    };
    return providers;
}

/// Detect which languages are used in a project directory
/// Returns a list of detected languages sorted by confidence
pub fn detectProjectLanguages(io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) ![]DetectedLanguage {
    var detected = std.ArrayList(DetectedLanguage).empty;
    errdefer detected.deinit(allocator);

    const all_providers = getAllProviders();
    for (all_providers) |lang_provider| {
        const info = try lang_provider.detectProject(io, allocator, dir_path);
        if (info.detected) {
            try detected.append(allocator, .{
                .provider = lang_provider,
                .confidence = info.confidence,
                .files_found = info.files_found,
            });
        } else {
            // Free files_found if not detected
            allocator.free(info.files_found);
        }
    }

    // Sort by confidence (descending)
    const items = try detected.toOwnedSlice(allocator);
    std.mem.sort(DetectedLanguage, items, {}, compareByConfidence);

    return items;
}

pub const DetectedLanguage = struct {
    provider: *const LanguageProvider,
    confidence: u8,
    files_found: []const []const u8,

    pub fn deinit(self: *DetectedLanguage, allocator: std.mem.Allocator) void {
        allocator.free(self.files_found);
    }
};

fn compareByConfidence(_: void, a: DetectedLanguage, b: DetectedLanguage) bool {
    return a.confidence > b.confidence;
}

test "getAllProviders" {
    const providers = getAllProviders();
    try std.testing.expectEqual(@as(usize, 10), providers.len);
}
