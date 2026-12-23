const std = @import("std");
const c = @import("iokit");

extern fn usleep(useconds: c_uint) c_int;

pub const LogitechVendorID: u16 = 0x046D;

pub const MAX_REPORT_LEN = 64;
const QUEUE_CAP = 64;

const ReportSlot = struct {
    data: [MAX_REPORT_LEN]u8 = undefined,
    len: usize = 0,
};

pub const DeviceInfo = struct {
    vendor_id: u16 = 0,
    product_id: u16 = 0,
    product: []const u8 = "",
    transport: []const u8 = "",
    serial_number: []const u8 = "",
    physical_device_unique_id: []const u8 = "",
    location_id: u64 = 0,
    primary_usage_page: u16 = 0,
    primary_usage: u16 = 0,
    max_input_report_size: i32 = 0,
    max_output_report_size: i32 = 0,
    max_feature_report_size: i32 = 0,
};

/// HID++ in this project currently supports direct BLE only. Receiver-paired
/// USB slots require a different, explicitly assigned device index.
pub fn isDirectBleTransport(transport: []const u8) bool {
    const direct_ble = [_][]const u8{ "Bluetooth", "Bluetooth HID", "Bluetooth LE", "Bluetooth Low Energy", "BLE" };
    for (direct_ble) |candidate| {
        if (std.ascii.eqlIgnoreCase(transport, candidate)) return true;
    }
    return false;
}

pub fn enumerate(arena: std.mem.Allocator, vendor_id: u16) ![]DeviceInfo {
    const mgr = c.IOHIDManagerCreate(null, 0) orelse return error.CreateFailed;
    defer c.CFRelease(mgr);

    try setVendorMatch(mgr, vendor_id);

    const set = c.IOHIDManagerCopyDevices(mgr) orelse return error.CopyFailed;
    defer c.CFRelease(set);

    const count: usize = @intCast(c.CFSetGetCount(set));
    if (count == 0) return &.{};

    const refs = try arena.alloc(?*anyopaque, count);
    c.CFSetGetValues(set, @ptrCast(refs.ptr));

    var list: std.ArrayList(DeviceInfo) = .empty;
    for (refs) |ref| {
        const dev: c.IOHIDDeviceRef = @ptrCast(ref);
        try list.append(arena, try readDeviceInfo(arena, dev));
    }
    return list.items;
}

// Open a specific device (matched by serial number) and start its input-report
// run loop. Returns a Device ready for write/read/close.
pub fn open(allocator: std.mem.Allocator, info: DeviceInfo) !*Device {
    if (!hasDeviceIdentifier(info)) return error.MissingDeviceIdentifier;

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

    try setVendorMatch(mgr, info.vendor_id);

    const set = c.IOHIDManagerCopyDevices(mgr) orelse return error.CopyFailed;
    defer c.CFRelease(set);

    const count: usize = @intCast(c.CFSetGetCount(set));
    const refs = try allocator.alloc(?*anyopaque, count);
    defer allocator.free(refs);
    c.CFSetGetValues(set, @ptrCast(refs.ptr));

    var found: c.IOHIDDeviceRef = null;
    for (refs) |ref| {
        const dev: c.IOHIDDeviceRef = @ptrCast(ref);
        if (deviceMatches(dev, info)) {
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

    d.thread = std.Thread.spawn(.{}, runLoopThread, .{d}) catch return error.ThreadSpawnFailed;

    var waited: u32 = 0;
    while (!d.ready.load(.acquire)) {
        if (waited >= 2000) return error.OpenFailed;
        _ = usleep(1000);
        waited += 1;
    }

    return d;
}

pub const Device = struct {
    dev: c.IOHIDDeviceRef,
    callback_buf: []u8,
    thread: ?std.Thread,
    runloop: c.CFRunLoopRef,
    /// Set by `open`; when present, `close` releases this device and its callback buffer.
    allocator: ?std.mem.Allocator = null,

    removed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    runloop_ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    queue: [QUEUE_CAP]ReportSlot = undefined,
    head: usize = 0,
    tail: usize = 0,
    count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    pub fn write(self: *Device, report: []const u8) !void {
        if (report.len == 0) return error.EmptyReport;
        if (self.closed.load(.acquire) or self.removed.load(.acquire)) return error.DeviceRemoved;
        const rc = c.IOHIDDeviceSetReport(self.dev, c.kIOHIDReportTypeOutput, report[0], @ptrCast(report.ptr), @intCast(report.len));
        if (rc != 0) return error.WriteFailed;
    }

    /// Reads a HID++ report into `buffer`. The returned slice borrows `buffer`,
    /// not the device's reusable queue, and remains valid until the next read.
    pub fn read(self: *Device, buffer: []u8, timeout_ms: u32) ![]const u8 {
        const started = try monotonicMilliseconds();
        const timeout: u64 = timeout_ms;
        while (true) {
            if (self.closed.load(.acquire)) return error.DeviceClosed;
            if (self.removed.load(.acquire)) return error.DeviceRemoved;
            if (self.count.load(.acquire) > 0) {
                const head = self.head;
                const slot = &self.queue[head];
                const report = slot.data[0..slot.len];
                // Only surface HID++ reports (long 0x11 / short 0x10); skip
                // ordinary mouse/keyboard input that shares the endpoint.
                if (report.len >= 1 and (report[0] == 0x11 or report[0] == 0x10)) {
                    if (report.len > buffer.len) return error.ReportTooLarge;
                    // Copy before releasing the slot: the callback may reuse it
                    // as soon as head/count are advanced.
                    @memcpy(buffer[0..report.len], report);
                    self.head = (head + 1) % QUEUE_CAP;
                    _ = self.count.fetchSub(1, .release);
                    return buffer[0..report.len];
                }
                self.head = (head + 1) % QUEUE_CAP;
                _ = self.count.fetchSub(1, .release);
            }

            // Check elapsed time even when reports are being discarded. Otherwise
            // a steady stream of mouse/keyboard input can keep a read alive forever.
            const now = try monotonicMilliseconds();
            if (now >= started and now - started >= timeout) return error.Timeout;
            _ = usleep(1000);
        }
    }

    /// Closes the device. Devices returned by `open` also release their
    /// allocator-owned callback buffer and Device allocation.
    pub fn close(self: *Device) void {
        if (self.closed.swap(true, .release)) return;
        const allocator = self.allocator;
        self.stop_requested.store(true, .release);

        // The thread publishes its run loop before using it. If cleanup wins
        // the race, stop_requested makes the thread exit before scheduling.
        if (self.runloop_ready.load(.acquire)) {
            if (self.runloop) |rl| c.CFRunLoopStop(rl);
        }
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }

        // A failed open can leave a partially initialized Device.
        if (self.dev) |dev| {
            _ = c.IOHIDDeviceClose(dev, 0);
            c.CFRelease(dev);
            self.dev = null;
        }
        if (allocator) |a| {
            a.free(self.callback_buf);
            a.destroy(self);
        }
    }
};

fn monotonicMilliseconds() !u64 {
    var ts: std.posix.timespec = undefined;
    if (std.posix.errno(std.posix.system.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) {
        return error.ClockUnavailable;
    }
    const seconds: u64 = @intCast(ts.sec);
    const nanoseconds: u64 = @intCast(ts.nsec);
    return seconds * std.time.ms_per_s + nanoseconds / std.time.ns_per_ms;
}

fn runLoopThread(d: *Device) void {
    const rl = c.CFRunLoopGetCurrent();
    d.runloop = rl;
    d.runloop_ready.store(true, .release);
    if (d.stop_requested.load(.acquire)) return;

    c.IOHIDDeviceScheduleWithRunLoop(d.dev, rl, c.kCFRunLoopDefaultMode);
    defer {
        c.IOHIDDeviceRegisterInputReportCallback(d.dev, @ptrCast(d.callback_buf.ptr), @intCast(d.callback_buf.len), null, null);
        c.IOHIDDeviceRegisterRemovalCallback(d.dev, null, null);
        c.IOHIDDeviceUnscheduleFromRunLoop(d.dev, rl, c.kCFRunLoopDefaultMode);
    }

    c.IOHIDDeviceRegisterInputReportCallback(d.dev, @ptrCast(d.callback_buf.ptr), @intCast(d.callback_buf.len), inputReportCallback, d);
    c.IOHIDDeviceRegisterRemovalCallback(d.dev, removalCallback, d);
    d.ready.store(true, .release);

    // Bounded iterations ensure a stop request racing with run-loop startup
    // cannot leave close() waiting forever in join().
    while (!d.stop_requested.load(.acquire) and !d.removed.load(.acquire)) {
        _ = c.CFRunLoopRunInMode(c.kCFRunLoopDefaultMode, 0.1, 1);
    }
}

fn removalCallback(context: ?*anyopaque, result: c.IOReturn, sender: ?*anyopaque) callconv(.c) void {
    _ = result;
    _ = sender;
    const d: *Device = @ptrCast(@alignCast(context orelse return));
    d.removed.store(true, .release);
}

fn inputReportCallback(
    context: ?*anyopaque,
    result: c.IOReturn,
    sender: ?*anyopaque,
    report_type: c.IOHIDReportType,
    report_id: u32,
    report: [*c]u8,
    report_len: c.CFIndex,
) callconv(.c) void {
    _ = result;
    _ = sender;
    _ = report_type;
    _ = report_id;
    const d: *Device = @ptrCast(@alignCast(context orelse return));
    if (report_len <= 0) return;
    const n: usize = @intCast(report_len);
    const copy_len = @min(n, MAX_REPORT_LEN);
    if (d.count.load(.acquire) == QUEUE_CAP) return; // drop newest if full
    const tail = d.tail;
    @memcpy(d.queue[tail].data[0..copy_len], report[0..copy_len]);
    d.queue[tail].len = copy_len;
    d.tail = (tail + 1) % QUEUE_CAP;
    _ = d.count.fetchAdd(1, .release);
}

fn setVendorMatch(mgr: c.IOHIDManagerRef, vendor_id: u16) !void {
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

fn hasDeviceIdentifier(info: DeviceInfo) bool {
    return std.mem.trim(u8, info.serial_number, " \t").len > 0 or
        std.mem.trim(u8, info.physical_device_unique_id, " \t").len > 0;
}

fn deviceMatches(dev: c.IOHIDDeviceRef, info: DeviceInfo) bool {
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

fn readDeviceInfo(arena: std.mem.Allocator, dev: c.IOHIDDeviceRef) !DeviceInfo {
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

test "direct BLE transport is explicit" {
    try std.testing.expect(isDirectBleTransport("Bluetooth"));
    try std.testing.expect(isDirectBleTransport("bluetooth low energy"));
    try std.testing.expect(!isDirectBleTransport("USB"));
    try std.testing.expect(!isDirectBleTransport(""));
}

test "open requires a device identifier" {
    try std.testing.expectError(error.MissingDeviceIdentifier, open(std.testing.allocator, .{}));
    try std.testing.expectError(error.MissingDeviceIdentifier, open(std.testing.allocator, .{ .serial_number = "  " }));
}

test "write rejects an empty report" {
    var callback_buf: [MAX_REPORT_LEN]u8 = undefined;
    var device: Device = .{
        .dev = null,
        .callback_buf = &callback_buf,
        .thread = null,
        .runloop = null,
    };
    const report = [_]u8{};
    try std.testing.expectError(error.EmptyReport, device.write(&report));
}

test "close releases allocator-owned device" {
    const allocator = std.testing.allocator;
    const callback_buf = try allocator.alloc(u8, MAX_REPORT_LEN);
    const device = try allocator.create(Device);
    device.* = .{
        .dev = null,
        .callback_buf = callback_buf,
        .thread = null,
        .runloop = null,
        .allocator = allocator,
    };
    device.close();
}

test "close releases arena-owned device" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const callback_buf = try allocator.alloc(u8, MAX_REPORT_LEN);
    const device = try allocator.create(Device);
    device.* = .{
        .dev = null,
        .callback_buf = callback_buf,
        .thread = null,
        .runloop = null,
        .allocator = allocator,
    };
    device.close();
}

test "close joins a thread during partial cleanup" {
    var callback_buf: [MAX_REPORT_LEN]u8 = undefined;
    var device: Device = .{
        .dev = null,
        .callback_buf = &callback_buf,
        .thread = null,
        .runloop = null,
    };

    const Worker = struct {
        fn run(d: *Device) void {
            while (!d.stop_requested.load(.acquire)) _ = usleep(1000);
        }
    };

    device.thread = try std.Thread.spawn(.{}, Worker.run, .{&device});
    device.close();
    try std.testing.expect(device.thread == null);
    try std.testing.expect(device.closed.load(.acquire));
}

test "read returns a copy that survives queue reuse" {
    var callback_buf: [MAX_REPORT_LEN]u8 = undefined;
    var device: Device = .{
        .dev = null,
        .callback_buf = &callback_buf,
        .thread = null,
        .runloop = null,
    };
    var read_buf: [MAX_REPORT_LEN]u8 = undefined;

    var first = [_]u8{ 0x11, 1, 2, 3, 4 };
    inputReportCallback(@ptrCast(&device), 0, null, 0, 0, &first, @intCast(first.len));
    const report = try device.read(&read_buf, 0);
    try std.testing.expectEqualSlices(u8, first[0..], report);

    // Reuse every queue slot, including the slot backing the old return value.
    var replacement = [_]u8{ 0x11, 9, 9, 9, 9 };
    for (0..QUEUE_CAP) |_| {
        inputReportCallback(@ptrCast(&device), 0, null, 0, 0, &replacement, @intCast(replacement.len));
    }
    try std.testing.expectEqualSlices(u8, first[0..], report);
}

test "read timeout is not extended by ordinary input reports" {
    var callback_buf: [MAX_REPORT_LEN]u8 = undefined;
    var device: Device = .{
        .dev = null,
        .callback_buf = &callback_buf,
        .thread = null,
        .runloop = null,
    };
    var read_buf: [MAX_REPORT_LEN]u8 = undefined;
    var stop = std.atomic.Value(bool).init(false);

    const Producer = struct {
        fn run(d: *Device, stop_flag: *std.atomic.Value(bool)) void {
            const started = monotonicMilliseconds() catch return;
            var report = [_]u8{0x01};
            while (!stop_flag.load(.acquire)) {
                const now = monotonicMilliseconds() catch return;
                if (now >= started and now - started >= 250) return;
                inputReportCallback(@ptrCast(d), 0, null, 0, 0, &report, @intCast(report.len));
            }
        }
    };

    const producer = try std.Thread.spawn(.{}, Producer.run, .{ &device, &stop });
    defer {
        stop.store(true, .release);
        producer.join();
    }

    const started = try monotonicMilliseconds();
    try std.testing.expectError(error.Timeout, device.read(&read_buf, 20));
    const elapsed = (try monotonicMilliseconds()) - started;
    try std.testing.expect(elapsed < 200);
}
