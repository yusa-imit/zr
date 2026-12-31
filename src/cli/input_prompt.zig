const std = @import("std");
const types = @import("../config/types.zig");

/// Errors from input collection and validation.
pub const InputError = error{
    RequiredInputMissing,
    InvalidInputType,
    InvalidInputChoice,
    InputMissing,
};

/// Validate a value against an InputPrompt's type and choices constraints.
pub fn validateInputValue(
    ip: types.InputPrompt,
    value: []const u8,
) InputError!void {
    // Type validation
    if (std.mem.eql(u8, ip.type, "number")) {
        _ = std.fmt.parseFloat(f64, value) catch {
            return InputError.InvalidInputType;
        };
    } else if (std.mem.eql(u8, ip.type, "bool")) {
        const valid = std.mem.eql(u8, value, "true") or
            std.mem.eql(u8, value, "false") or
            std.mem.eql(u8, value, "1") or
            std.mem.eql(u8, value, "0") or
            std.mem.eql(u8, value, "yes") or
            std.mem.eql(u8, value, "no");
        if (!valid) {
            return InputError.InvalidInputType;
        }
    }

    // Choices validation
    if (ip.choices.len > 0) {
        var valid_choice = false;
        for (ip.choices) |choice| {
            if (std.mem.eql(u8, value, choice)) {
                valid_choice = true;
                break;
            }
        }
        if (!valid_choice) {
            return InputError.InvalidInputChoice;
        }
    }
}

test "InputPrompt: validate number type accepts float" {
    const ip = types.InputPrompt{
        .name = "timeout",
        .prompt = "Timeout in seconds:",
        .type = "number",
    };
    try validateInputValue(ip, "3.14");
}

test "InputPrompt: validate number type rejects non-numeric" {
    const ip = types.InputPrompt{
        .name = "count",
        .prompt = "Count:",
        .type = "number",
    };
    try std.testing.expectError(InputError.InvalidInputType, validateInputValue(ip, "not-a-number"));
}

test "InputPrompt: validate bool type accepts true/false" {
    const ip = types.InputPrompt{
        .name = "debug",
        .prompt = "Enable debug:",
        .type = "bool",
    };
    try validateInputValue(ip, "true");
    try validateInputValue(ip, "false");
}

test "InputPrompt: validate bool type rejects invalid" {
    const ip = types.InputPrompt{
        .name = "verbose",
        .prompt = "Verbose:",
        .type = "bool",
    };
    try std.testing.expectError(InputError.InvalidInputType, validateInputValue(ip, "maybe"));
}

test "InputPrompt: validate choices constraint" {
    var choice_data = [_][]const u8{ "prod", "staging" };
    const ip = types.InputPrompt{
        .name = "env",
        .prompt = "Environment:",
        .choices = &choice_data,
    };

    try validateInputValue(ip, "prod");
    try std.testing.expectError(InputError.InvalidInputChoice, validateInputValue(ip, "invalid"));
}
