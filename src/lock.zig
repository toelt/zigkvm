const std = @import("std");

/// Advisory single-owner lock backed by a file descriptor. The exclusive,
/// non-blocking lock is taken at acquisition time (atomically with open on
/// Darwin) and released when the file is closed.
pub const Lock = struct {
    io: std.Io,
    file: ?std.Io.File,

    /// Acquires the exclusive lock at `path`. Every acquisition re-asserts the
    /// owner-only directory, and the opened file must still be the regular,
    /// self-owned file named by `path`; otherwise this fails closed.
    pub fn acquire(io: std.Io, path: []const u8) !Lock {
        if (std.fs.path.dirname(path)) |dir| try ensurePrivateDir(io, dir);

        var attempt: usize = 0;
        while (attempt < 2) : (attempt += 1) {
            const file = std.Io.Dir.createFileAbsolute(io, path, .{
                .lock = .exclusive,
                .lock_nonblocking = true,
                .truncate = false,
                .permissions = std.Io.File.Permissions.fromMode(0o600),
            }) catch |err| switch (err) {
                error.WouldBlock => return error.Busy,
                else => |e| return e,
            };
            verifyLockIdentity(io, file, path) catch |err| {
                file.close(io);
                switch (err) {
                    // The path was replaced between create and verification;
                    // retry once so the winner locks the current inode.
                    error.LockReplaced => if (attempt + 1 < 2) continue else return err,
                    else => return err,
                }
            };
            file.setPermissions(io, std.Io.File.Permissions.fromMode(0o600)) catch |err| {
                file.close(io);
                return err;
            };
            return .{ .io = io, .file = file };
        }
        return error.LockReplaced;
    }

    pub fn release(self: *Lock) void {
        if (self.file) |file| file.close(self.io);
        self.file = null;
    }
};

/// Fetches metadata without following a final symlink. Used for ownership
/// checks that the portable Io.Stat does not expose.
fn pathStatNoFollow(path: []const u8) !std.c.Stat {
    var buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    if (path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    var st: std.c.Stat = undefined;
    if (std.c.fstatat(std.c.AT.FDCWD, @ptrCast(&buf), &st, std.c.AT.SYMLINK_NOFOLLOW) != 0) return error.StatFailed;
    return st;
}

/// Returns the uid owning `path` without following a final symlink.
pub fn pathOwner(path: []const u8) !std.c.uid_t {
    return (try pathStatNoFollow(path)).uid;
}

/// Ensures `file` (opened from `path`) is a regular file owned by this user
/// and is still the file that `path` names, so an advisory lock on the fd
/// cannot silently bind to a different inode than other processes probe.
fn verifyLockIdentity(io: std.Io, file: std.Io.File, path: []const u8) !void {
    const fd_stat = try file.stat(io);
    if (fd_stat.kind != .file) return error.NotLockFile;

    const path_stat = std.Io.Dir.statFile(std.Io.Dir.cwd(), io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.LockReplaced,
        else => |e| return e,
    };
    if (path_stat.kind != .file) return error.NotLockFile;
    if (path_stat.inode != fd_stat.inode) return error.LockReplaced;
    if (try pathOwner(path) != std.c.geteuid()) return error.NotOwner;
}

/// Creates or secures a directory that must only be accessible by its owner.
/// Symlinks, non-directory paths, and directories owned by another user are
/// rejected rather than followed or accepted.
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
    if (try pathOwner(path) != std.c.geteuid()) return error.NotOwner;
}

/// Returns true if another process currently holds the exclusive lock at `path`
/// without creating the file as a side effect. Unexpected probe errors are
/// propagated so callers fail closed.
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
    defer file.close(io);
    try verifyLockIdentity(io, file, path);
    return false;
}

var test_counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

fn tempPath(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    const tmp = std.c.getenv("TMPDIR") orelse "/tmp";
    const n = test_counter.fetchAdd(1, .monotonic);
    return allocator.print("{s}/zigkvm-test-{d}-{s}", .{ std.mem.span(tmp), n, name });
}

fn tempDir(allocator: std.mem.Allocator, io: std.Io, name: []const u8) ![]const u8 {
    const path = try tempPath(allocator, name);
    errdefer allocator.free(path);
    try std.Io.Dir.createDirAbsolute(io, path, std.Io.File.Permissions.fromMode(0o700));
    return path;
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

test "ensurePrivateDir rejects symlinked directories" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const dir = try tempPath(gpa, "private-real");
    defer gpa.free(dir);
    const link = try tempPath(gpa, "private-link");
    defer gpa.free(link);
    try ensurePrivateDir(io, dir);
    defer std.Io.Dir.deleteTree(std.Io.Dir.cwd(), io, dir) catch {};
    try std.Io.Dir.symLinkAbsolute(io, dir, link, .{ .is_directory = true });
    defer std.Io.Dir.deleteFileAbsolute(io, link) catch {};

    try std.testing.expectError(error.NotDir, ensurePrivateDir(io, link));
}

test "lock paths reject symlinks" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const dir = try tempDir(gpa, io, "lock-symlinks");
    defer gpa.free(dir);
    defer std.Io.Dir.deleteTree(std.Io.Dir.cwd(), io, dir) catch {};
    const target = try std.fs.path.join(gpa, &.{ dir, "target" });
    defer gpa.free(target);
    const link = try std.fs.path.join(gpa, &.{ dir, "link" });
    defer gpa.free(link);

    var file = try std.Io.Dir.createFileAbsolute(io, target, .{});
    file.close(io);
    try std.Io.Dir.symLinkAbsolute(io, target, link, .{});

    try std.testing.expectError(error.NotLockFile, Lock.acquire(io, link));
    try std.testing.expectError(error.NotLockFile, isHeld(io, link));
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
    const dir = try tempDir(gpa, io, "lock-exclusion");
    defer gpa.free(dir);
    defer std.Io.Dir.deleteTree(std.Io.Dir.cwd(), io, dir) catch {};
    const path = try std.fs.path.join(gpa, &.{ dir, "operation.lock" });
    defer gpa.free(path);

    var held_lock = try Lock.acquire(io, path);
    try std.testing.expectError(error.Busy, Lock.acquire(io, path));
    try std.testing.expect(try isHeld(io, path));
    held_lock.release();
    try std.testing.expect(!try isHeld(io, path));

    var relocked = try Lock.acquire(io, path);
    relocked.release();
}
