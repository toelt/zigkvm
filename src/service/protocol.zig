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

test "request/response json round-trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const req = Request{
        .version = protocol_version,
        .config_id = "/configs/work.yaml",
        .action = "switch",
        .target_host = "macbook",
        .only = &.{ .display, .mouse },
        .dry_run = true,
    };
    const json = try std.json.Stringify.valueAlloc(a, req, .{});
    const parsed = try parseRequest(a, json);
    try std.testing.expectEqual(protocol_version, parsed.version);
    try std.testing.expectEqualStrings("/configs/work.yaml", parsed.config_id);
    try std.testing.expectEqualStrings("switch", parsed.action);
    try std.testing.expectEqualStrings("macbook", parsed.target_host);
    try std.testing.expectEqual(@as(usize, 2), parsed.only.len);
    try std.testing.expect(parsed.dry_run);
}

test "request parser rejects unknown, missing, and duplicate values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectError(error.UnknownField, parseRequest(a, "{\"version\":4,\"config_id\":\"/configs/work.yaml\",\"action\":\"switch\",\"target_host\":\"macbook\",\"only\":[\"display\"],\"dry_run\":true,\"onyl\":[]}"));
    try std.testing.expectError(error.MissingField, parseRequest(a, "{\"version\":4,\"config_id\":\"/configs/work.yaml\",\"action\":\"switch\",\"target_host\":\"macbook\",\"only\":[\"display\"]}"));
    try std.testing.expectError(error.MissingField, parseRequest(a, "{\"version\":4,\"config_id\":\"/configs/work.yaml\",\"action\":\"switch\",\"target_host\":\"macbook\",\"dry_run\":true}"));
    try std.testing.expectError(error.DuplicateField, parseRequest(a, "{\"version\":4,\"config_id\":\"/configs/work.yaml\",\"action\":\"toggle\",\"dry_run\":true,\"dry_run\":false}"));
    try std.testing.expectError(error.EmptyComponentList, parseRequest(a, "{\"version\":4,\"config_id\":\"/configs/work.yaml\",\"action\":\"switch\",\"target_host\":\"macbook\",\"only\":[],\"dry_run\":true}"));
    try std.testing.expectError(error.DuplicateComponent, parseRequest(a, "{\"version\":4,\"config_id\":\"/configs/work.yaml\",\"action\":\"switch\",\"target_host\":\"macbook\",\"only\":[\"display\",\"display\"],\"dry_run\":true}"));
}
