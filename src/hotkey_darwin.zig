const std = @import("std");
const c = @import("carbon");
const hotkey = @import("hotkey.zig");

pub const Trigger = struct {
    ctx: ?*anyopaque,
    func: *const fn (?*anyopaque) void,
};

const RunState = struct {
    io: std.Io,
    stop: *std.atomic.Value(bool),
    trigger: Trigger,
    pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    worker: ?std.Thread = null,

    fn stopWorker(self: *RunState) void {
        self.stopping.store(true, .release);
        self.pending.store(true, .release);
        if (self.worker) |worker| {
            worker.join();
            self.worker = null;
        }
    }
};

fn onEvent(
    call_ref: c.EventHandlerCallRef,
    event: c.EventRef,
    user_data: ?*anyopaque,
) callconv(.c) c.OSStatus {
    _ = call_ref;
    _ = event;
    const state: *RunState = @ptrCast(@alignCast(user_data.?));
    if (!state.stopping.load(.acquire) and !state.stop.load(.acquire)) {
        // A boolean pending flag coalesces bursts instead of creating workers.
        state.pending.store(true, .release);
    }
    return c.noErr;
}

fn triggerWorker(state: *RunState) void {
    while (!state.stopping.load(.acquire)) {
        if (!state.pending.swap(false, .acquire)) {
            std.Io.sleep(state.io, std.Io.Duration.fromMilliseconds(10), .awake) catch return;
            continue;
        }

        waitForModifiersRelease(state, 500);
        if (state.stopping.load(.acquire) or state.stop.load(.acquire)) return;
        state.trigger.func(state.trigger.ctx);
    }
}

fn waitForModifiersRelease(state: *RunState, timeout_ms: u64) void {
    const mask: c.CGEventFlags = c.kCGEventFlagMaskCommand |
        c.kCGEventFlagMaskControl |
        c.kCGEventFlagMaskAlternate |
        c.kCGEventFlagMaskShift;
    var elapsed: u64 = 0;
    while (elapsed <= timeout_ms) {
        if (state.stopping.load(.acquire) or state.stop.load(.acquire)) return;
        const flags = c.CGEventSourceFlagsState(c.kCGEventSourceStateHIDSystemState);
        if ((flags & mask) == 0) return;
        std.Io.sleep(state.io, std.Io.Duration.fromMilliseconds(15), .awake) catch return;
        elapsed += 15;
    }
}

/// Registers `spec` as a macOS global hotkey (firing on key release) and runs
/// the Carbon event loop on the calling thread until `stop` is set.
pub fn run(spec: hotkey.Spec, stop: *std.atomic.Value(bool), trigger: Trigger, io: std.Io) !void {
    var state = RunState{ .io = io, .stop = stop, .trigger = trigger };
    state.worker = std.Thread.spawn(.{}, triggerWorker, .{&state}) catch return error.ThreadSpawnFailed;
    defer state.stopWorker();
    const state_ptr: *anyopaque = &state;

    const event_type = c.EventTypeSpec{
        .eventClass = c.kEventClassKeyboard,
        .eventKind = c.kEventHotKeyReleased,
    };

    const upp: c.EventHandlerUPP = @ptrCast(&onEvent);
    var handler_ref: c.EventHandlerRef = null;
    var status = c.InstallEventHandler(
        c.GetApplicationEventTarget(),
        upp,
        1,
        &event_type,
        state_ptr,
        &handler_ref,
    );
    if (status != c.noErr) return error.RegisterFailed;
    defer _ = c.RemoveEventHandler(handler_ref);

    const hot_key_id = c.EventHotKeyID{ .signature = 0x5A4B564D, .id = 1 };
    var hot_key_ref: c.EventHotKeyRef = null;
    status = c.RegisterEventHotKey(
        spec.key_code,
        spec.modifiers,
        hot_key_id,
        c.GetApplicationEventTarget(),
        0,
        &hot_key_ref,
    );
    if (status != c.noErr) return error.RegisterFailed;
    defer _ = c.UnregisterEventHotKey(hot_key_ref);

    while (!stop.load(.acquire)) {
        var event: c.EventRef = null;
        const err = c.ReceiveNextEvent(0, null, 0.25, 1, &event);
        if (err == c.noErr and event != null) {
            _ = c.SendEventToEventTarget(event, c.GetEventDispatcherTarget());
            c.ReleaseEvent(event);
        }
    }
}

test "hotkey worker stops and joins" {
    const Noop = struct {
        fn trigger(_: ?*anyopaque) void {}
    };

    var stop = std.atomic.Value(bool).init(false);
    var state = RunState{
        .io = std.testing.io,
        .stop = &stop,
        .trigger = .{ .ctx = null, .func = Noop.trigger },
    };
    state.worker = try std.Thread.spawn(.{}, triggerWorker, .{&state});
    state.stopWorker();
    try std.testing.expect(state.worker == null);
}
