const std = @import("std");
const c = @import("iokit");
const types = @import("hid/types.zig");
const properties = @import("hid/properties.zig");
const device_mod = @import("hid/device.zig");
const runloop = @import("hid/runloop.zig");

pub const LogitechVendorID = types.LogitechVendorID;
pub const MAX_REPORT_LEN = types.MAX_REPORT_LEN;
pub const DeviceInfo = types.DeviceInfo;
pub const Device = device_mod.Device;
pub const isDirectBleTransport = types.isDirectBleTransport;

pub fn enumerate(arena: std.mem.Allocator, vendor_id: u16) ![]DeviceInfo {
    const mgr = c.IOHIDManagerCreate(null, 0) orelse return error.CreateFailed;
    defer c.CFRelease(mgr);

    try properties.setVendorMatch(mgr, vendor_id);

    const set = c.IOHIDManagerCopyDevices(mgr) orelse return error.CopyFailed;
    defer c.CFRelease(set);

    const count: usize = @intCast(c.CFSetGetCount(set));
    if (count == 0) return &.{};

    const refs = try arena.alloc(?*anyopaque, count);
    c.CFSetGetValues(set, @ptrCast(refs.ptr));

    var list: std.ArrayList(DeviceInfo) = .empty;
    for (refs) |ref| {
        const dev: c.IOHIDDeviceRef = @ptrCast(ref);
        try list.append(arena, try properties.readDeviceInfo(arena, dev));
    }
    return list.items;
}

// Open a specific device (matched by serial number) and start its input-report
// run loop. Returns a Device ready for write/read/close.
pub fn open(allocator: std.mem.Allocator, info: DeviceInfo) !*Device {
    if (!properties.hasDeviceIdentifier(info)) return error.MissingDeviceIdentifier;

    // Allocate before opening the device so every later failure can use the
    // same scoped cleanup path without leaking partial allocations.
    const callback_buf = try allocator.alloc(u8, MAX_REPORT_LEN);
    var free_callback = true;
    errdefer {
        if (free_callback) allocator.free(callback_buf);
    }

    const d = try allocator.create(Device);
    var destroy_device = true;
    errdefer {
        if (destroy_device) allocator.destroy(d);
    }
    d.* = .{
        .dev = null,
        .callback_buf = callback_buf,
        .thread = null,
        .runloop = null,
        .allocator = null,
    };

    const mgr = c.IOHIDManagerCreate(null, 0) orelse return error.CreateFailed;
    defer c.CFRelease(mgr);

    try properties.setVendorMatch(mgr, info.vendor_id);

    const set = c.IOHIDManagerCopyDevices(mgr) orelse return error.CopyFailed;
    defer c.CFRelease(set);

    const count: usize = @intCast(c.CFSetGetCount(set));
    const refs = try allocator.alloc(?*anyopaque, count);
    defer allocator.free(refs);
    c.CFSetGetValues(set, @ptrCast(refs.ptr));

    var found: c.IOHIDDeviceRef = null;
    for (refs) |ref| {
        const dev: c.IOHIDDeviceRef = @ptrCast(ref);
        if (properties.deviceMatches(dev, info)) {
            found = dev;
            break;
        }
    }
    const dev = found orelse return error.DeviceNotFound;
    _ = c.CFRetain(dev);
    d.dev = dev;

    const rc = c.IOHIDDeviceOpen(dev, 0);
    if (rc != 0) {
        c.CFRelease(dev);
        d.dev = null;
        return switch (rc) {
            c.kIOReturnNotPermitted => error.NotPermitted,
            c.kIOReturnExclusiveAccess => error.ExclusiveAccess,
            else => error.OpenFailed,
        };
    }

    // From this point on, every error must stop and join the run loop before
    // releasing the device or freeing the memory captured by its callbacks.
    free_callback = false;
    destroy_device = false;
    d.allocator = allocator;
    errdefer d.close();

    d.thread = std.Thread.spawn(.{}, runloop.runLoopThread, .{d}) catch return error.ThreadSpawnFailed;

    var waited: u32 = 0;
    while (!d.ready.load(.acquire)) {
        if (waited >= 2000) return error.OpenFailed;
        _ = device_mod.usleep(1000);
        waited += 1;
    }

    return d;
}
