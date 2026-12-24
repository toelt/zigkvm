const std = @import("std");
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");
const daemon = @import("daemon.zig");

const Request = protocol.Request;
const protocol_version = protocol.protocol_version;
const parseRequest = protocol.parseRequest;
const max_socket_path_len = transport.max_socket_path_len;
const validateSocketPath = transport.validateSocketPath;

var test_counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

test "socket path length is validated" {
    var too_long: [max_socket_path_len + 1]u8 = @splat('a');
    try std.testing.expectError(error.SocketPathTooLong, validateSocketPath(&too_long));
    try std.testing.expectError(error.SocketPathTooLong, validateSocketPath(""));
    try validateSocketPath("/tmp/zigkvm-test.sock");
}

test "peer credential probe requires the same user" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try arena.print("/tmp/zkd-peer-{d}.sock", .{test_counter.fetchAdd(1, .monotonic)});
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const addr = try std.Io.net.UnixAddress.init(path);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);

    const client = try addr.connect(io);
    defer client.close(io);
    const accepted = try server.accept(io);
    defer accepted.close(io);

    const self_uid = std.c.geteuid();
    try std.testing.expect(daemon.peerMatchesUser(accepted, self_uid));
    try std.testing.expect(!daemon.peerMatchesUser(accepted, self_uid +% 1));
}

test "stale socket cleanup rejects regular files" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const path = try arena.allocator().print("/tmp/zkd-stale-{d}", .{test_counter.fetchAdd(1, .monotonic)});
    var file = try std.Io.Dir.createFileAbsolute(io, path, .{});
    file.close(io);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    try std.testing.expectError(error.InvalidSocket, daemon.removeStaleSocket(io, path));
}

test "request/response json round-trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const req = Request{
        .version = protocol_version,
        .config_id = "/configs/work.yaml",
        .action = "switch",
        .target_host = "macbook",
        .only = &.{ .display, .mouse },
        .dry_run = true,
    };
    const json = try std.json.Stringify.valueAlloc(a, req, .{});
    const parsed = try parseRequest(a, json);
    try std.testing.expectEqual(protocol_version, parsed.version);
    try std.testing.expectEqualStrings("/configs/work.yaml", parsed.config_id);
    try std.testing.expectEqualStrings("switch", parsed.action);
    try std.testing.expectEqualStrings("macbook", parsed.target_host);
    try std.testing.expectEqual(@as(usize, 2), parsed.only.len);
    try std.testing.expect(parsed.dry_run);
}

test "request parser rejects unknown, missing, and duplicate values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectError(error.UnknownField, parseRequest(a, "{\"version\":4,\"config_id\":\"/configs/work.yaml\",\"action\":\"switch\",\"target_host\":\"macbook\",\"only\":[\"display\"],\"dry_run\":true,\"onyl\":[]}"));
    try std.testing.expectError(error.MissingField, parseRequest(a, "{\"version\":4,\"config_id\":\"/configs/work.yaml\",\"action\":\"switch\",\"target_host\":\"macbook\",\"only\":[\"display\"]}"));
    try std.testing.expectError(error.MissingField, parseRequest(a, "{\"version\":4,\"config_id\":\"/configs/work.yaml\",\"action\":\"switch\",\"target_host\":\"macbook\",\"dry_run\":true}"));
    try std.testing.expectError(error.DuplicateField, parseRequest(a, "{\"version\":4,\"config_id\":\"/configs/work.yaml\",\"action\":\"toggle\",\"dry_run\":true,\"dry_run\":false}"));
    try std.testing.expectError(error.EmptyComponentList, parseRequest(a, "{\"version\":4,\"config_id\":\"/configs/work.yaml\",\"action\":\"switch\",\"target_host\":\"macbook\",\"only\":[],\"dry_run\":true}"));
    try std.testing.expectError(error.DuplicateComponent, parseRequest(a, "{\"version\":4,\"config_id\":\"/configs/work.yaml\",\"action\":\"switch\",\"target_host\":\"macbook\",\"only\":[\"display\",\"display\"],\"dry_run\":true}"));
}
