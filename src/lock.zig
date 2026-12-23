const std = @import("std");

/// Advisory single-owner lock backed by a file descriptor. The exclusive,
/// non-blocking lock is taken at acquisition time (atomically with open on
/// Darwin) and released when the file is closed.
pub const Lock = struct {
    io: std.Io,
    file: ?std.Io.File,

    pub const AcquireError = error{Busy} || std.Io.Dir.CreateDirPathError || std.Io.File.OpenError || std.Io.File.SetPermissionsError;

    pub fn acquire(io: std.Io, path: []const u8) AcquireError!Lock {
        if (std.fs.path.dirname(path)) |dir| {
            try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io, dir);
        }
        const file = std.Io.Dir.createFileAbsolute(io, path, .{
            .lock = .exclusive,
            .lock_nonblocking = true,
            .truncate = false,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
        }) catch |err| switch (err) {
            error.WouldBlock => return error.Busy,
            else => |e| return e,
        };
        file.setPermissions(io, std.Io.File.Permissions.fromMode(0o600)) catch |err| {
            file.close(io);
            return err;
        };
        return .{ .io = io, .file = file };
    }

    pub fn release(self: *Lock) void {
        if (self.file) |file| file.close(self.io);
        self.file = null;
    }
};

/// Creates or secures a directory that must only be accessible by its owner.
/// Symlinks and non-directory paths are rejected rather than followed.
pub fn ensurePrivateDir(io: std.Io, path: []const u8) !void {
    const initial: ?std.Io.File.Stat = std.Io.Dir.statFile(std.Io.Dir.cwd(), io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (initial) |stat| {
        if (stat.kind != .directory) return error.NotDir;
    }

    _ = try std.Io.Dir.createDirPathStatus(
        std.Io.Dir.cwd(),
        io,
        path,
        std.Io.File.Permissions.fromMode(0o700),
    );
    try std.Io.Dir.setFilePermissions(
        std.Io.Dir.cwd(),
        io,
        path,
        std.Io.File.Permissions.fromMode(0o700),
        .{ .follow_symlinks = false },
    );

    const stat = try std.Io.Dir.statFile(std.Io.Dir.cwd(), io, path, .{ .follow_symlinks = false });
    if (stat.kind != .directory) return error.NotDir;
    if (stat.permissions.toMode() & 0o7777 != 0o700) return error.InsecureDirectory;
}

/// Returns true if another process currently holds the exclusive lock at `path`
/// without creating the file as a side effect.
pub fn isHeld(io: std.Io, path: []const u8) !bool {
    const file = std.Io.Dir.openFileAbsolute(io, path, .{
        .mode = .read_write,
        .lock = .exclusive,
        .lock_nonblocking = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return false,
        error.WouldBlock => return true,
        else => return err,
    };
    file.close(io);
    return false;
}

var test_counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

fn tempPath(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    const tmp = std.c.getenv("TMPDIR") orelse "/tmp";
    const n = test_counter.fetchAdd(1, .monotonic);
    return allocator.print("{s}/zigkvm-test-{d}-{s}", .{ std.mem.span(tmp), n, name });
}

test "ensurePrivateDir enforces owner-only permissions" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const path = try tempPath(gpa, "private-dir");
    defer gpa.free(path);
    try std.Io.Dir.createDirAbsolute(io, path, std.Io.File.Permissions.fromMode(0o755));
    defer std.Io.Dir.deleteTree(std.Io.Dir.cwd(), io, path) catch {};

    try ensurePrivateDir(io, path);
    const stat = try std.Io.Dir.statFile(std.Io.Dir.cwd(), io, path, .{ .follow_symlinks = false });
    try std.testing.expect(stat.kind == .directory);
    try std.testing.expect((stat.permissions.toMode() & 0o7777) == 0o700);
}

test "isHeld propagates probe errors" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const parent = try tempPath(gpa, "not-directory");
    defer gpa.free(parent);

    var file = try std.Io.Dir.createFileAbsolute(io, parent, .{});
    file.close(io);
    defer std.Io.Dir.deleteFileAbsolute(io, parent) catch {};

    const invalid_path = try std.fs.path.join(gpa, &.{ parent, "daemon.lock" });
    defer gpa.free(invalid_path);
    try std.testing.expectError(error.NotDir, isHeld(io, invalid_path));
}

test "lock excludes concurrent acquirers" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const path = try tempPath(gpa, "lock");
    defer gpa.free(path);

    var held_lock = try Lock.acquire(io, path);
    try std.testing.expectError(error.Busy, Lock.acquire(io, path));
    try std.testing.expect(try isHeld(io, path));
    held_lock.release();
    try std.testing.expect(!try isHeld(io, path));

    var relocked = try Lock.acquire(io, path);
    relocked.release();
}
