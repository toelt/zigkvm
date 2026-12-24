const std = @import("std");

pub fn supportDir(allocator: std.mem.Allocator) ![]const u8 {
    const home = std.c.getenv("HOME") orelse return error.MissingHome;
    return std.fs.path.join(allocator, &.{ std.mem.span(home), "Library", "Application Support", "ZigKVM" });
}

pub fn defaultConfigPath(allocator: std.mem.Allocator) ![]const u8 {
    const dir = try supportDir(allocator);
    return std.fs.path.join(allocator, &.{ dir, "config.yaml" });
}

pub fn defaultStatePath(allocator: std.mem.Allocator) ![]const u8 {
    const dir = try supportDir(allocator);
    return std.fs.path.join(allocator, &.{ dir, "state.json" });
}

/// Single-owner switch lock, held for the duration of one switch operation.
pub fn defaultLockPath(allocator: std.mem.Allocator) ![]const u8 {
    const dir = try supportDir(allocator);
    return std.fs.path.join(allocator, &.{ dir, "lock" });
}

/// Single-instance lock for the `daemon` command.
pub fn defaultDaemonLockPath(allocator: std.mem.Allocator) ![]const u8 {
    const dir = try supportDir(allocator);
    return std.fs.path.join(allocator, &.{ dir, "daemon.lock" });
}

/// Per-user Unix-domain socket used by the `daemon` command.
pub fn defaultSocketPath(allocator: std.mem.Allocator) ![]const u8 {
    const dir = try supportDir(allocator);
    return std.fs.path.join(allocator, &.{ dir, "daemon.sock" });
}

/// Files and IPC identity associated with one configuration file. The default
/// configuration retains its original paths; custom configurations get isolated
/// paths so they cannot accidentally share a daemon, lock, or state file.
pub const SessionPaths = struct {
    config_id: []const u8,
    config_path: []const u8,
    state_path: []const u8,
    lock_path: []const u8,
    daemon_lock_path: []const u8,
    socket_path: []const u8,
};

fn absolutePath(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolveAlloc(allocator, &.{path});
    const cwd = try std.process.currentPathAlloc(io, allocator);
    return std.fs.path.resolveAlloc(allocator, &.{ cwd, path });
}

pub fn sessionPaths(allocator: std.mem.Allocator, io: std.Io, config_path: []const u8) !SessionPaths {
    const default_path = try defaultConfigPath(allocator);
    const requested_path = if (config_path.len == 0) default_path else config_path;
    const path = try absolutePath(allocator, io, requested_path);
    const canonical_default_path = try absolutePath(allocator, io, default_path);
    const dir = try supportDir(allocator);

    if (std.mem.eql(u8, path, canonical_default_path)) {
        return .{
            .config_id = path,
            .config_path = path,
            .state_path = try std.fs.path.join(allocator, &.{ dir, "state.json" }),
            .lock_path = try std.fs.path.join(allocator, &.{ dir, "lock" }),
            .daemon_lock_path = try std.fs.path.join(allocator, &.{ dir, "daemon.lock" }),
            .socket_path = try std.fs.path.join(allocator, &.{ dir, "daemon.sock" }),
        };
    }

    // Use a fixed-size, short filename rather than putting the config path in
    // the Unix socket path, which has a small platform limit.
    const hash_a = std.hash.Wyhash.hash(0, path);
    const hash_b = std.hash.Wyhash.hash(1, path);
    const id = try std.fmt.allocPrint(allocator, "{x:0>16}{x:0>16}", .{ hash_a, hash_b });
    return .{
        .config_id = path,
        .config_path = path,
        .state_path = try std.fs.path.join(allocator, &.{ dir, try std.fmt.allocPrint(allocator, "state-{s}.json", .{id}) }),
        .lock_path = try std.fs.path.join(allocator, &.{ dir, try std.fmt.allocPrint(allocator, "lock-{s}", .{id}) }),
        .daemon_lock_path = try std.fs.path.join(allocator, &.{ dir, try std.fmt.allocPrint(allocator, "daemon-{s}.lock", .{id}) }),
        .socket_path = try std.fs.path.join(allocator, &.{ dir, try std.fmt.allocPrint(allocator, "daemon-{s}.sock", .{id}) }),
    };
}
