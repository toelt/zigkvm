const std = @import("std");
const config = @import("../config.zig");
const orchestrator = @import("../orchestrator.zig");
const cli = @import("../cli.zig");
const runtime = @import("../runtime.zig");
const output = @import("../output.zig");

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

pub fn run(gpa: std.mem.Allocator, io: std.Io, arena: std.mem.Allocator, options: cli.CliOptions) !u8 {
    const config_path = options.config_path orelse "";
    const as_json = options.json;
    const paths = config.sessionPaths(arena, io, config_path) catch |err| {
        try output.stderrPrint(io, "error: {s}\n", .{@errorName(err)});
        return 1;
    };

    var orch = runtime.loadOrchestrator(gpa, arena, io, paths) catch |err| {
        try output.stderrPrint(io, "error: {s}\n", .{@errorName(err)});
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

    try output.stdoutPrint(io, "Local host: {s}\n", .{rep.local_host});

    try output.stdoutPrint(io, "\nObserved Display:\n", .{});
    if (rep.display_error) |e| {
        try output.stdoutPrint(io, "  error: {s}\n", .{e});
    } else if (rep.displays.len == 0) {
        try output.stdoutPrint(io, "  (none)\n", .{});
    } else {
        for (rep.displays) |d| {
            if (d.current_input) |v| {
                try output.stdoutPrint(io, "  {s} ({s}): input={d}\n", .{ d.product_name, d.system_uuid orelse "-", v });
            } else {
                try output.stdoutPrint(io, "  {s} ({s}): input=unknown\n", .{ d.product_name, d.system_uuid orelse "-" });
            }
        }
    }

    try output.stdoutPrint(io, "\nObserved Peripherals:\n", .{});
    if (rep.mouse_error) |e| {
        try output.stdoutPrint(io, "  mouse:    unavailable ({s})\n", .{e});
    } else if (rep.mouse) |m| {
        try output.stdoutPrint(io, "  mouse:    {s} channel={d}/{d}\n", .{ m.product, m.current_channel, m.num_hosts });
    }
    if (rep.keyboard_error) |e| {
        try output.stdoutPrint(io, "  keyboard: unavailable ({s})\n", .{e});
    } else if (rep.keyboard) |k| {
        try output.stdoutPrint(io, "  keyboard: {s} channel={d}/{d}\n", .{ k.product, k.current_channel, k.num_hosts });
    }

    try output.stdoutPrint(io, "\nLast Operation:\n", .{});
    if (rep.state_error) |e| {
        try output.stdoutPrint(io, "  error: {s}\n", .{e});
    } else if (rep.last_operation) |*rec| {
        try output.printOperation(io, rec);
    } else {
        try output.stdoutPrint(io, "  (none recorded)\n", .{});
    }
    return 0;
}
