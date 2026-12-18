const std = @import("std");
const c = @import("carbon");
const hotkey = @import("hotkey.zig");

pub const Trigger = struct {
    ctx: ?*anyopaque,
    func: *const fn (?*anyopaque) void,
};

const WorkerArgs = struct {
    io: std.Io,
    stop: *std.atomic.Value(bool),
    trigger: Trigger,
};

const RunState = struct {
    io: std.Io,
    stop: *std.atomic.Value(bool),
    trigger: Trigger,
};

fn onEvent(
    call_ref: c.EventHandlerCallRef,
    event: c.EventRef,
    user_data: ?*anyopaque,
) callconv(.c) c.OSStatus {
    _ = call_ref;
    _ = event;
    const state: *RunState = @ptrCast(@alignCast(user_data.?));
    const args = WorkerArgs{ .io = state.io, .stop = state.stop, .trigger = state.trigger };
    if (std.Thread.spawn(.{}, triggerWorker, .{args})) |t| {
        t.detach();
    } else |_| {}
    return c.noErr;
}

fn triggerWorker(args: WorkerArgs) void {
    waitForModifiersRelease(args.io, 500);
    if (args.stop.load(.acquire)) return;
    args.trigger.func(args.trigger.ctx);
}

fn waitForModifiersRelease(io: std.Io, timeout_ms: u64) void {
    const mask: c.CGEventFlags = c.kCGEventFlagMaskCommand |
        c.kCGEventFlagMaskControl |
        c.kCGEventFlagMaskAlternate |
        c.kCGEventFlagMaskShift;
    var elapsed: u64 = 0;
    while (elapsed <= timeout_ms) {
        const flags = c.CGEventSourceFlagsState(c.kCGEventSourceStateHIDSystemState);
        if ((flags & mask) == 0) return;
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(15), .awake) catch return;
        elapsed += 15;
    }
}

/// Registers `spec` as a macOS global hotkey (firing on key release) and runs
/// the Carbon event loop on the calling thread until `stop` is set.
pub fn run(spec: hotkey.Spec, stop: *std.atomic.Value(bool), trigger: Trigger, io: std.Io) !void {
    var state = RunState{ .io = io, .stop = stop, .trigger = trigger };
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
