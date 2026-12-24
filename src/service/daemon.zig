const std = @import("std");
const orchestrator = @import("../orchestrator.zig");
const locking = @import("../lock.zig");
const connection = @import("connection.zig");
const pool = @import("pool.zig");
const transport = @import("transport.zig");

/// Darwin `struct xucred` returned by getsockopt(LOCAL_PEERCRED); see sys/ucred.h.
const LocalPeerCred = extern struct {
    version: u32,
    uid: std.c.uid_t,
    ngroups: i16,
    groups: [16]std.c.gid_t,
};

const SOL_LOCAL: i32 = 0;
const LOCAL_PEERCRED: u32 = 0x001;

/// Verifies the connecting process runs under `expected_uid`. A failed or
/// truncated credential probe returns false so callers reject the peer.
fn peerMatchesUser(stream: std.Io.net.Stream, expected_uid: std.c.uid_t) bool {
    var cred: LocalPeerCred = undefined;
    var len: std.c.socklen_t = @sizeOf(LocalPeerCred);
    if (std.c.getsockopt(stream.socket.handle, SOL_LOCAL, LOCAL_PEERCRED, &cred, &len) != 0) return false;
    if (len < @sizeOf(LocalPeerCred)) return false;
    return cred.version == 0 and cred.uid == expected_uid;
}

fn peerIsSameUser(stream: std.Io.net.Stream) bool {
    return peerMatchesUser(stream, std.c.geteuid());
}

// Shutdown coordination shared with the signal handler.
var g_stop: ?*std.atomic.Value(bool) = null;

fn handleSignal(_: std.posix.SIG) callconv(.c) void {
    if (g_stop) |s| s.store(true, .seq_cst);
}

/// Installs SIGINT/SIGTERM handlers that flip `stop`.
pub fn installSignalHandlers(stop: *std.atomic.Value(bool)) void {
    g_stop = stop;
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = handleSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
}

/// Wakes a blocked accept() by making and closing a throwaway connection.
/// Call after `stop` has been set so the accept loop exits its wait.
pub fn requestShutdown(io: std.Io, socket_path: []const u8) void {
    transport.validateSocketPath(socket_path) catch return;
    const addr = std.Io.net.UnixAddress.init(socket_path) catch return;
    const stream = addr.connect(io) catch return;
    stream.close(io);
}

/// Returns true if another process holds the daemon lock.
pub fn isDaemonRunning(io: std.Io, lock_path: []const u8) !bool {
    return locking.isHeld(io, lock_path);
}

fn removeStaleSocket(io: std.Io, socket_path: []const u8) !void {
    const stat = std.Io.Dir.statFile(std.Io.Dir.cwd(), io, socket_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (stat.kind != .unix_domain_socket) return error.InvalidSocket;
    if (try locking.pathOwner(socket_path) != std.c.geteuid()) return error.NotOwner;
    try std.Io.Dir.deleteFileAbsolute(io, socket_path);
}

fn secureSocket(io: std.Io, socket_path: []const u8) !void {
    try std.Io.Dir.setFilePermissions(
        std.Io.Dir.cwd(),
        io,
        socket_path,
        std.Io.File.Permissions.fromMode(0o600),
        .{ .follow_symlinks = false },
    );
    const stat = try std.Io.Dir.statFile(std.Io.Dir.cwd(), io, socket_path, .{ .follow_symlinks = false });
    if (stat.kind != .unix_domain_socket) return error.InvalidSocket;
    if (stat.permissions.toMode() & 0o7777 != 0o600) return error.InsecureSocket;
    if (try locking.pathOwner(socket_path) != std.c.geteuid()) return error.NotOwner;
}

/// Runs the daemon: acquires the single-instance lock, listens on `socket_path`
/// (0600), and serves requests until `stop` is set.
pub fn run(
    io: std.Io,
    gpa: std.mem.Allocator,
    socket_path: []const u8,
    lock_path: []const u8,
    config_id: []const u8,
    orch: *orchestrator.Orchestrator,
    mutex: *std.Io.Mutex,
    stop: *std.atomic.Value(bool),
) !void {
    try transport.validateSocketPath(socket_path);
    if (std.fs.path.dirname(socket_path)) |dir| try locking.ensurePrivateDir(io, dir);
    if (std.fs.path.dirname(lock_path)) |dir| try locking.ensurePrivateDir(io, dir);

    var daemon_lock = try locking.Lock.acquire(io, lock_path);
    defer daemon_lock.release();

    // Remove a stale socket now that we hold the daemon lock.
    try removeStaleSocket(io, socket_path);

    const addr = try std.Io.net.UnixAddress.init(socket_path);
    var server = try addr.listen(io, .{});
    transport.logStderr(io, "daemon listening on {s}\n", .{socket_path});
    defer {
        server.deinit(io);
        std.Io.Dir.deleteFileAbsolute(io, socket_path) catch |err| {
            transport.logStderr(io, "failed to remove socket {s}: {s}\n", .{ socket_path, @errorName(err) });
        };
    }

    try secureSocket(io, socket_path);

    const ctx = connection.ConnContext{ .io = io, .gpa = gpa, .config_id = config_id, .orch = orch, .mutex = mutex, .stop = stop };
    var connection_pool: pool.ConnectionPool = undefined;
    try connection_pool.init(io, ctx);
    defer connection_pool.deinit();

    while (!stop.load(.acquire) and !connection_pool.stopping.load(.acquire)) {
        const stream = server.accept(io) catch |err| {
            if (stop.load(.acquire) or connection_pool.stopping.load(.acquire)) break;
            switch (err) {
                error.Canceled => break,
                else => continue,
            }
        };
        if (stop.load(.acquire) or connection_pool.stopping.load(.acquire)) {
            stream.close(io);
            break;
        }
        // Authenticate the peer independently of the socket directory mode.
        if (!peerIsSameUser(stream)) {
            transport.logStderr(io, "rejected IPC peer with unexpected credentials\n", .{});
            stream.close(io);
            continue;
        }
        if (!connection_pool.assign(stream)) stream.close(io);
    }
}

var test_counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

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
    try std.testing.expect(peerMatchesUser(accepted, self_uid));
    try std.testing.expect(!peerMatchesUser(accepted, self_uid +% 1));
}

test "stale socket cleanup rejects regular files" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const path = try arena.allocator().print("/tmp/zkd-stale-{d}", .{test_counter.fetchAdd(1, .monotonic)});
    var file = try std.Io.Dir.createFileAbsolute(io, path, .{});
    file.close(io);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    try std.testing.expectError(error.InvalidSocket, removeStaleSocket(io, path));
}
