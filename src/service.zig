const std = @import("std");
const orchestrator = @import("orchestrator.zig");
const locking = @import("lock.zig");

pub const protocol_version: i64 = 4;

/// Bounds each complete transport exchange, including trickled input: reading
/// one request line, writing one response, or writing one request line.
const ipc_timeout: std.Io.Timeout = .{
    .duration = .{
        .clock = .awake,
        .raw = std.Io.Duration.fromMilliseconds(if (@import("builtin").is_test) 150 else 2000),
    },
};

/// Bounds how long a client waits for the daemon to execute its request and
/// reply. The daemon only responds after the switch finishes, which can take
/// tens of seconds when `m1ddc` or HID++ calls reach their timeouts, so this
/// must stay much larger than `ipc_timeout`.
const response_timeout: std.Io.Timeout = .{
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

/// Versioned JSON-line IPC command accepted by the daemon.
pub const Request = struct {
    version: i64 = 0,
    config_id: []const u8 = "",
    action: []const u8 = "",
    target_host: []const u8 = "",
    only: []const orchestrator.Component = &.{},
    dry_run: bool = false,
};

/// Optional wire fields let the decoder distinguish missing values from explicit
/// false/empty values before constructing the concrete request used by the daemon.
const RequestMessage = struct {
    version: ?i64 = null,
    config_id: ?[]const u8 = null,
    action: ?[]const u8 = null,
    target_host: ?[]const u8 = null,
    only: ?[]const orchestrator.Component = null,
    dry_run: ?bool = null,
};

fn parseRequest(allocator: std.mem.Allocator, line: []const u8) !Request {
    const msg = try std.json.parseFromSliceLeaky(RequestMessage, allocator, line, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
        .duplicate_field_behavior = .@"error",
    });

    const action = msg.action orelse return error.MissingField;
    const is_toggle = std.mem.eql(u8, action, "toggle");
    const is_switch = std.mem.eql(u8, action, "switch");
    if (!is_toggle and !is_switch) return error.UnknownAction;

    const dry_run = msg.dry_run orelse return error.MissingField;
    const version = msg.version orelse return error.MissingField;
    const config_id = msg.config_id orelse return error.MissingField;

    var target_host: []const u8 = "";
    var only: []const orchestrator.Component = &.{};
    if (is_switch) {
        target_host = msg.target_host orelse return error.MissingField;
        if (target_host.len == 0) return error.MissingField;
        only = msg.only orelse return error.MissingField;
        try orchestrator.validateComponents(only);
    } else {
        target_host = msg.target_host orelse "";
        only = msg.only orelse &.{};
    }

    return .{
        .version = version,
        .config_id = config_id,
        .action = action,
        .target_host = target_host,
        .only = only,
        .dry_run = dry_run,
    };
}

/// Response returned by the daemon for a Request.
pub const Response = struct {
    record: ?orchestrator.OperationRecord = null,
    @"error": []const u8 = "",
    code: []const u8 = "",
};

const ConnContext = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    config_id: []const u8,
    orch: *orchestrator.Orchestrator,
    mutex: *std.Io.Mutex,
    stop: *std.atomic.Value(bool),
};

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
    validateSocketPath(socket_path) catch return;
    const addr = std.Io.net.UnixAddress.init(socket_path) catch return;
    const stream = addr.connect(io) catch return;
    stream.close(io);
}

/// Returns true if another process holds the daemon lock.
pub fn isDaemonRunning(io: std.Io, lock_path: []const u8) !bool {
    return locking.isHeld(io, lock_path);
}

fn logStderr(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    if (@import("builtin").is_test) return;
    var buf: [512]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    std.Io.File.stderr().writeStreamingAll(io, s) catch {};
}

fn writeAllTimeout(io: std.Io, stream: std.Io.net.Stream, bytes: []const u8, deadline: std.Io.Timeout) !void {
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

fn writeResponse(io: std.Io, gpa: std.mem.Allocator, stream: std.Io.net.Stream, resp: Response) void {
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
fn readRequestLine(io: std.Io, stream: std.Io.net.Stream, buf: []u8, deadline: std.Io.Timeout) ![]const u8 {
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

fn handleConnection(ctx: ConnContext, stream: std.Io.net.Stream) void {
    if (ctx.stop.load(.acquire)) return;

    var rbuf: [64 * 1024]u8 = undefined;
    const line = readRequestLine(ctx.io, stream, &rbuf, ipc_timeout.toDeadline(ctx.io)) catch |err| {
        if (err == error.Timeout) {
            logStderr(ctx.io, "request read timeout\n", .{});
        } else {
            writeResponse(ctx.io, ctx.gpa, stream, .{ .@"error" = "invalid request", .code = "invalid" });
        }
        return;
    };

    var conn_arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer conn_arena_state.deinit();
    const conn_arena = conn_arena_state.allocator();

    const req = parseRequest(conn_arena, line) catch |err| {
        const message = if (err == error.UnknownAction) "unknown action" else "invalid request";
        writeResponse(ctx.io, ctx.gpa, stream, .{ .@"error" = message, .code = "invalid" });
        return;
    };

    if (req.version != protocol_version) {
        writeResponse(ctx.io, ctx.gpa, stream, .{ .@"error" = "unsupported protocol version", .code = "invalid" });
        return;
    }

    if (!std.mem.eql(u8, req.config_id, ctx.config_id)) {
        writeResponse(ctx.io, ctx.gpa, stream, .{ .@"error" = "configuration mismatch", .code = "invalid" });
        return;
    }

    const is_toggle = std.mem.eql(u8, req.action, "toggle");
    const is_switch = std.mem.eql(u8, req.action, "switch");
    if (!is_toggle and !is_switch) {
        writeResponse(ctx.io, ctx.gpa, stream, .{ .@"error" = "unknown action", .code = "invalid" });
        return;
    }
    logStderr(ctx.io, "request: action={s} dry_run={}\n", .{ req.action, req.dry_run });

    // Serialize access to the orchestrator (it shares an arena and device state
    // with the hotkey trigger thread) and format the response while holding it.
    if (ctx.stop.load(.acquire)) return;
    var resp = Response{};
    {
        ctx.mutex.lockUncancelable(ctx.io);
        defer ctx.mutex.unlock(ctx.io);
        if (ctx.stop.load(.acquire)) return;

        if (is_toggle) {
            if (ctx.orch.toggle(req.dry_run)) |rec| {
                resp.record = rec.*;
                resp.code = orchestrator.classify(rec, null);
                if (resp.code.len > 0) resp.@"error" = if (rec.err.len > 0) rec.err else (rec.state_error orelse "");
            } else |err| {
                resp.@"error" = @errorName(err);
                resp.code = orchestrator.classify(null, err);
            }
        } else {
            if (ctx.orch.switchHost(req.target_host, req.only, req.dry_run)) |rec| {
                resp.record = rec.*;
                resp.code = orchestrator.classify(rec, null);
                if (resp.code.len > 0) resp.@"error" = if (rec.err.len > 0) rec.err else (rec.state_error orelse "");
            } else |err| {
                resp.@"error" = @errorName(err);
                resp.code = orchestrator.classify(null, err);
            }
        }

        // Serialize while holding the mutex: the record and its strings live in
        // the orchestrator's per-operation arena, which the next operation resets.
        writeResponse(ctx.io, ctx.gpa, stream, resp);
    }
}

const connection_worker_count = 4;

const ConnectionWorker = struct {
    ctx: ConnContext,
    stream: ?std.Io.net.Stream = null,
    thread: ?std.Thread = null,
};

const ConnectionPool = struct {
    io: std.Io,
    workers: [connection_worker_count]ConnectionWorker,
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    mutex: std.Io.Mutex = .init,

    fn init(self: *ConnectionPool, io: std.Io, ctx: ConnContext) !void {
        self.* = .{ .io = io, .workers = undefined };
        for (&self.workers) |*worker| worker.* = .{ .ctx = ctx };
        errdefer self.deinit();

        for (&self.workers, 0..) |*worker, index| {
            worker.thread = try std.Thread.spawn(.{}, connectionWorkerMain, .{ self, index });
        }
    }

    fn deinit(self: *ConnectionPool) void {
        self.stopping.store(true, .release);

        // Shutdown wakes socket I/O without closing descriptors underneath the
        // workers. Workers close their own streams while holding this mutex.
        self.mutex.lockUncancelable(self.io);
        for (&self.workers) |*worker| {
            if (worker.stream) |stream| stream.shutdown(self.io, .both) catch {};
        }
        self.mutex.unlock(self.io);

        for (&self.workers) |*worker| {
            if (worker.thread) |thread| {
                thread.join();
                worker.thread = null;
            }
        }
    }

    fn assign(self: *ConnectionPool, stream: std.Io.net.Stream) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping.load(.acquire)) return false;

        for (&self.workers) |*worker| {
            if (worker.thread != null and worker.stream == null) {
                worker.stream = stream;
                return true;
            }
        }
        return false;
    }
};

fn connectionWorkerMain(pool: *ConnectionPool, index: usize) void {
    const io = pool.io;
    while (!pool.stopping.load(.acquire)) {
        pool.mutex.lockUncancelable(io);
        const maybe_stream = pool.workers[index].stream;
        pool.mutex.unlock(io);

        if (maybe_stream) |stream| {
            handleConnection(pool.workers[index].ctx, stream);

            // Serialize close with pool shutdown so shutdown never calls
            // shutdown(2) on a descriptor that has already been reused.
            pool.mutex.lockUncancelable(io);
            stream.close(io);
            pool.workers[index].stream = null;
            pool.mutex.unlock(io);
        } else {
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {
                pool.stopping.store(true, .release);
                return;
            };
        }
    }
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
    try validateSocketPath(socket_path);
    if (std.fs.path.dirname(socket_path)) |dir| try locking.ensurePrivateDir(io, dir);
    if (std.fs.path.dirname(lock_path)) |dir| try locking.ensurePrivateDir(io, dir);

    var daemon_lock = try locking.Lock.acquire(io, lock_path);
    defer daemon_lock.release();

    // Remove a stale socket now that we hold the daemon lock.
    try removeStaleSocket(io, socket_path);

    const addr = try std.Io.net.UnixAddress.init(socket_path);
    var server = try addr.listen(io, .{});
    logStderr(io, "daemon listening on {s}\n", .{socket_path});
    defer {
        server.deinit(io);
        std.Io.Dir.deleteFileAbsolute(io, socket_path) catch |err| {
            logStderr(io, "failed to remove socket {s}: {s}\n", .{ socket_path, @errorName(err) });
        };
    }

    try secureSocket(io, socket_path);

    const ctx = ConnContext{ .io = io, .gpa = gpa, .config_id = config_id, .orch = orch, .mutex = mutex, .stop = stop };
    var pool: ConnectionPool = undefined;
    try pool.init(io, ctx);
    defer pool.deinit();

    while (!stop.load(.acquire) and !pool.stopping.load(.acquire)) {
        const stream = server.accept(io) catch |err| {
            if (stop.load(.acquire) or pool.stopping.load(.acquire)) break;
            switch (err) {
                error.Canceled => break,
                else => continue,
            }
        };
        if (stop.load(.acquire) or pool.stopping.load(.acquire)) {
            stream.close(io);
            break;
        }
        // Authenticate the peer independently of the socket directory mode.
        if (!peerIsSameUser(stream)) {
            logStderr(io, "rejected IPC peer with unexpected credentials\n", .{});
            stream.close(io);
            continue;
        }
        if (!pool.assign(stream)) stream.close(io);
    }
}

fn connectWithRetry(io: std.Io, socket_path: []const u8) !std.Io.net.Stream {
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

/// Sends a Request to the running daemon. The response is allocated from
/// `allocator` (use an arena). `req.version` is always stamped with the
/// current protocol version.
pub fn send(
    io: std.Io,
    allocator: std.mem.Allocator,
    socket_path: []const u8,
    req_in: Request,
) !Response {
    const stream = try connectWithRetry(io, socket_path);
    defer stream.close(io);

    var req = req_in;
    req.version = protocol_version;

    const json = try std.json.Stringify.valueAlloc(allocator, req, .{});
    defer allocator.free(json);

    // Writing the request is a local socket operation; the reply only arrives
    // after the daemon finishes executing and may legitimately take far longer.
    const write_deadline = ipc_timeout.toDeadline(io);
    writeAllTimeout(io, stream, json, write_deadline) catch |err| return err;
    writeAllTimeout(io, stream, "\n", write_deadline) catch |err| return err;

    var rbuf: [64 * 1024]u8 = undefined;
    const line = try readRequestLine(io, stream, &rbuf, response_timeout.toDeadline(io));

    return std.json.parseFromSliceLeaky(Response, allocator, line, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
}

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
    run(io, gpa, socket_path, lock_path, config_id, orch, mutex, stop) catch |err| {
        var buf: [256]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "serverRun failed: {s}\n", .{@errorName(err)}) catch return;
        std.Io.File.stderr().writeStreamingAll(io, s) catch {};
    };
}

fn sendRaw(io: std.Io, allocator: std.mem.Allocator, socket_path: []const u8, line: []const u8) !Response {
    const stream = try connectWithRetry(io, socket_path);
    defer stream.close(io);

    const write_deadline = ipc_timeout.toDeadline(io);
    writeAllTimeout(io, stream, line, write_deadline) catch |err| return err;
    writeAllTimeout(io, stream, "\n", write_deadline) catch |err| return err;

    var rbuf: [64 * 1024]u8 = undefined;
    const resp_line = try readRequestLine(io, stream, &rbuf, response_timeout.toDeadline(io));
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
            _ = readRequestLine(io_ctx, stream, &buf, ipc_timeout.toDeadline(io_ctx)) catch return;
            // Longer than ipc_timeout (150ms in tests) but well inside
            // response_timeout (1500ms).
            std.Io.sleep(io_ctx, std.Io.Duration.fromMilliseconds(400), .awake) catch return;
            writeResponse(io_ctx, std.heap.page_allocator, stream, .{ .code = "invalid" });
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
    const config_mod = @import("config.zig");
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
