const std = @import("std");
const display = @import("../display.zig");
const hid = @import("../hid.zig");
const hidpp = @import("../hidpp.zig");
const output = @import("../output.zig");

const DiscoverReport = struct {
    displays: []const display.Display,
    peripherals: []const hid.DeviceInfo,
};

pub fn run(gpa: std.mem.Allocator, io: std.Io, arena: std.mem.Allocator, as_json: bool) !u8 {
    var adapter = display.Adapter{ .gpa = gpa, .io = io };

    var displays: []const display.Display = &.{};
    if (adapter.list(arena)) |d| {
        displays = d;
    } else |err| {
        try output.stderrPrint(io, "display list error: {s}\n", .{@errorName(err)});
    }

    const peripherals = hid.enumerate(arena, hid.LogitechVendorID) catch |err| blk: {
        try output.stderrPrint(io, "hid enumerate error: {s}\n", .{@errorName(err)});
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
            try output.stdoutPrint(io, "  [{d}] {s} ({s})\n", .{ d.index, d.product_name, uuid });
        } else {
            try output.stdoutPrint(io, "  [{d}] {s}\n", .{ d.index, d.product_name });
        }
    }

    for (peripherals) |p| {
        try output.stdoutPrint(io, "  {s} (VID=0x{x:0>4} PID=0x{x:0>4}) transport={s}\n", .{
            p.product,
            p.vendor_id,
            p.product_id,
            p.transport,
        });
        probeDevice(arena, io, p) catch |err| {
            try output.stderrPrint(io, "  probe {s} error: {s}\n", .{ p.product, @errorName(err) });
        };
    }
    return 0;
}

fn probeDevice(arena: std.mem.Allocator, io: std.Io, info: hid.DeviceInfo) !void {
    const dev = try hid.open(arena, info);
    defer dev.close();

    var client = hidpp.Client{ .dev = dev };

    const ver = client.ping() catch |err| {
        try output.stderrPrint(io, "  ping error: {s}\n", .{@errorName(err)});
        return;
    };
    try output.stdoutPrint(io, "  HID++ {d}.{d}\n", .{ ver.major, ver.minor });

    const feat = client.getFeatureIndex(hidpp.FeatureChangeHost) catch |err| {
        try output.stderrPrint(io, "  getFeature(0x1814) error: {s}\n", .{@errorName(err)});
        return;
    };
    try output.stdoutPrint(io, "  ChangeHost index=0x{x:0>2} (version={d})\n", .{ feat.index, feat.version });

    const host = client.getHostInfo(feat.index) catch |err| {
        try output.stderrPrint(io, "  getHostInfo error: {s}\n", .{@errorName(err)});
        return;
    };
    try output.stdoutPrint(io, "  Host: channel {d} of {d} (slot={d})\n", .{ host.current_channel, host.num_hosts, host.current_host });
}
