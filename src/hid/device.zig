const std = @import("std");
const c = @import("iokit");
const types = @import("types.zig");

const QUEUE_CAP = types.QUEUE_CAP;
const ReportSlot = types.ReportSlot;

pub extern fn usleep(useconds: c_uint) c_int;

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

        // The thread publishes a retained run loop before using it. If cleanup
        // wins the race, stop_requested makes the thread exit before scheduling.
        if (self.runloop_ready.load(.acquire)) {
            if (self.runloop) |rl| c.CFRunLoopStop(rl);
        }
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        // The worker may already have exited, so release only after join. This
        // also covers a worker that published its run loop after our first check.
        if (self.runloop) |rl| {
            c.CFRelease(rl);
            self.runloop = null;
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

pub fn monotonicMilliseconds() !u64 {
    var ts: std.posix.timespec = undefined;
    if (std.posix.errno(std.posix.system.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) {
        return error.ClockUnavailable;
    }
    const seconds: u64 = @intCast(ts.sec);
    const nanoseconds: u64 = @intCast(ts.nsec);
    return seconds * std.time.ms_per_s + nanoseconds / std.time.ns_per_ms;
}
