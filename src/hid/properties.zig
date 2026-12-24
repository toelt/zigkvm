const std = @import("std");
const c = @import("iokit");
const types = @import("types.zig");

const DeviceInfo = types.DeviceInfo;

pub fn setVendorMatch(mgr: c.IOHIDManagerRef, vendor_id: u16) !void {
    var vid: i32 = vendor_id;
    const num = c.CFNumberCreate(null, c.kCFNumberSInt32Type, &vid) orelse return error.CreateFailed;
    defer c.CFRelease(num);
    const vendor_key: c.CFStringRef = c.CFSTR("VendorID");
    var keys = [1]?*const anyopaque{@ptrCast(vendor_key)};
    var vals = [1]?*const anyopaque{@ptrCast(num)};
    const dict = c.CFDictionaryCreate(null, &keys, &vals, 1, &c.kCFTypeDictionaryKeyCallBacks, &c.kCFTypeDictionaryValueCallBacks) orelse return error.CreateFailed;
    defer c.CFRelease(dict);
    c.IOHIDManagerSetDeviceMatching(mgr, dict);
}

pub fn hasDeviceIdentifier(info: DeviceInfo) bool {
    return std.mem.trim(u8, info.serial_number, " \t").len > 0 or
        std.mem.trim(u8, info.physical_device_unique_id, " \t").len > 0;
}

pub fn deviceMatches(dev: c.IOHIDDeviceRef, info: DeviceInfo) bool {
    const has_serial = std.mem.trim(u8, info.serial_number, " \t").len > 0;
    const has_uid = std.mem.trim(u8, info.physical_device_unique_id, " \t").len > 0;
    if (!has_serial and !has_uid) return false;

    if (has_serial) {
        var buf: [256]u8 = undefined;
        const serial = readStringPropertyBuf(dev, "SerialNumber", &buf) orelse return false;
        if (serial.len == 0 or !std.mem.eql(u8, serial, info.serial_number)) return false;
    }
    if (has_uid) {
        var buf: [256]u8 = undefined;
        const uid = readStringPropertyBuf(dev, "PhysicalDeviceUniqueID", &buf) orelse return false;
        if (uid.len == 0 or !std.mem.eql(u8, uid, info.physical_device_unique_id)) return false;
    }
    return true;
}

pub fn readDeviceInfo(arena: std.mem.Allocator, dev: c.IOHIDDeviceRef) !DeviceInfo {
    var info = DeviceInfo{};
    var v: i64 = 0;
    if (getIntProperty(dev, "VendorID", &v)) info.vendor_id = @intCast(v);
    if (getIntProperty(dev, "ProductID", &v)) info.product_id = @intCast(v);
    if (getIntProperty(dev, "LocationID", &v)) info.location_id = @intCast(v);
    if (getIntProperty(dev, "PrimaryUsagePage", &v)) info.primary_usage_page = @intCast(v);
    if (getIntProperty(dev, "PrimaryUsage", &v)) info.primary_usage = @intCast(v);
    if (getIntProperty(dev, "MaxInputReportSize", &v)) info.max_input_report_size = @intCast(v);
    if (getIntProperty(dev, "MaxOutputReportSize", &v)) info.max_output_report_size = @intCast(v);
    if (getIntProperty(dev, "MaxFeatureReportSize", &v)) info.max_feature_report_size = @intCast(v);

    info.product = try copyStringProperty(arena, dev, "Product");
    info.transport = try copyStringProperty(arena, dev, "Transport");
    info.serial_number = try copyStringProperty(arena, dev, "SerialNumber");
    info.physical_device_unique_id = try copyStringProperty(arena, dev, "PhysicalDeviceUniqueID");

    return info;
}

fn getIntProperty(dev: c.IOHIDDeviceRef, comptime key_name: []const u8, out: *i64) bool {
    const key: c.CFStringRef = c.CFSTR(key_name);
    const ref = c.IOHIDDeviceGetProperty(dev, key) orelse return false;
    if (c.CFGetTypeID(ref) != c.CFNumberGetTypeID()) return false;
    var val: i64 = 0;
    if (c.CFNumberGetValue(@ptrCast(ref), c.kCFNumberSInt64Type, &val) != 0) {
        out.* = val;
        return true;
    }
    return false;
}

fn copyStringProperty(arena: std.mem.Allocator, dev: c.IOHIDDeviceRef, comptime key_name: []const u8) ![]const u8 {
    var buf: [512]u8 = undefined;
    const s = readStringPropertyBuf(dev, key_name, &buf) orelse return "";
    return arena.dupe(u8, s);
}

fn readStringPropertyBuf(dev: c.IOHIDDeviceRef, comptime key_name: []const u8, buf: []u8) ?[]const u8 {
    const key: c.CFStringRef = c.CFSTR(key_name);
    const ref = c.IOHIDDeviceGetProperty(dev, key) orelse return null;
    if (c.CFGetTypeID(ref) != c.CFStringGetTypeID()) return null;
    if (c.CFStringGetCString(@ptrCast(ref), buf.ptr, @intCast(buf.len), c.kCFStringEncodingUTF8) != 0) {
        const len = std.mem.indexOfScalar(u8, buf, 0) orelse return null;
        return buf[0..len];
    }
    return null;
}
