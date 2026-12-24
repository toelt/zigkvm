const std = @import("std");
const connection = @import("connection.zig");

const ConnContext = connection.ConnContext;
const connection_worker_count = 4;

const ConnectionWorker = struct {
    ctx: ConnContext,
    stream: ?std.Io.net.Stream = null,
    thread: ?std.Thread = null,
};

pub const ConnectionPool = struct {
    io: std.Io,
    workers: [connection_worker_count]ConnectionWorker,
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    mutex: std.Io.Mutex = .init,

    pub fn init(self: *ConnectionPool, io: std.Io, ctx: ConnContext) !void {
        self.* = .{ .io = io, .workers = undefined };
        for (&self.workers) |*worker| worker.* = .{ .ctx = ctx };
        errdefer self.deinit();

        for (&self.workers, 0..) |*worker, index| {
            worker.thread = try std.Thread.spawn(.{}, connectionWorkerMain, .{ self, index });
        }
    }

    pub fn deinit(self: *ConnectionPool) void {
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

    pub fn assign(self: *ConnectionPool, stream: std.Io.net.Stream) bool {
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
            connection.handleConnection(pool.workers[index].ctx, stream);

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
