//! TCP helpers shared by the live-reload server and the registry code.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = std.Io.net;
const posix = std.posix;
const net_util = @This();

pub const ListenError = net.IpAddress.ListenError || posix.SetSockOptError;

/// Listens on 127.0.0.1 with SO_REUSEADDR and without SO_REUSEPORT: a restart can reuse the port
/// at once, and a second server on the port still fails with `error.AddressInUse`. The
/// `reuse_address` option of std sets both on POSIX, which would let the second server succeed.
pub fn listenLoopback(io: Io, port: u16, backlog: u31) ListenError!net.Server {
    std.debug.assert(port > 0);
    std.debug.assert(backlog > 0);
    const address: net.IpAddress = .{ .ip4 = .loopback(port) };
    if (builtin.os.tag == .windows) {
        return address.listen(io, .{ .reuse_address = true, .kernel_backlog = backlog });
    }

    const rc = posix.system.socket(posix.AF.INET, posix.SOCK.STREAM, posix.IPPROTO.TCP);
    switch (posix.errno(rc)) {
        .SUCCESS => {},
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NFILE => return error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM => return error.SystemResources,
        else => |err| return posix.unexpectedErrno(err),
    }
    const handle: posix.socket_t = @intCast(rc);
    errdefer _ = posix.system.close(handle);

    const enable: c_int = 1;
    const enable_bytes = std.mem.asBytes(&enable);
    try posix.setsockopt(handle, posix.SOL.SOCKET, posix.SO.REUSEADDR, enable_bytes);

    const sockaddr: posix.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, port),
        // Network byte order: the bytes as they are in memory.
        .addr = @as(*align(1) const u32, @ptrCast(&address.ip4.bytes)).*,
    };
    const bound = posix.system.bind(handle, @ptrCast(&sockaddr), @sizeOf(posix.sockaddr.in));
    switch (posix.errno(bound)) {
        .SUCCESS => {},
        .ADDRINUSE => return error.AddressInUse,
        .ADDRNOTAVAIL => return error.AddressUnavailable,
        else => |err| return posix.unexpectedErrno(err),
    }
    switch (posix.errno(posix.system.listen(handle, backlog))) {
        .SUCCESS => {},
        .ADDRINUSE => return error.AddressInUse,
        else => |err| return posix.unexpectedErrno(err),
    }
    return .{ .socket = .{ .handle = handle, .address = address }, .options = {} };
}

pub fn connectLoopback(io: Io, port: u16) net.IpAddress.ConnectError!net.Stream {
    const address: net.IpAddress = .{ .ip4 = .loopback(port) };
    return address.connect(io, .{ .mode = .stream });
}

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

test "listenLoopback: a second listener on the port is refused" {
    const io = std.testing.io;
    var first = try listenLoopback(io, 45741, 1);
    defer first.deinit(io);
    try std.testing.expectError(error.AddressInUse, listenLoopback(io, 45741, 1));
}

test "listenLoopback: bytes travel both ways and closing reads as zero bytes" {
    const io = std.testing.io;
    var listener = try listenLoopback(io, 45742, 1);
    defer listener.deinit(io);
    const client = try connectLoopback(io, 45742);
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
