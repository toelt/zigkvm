const std = @import("std");
const display = @import("../display.zig");
const peripheral = @import("../peripheral.zig");
const operation = @import("operation.zig");

const Component = operation.Component;
const OperationRecord = operation.OperationRecord;
const idx = operation.idx;

pub fn preflightDisplay(
    op: std.mem.Allocator,
    adapter: *display.Adapter,
    rec: *OperationRecord,
    selector: []const u8,
) ![]const u8 {
    const displays = try adapter.list(op);
    var found: ?display.Display = null;
    var count: usize = 0;
    for (displays) |d| {
        if (std.mem.eql(u8, d.system_uuid orelse "", selector) or
            std.mem.eql(u8, d.edid_uuid orelse "", selector) or
            std.mem.eql(u8, d.display_id orelse "", selector) or
            std.mem.eql(u8, d.an_serial orelse "", selector))
        {
            found = d;
            count += 1;
        }
    }
    if (count == 0) return error.DisplayNotFound;
    if (count > 1) return error.DisplayAmbiguous;
    const d = found.?;

    const target = d.system_uuid orelse d.display_id orelse selector;
    if (adapter.getInput(target)) |reading| {
        rec.components[idx(.display)].observed_before = try op.print("input={d} ({s})", .{ reading.vcp, d.product_name });
    } else |_| {
        rec.components[idx(.display)].observed_before = try op.print("{s} (input readback unavailable)", .{d.product_name});
    }
    return target;
}

pub fn preflightPeripheral(
    op: std.mem.Allocator,
    manager: *peripheral.Manager,
    rec: *OperationRecord,
    comp: Component,
    selector: []const u8,
    target_channel: u8,
) !*peripheral.Session {
    const role: peripheral.Role = switch (comp) {
        .mouse => .mouse,
        .keyboard => .keyboard,
        .display => return error.InvalidComponent,
    };
    const session = try manager.resolveAndPreflight(role, selector, target_channel);
    const st = &session.state;
    rec.components[idx(comp)].observed_before = try op.print("{s} channel={d}/{d} (ChangeHost=0x{x:0>2})", .{
        st.device.product,
        st.host_info.current_channel,
        st.host_info.num_hosts,
        st.change_host.index,
    });
    return session;
}

pub fn executeDisplay(
    op: std.mem.Allocator,
    adapter: *display.Adapter,
    rec: *OperationRecord,
    selector: []const u8,
    input: i32,
) !void {
    adapter.setInput(selector, input) catch |err| {
        const comp = &rec.components[idx(.display)];
        comp.status = if (err == error.Timeout) .uncertain else .failed;
        comp.err = @errorName(err);
        return err;
    };
    rec.components[idx(.display)].status = .submitted;
    rec.components[idx(.display)].evidence = try op.print("m1ddc set input {d} exited 0", .{input});
}

pub fn executePeripheral(
    op: std.mem.Allocator,
    rec: *OperationRecord,
    comp: Component,
    session: *peripheral.Session,
    channel: u8,
) !void {
    const result = session.switchChannel(channel) catch |err| {
        rec.components[idx(comp)].status = if (err == error.WriteUncertain) .uncertain else .failed;
        rec.components[idx(comp)].err = @errorName(err);
        return err;
    };
    const c = &rec.components[idx(comp)];
    c.status = switch (result.outcome) {
        .acknowledged => .acknowledged,
        .disconnected, .timeout => .submitted,
    };
    c.evidence = try op.print("{s} ({s})", .{ @tagName(result.outcome), result.detail });
}
