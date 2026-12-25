const c = @import("iokit");
const device_mod = @import("device.zig");
const types = @import("types.zig");

const Device = device_mod.Device;
const MAX_REPORT_LEN = types.MAX_REPORT_LEN;
const QUEUE_CAP = types.QUEUE_CAP;

/// Publishes a run loop retained by the device until close finishes joining
/// the worker. This keeps CFRunLoopStop valid even if the worker already exited.
pub fn publishRunLoop(d: *Device) c.CFRunLoopRef {
    const rl = c.CFRunLoopGetCurrent();
    _ = c.CFRetain(rl);
    d.runloop = rl;
    d.runloop_ready.store(true, .release);
    return rl;
}

pub fn runLoopThread(d: *Device) void {
    const rl = publishRunLoop(d);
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

pub fn inputReportCallback(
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
