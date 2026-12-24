const std = @import("std");
const operation = @import("../orchestrator/operation.zig");

pub const protocol_version: i64 = 4;

/// Versioned JSON-line IPC command accepted by the daemon.
pub const Request = struct {
    version: i64 = 0,
    config_id: []const u8 = "",
    action: []const u8 = "",
    target_host: []const u8 = "",
    only: []const operation.Component = &.{},
    dry_run: bool = false,
};

/// Optional wire fields let the decoder distinguish missing values from explicit
/// false/empty values before constructing the concrete request used by the daemon.
const RequestMessage = struct {
    version: ?i64 = null,
    config_id: ?[]const u8 = null,
    action: ?[]const u8 = null,
    target_host: ?[]const u8 = null,
    only: ?[]const operation.Component = null,
    dry_run: ?bool = null,
};

pub fn parseRequest(allocator: std.mem.Allocator, line: []const u8) !Request {
    const msg = try std.json.parseFromSliceLeaky(RequestMessage, allocator, line, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
        .duplicate_field_behavior = .@"error",
    });

    const action = msg.action orelse return error.MissingField;
    const is_toggle = std.mem.eql(u8, action, "toggle");
    const is_switch = std.mem.eql(u8, action, "switch");
    if (!is_toggle and !is_switch) return error.UnknownAction;

    const dry_run = msg.dry_run orelse return error.MissingField;
    const version = msg.version orelse return error.MissingField;
    const config_id = msg.config_id orelse return error.MissingField;

    var target_host: []const u8 = "";
    var only: []const operation.Component = &.{};
    if (is_switch) {
        target_host = msg.target_host orelse return error.MissingField;
        if (target_host.len == 0) return error.MissingField;
        only = msg.only orelse return error.MissingField;
        try operation.validateComponents(only);
    } else {
        target_host = msg.target_host orelse "";
        only = msg.only orelse &.{};
    }

    return .{
        .version = version,
        .config_id = config_id,
        .action = action,
        .target_host = target_host,
        .only = only,
        .dry_run = dry_run,
    };
}

/// Response returned by the daemon for a Request.
pub const Response = struct {
    record: ?operation.OperationRecord = null,
    @"error": []const u8 = "",
    code: []const u8 = "",
};
