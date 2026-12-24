const std = @import("std");
const fs_util = @import("../util/fs_util.zig");
const jsonrpc_types = @import("../jsonrpc/types.zig");
const jsonrpc_parser = @import("../jsonrpc/parser.zig");
const document_mod = @import("document.zig");
const handlers = @import("handlers.zig");
const completion_mod = @import("completion.zig");
const hover_mod = @import("hover.zig");
const definition_mod = @import("definition.zig");
const message_reader = @import("message_reader.zig");

/// LSP server state
pub const Server = struct {
    allocator: std.mem.Allocator,
    doc_store: document_mod.DocumentStore,
    initialized: bool = false,
    shutdown_requested: bool = false,

    pub fn init(allocator: std.mem.Allocator) Server {
        return Server{
            .allocator = allocator,
            .doc_store = document_mod.DocumentStore.init(allocator),
        };
    }

    pub fn deinit(self: *Server) void {
        self.doc_store.deinit();
    }

    /// Main server loop - read from stdin, write to stdout
    pub fn run(self: *Server, io: std.Io) !void {
        var stdin: fs_util.Source = .{ .io = io, .file = std.Io.File.stdin() };
        const stdout = std.Io.File.stdout();

        var reader: message_reader.MessageReader = .{};

        while (!self.shutdown_requested) {
            const json_buf = reader.next(self.allocator, &stdin) catch |err| switch (err) {
                // A header block without a usable length carries no message; read the next one.
                error.MissingContentLength => continue,
                else => return err,
            } orelse return;
            defer self.allocator.free(json_buf);

            try self.handleMessage(io, json_buf, stdout);
        }
    }

    fn handleMessage(self: *Server, io: std.Io, json: []const u8, stdout: std.Io.File) !void {
        var message = jsonrpc_parser.parseMessage(self.allocator, json) catch |err| {
            std.debug.print("LSP: failed to parse message: {}\n", .{err});
            return;
        };
        defer message.deinit(self.allocator);

        switch (message) {
            .request => |req| {
                const response_json = try self.handleRequest(io, req);
                if (response_json) |resp_json| {
                    defer self.allocator.free(resp_json);
                    try self.writeResponse(io, stdout, resp_json);
                }
            },
            .notification => |notif| {
                const notif_json = try self.handleNotification(io, notif);
                if (notif_json) |resp_json| {
                    defer self.allocator.free(resp_json);
                    try self.writeResponse(io, stdout, resp_json);
                }
            },
            .response, .error_response => {
                // Server doesn't handle responses/errors (only sends them)
            },
        }
    }

    fn writeResponse(self: *Server, io: std.Io, stdout: std.Io.File, json: []const u8) !void {
        const header = try std.fmt.allocPrint(self.allocator, "Content-Length: {d}\r\n\r\n", .{json.len});
        defer self.allocator.free(header);

        try stdout.writeStreamingAll(io, header);
        try stdout.writeStreamingAll(io, json);
        // Don't call sync() - writeAll() is unbuffered and sync() fails on pipes/TTYs
    }

    /// Handle JSON-RPC request (expects response)
    fn handleRequest(self: *Server, io: std.Io, request: jsonrpc_types.Request) !?[]const u8 {
        if (std.mem.eql(u8, request.method, "initialize")) {
            self.initialized = true;
            return try handlers.handleInitialize(self.allocator, &request);
        } else if (std.mem.eql(u8, request.method, "shutdown")) {
            // Don't set shutdown_requested here - wait for exit notification
            return try handlers.handleShutdown(self.allocator, &request);
        } else if (std.mem.eql(u8, request.method, "textDocument/completion")) {
            if (!self.initialized) {
                return try self.errorResponse(request.id, .server_not_initialized, "Server not initialized");
            }
            const params = request.params orelse return try self.errorResponse(request.id, .invalid_params, "Missing params");
            return try completion_mod.handleCompletion(io, self.allocator, &request, params, &self.doc_store);
        } else if (std.mem.eql(u8, request.method, "textDocument/hover")) {
            if (!self.initialized) {
                return try self.errorResponse(request.id, .server_not_initialized, "Server not initialized");
            }
            const params = request.params orelse return try self.errorResponse(request.id, .invalid_params, "Missing params");
            return try hover_mod.handleHover(io, self.allocator, &request, params, &self.doc_store);
        } else if (std.mem.eql(u8, request.method, "textDocument/definition")) {
            if (!self.initialized) {
                return try self.errorResponse(request.id, .server_not_initialized, "Server not initialized");
            }
            const params = request.params orelse return try self.errorResponse(request.id, .invalid_params, "Missing params");
            return try definition_mod.handleDefinition(self.allocator, &request, params, &self.doc_store);
        } else {
            // Unknown method
            if (!self.initialized) {
                return try self.errorResponse(request.id, .server_not_initialized, "Server not initialized");
            }
            return try self.errorResponse(request.id, .method_not_found, "Method not found");
        }
    }

    /// Handle JSON-RPC notification (no response expected)
    fn handleNotification(
        self: *Server,
        io: std.Io,
        notification: jsonrpc_types.Notification,
    ) !?[]const u8 {
        if (std.mem.eql(u8, notification.method, "initialized")) {
            try handlers.handleInitialized();
            return null;
        } else if (std.mem.eql(u8, notification.method, "exit")) {
            self.shutdown_requested = true;
            return null;
        } else if (std.mem.eql(u8, notification.method, "textDocument/didOpen")) {
            const params = notification.params orelse return null;
            return try handlers.handleDidOpen(io, self.allocator, params, &self.doc_store);
        } else if (std.mem.eql(u8, notification.method, "textDocument/didChange")) {
            const params = notification.params orelse return null;
            return try handlers.handleDidChange(io, self.allocator, params, &self.doc_store);
        } else if (std.mem.eql(u8, notification.method, "textDocument/didClose")) {
            const params = notification.params orelse return null;
            try handlers.handleDidClose(params, &self.doc_store);
            return null;
        } else {
            // Unknown notification - ignore
            return null;
        }
    }

    /// Create error response
    fn errorResponse(self: *Server, id: jsonrpc_types.MessageId, code: jsonrpc_types.ErrorCode, message: []const u8) ![]const u8 {
        const msg_copy = try self.allocator.dupe(u8, message);
        defer self.allocator.free(msg_copy);

        const error_obj = jsonrpc_types.ErrorObject{
            .code = code,
            .message = msg_copy,
        };

        const id_json = switch (id) {
            .string => |s| try std.fmt.allocPrint(self.allocator, "\"{s}\"", .{s}),
            .number => |n| try std.fmt.allocPrint(self.allocator, "{d}", .{n}),
            .null_id => try self.allocator.dupe(u8, "null"),
        };
        defer self.allocator.free(id_json);

        return std.fmt.allocPrint(self.allocator,
            \\{{"jsonrpc":"2.0","id":{s},"error":{{"code":{d},"message":"{s}"}}}}
        , .{ id_json, @backingInt(error_obj.code), error_obj.message });
    }
};

/// Entry point for LSP server
pub fn serve(io: std.Io, allocator: std.mem.Allocator) !u8 {
    var server = Server.init(allocator);
    defer server.deinit();

    try server.run(io);
    return 0;
}

test "Server - init and deinit" {
    const allocator = std.testing.allocator;
    var server = Server.init(allocator);
    defer server.deinit();

    try std.testing.expect(!server.initialized);
    try std.testing.expect(!server.shutdown_requested);
}
