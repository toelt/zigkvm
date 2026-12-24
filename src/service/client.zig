const std = @import("std");
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");

const Request = protocol.Request;
const Response = protocol.Response;

/// Sends a Request to the running daemon. The response is allocated from
/// `allocator` (use an arena). `req.version` is always stamped with the
/// current protocol version.
pub fn send(
    io: std.Io,
    allocator: std.mem.Allocator,
    socket_path: []const u8,
    req_in: Request,
) !Response {
    const stream = try transport.connectWithRetry(io, socket_path);
    defer stream.close(io);

    var req = req_in;
    req.version = protocol.protocol_version;

    const json = try std.json.Stringify.valueAlloc(allocator, req, .{});
    defer allocator.free(json);

    // Writing the request is a local socket operation; the reply only arrives
    // after the daemon finishes executing and may legitimately take far longer.
    const write_deadline = transport.ipc_timeout.toDeadline(io);
    transport.writeAllTimeout(io, stream, json, write_deadline) catch |err| return err;
    transport.writeAllTimeout(io, stream, "\n", write_deadline) catch |err| return err;

    var rbuf: [64 * 1024]u8 = undefined;
    const line = try transport.readRequestLine(io, stream, &rbuf, transport.response_timeout.toDeadline(io));

    return std.json.parseFromSliceLeaky(Response, allocator, line, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
}
