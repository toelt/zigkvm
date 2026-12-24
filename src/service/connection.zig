const std = @import("std");
const orchestrator = @import("../orchestrator.zig");
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");

const Response = protocol.Response;

pub const ConnContext = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    config_id: []const u8,
    orch: *orchestrator.Orchestrator,
    mutex: *std.Io.Mutex,
    stop: *std.atomic.Value(bool),
};

pub fn handleConnection(ctx: ConnContext, stream: std.Io.net.Stream) void {
    if (ctx.stop.load(.acquire)) return;

    var rbuf: [64 * 1024]u8 = undefined;
    const line = transport.readRequestLine(ctx.io, stream, &rbuf, transport.ipc_timeout.toDeadline(ctx.io)) catch |err| {
        if (err == error.Timeout) {
            transport.logStderr(ctx.io, "request read timeout\n", .{});
        } else {
            transport.writeResponse(ctx.io, ctx.gpa, stream, .{ .@"error" = "invalid request", .code = "invalid" });
        }
        return;
    };

    var conn_arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer conn_arena_state.deinit();
    const conn_arena = conn_arena_state.allocator();

    const req = protocol.parseRequest(conn_arena, line) catch |err| {
        const message = if (err == error.UnknownAction) "unknown action" else "invalid request";
        transport.writeResponse(ctx.io, ctx.gpa, stream, .{ .@"error" = message, .code = "invalid" });
        return;
    };

    if (req.version != protocol.protocol_version) {
        transport.writeResponse(ctx.io, ctx.gpa, stream, .{ .@"error" = "unsupported protocol version", .code = "invalid" });
        return;
    }

    if (!std.mem.eql(u8, req.config_id, ctx.config_id)) {
        transport.writeResponse(ctx.io, ctx.gpa, stream, .{ .@"error" = "configuration mismatch", .code = "invalid" });
        return;
    }

    const is_toggle = std.mem.eql(u8, req.action, "toggle");
    const is_switch = std.mem.eql(u8, req.action, "switch");
    if (!is_toggle and !is_switch) {
        transport.writeResponse(ctx.io, ctx.gpa, stream, .{ .@"error" = "unknown action", .code = "invalid" });
        return;
    }
    transport.logStderr(ctx.io, "request: action={s} dry_run={}\n", .{ req.action, req.dry_run });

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
        transport.writeResponse(ctx.io, ctx.gpa, stream, resp);
    }
}
