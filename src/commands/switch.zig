const std = @import("std");
const config = @import("../config.zig");
const orchestrator = @import("../orchestrator.zig");
const service = @import("../service.zig");
const cli = @import("../cli.zig");
const runtime = @import("../runtime.zig");
const output = @import("../output.zig");

pub const Command = union(enum) {
    target: []const u8,
    toggle,
};

pub fn run(gpa: std.mem.Allocator, io: std.Io, arena: std.mem.Allocator, cmd: Command, options: cli.CliOptions) !u8 {
    const dry_run = options.dry_run;
    const only_raw = options.only_raw orelse "display,mouse,keyboard";
    const config_path = options.config_path orelse "";
    const as_json = options.json;
    const paths = config.sessionPaths(arena, io, config_path) catch |err| {
        try output.stderrPrint(io, "error: {s}\n", .{@errorName(err)});
        return 1;
    };
    service.validateSocketPath(paths.socket_path) catch |err| {
        try output.stderrPrint(io, "error: {s}\n", .{@errorName(err)});
        return 1;
    };

    const only = orchestrator.parseComponents(arena, only_raw) catch |err| {
        try output.stderrPrint(io, "invalid --only: {s}\n", .{@errorName(err)});
        return 2;
    };

    var orch = runtime.loadOrchestrator(gpa, arena, io, paths) catch |err| {
        try output.stderrPrint(io, "error: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer orch.deinit();

    // If the daemon owns this session, route the request through it. Probe
    // errors must not fall back to direct execution while a daemon may exist.
    const daemon_running = service.isDaemonRunning(io, paths.daemon_lock_path) catch |err| {
        try output.stderrPrint(io, "error: daemon lock probe failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    if (daemon_running) {
        var req = switch (cmd) {
            .target => |t| service.Request{ .action = "switch", .target_host = t, .only = only, .dry_run = dry_run },
            .toggle => service.Request{ .action = "toggle", .dry_run = dry_run },
        };
        req.config_id = paths.config_id;
        const resp = service.send(io, arena, paths.socket_path, req) catch |err| {
            try output.stderrPrint(io, "error: daemon unreachable: {s}\n", .{@errorName(err)});
            return 1;
        };
        if (resp.record) |rec| {
            try output.printOperationRecord(io, arena, &rec, as_json);
        }
        if (resp.code.len > 0) {
            if (resp.@"error".len > 0) try output.stderrPrint(io, "error: {s}\n", .{resp.@"error"});
            return cli.exitCodeFor(resp.code);
        }
        return 0;
    }

    const rec = switch (cmd) {
        .target => |t| orch.switchHost(t, only, dry_run),
        .toggle => orch.toggle(dry_run),
    } catch |err| {
        try output.stderrPrint(io, "error: {s}\n", .{@errorName(err)});
        return cli.exitCodeFor(orchestrator.classify(null, err));
    };

    try output.printOperationRecord(io, arena, rec, as_json);
    const code = orchestrator.classify(rec, null);
    if (code.len > 0 and rec.err.len > 0) try output.stderrPrint(io, "error: {s}\n", .{rec.err});
    if (rec.state_error) |e| try output.stderrPrint(io, "error: state persistence failed: {s}\n", .{e});
    return cli.exitCodeFor(code);
}
