//! TCP helpers for the check for a new version.

const std = @import("std");
const Io = std.Io;
const net = std.Io.net;
const net_util = @This();

/// Connects to an IP address literal or a host name.
pub fn connectHost(io: Io, host: []const u8, port: u16) !net.Stream {
    if (net.IpAddress.parse(host, port)) |address| {
        return address.connect(io, .{ .mode = .stream });
    } else |_| {}
    const name: net.HostName = try .init(host);
    return name.connect(io, port, .{ .mode = .stream });
}

/// A connection with the one method that zr's bounded readers ask of their source.
pub const Source = struct {
    io: Io,
    stream: net.Stream,

    pub fn read(source: Source, buffer: []u8) net.Stream.Reader.Error!usize {
        return net_util.read(source.io, source.stream, buffer);
    }
};

/// Writes all of `bytes` without buffering.
pub fn writeAll(io: Io, stream: net.Stream, bytes: []const u8) net.Stream.Writer.Error!void {
    var writer = stream.writer(io, &.{});
    writer.interface.writeAll(bytes) catch return writer.err.?;
}

/// Waits for data and returns how much arrived; 0 means the peer closed its side.
pub fn read(io: Io, stream: net.Stream, buffer: []u8) net.Stream.Reader.Error!usize {
    std.debug.assert(buffer.len > 0);
    var data = [_][]u8{buffer};
    return stream.read(io, &data);
}

test "bytes travel both ways and closing reads as zero bytes" {
    const io = std.testing.io;
    // The system takes a free port.
    const any_port: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try any_port.listen(io, .{});
    defer listener.deinit(io);
    const client = try connectHost(io, "127.0.0.1", listener.socket.address.getPort());
    const server = try listener.accept(io);
    defer server.close(io);

    var buffer: [8]u8 = undefined;
    try writeAll(io, client, "ping");
    try std.testing.expectEqualStrings("ping", buffer[0..try read(io, server, &buffer)]);
    try writeAll(io, server, "pong");
    try std.testing.expectEqualStrings("pong", buffer[0..try read(io, client, &buffer)]);
    client.close(io);
    try std.testing.expectEqual(@as(usize, 0), try read(io, server, &buffer));
}
