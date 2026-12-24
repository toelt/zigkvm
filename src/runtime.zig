const std = @import("std");
const config = @import("config.zig");
const orchestrator = @import("orchestrator.zig");
const locking = @import("lock.zig");
const output = @import("output.zig");

pub fn loadOrchestrator(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, paths: config.SessionPaths) !orchestrator.Orchestrator {
    if (std.fs.path.dirname(paths.state_path)) |dir| try locking.ensurePrivateDir(io, dir);
    const cfg = try arena.create(config.Config);
    cfg.* = config.load(arena, io, paths.config_path) catch |err| {
        try output.stderrPrint(io, "config error ({s}): {s}\n", .{ paths.config_path, @errorName(err) });
        return err;
    };
    return orchestrator.Orchestrator.init(
        cfg,
        gpa,
        arena,
        io,
        paths.state_path,
        paths.lock_path,
    );
}
