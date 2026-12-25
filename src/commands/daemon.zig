const std = @import("std");
const config = @import("../config.zig");
const orchestrator = @import("../orchestrator.zig");
const service = @import("../service.zig");
const hotkey = @import("../hotkey.zig");
const hotkey_darwin = @import("../hotkey_darwin.zig");
const cli = @import("../cli.zig");
const runtime = @import("../runtime.zig");
const output = @import("../output.zig");

const HotkeyContext = struct {
    orch: *orchestrator.Orchestrator,
    mutex: *std.Io.Mutex,
    io: std.Io,
    stop: *std.atomic.Value(bool),
    log_results: bool,
};

fn hotkeyLog(ctx: *HotkeyContext, comptime fmt: []const u8, args: anytype) void {
    if (!ctx.log_results) return;
    output.stderrPrint(ctx.io, fmt, args) catch {};
}

fn appendHotkeyLog(buffer: []u8, used: *usize, truncated: *bool, comptime fmt: []const u8, args: anytype) void {
    if (truncated.* or used.* >= buffer.len) return;
    const written = std.fmt.bufPrint(buffer[used.*..], fmt, args) catch {
        const marker = "...\n";
        if (used.* + marker.len <= buffer.len) {
            @memcpy(buffer[used.*..][0..marker.len], marker);
            used.* += marker.len;
        }
        truncated.* = true;
        return;
    };
    used.* += written.len;
}

fn formatHotkeyResult(buffer: []u8, rec: *const orchestrator.OperationRecord) usize {
    var used: usize = 0;
    var truncated = false;
    const code = orchestrator.classify(rec, null);
    appendHotkeyLog(buffer, &used, &truncated, "hotkey result: op={s} overall={s} code={s} target={s} err={s} state_error={s}\n", .{
        rec.operation_id,
        @tagName(rec.overall),
        if (code.len == 0) "ok" else code,
        rec.target_host,
        if (rec.err.len == 0) "-" else rec.err,
        rec.state_error orelse "-",
    });

    const order = [_]orchestrator.Component{ .display, .mouse, .keyboard };
    for (order) |component| {
        const result = rec.components[@intCast(@backingInt(component))];
        if (!result.selected) continue;
        appendHotkeyLog(buffer, &used, &truncated, "hotkey component: op={s} component={s} status={s} err={s}\n", .{
            rec.operation_id,
            @tagName(component),
            @tagName(result.status),
            if (result.err.len == 0) "-" else result.err,
        });
    }
    return used;
}

fn hotkeyTrigger(ctx_ptr: ?*anyopaque) void {
    const ctx: *HotkeyContext = @ptrCast(@alignCast(ctx_ptr.?));
    hotkeyLog(ctx, "hotkey trigger dispatched\n", .{});
    if (ctx.stop.load(.acquire)) return;
    ctx.mutex.lockUncancelable(ctx.io);
    if (ctx.stop.load(.acquire)) {
        ctx.mutex.unlock(ctx.io);
        return;
    }
    const rec = ctx.orch.toggle(false) catch |err| {
        ctx.mutex.unlock(ctx.io);
        var buf: [256]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "hotkey toggle error: {s}\n", .{@errorName(err)}) catch return;
        std.Io.File.stderr().writeStreamingAll(ctx.io, s) catch {};
        return;
    };

    // Format while the operation arena is protected, but write after unlocking
    // so a slow log destination cannot stall IPC or another hotkey operation.
    var log_buffer: [8192]u8 = undefined;
    const log_len = if (ctx.log_results) formatHotkeyResult(&log_buffer, rec) else 0;
    ctx.mutex.unlock(ctx.io);
    if (log_len > 0) {
        std.Io.File.stderr().writeStreamingAll(ctx.io, log_buffer[0..log_len]) catch {};
    }
}

const ServerArgs = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    socket_path: []const u8,
    lock_path: []const u8,
    config_id: []const u8,
    orch: *orchestrator.Orchestrator,
    mutex: *std.Io.Mutex,
    stop: *std.atomic.Value(bool),
    failed: *std.atomic.Value(bool),
};

fn serverThread(args: ServerArgs) void {
    service.run(args.io, args.gpa, args.socket_path, args.lock_path, args.config_id, args.orch, args.mutex, args.stop) catch |err| {
        args.failed.store(true, .seq_cst);
        args.stop.store(true, .seq_cst);
        var buf: [256]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "daemon error: {s}\n", .{@errorName(err)}) catch return;
        std.Io.File.stderr().writeStreamingAll(args.io, s) catch {};
    };
}

pub fn run(gpa: std.mem.Allocator, io: std.Io, arena: std.mem.Allocator, options: cli.CliOptions) !u8 {
    const config_path = options.config_path orelse "";
    const paths = config.sessionPaths(arena, io, config_path) catch |err| {
        try output.stderrPrint(io, "error: {s}\n", .{@errorName(err)});
        return 1;
    };

    var orch = runtime.loadOrchestrator(gpa, arena, io, paths) catch |err| {
        try output.stderrPrint(io, "error: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer orch.deinit();
    const cfg = orch.cfg;

    const socket_path = paths.socket_path;
    const daemon_lock_path = paths.daemon_lock_path;

    var stop = std.atomic.Value(bool).init(false);
    var failed = std.atomic.Value(bool).init(false);
    var mutex: std.Io.Mutex = .init;

    service.installSignalHandlers(&stop);

    const trigger_ctx = try arena.create(HotkeyContext);
    trigger_ctx.* = .{ .orch = &orch, .mutex = &mutex, .io = io, .stop = &stop, .log_results = cfg.hotkey.log_results };

    const server_args = ServerArgs{
        .io = io,
        .gpa = gpa,
        .socket_path = socket_path,
        .lock_path = daemon_lock_path,
        .config_id = paths.config_id,
        .orch = &orch,
        .mutex = &mutex,
        .stop = &stop,
        .failed = &failed,
    };
    const server_thread = std.Thread.spawn(.{}, serverThread, .{server_args}) catch |err| {
        try output.stderrPrint(io, "daemon error: {s}\n", .{@errorName(err)});
        return 1;
    };

    var exit_code: u8 = 0;

    if (cfg.hotkey.enabled) {
        const spec = hotkey.parseShortcut(arena, cfg.hotkey.shortcut orelse "") catch |err| {
            try output.stderrPrint(io, "hotkey config error: {s}\n", .{@errorName(err)});
            stop.store(true, .seq_cst);
            service.requestShutdown(io, socket_path);
            server_thread.join();
            return 2;
        };
        try output.stderrPrint(io, "hotkey registered: {s} (keycode=0x{x} modifiers=0x{x})\n", .{ spec.raw, spec.key_code, spec.modifiers });
        hotkey_darwin.run(spec, &stop, .{ .ctx = trigger_ctx, .func = hotkeyTrigger }, io) catch |err| {
            try output.stderrPrint(io, "hotkey error: {s}\n", .{@errorName(err)});
            exit_code = 1;
            stop.store(true, .seq_cst);
            service.requestShutdown(io, socket_path);
        };
    } else {
        try output.stderrPrint(io, "hotkey disabled\n", .{});
        while (!stop.load(.acquire)) {
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(100), .awake) catch break;
        }
    }

    service.requestShutdown(io, socket_path);
    server_thread.join();
    if (failed.load(.seq_cst) and exit_code == 0) exit_code = 1;
    return exit_code;
}

test "hotkey log formatting truncates safely" {
    var long: [9000]u8 = @splat('x');
    const rec = orchestrator.OperationRecord{
        .operation_id = long[0..],
        .local_host = "macmini",
        .target_host = "macbook",
        .dry_run = false,
        .only = &.{},
        .overall = .failed,
        .in_progress = false,
        .components = .{ .{}, .{}, .{} },
    };
    var buffer: [32]u8 = @splat(0);
    const len = formatHotkeyResult(&buffer, &rec);
    try std.testing.expectEqualStrings("...\n", buffer[0..len]);
}
