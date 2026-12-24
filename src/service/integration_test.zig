const std = @import("std");
const config_mod = @import("../config.zig");
const orchestrator = @import("../orchestrator.zig");
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");
const client = @import("client.zig");
const daemon = @import("daemon.zig");

const Response = protocol.Response;
const send = client.send;
const requestShutdown = daemon.requestShutdown;

var test_counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

fn serverRun(
    io: std.Io,
    gpa: std.mem.Allocator,
    socket_path: []const u8,
    lock_path: []const u8,
    config_id: []const u8,
    orch: *orchestrator.Orchestrator,
    mutex: *std.Io.Mutex,
    stop: *std.atomic.Value(bool),
) void {
    daemon.run(io, gpa, socket_path, lock_path, config_id, orch, mutex, stop) catch |err| {
        var buf: [256]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "serverRun failed: {s}\n", .{@errorName(err)}) catch return;
        std.Io.File.stderr().writeStreamingAll(io, s) catch {};
    };
}

fn sendRaw(io: std.Io, allocator: std.mem.Allocator, socket_path: []const u8, line: []const u8) !Response {
    const stream = try transport.connectWithRetry(io, socket_path);
    defer stream.close(io);

    const write_deadline = transport.ipc_timeout.toDeadline(io);
    transport.writeAllTimeout(io, stream, line, write_deadline) catch |err| return err;
    transport.writeAllTimeout(io, stream, "\n", write_deadline) catch |err| return err;

    var rbuf: [64 * 1024]u8 = undefined;
    const resp_line = try transport.readRequestLine(io, stream, &rbuf, transport.response_timeout.toDeadline(io));
    return std.json.parseFromSliceLeaky(Response, allocator, resp_line, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
}

test "client waits for a slow daemon response beyond the transport timeout" {
    const io = std.testing.io;
    const Slow = struct {
        fn run(io_ctx: std.Io, server: *std.Io.net.Server) void {
            const stream = server.accept(io_ctx) catch return;
            defer stream.close(io_ctx);
            var buf: [4096]u8 = undefined;
            _ = transport.readRequestLine(io_ctx, stream, &buf, transport.ipc_timeout.toDeadline(io_ctx)) catch return;
            // Longer than ipc_timeout (150ms in tests) but well inside
            // response_timeout (1500ms).
            std.Io.sleep(io_ctx, std.Io.Duration.fromMilliseconds(400), .awake) catch return;
            transport.writeResponse(io_ctx, std.heap.page_allocator, stream, .{ .code = "invalid" });
        }
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try arena.print("/tmp/zkd-slow-{d}.sock", .{test_counter.fetchAdd(1, .monotonic)});
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const addr = try std.Io.net.UnixAddress.init(path);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);

    const server_thread = try std.Thread.spawn(.{}, Slow.run, .{ io, &server });
    defer server_thread.join();

    const resp = try send(io, arena, path, .{
        .config_id = "/configs/slow.yaml",
        .action = "toggle",
        .dry_run = true,
    });
    try std.testing.expectEqualStrings("invalid", resp.code);
}

test "daemon serves requests over the unix socket" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dir_path = try arena.print("/tmp/zkd-{d}", .{test_counter.fetchAdd(1, .monotonic)});
    std.Io.Dir.deleteTree(std.Io.Dir.cwd(), io, dir_path) catch {};
    try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io, dir_path);
    defer std.Io.Dir.deleteTree(std.Io.Dir.cwd(), io, dir_path) catch {};

    const socket_path = try std.fs.path.join(arena, &.{ dir_path, "daemon.sock" });
    const lock_path = try std.fs.path.join(arena, &.{ dir_path, "daemon.lock" });
    const config_id = "/configs/test.yaml";

    const cfg = try arena.create(config_mod.Config);
    cfg.* = .{ .local_host = "a" };
    var orch = orchestrator.Orchestrator.init(cfg, gpa, arena, io, "", "");
    defer orch.deinit();
    var mutex: std.Io.Mutex = .init;
    var stop = std.atomic.Value(bool).init(false);

    const thread = try std.Thread.spawn(.{}, serverRun, .{ io, gpa, socket_path, lock_path, config_id, &orch, &mutex, &stop });
    var server_joined = false;
    defer {
        if (!server_joined) {
            stop.store(true, .seq_cst);
            requestShutdown(io, socket_path);
            thread.join();
        }
    }

    // Wait for the socket to be ready.
    var ready = false;
    var attempts: usize = 0;
    while (attempts < 200 and !ready) : (attempts += 1) {
        std.Io.Dir.accessAbsolute(io, socket_path, .{ .read = true }) catch {
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
            continue;
        };
        ready = true;
    }
    try std.testing.expect(ready);
    const socket_stat = try std.Io.Dir.statFile(std.Io.Dir.cwd(), io, socket_path, .{ .follow_symlinks = false });
    try std.testing.expect(socket_stat.kind == .unix_domain_socket);
    try std.testing.expect((socket_stat.permissions.toMode() & 0o7777) == 0o600);

    // Unknown target -> invalid, without touching hardware.
    const resp = try send(io, arena, socket_path, .{ .config_id = config_id, .action = "switch", .target_host = "bogus", .only = &.{.display}, .dry_run = true });
    try std.testing.expectEqualStrings("invalid", resp.code);
    try std.testing.expectEqualStrings("InvalidTarget", resp.@"error");
    try std.testing.expect(resp.record == null);

    // Unsupported protocol version -> invalid.
    const bad_version = try sendRaw(io, arena, socket_path, "{\"version\":999,\"action\":\"toggle\",\"dry_run\":false}");
    try std.testing.expectEqualStrings("invalid", bad_version.code);

    // Unknown fields and missing safety-critical fields are rejected before execution.
    const unknown_field = try sendRaw(io, arena, socket_path, "{\"version\":4,\"config_id\":\"/configs/test.yaml\",\"action\":\"switch\",\"target_host\":\"b\",\"only\":[\"display\"],\"dry_run\":true,\"dry-run\":true}");
    try std.testing.expectEqualStrings("invalid", unknown_field.code);
    try std.testing.expectEqualStrings("invalid request", unknown_field.@"error");
    try std.testing.expect(unknown_field.record == null);
    const missing_dry_run = try sendRaw(io, arena, socket_path, "{\"version\":4,\"config_id\":\"/configs/test.yaml\",\"action\":\"toggle\"}");
    try std.testing.expectEqualStrings("invalid", missing_dry_run.code);
    try std.testing.expect(missing_dry_run.record == null);

    // A request for another configuration must not execute on this daemon.
    const wrong_config = try sendRaw(io, arena, socket_path, "{\"version\":4,\"config_id\":\"/configs/other.yaml\",\"action\":\"toggle\",\"dry_run\":false}");
    try std.testing.expectEqualStrings("invalid", wrong_config.code);
    try std.testing.expectEqualStrings("configuration mismatch", wrong_config.@"error");
    try std.testing.expect(wrong_config.record == null);

    // Unknown action -> invalid.
    const bad_action = try send(io, arena, socket_path, .{ .config_id = config_id, .action = "explode" });
    try std.testing.expectEqualStrings("invalid", bad_action.code);

    // A trickling client must not prevent another request from being served.
    const addr = try std.Io.net.UnixAddress.init(socket_path);
    const trickler = try addr.connect(io);
    var trickle_stop = std.atomic.Value(bool).init(false);
    const Trickler = struct {
        fn run(stream: std.Io.net.Stream, io_ctx: std.Io, stop_flag: *std.atomic.Value(bool)) void {
            var wbuf: [16]u8 = undefined;
            var writer = stream.writer(io_ctx, &wbuf);
            var count: usize = 0;
            while (!stop_flag.load(.acquire) and count < 100) : (count += 1) {
                writer.interface.writeAll("x") catch return;
                writer.interface.flush() catch return;
                std.Io.sleep(io_ctx, std.Io.Duration.fromMilliseconds(20), .awake) catch return;
            }
        }
    };
    const trickler_thread = try std.Thread.spawn(.{}, Trickler.run, .{ trickler, io, &trickle_stop });
    defer {
        trickle_stop.store(true, .seq_cst);
        trickler_thread.join();
        trickler.close(io);
    }
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(20), .awake) catch {};

    const after_trickle = try send(io, arena, socket_path, .{ .config_id = config_id, .action = "explode" });
    try std.testing.expectEqualStrings("invalid", after_trickle.code);

    // Shutdown must wake the active trickler and join the server promptly.
    stop.store(true, .seq_cst);
    const shutdown_started = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    requestShutdown(io, socket_path);
    thread.join();
    server_joined = true;
    const shutdown_elapsed = std.Io.Timestamp.now(io, .awake).toMilliseconds() - shutdown_started;
    try std.testing.expect(shutdown_elapsed < 500);
}
