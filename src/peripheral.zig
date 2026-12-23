const std = @import("std");
const hid = @import("hid.zig");
const hidpp = @import("hidpp.zig");

pub const Role = enum { mouse, keyboard };

pub const ProbeState = struct {
    role: Role,
    selector: []const u8,
    device: hid.DeviceInfo,
    protocol_version: hidpp.ProtocolVersion,
    change_host: hidpp.FeatureInfo,
    host_info: hidpp.HostInfo,
};

pub const Session = struct {
    state: ProbeState,
    client: hidpp.Client,

    pub fn close(self: *Session) void {
        self.client.dev.close();
    }

    pub fn switchChannel(self: *Session, channel: u8) !hidpp.SetHostResult {
        if (channel < 1 or channel > self.state.host_info.num_hosts) return error.ChannelOutOfRange;
        return self.client.setCurrentHost(self.state.change_host.index, channel - 1);
    }
};

pub const Manager = struct {
    arena: std.mem.Allocator,

    /// Enumerates Logitech devices, matches the selector unambiguously, opens
    /// the control endpoint, pings HID++ 2.0, resolves ChangeHost, and queries
    /// HostInfo. If target_channel > 0 it is validated against the device.
    pub fn resolveAndPreflight(self: *Manager, role: Role, selector: []const u8, target_channel: u8) !*Session {
        const devices = try hid.enumerate(self.arena, hid.LogitechVendorID);
        const info = try resolveDevice(devices, selector);
        if (!hid.isDirectBleTransport(info.transport)) return error.UnsupportedTransport;

        const dev = try hid.open(self.arena, info);
        errdefer dev.close();

        var client = hidpp.Client{ .dev = dev };
        const ver = try client.ping();
        const feat = try client.getFeatureIndex(hidpp.FeatureChangeHost);
        const host_info = try client.getHostInfo(feat.index);

        if (target_channel > 0 and (target_channel < 1 or target_channel > host_info.num_hosts)) {
            return error.ChannelOutOfRange;
        }

        const session = try self.arena.create(Session);
        session.* = .{
            .state = .{
                .role = role,
                .selector = selector,
                .device = info,
                .protocol_version = ver,
                .change_host = feat,
                .host_info = host_info,
            },
            .client = client,
        };
        return session;
    }
};

fn resolveDevice(devices: []const hid.DeviceInfo, selector: []const u8) !hid.DeviceInfo {
    if (std.mem.trim(u8, selector, " \t").len == 0) return error.MissingDeviceIdentifier;

    var found: ?hid.DeviceInfo = null;
    var count: usize = 0;
    for (devices) |d| {
        const serial_matches = d.serial_number.len > 0 and std.mem.eql(u8, d.serial_number, selector);
        const uid_matches = d.physical_device_unique_id.len > 0 and std.mem.eql(u8, d.physical_device_unique_id, selector);
        if (serial_matches or uid_matches) {
            found = d;
            count += 1;
        }
    }
    if (count == 0) return error.NotFound;
    if (count > 1) return error.Ambiguous;
    return found.?;
}

test "resolveDevice requires a nonempty identifier" {
    const devices = [_]hid.DeviceInfo{
        .{},
        .{ .serial_number = "serial-1" },
    };
    try std.testing.expectError(error.MissingDeviceIdentifier, resolveDevice(&devices, ""));
    try std.testing.expectError(error.MissingDeviceIdentifier, resolveDevice(&devices, "  "));
    try std.testing.expectError(error.NotFound, resolveDevice(&devices, "missing"));
    const found = try resolveDevice(&devices, "serial-1");
    try std.testing.expectEqualStrings("serial-1", found.serial_number);
}
