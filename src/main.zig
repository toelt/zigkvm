const std = @import("std");
const hid = @import("hid.zig");
const hidpp = @import("hidpp.zig");
const display = @import("display.zig");
const config = @import("config.zig");
const peripheral = @import("peripheral.zig");
const orchestrator = @import("orchestrator.zig");
const hotkey = @import("hotkey.zig");
const hotkey_darwin = @import("hotkey_darwin.zig");
const service = @import("service.zig");
const locking = @import("lock.zig");

const DiscoverReport = struct {
    displays: []const display.Display,
    peripherals: []const hid.DeviceInfo,
};

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) return usage(io);

    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "discover")) {
        const options = parseCliOptions(args[2..], &.{.json}) catch |err| return cliArgumentError(io, err);
        return discover(gpa, io, arena, options.json);
    }
    if (std.mem.eql(u8, cmd, "status")) {
        const options = parseCliOptions(args[2..], &.{ .config, .json }) catch |err| return cliArgumentError(io, err);
        return runStatus(gpa, io, arena, options);
    }
    if (std.mem.eql(u8, cmd, "switch")) {
        if (args.len < 3 or args[2].len == 0 or std.mem.startsWith(u8, args[2], "--")) {
            try stderrPrint(io, "usage: zigkvm switch <target-host> [--dry-run] [--only display,mouse,keyboard]\n", .{});
            return 2;
        }
        const options = parseCliOptions(args[3..], &.{ .dry_run, .only, .config, .json }) catch |err| return cliArgumentError(io, err);
        return runOrchestrated(gpa, io, arena, .{ .target = args[2] }, options);
    }
    if (std.mem.eql(u8, cmd, "toggle")) {
        const options = parseCliOptions(args[2..], &.{ .dry_run, .config, .json }) catch |err| return cliArgumentError(io, err);
        return runOrchestrated(gpa, io, arena, .toggle, options);
    }
    if (std.mem.eql(u8, cmd, "daemon")) {
        const options = parseCliOptions(args[2..], &.{.config}) catch |err| return cliArgumentError(io, err);
        return runDaemon(gpa, io, arena, options);
    }
    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "-h") or std.mem.eql(u8, cmd, "--help")) return usage(io);

    try stderrPrint(io, "unknown command: {s}\n", .{cmd});
    return usage(io);
}

fn usage(io: std.Io) !u8 {
    try stderrPrint(io, "usage: zigkvm discover [--json]\n", .{});
    try stderrPrint(io, "       zigkvm status [--config path] [--json]\n", .{});
    try stderrPrint(io, "       zigkvm switch <target-host> [--dry-run] [--only ...] [--json]\n", .{});
    try stderrPrint(io, "       zigkvm toggle [--dry-run] [--json]\n", .{});
    try stderrPrint(io, "       zigkvm daemon [--config path]\n", .{});
    return 2;
}

const CliOptions = struct {
    dry_run: bool = false,
    json: bool = false,
    config_path: ?[]const u8 = null,
    only_raw: ?[]const u8 = null,
};

const CliFlag = enum { dry_run, only, config, json };
const CliArgumentError = error{ UnknownFlag, MissingValue, DuplicateFlag, InvalidFlagValue, UnexpectedArgument };

fn cliArgumentError(io: std.Io, err: CliArgumentError) !u8 {
    try stderrPrint(io, "invalid arguments: {s}\n", .{@errorName(err)});
    return 2;
}

fn cliFlagFromName(name: []const u8) ?CliFlag {
    if (std.mem.eql(u8, name, "dry-run")) return .dry_run;
    if (std.mem.eql(u8, name, "only")) return .only;
    if (std.mem.eql(u8, name, "config")) return .config;
    if (std.mem.eql(u8, name, "json")) return .json;
    return null;
}

fn cliFlagAllowed(allowed: []const CliFlag, flag: CliFlag) bool {
    for (allowed) |candidate| {
        if (candidate == flag) return true;
    }
    return false;
}

fn cliFlagTakesValue(flag: CliFlag) bool {
    return flag == .only or flag == .config;
}

/// Parses one command's flags without ignoring misspellings or malformed values.
fn parseCliOptions(args: []const [:0]const u8, allowed: []const CliFlag) CliArgumentError!CliOptions {
    var options: CliOptions = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (!std.mem.startsWith(u8, arg, "--")) return error.UnexpectedArgument;

        const equals = std.mem.indexOfScalar(u8, arg, '=');
        const name = if (equals) |index| arg[0..index] else arg;
        if (name.len <= 2) return error.UnknownFlag;
        const flag = cliFlagFromName(name[2..]) orelse return error.UnknownFlag;
        if (!cliFlagAllowed(allowed, flag)) return error.UnknownFlag;

        if (!cliFlagTakesValue(flag)) {
            if (equals != null) return error.InvalidFlagValue;
            switch (flag) {
                .dry_run => {
                    if (options.dry_run) return error.DuplicateFlag;
                    options.dry_run = true;
                },
                .json => {
                    if (options.json) return error.DuplicateFlag;
                    options.json = true;
                },
                else => unreachable,
            }
            continue;
        }

        var value: []const u8 = undefined;
        if (equals) |index| {
            value = arg[index + 1 ..];
        } else {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            value = args[i];
            if (std.mem.startsWith(u8, value, "--")) return error.MissingValue;
        }
        if (value.len == 0) return error.MissingValue;

        switch (flag) {
            .only => {
                if (options.only_raw != null) return error.DuplicateFlag;
                options.only_raw = value;
            },
            .config => {
                if (options.config_path != null) return error.DuplicateFlag;
                options.config_path = value;
            },
            else => unreachable,
        }
    }
    return options;
}

fn stdoutPrint(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [8192]u8 = undefined;
    const s = try std.fmt.bufPrint(&buf, fmt, args);
    try std.Io.File.stdout().writeStreamingAll(io, s);
}

fn stderrPrint(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [8192]u8 = undefined;
    const s = try std.fmt.bufPrint(&buf, fmt, args);
    try std.Io.File.stderr().writeStreamingAll(io, s);
}

fn exitCodeFor(code: []const u8) u8 {
    if (code.len == 0) return 0;
    if (std.mem.eql(u8, code, "invalid")) return 2;
    if (std.mem.eql(u8, code, "preflight")) return 3;
    if (std.mem.eql(u8, code, "busy")) return 4;
    if (std.mem.eql(u8, code, "partial")) return 5;
    if (std.mem.eql(u8, code, "uncertain")) return 6;
    if (std.mem.eql(u8, code, "state")) return 7;
    return 1;
}

fn discover(gpa: std.mem.Allocator, io: std.Io, arena: std.mem.Allocator, as_json: bool) !u8 {
    var adapter = display.Adapter{ .gpa = gpa, .io = io };

    var displays: []const display.Display = &.{};
    if (adapter.list(arena)) |d| {
        displays = d;
    } else |err| {
        try stderrPrint(io, "display list error: {s}\n", .{@errorName(err)});
    }

    const peripherals = hid.enumerate(arena, hid.LogitechVendorID) catch |err| blk: {
        try stderrPrint(io, "hid enumerate error: {s}\n", .{@errorName(err)});
        break :blk &.{};
    };

    if (as_json) {
        const report = DiscoverReport{ .displays = displays, .peripherals = peripherals };
        const json = try std.json.Stringify.valueAlloc(gpa, report, .{
            .whitespace = .indent_2,
            .emit_null_optional_fields = false,
        });
        defer gpa.free(json);
        try std.Io.File.stdout().writeStreamingAll(io, json);
        try std.Io.File.stdout().writeStreamingAll(io, "\n");
        return 0;
    }

    for (displays) |d| {
        if (d.system_uuid) |uuid| {
            try stdoutPrint(io, "  [{d}] {s} ({s})\n", .{ d.index, d.product_name, uuid });
        } else {
            try stdoutPrint(io, "  [{d}] {s}\n", .{ d.index, d.product_name });
        }
    }

    for (peripherals) |p| {
        try stdoutPrint(io, "  {s} (VID=0x{x:0>4} PID=0x{x:0>4}) transport={s}\n", .{
            p.product,
            p.vendor_id,
            p.product_id,
            p.transport,
        });
        probeDevice(arena, io, p) catch |err| {
            try stderrPrint(io, "  probe {s} error: {s}\n", .{ p.product, @errorName(err) });
        };
    }
    return 0;
}

const OrchestratedCommand = union(enum) {
    target: []const u8,
    toggle,
};

fn runOrchestrated(gpa: std.mem.Allocator, io: std.Io, arena: std.mem.Allocator, cmd: OrchestratedCommand, options: CliOptions) !u8 {
    const dry_run = options.dry_run;
    const only_raw = options.only_raw orelse "display,mouse,keyboard";
    const config_path = options.config_path orelse "";
    const as_json = options.json;
    const paths = config.sessionPaths(arena, io, config_path) catch |err| {
        try stderrPrint(io, "error: {s}\n", .{@errorName(err)});
        return 1;
    };
    service.validateSocketPath(paths.socket_path) catch |err| {
        try stderrPrint(io, "error: {s}\n", .{@errorName(err)});
        return 1;
    };

    const only = orchestrator.parseComponents(arena, only_raw) catch |err| {
        try stderrPrint(io, "invalid --only: {s}\n", .{@errorName(err)});
        return 2;
    };

    var orch = loadOrchestrator(gpa, arena, io, paths) catch |err| {
        try stderrPrint(io, "error: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer orch.deinit();

    // If the daemon owns this session, route the request through it. Probe
    // errors must not fall back to direct execution while a daemon may exist.
    const daemon_running = service.isDaemonRunning(io, paths.daemon_lock_path) catch |err| {
        try stderrPrint(io, "error: daemon lock probe failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    if (daemon_running) {
        var req = switch (cmd) {
            .target => |t| service.Request{ .action = "switch", .target_host = t, .only = only, .dry_run = dry_run },
            .toggle => service.Request{ .action = "toggle", .dry_run = dry_run },
        };
        req.config_id = paths.config_id;
        const resp = service.send(io, arena, paths.socket_path, req) catch |err| {
            try stderrPrint(io, "error: daemon unreachable: {s}\n", .{@errorName(err)});
            return 1;
        };
        if (resp.record) |rec| {
            try printOperationRecord(io, arena, &rec, as_json);
        }
        if (resp.code.len > 0) {
            if (resp.@"error".len > 0) try stderrPrint(io, "error: {s}\n", .{resp.@"error"});
            return exitCodeFor(resp.code);
        }
        return 0;
    }

    const rec = switch (cmd) {
        .target => |t| orch.switchHost(t, only, dry_run),
        .toggle => orch.toggle(dry_run),
    } catch |err| {
        try stderrPrint(io, "error: {s}\n", .{@errorName(err)});
        return exitCodeFor(orchestrator.classify(null, err));
    };

    try printOperationRecord(io, arena, rec, as_json);
    const code = orchestrator.classify(rec, null);
    if (code.len > 0 and rec.err.len > 0) try stderrPrint(io, "error: {s}\n", .{rec.err});
    if (rec.state_error) |e| try stderrPrint(io, "error: state persistence failed: {s}\n", .{e});
    return exitCodeFor(code);
}

fn loadOrchestrator(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, paths: config.SessionPaths) !orchestrator.Orchestrator {
    if (std.fs.path.dirname(paths.state_path)) |dir| try locking.ensurePrivateDir(io, dir);
    const cfg = try arena.create(config.Config);
    cfg.* = config.load(arena, io, paths.config_path) catch |err| {
        try stderrPrint(io, "config error ({s}): {s}\n", .{ paths.config_path, @errorName(err) });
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

fn printOperationRecord(io: std.Io, arena: std.mem.Allocator, rec: *const orchestrator.OperationRecord, as_json: bool) !void {
    if (as_json) {
        const json = try std.json.Stringify.valueAlloc(arena, rec.*, .{
            .whitespace = .indent_2,
            .emit_null_optional_fields = false,
        });
        try std.Io.File.stdout().writeStreamingAll(io, json);
        try std.Io.File.stdout().writeStreamingAll(io, "\n");
        return;
    }
    try printOperation(io, rec);
}

fn printOperation(io: std.Io, rec: *const orchestrator.OperationRecord) !void {
    try stdoutPrint(io, "Operation {s}: {s} -> {s} [{s}]\n", .{ rec.operation_id, rec.local_host, rec.target_host, @tagName(rec.overall) });
    const order = [_]orchestrator.Component{ .display, .mouse, .keyboard };
    for (order) |c| {
        const comp = rec.components[@intCast(@backingInt(c))];
        if (!comp.selected) continue;
        try stdoutPrint(io, "  {s}: {s}", .{ @tagName(c), @tagName(comp.status) });
        if (comp.observed_before.len > 0) try stdoutPrint(io, "  before={s}", .{comp.observed_before});
        if (comp.evidence.len > 0) try stdoutPrint(io, "  evidence={s}", .{comp.evidence});
        if (comp.err.len > 0) try stdoutPrint(io, "  err={s}", .{comp.err});
        try stdoutPrint(io, "\n", .{});
    }
    if (rec.state_error) |e| try stdoutPrint(io, "  state_error: {s}\n", .{e});
}

// --- status ---

const DisplayStatus = struct {
    index: i32,
    product_name: []const u8,
    system_uuid: ?[]const u8 = null,
    current_input_raw: ?i32 = null,
    current_input: ?i32 = null,
    input_read_error: ?[]const u8 = null,
};

const PeripheralSummary = struct {
    product: []const u8,
    current_channel: u8,
    num_hosts: u8,
    change_host_index: u8,
};

const StatusReport = struct {
    local_host: []const u8,
    displays: []const DisplayStatus = &.{},
    display_error: ?[]const u8 = null,
    mouse: ?PeripheralSummary = null,
    mouse_error: ?[]const u8 = null,
    keyboard: ?PeripheralSummary = null,
    keyboard_error: ?[]const u8 = null,
    last_operation: ?orchestrator.OperationRecord = null,
    state_error: ?[]const u8 = null,
};

fn runStatus(gpa: std.mem.Allocator, io: std.Io, arena: std.mem.Allocator, options: CliOptions) !u8 {
    const config_path = options.config_path orelse "";
    const as_json = options.json;
    const paths = config.sessionPaths(arena, io, config_path) catch |err| {
        try stderrPrint(io, "error: {s}\n", .{@errorName(err)});
        return 1;
    };

    var orch = loadOrchestrator(gpa, arena, io, paths) catch |err| {
        try stderrPrint(io, "error: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer orch.deinit();
    orch.beginOperation();
    const cfg = orch.cfg;

    var rep = StatusReport{ .local_host = cfg.local_host };

    if (orch.display_adapter.list(arena)) |displays| {
        var out = std.ArrayList(DisplayStatus).empty;
        for (displays) |d| {
            var st = DisplayStatus{
                .index = d.index,
                .product_name = d.product_name,
                .system_uuid = d.system_uuid,
            };
            if (d.system_uuid orelse d.display_id) |selector| {
                if (orch.display_adapter.getInput(selector)) |reading| {
                    st.current_input_raw = reading.raw;
                    st.current_input = reading.vcp;
                } else |err| {
                    st.input_read_error = @errorName(err);
                }
            }
            try out.append(arena, st);
        }
        rep.displays = out.items;
    } else |err| {
        rep.display_error = @errorName(err);
    }

    if (orch.peripheral_manager.resolveAndPreflight(.mouse, cfg.devices.mouse.selector.?, 0)) |sess| {
        rep.mouse = .{
            .product = sess.state.device.product,
            .current_channel = sess.state.host_info.current_channel,
            .num_hosts = sess.state.host_info.num_hosts,
            .change_host_index = sess.state.change_host.index,
        };
        sess.close();
    } else |err| {
        rep.mouse_error = @errorName(err);
    }

    if (orch.peripheral_manager.resolveAndPreflight(.keyboard, cfg.devices.keyboard.selector.?, 0)) |sess| {
        rep.keyboard = .{
            .product = sess.state.device.product,
            .current_channel = sess.state.host_info.current_channel,
            .num_hosts = sess.state.host_info.num_hosts,
            .change_host_index = sess.state.change_host.index,
        };
        sess.close();
    } else |err| {
        rep.keyboard_error = @errorName(err);
    }

    if (orch.loadState()) |maybe_rec| {
        if (maybe_rec) |rec| rep.last_operation = rec.*;
    } else |err| {
        rep.state_error = @errorName(err);
    }

    if (as_json) {
        const json = try std.json.Stringify.valueAlloc(gpa, rep, .{
            .whitespace = .indent_2,
            .emit_null_optional_fields = false,
        });
        defer gpa.free(json);
        try std.Io.File.stdout().writeStreamingAll(io, json);
        try std.Io.File.stdout().writeStreamingAll(io, "\n");
        return 0;
    }

    try stdoutPrint(io, "Local host: {s}\n", .{rep.local_host});

    try stdoutPrint(io, "\nObserved Display:\n", .{});
    if (rep.display_error) |e| {
        try stdoutPrint(io, "  error: {s}\n", .{e});
    } else if (rep.displays.len == 0) {
        try stdoutPrint(io, "  (none)\n", .{});
    } else {
        for (rep.displays) |d| {
            if (d.current_input) |v| {
                try stdoutPrint(io, "  {s} ({s}): input={d}\n", .{ d.product_name, d.system_uuid orelse "-", v });
            } else {
                try stdoutPrint(io, "  {s} ({s}): input=unknown\n", .{ d.product_name, d.system_uuid orelse "-" });
            }
        }
    }

    try stdoutPrint(io, "\nObserved Peripherals:\n", .{});
    if (rep.mouse_error) |e| {
        try stdoutPrint(io, "  mouse:    unavailable ({s})\n", .{e});
    } else if (rep.mouse) |m| {
        try stdoutPrint(io, "  mouse:    {s} channel={d}/{d}\n", .{ m.product, m.current_channel, m.num_hosts });
    }
    if (rep.keyboard_error) |e| {
        try stdoutPrint(io, "  keyboard: unavailable ({s})\n", .{e});
    } else if (rep.keyboard) |k| {
        try stdoutPrint(io, "  keyboard: {s} channel={d}/{d}\n", .{ k.product, k.current_channel, k.num_hosts });
    }

    try stdoutPrint(io, "\nLast Operation:\n", .{});
    if (rep.state_error) |e| {
        try stdoutPrint(io, "  error: {s}\n", .{e});
    } else if (rep.last_operation) |*rec| {
        try printOperation(io, rec);
    } else {
        try stdoutPrint(io, "  (none recorded)\n", .{});
    }
    return 0;
}

// --- daemon ---

const HotkeyContext = struct {
    orch: *orchestrator.Orchestrator,
    mutex: *std.Io.Mutex,
    io: std.Io,
    stop: *std.atomic.Value(bool),
};

fn hotkeyTrigger(ctx_ptr: ?*anyopaque) void {
    const ctx: *HotkeyContext = @ptrCast(@alignCast(ctx_ptr.?));
    if (ctx.stop.load(.acquire)) return;
    ctx.mutex.lockUncancelable(ctx.io);
    defer ctx.mutex.unlock(ctx.io);
    if (ctx.stop.load(.acquire)) return;
    _ = ctx.orch.toggle(false) catch |err| {
        var buf: [256]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "hotkey toggle error: {s}\n", .{@errorName(err)}) catch return;
        std.Io.File.stderr().writeStreamingAll(ctx.io, s) catch {};
    };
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

fn runDaemon(gpa: std.mem.Allocator, io: std.Io, arena: std.mem.Allocator, options: CliOptions) !u8 {
    const config_path = options.config_path orelse "";
    const paths = config.sessionPaths(arena, io, config_path) catch |err| {
        try stderrPrint(io, "error: {s}\n", .{@errorName(err)});
        return 1;
    };

    var orch = loadOrchestrator(gpa, arena, io, paths) catch |err| {
        try stderrPrint(io, "error: {s}\n", .{@errorName(err)});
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
    trigger_ctx.* = .{ .orch = &orch, .mutex = &mutex, .io = io, .stop = &stop };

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
        try stderrPrint(io, "daemon error: {s}\n", .{@errorName(err)});
        return 1;
    };

    var exit_code: u8 = 0;

    if (cfg.hotkey.enabled) {
        const spec = hotkey.parseShortcut(arena, cfg.hotkey.shortcut orelse "") catch |err| {
            try stderrPrint(io, "hotkey config error: {s}\n", .{@errorName(err)});
            stop.store(true, .seq_cst);
            service.requestShutdown(io, socket_path);
            server_thread.join();
            return 2;
        };
        try stderrPrint(io, "hotkey registered: {s} (keycode=0x{x} modifiers=0x{x})\n", .{ spec.raw, spec.key_code, spec.modifiers });
        hotkey_darwin.run(spec, &stop, .{ .ctx = trigger_ctx, .func = hotkeyTrigger }, io) catch |err| {
            try stderrPrint(io, "hotkey error: {s}\n", .{@errorName(err)});
            exit_code = 1;
            stop.store(true, .seq_cst);
            service.requestShutdown(io, socket_path);
        };
    } else {
        try stderrPrint(io, "hotkey disabled\n", .{});
        while (!stop.load(.acquire)) {
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(100), .awake) catch break;
        }
    }

    service.requestShutdown(io, socket_path);
    server_thread.join();
    if (failed.load(.seq_cst) and exit_code == 0) exit_code = 1;
    return exit_code;
}

fn probeDevice(arena: std.mem.Allocator, io: std.Io, info: hid.DeviceInfo) !void {
    const dev = try hid.open(arena, info);
    defer dev.close();

    var client = hidpp.Client{ .dev = dev };

    const ver = client.ping() catch |err| {
        try stderrPrint(io, "  ping error: {s}\n", .{@errorName(err)});
        return;
    };
    try stdoutPrint(io, "  HID++ {d}.{d}\n", .{ ver.major, ver.minor });

    const feat = client.getFeatureIndex(hidpp.FeatureChangeHost) catch |err| {
        try stderrPrint(io, "  getFeature(0x1814) error: {s}\n", .{@errorName(err)});
        return;
    };
    try stdoutPrint(io, "  ChangeHost index=0x{x:0>2} (version={d})\n", .{ feat.index, feat.version });

    const host = client.getHostInfo(feat.index) catch |err| {
        try stderrPrint(io, "  getHostInfo error: {s}\n", .{@errorName(err)});
        return;
    };
    try stdoutPrint(io, "  Host: channel {d} of {d} (slot={d})\n", .{ host.current_channel, host.num_hosts, host.current_host });
}

test "CLI options accept valid values and reject malformed flags" {
    const valid_args = [_][:0]const u8{ "--dry-run", "--only=display,mouse", "--config", "cfg.yaml", "--json" };
    const options = try parseCliOptions(&valid_args, &.{ .dry_run, .only, .config, .json });
    try std.testing.expect(options.dry_run);
    try std.testing.expect(options.json);
    try std.testing.expectEqualStrings("display,mouse", options.only_raw.?);
    try std.testing.expectEqualStrings("cfg.yaml", options.config_path.?);

    const unknown = [_][:0]const u8{"--dry-ru"};
    try std.testing.expectError(error.UnknownFlag, parseCliOptions(&unknown, &.{.dry_run}));
    const underscore = [_][:0]const u8{"--dry_run"};
    try std.testing.expectError(error.UnknownFlag, parseCliOptions(&underscore, &.{.dry_run}));
    const missing_only = [_][:0]const u8{"--only"};
    try std.testing.expectError(error.MissingValue, parseCliOptions(&missing_only, &.{.only}));
    const missing_config = [_][:0]const u8{ "--config", "--json" };
    try std.testing.expectError(error.MissingValue, parseCliOptions(&missing_config, &.{ .config, .json }));
    const empty_only = [_][:0]const u8{"--only="};
    try std.testing.expectError(error.MissingValue, parseCliOptions(&empty_only, &.{.only}));
    const duplicate_json = [_][:0]const u8{ "--json", "--json" };
    try std.testing.expectError(error.DuplicateFlag, parseCliOptions(&duplicate_json, &.{.json}));
    const duplicate_config = [_][:0]const u8{ "--config", "a", "--config=b" };
    try std.testing.expectError(error.DuplicateFlag, parseCliOptions(&duplicate_config, &.{.config}));
    const invalid_bool = [_][:0]const u8{"--json=true"};
    try std.testing.expectError(error.InvalidFlagValue, parseCliOptions(&invalid_bool, &.{.json}));
    const positional = [_][:0]const u8{"host"};
    try std.testing.expectError(error.UnexpectedArgument, parseCliOptions(&positional, &.{.json}));
    const disallowed = [_][:0]const u8{ "--only", "display" };
    try std.testing.expectError(error.UnknownFlag, parseCliOptions(&disallowed, &.{.json}));
}

test "display json serialization omits null optionals" {
    const d = display.Display{ .index = 1, .product_name = "DELL S3422DW", .system_uuid = "uuid-123" };
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, d, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(json);

    try std.testing.expect(std.mem.indexOf(u8, json, "\"product_name\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"system_uuid\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"manufacturer\"") == null);
}

// Force every module to be analyzed in test builds so their `test` blocks are
// collected; Zig's lazy analysis otherwise skips modules that no test references.
test {
    _ = @import("config.zig");
    _ = @import("config/tests.zig");
    _ = @import("display.zig");
    _ = @import("hid.zig");
    _ = @import("hid/tests.zig");
    _ = @import("hidpp.zig");
    _ = @import("peripheral.zig");
    _ = @import("orchestrator.zig");
    _ = @import("lock.zig");
    _ = @import("hotkey.zig");
    _ = @import("hotkey_darwin.zig");
    _ = @import("service.zig");
}
