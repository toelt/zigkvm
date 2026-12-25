const std = @import("std");
const hid = @import("../hid.zig");
const types = @import("types.zig");
const device_mod = @import("device.zig");
const runloop = @import("runloop.zig");

const Device = device_mod.Device;
const MAX_REPORT_LEN = types.MAX_REPORT_LEN;
const QUEUE_CAP = types.QUEUE_CAP;
const inputReportCallback = runloop.inputReportCallback;
const monotonicMilliseconds = device_mod.monotonicMilliseconds;
const usleep = device_mod.usleep;

test "direct BLE transport is explicit" {
    try std.testing.expect(hid.isDirectBleTransport("Bluetooth"));
    try std.testing.expect(hid.isDirectBleTransport("bluetooth low energy"));
    try std.testing.expect(!hid.isDirectBleTransport("USB"));
    try std.testing.expect(!hid.isDirectBleTransport(""));
}

test "open requires a device identifier" {
    try std.testing.expectError(error.MissingDeviceIdentifier, hid.open(std.testing.allocator, .{}));
    try std.testing.expectError(error.MissingDeviceIdentifier, hid.open(std.testing.allocator, .{ .serial_number = "  " }));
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

test "close releases run loop after worker exits" {
    var callback_buf: [MAX_REPORT_LEN]u8 = undefined;
    var device: Device = .{
        .dev = null,
        .callback_buf = &callback_buf,
        .thread = null,
        .runloop = null,
    };
    var finished = std.atomic.Value(bool).init(false);

    const Worker = struct {
        fn run(d: *Device, done: *std.atomic.Value(bool)) void {
            _ = runloop.publishRunLoop(d);
            done.store(true, .release);
        }
    };

    device.thread = try std.Thread.spawn(.{}, Worker.run, .{ &device, &finished });
    defer if (!device.closed.load(.acquire)) device.close();

    var waited: usize = 0;
    while (!finished.load(.acquire) and waited < 1000) : (waited += 1) {
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(finished.load(.acquire));

    device.close();
    try std.testing.expect(device.thread == null);
    try std.testing.expect(device.runloop == null);
}
