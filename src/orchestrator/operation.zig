const std = @import("std");

pub const Component = enum { display, mouse, keyboard };

pub const ComponentStatus = enum {
    not_attempted,
    submitted,
    acknowledged,
    failed,
    uncertain,
};

pub const OverallStatus = enum {
    dry_run,
    completed_submission,
    partial,
    failed,
    uncertain,
};

pub const ComponentResult = struct {
    selected: bool = false,
    status: ComponentStatus = .not_attempted,
    target_value: i64 = 0,
    observed_before: []const u8 = "",
    evidence: []const u8 = "",
    err: []const u8 = "",
    duration_ms: i64 = 0,
};

pub const OperationRecord = struct {
    operation_id: []const u8,
    started_at: i64 = 0,
    finished_at: ?i64 = null,
    local_host: []const u8,
    target_host: []const u8,
    dry_run: bool,
    only: []const Component,
    overall: OverallStatus,
    in_progress: bool,
    components: [3]ComponentResult,
    err: []const u8 = "",
    /// Non-empty when the operation outcome could not be persisted. Device
    /// state is still governed by `overall`; only the on-disk record is missing.
    state_error: ?[]const u8 = null,
};

var op_counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

pub fn idx(c: Component) usize {
    return @intCast(@backingInt(c));
}

pub fn contains(list: []const Component, c: Component) bool {
    for (list) |x| {
        if (x == c) return true;
    }
    return false;
}

pub fn validateComponents(components: []const Component) !void {
    if (components.len == 0) return error.EmptyComponentList;
    for (components, 0..) |component, index| {
        for (components[0..index]) |previous| {
            if (component == previous) return error.DuplicateComponent;
        }
    }
}

pub fn parseComponents(arena: std.mem.Allocator, raw: []const u8) ![]const Component {
    if (std.mem.trim(u8, raw, " \t").len == 0) return error.EmptyComponentList;
    var out = std.ArrayList(Component).empty;
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |part| {
        const s = std.mem.trim(u8, part, " \t");
        if (s.len == 0) return error.InvalidComponent;
        const c = std.meta.stringToEnum(Component, s) orelse return error.InvalidComponent;
        if (contains(out.items, c)) return error.DuplicateComponent;
        try out.append(arena, c);
    }
    return out.items;
}

pub fn resolveSelection(arena: std.mem.Allocator, only: []const Component) ![]const Component {
    const order = [_]Component{ .display, .mouse, .keyboard };
    var out = std.ArrayList(Component).empty;
    for (order) |c| {
        if (only.len == 0 or contains(only, c)) try out.append(arena, c);
    }
    return out.items;
}

pub fn nextOperationId(arena: std.mem.Allocator) ![]const u8 {
    const n = op_counter.fetchAdd(1, .monotonic);
    return arena.print("op-{d}", .{n});
}

pub fn preflightOverall(err: anyerror) OverallStatus {
    return if (err == error.WriteUncertain) .uncertain else .failed;
}

pub fn overallAfterFailure(rec: *OperationRecord, comp: Component, any_succeeded: bool) OverallStatus {
    if (rec.components[idx(comp)].status == .uncertain) return .uncertain;
    return if (any_succeeded) .partial else .failed;
}

/// Maps an operation outcome to the wire error code shared by the IPC protocol
/// and the CLI exit-code contract.
/// "" | "invalid" | "preflight" | "busy" | "partial" | "uncertain" | "state" | "failed"
pub fn classify(rec: ?*const OperationRecord, err: ?anyerror) []const u8 {
    if (err) |e| {
        return switch (e) {
            error.InvalidTarget, error.MixedState => "invalid",
            error.Busy => "busy",
            error.WriteUncertain => "uncertain",
            // A pre-write persistence failure happens before any device write,
            // so the device state is known and not uncertain.
            error.StatePersistence => "failed",
            else => "failed",
        };
    }
    const r = rec orelse return "failed";
    return switch (r.overall) {
        .dry_run, .completed_submission => if (r.state_error != null) "state" else "",
        .uncertain => "uncertain",
        .partial => "partial",
        .failed => if (isPreflightFailure(r)) "preflight" else "failed",
    };
}

fn isPreflightFailure(r: *const OperationRecord) bool {
    if (r.err.len == 0) return false;
    var any_selected = false;
    for (r.components) |comp| {
        if (!comp.selected) continue;
        any_selected = true;
        if (comp.status != .not_attempted) return false;
    }
    return any_selected;
}
