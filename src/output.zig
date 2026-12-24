const std = @import("std");
const orchestrator = @import("orchestrator.zig");

pub fn stdoutPrint(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [8192]u8 = undefined;
    const s = try std.fmt.bufPrint(&buf, fmt, args);
    try std.Io.File.stdout().writeStreamingAll(io, s);
}

pub fn stderrPrint(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [8192]u8 = undefined;
    const s = try std.fmt.bufPrint(&buf, fmt, args);
    try std.Io.File.stderr().writeStreamingAll(io, s);
}

pub fn printOperationRecord(io: std.Io, arena: std.mem.Allocator, rec: *const orchestrator.OperationRecord, as_json: bool) !void {
    if (as_json) {
        const json = try std.json.Stringify.valueAlloc(arena, rec.*, .{
            .whitespace = .indent_2,
            .emit_null_optional_fields = false,
        });
        try std.Io.File.stdout().writeStreamingAll(io, json);
        try std.Io.File.stdout().writeStreamingAll(io, "\n");
        return;
    }
    try printOperation(io, rec);
}

pub fn printOperation(io: std.Io, rec: *const orchestrator.OperationRecord) !void {
    try stdoutPrint(io, "Operation {s}: {s} -> {s} [{s}]\n", .{ rec.operation_id, rec.local_host, rec.target_host, @tagName(rec.overall) });
    const order = [_]orchestrator.Component{ .display, .mouse, .keyboard };
    for (order) |c| {
        const comp = rec.components[@intCast(@backingInt(c))];
        if (!comp.selected) continue;
        try stdoutPrint(io, "  {s}: {s}", .{ @tagName(c), @tagName(comp.status) });
        if (comp.observed_before.len > 0) try stdoutPrint(io, "  before={s}", .{comp.observed_before});
        if (comp.evidence.len > 0) try stdoutPrint(io, "  evidence={s}", .{comp.evidence});
        if (comp.err.len > 0) try stdoutPrint(io, "  err={s}", .{comp.err});
        try stdoutPrint(io, "\n", .{});
    }
    if (rec.state_error) |e| try stdoutPrint(io, "  state_error: {s}\n", .{e});
}
