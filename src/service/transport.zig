const std = @import("std");
const protocol = @import("protocol.zig");

const Response = protocol.Response;

/// Bounds each complete transport exchange, including trickled input: reading
/// one request line, writing one response, or writing one request line.
pub const ipc_timeout: std.Io.Timeout = .{
    .duration = .{
        .clock = .awake,
        .raw = std.Io.Duration.fromMilliseconds(if (@import("builtin").is_test) 150 else 2000),
    },
};

/// Bounds how long a client waits for the daemon to execute its request and
/// reply. The daemon only responds after the switch finishes, which can take
/// tens of seconds when `m1ddc` or HID++ calls reach their timeouts, so this
/// must stay much larger than `ipc_timeout`.
pub const response_timeout: std.Io.Timeout = .{
    .duration = .{
        .clock = .awake,
        .raw = std.Io.Duration.fromMilliseconds(if (@import("builtin").is_test) 1500 else 60_000),
    },
};

/// macOS sockaddr_un has a 104-byte sun_path including the terminating NUL.
/// Leave additional margin over Zig's generic UnixAddress limit.
pub const max_socket_path_len = std.Io.net.UnixAddress.max_len - 5;

pub fn validateSocketPath(path: []const u8) !void {
    if (path.len == 0 or path.len > max_socket_path_len) return error.SocketPathTooLong;
    _ = try std.Io.net.UnixAddress.init(path);
}

pub fn logStderr(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    if (@import("builtin").is_test) return;
    var buf: [512]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    std.Io.File.stderr().writeStreamingAll(io, s) catch {};
}

pub fn writeAllTimeout(io: std.Io, stream: std.Io.net.Stream, bytes: []const u8, deadline: std.Io.Timeout) !void {
    var written: usize = 0;
    while (written < bytes.len) {
        const result = try io.operateTimeout(.{
            .net_write = .{
                .socket_handle = stream.socket.handle,
                // NetWrite requires a data vector; the header carries the bytes and
                // a zero splat prevents the pattern from being sent twice.
                .header = bytes[written..],
                .data = &.{bytes[written..]},
                .splat = 0,
            },
        }, deadline);
        const n = try result.net_write;
        if (n == 0) return error.WriteFailed;
        written += n;
    }
}

pub fn writeResponse(io: std.Io, gpa: std.mem.Allocator, stream: std.Io.net.Stream, resp: Response) void {
    const json = std.json.Stringify.valueAlloc(gpa, resp, .{
        .emit_null_optional_fields = false,
    }) catch return;
    defer gpa.free(json);

    const deadline = ipc_timeout.toDeadline(io);
    writeAllTimeout(io, stream, json, deadline) catch return;
    writeAllTimeout(io, stream, "\n", deadline) catch return;
}

/// Reads one newline-terminated line using a single absolute deadline for the
/// complete request, rather than restarting the timeout after every byte.
pub fn readRequestLine(io: std.Io, stream: std.Io.net.Stream, buf: []u8, deadline: std.Io.Timeout) ![]const u8 {
    var used: usize = 0;
    while (used < buf.len) {
        var data = [_][]u8{buf[used..]};
        const result = try io.operateTimeout(.{ .net_read = .{
            .socket_handle = stream.socket.handle,
            .data = &data,
        } }, deadline);
        const read = try result.net_read;
        const n = read.data_len;
        if (n == 0) return error.EndOfStream;
        used += n;
        if (std.mem.indexOfScalar(u8, buf[0..used], '\n')) |newline| {
            return buf[0..newline];
        }
    }
    return error.StreamTooLong;
}

pub fn connectWithRetry(io: std.Io, socket_path: []const u8) !std.Io.net.Stream {
    try validateSocketPath(socket_path);
    const addr = try std.Io.net.UnixAddress.init(socket_path);
    var attempts: usize = 0;
    while (attempts <= 50) : (attempts += 1) {
        if (addr.connect(io)) |stream| return stream else |err| switch (err) {
            error.FileNotFound, error.ConnectionRefused => {
                if (attempts == 50) return err;
                std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
            },
            else => return err,
        }
    }
    return error.ConnectionRefused;
}

test "socket path length is validated" {
    var too_long: [max_socket_path_len + 1]u8 = @splat('a');
    try std.testing.expectError(error.SocketPathTooLong, validateSocketPath(&too_long));
    try std.testing.expectError(error.SocketPathTooLong, validateSocketPath(""));
    try validateSocketPath("/tmp/zigkvm-test.sock");
}
