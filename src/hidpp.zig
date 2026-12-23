const std = @import("std");
const hid = @import("hid.zig");

extern fn usleep(useconds: c_uint) c_int;

pub const ShortReportID: u8 = 0x10;
pub const LongReportID: u8 = 0x11;
pub const LongReportLen: usize = 20;
pub const ShortReportLen: usize = 7;
pub const DeviceIndexBLE: u8 = 0xFF;

pub const FeatureIndexRoot: u8 = 0x00;
pub const FeatureRoot: u16 = 0x0000;
pub const FeatureChangeHost: u16 = 0x1814;

const funcRootGetFeature: u8 = 0x00;
const funcRootPing: u8 = 0x01;
const funcChangeHostGetHostInfo: u8 = 0x00;
const funcChangeHostSetCurrentHost: u8 = 0x01;
const errorFeatureIndex: u8 = 0xFF;

pub const SetHostOutcome = enum {
    acknowledged,
    disconnected,
    timeout,
};

pub const SetHostResult = struct {
    target_slot: u8,
    target_channel: u8,
    outcome: SetHostOutcome,
    detail: []const u8,
};

pub const ProtocolVersion = struct {
    major: u8,
    minor: u8,
};

pub const FeatureInfo = struct {
    id: u16,
    index: u8,
    type: u8,
    version: u8,
};

pub const HostInfo = struct {
    num_hosts: u8,
    current_host: u8, // 0-based slot
    current_channel: u8, // 1-based channel (current_host + 1)
    capability_flags: u8,
};

pub const ProtocolError = struct {
    feature_index: u8,
    function: u8,
    software_id: u8,
    code: u8,
};

pub const Client = struct {
    dev: *hid.Device,
    /// Replies borrow this storage and remain valid until the next request.
    report_buf: [hid.MAX_REPORT_LEN]u8 = undefined,
    device_index: u8 = DeviceIndexBLE,
    sw_id: u8 = 0x0A,
    query_timeout_ms: u32 = 600,
    max_attempts: u8 = 3,
    protocol_error: ?ProtocolError = null,

    pub fn ping(self: *Client) !ProtocolVersion {
        const reply = try self.request(FeatureIndexRoot, funcRootPing, &.{ 0x00, 0x00, 0xAA });
        if (reply.len < 7) return error.ShortReply;
        return .{ .major = reply[4], .minor = reply[5] };
    }

    pub fn getFeatureIndex(self: *Client, feature_id: u16) !FeatureInfo {
        const params = [_]u8{ @intCast(feature_id >> 8), @intCast(feature_id & 0xFF) };
        const reply = try self.request(FeatureIndexRoot, funcRootGetFeature, &params);
        if (reply.len < 7) return error.ShortReply;
        if (reply[4] == 0) return error.FeatureUnsupported;
        return .{ .id = feature_id, .index = reply[4], .type = reply[5], .version = reply[6] };
    }

    pub fn getHostInfo(self: *Client, change_host_index: u8) !HostInfo {
        if (change_host_index == 0) return error.InvalidFeatureIndex;
        const reply = try self.request(change_host_index, funcChangeHostGetHostInfo, &.{});
        if (reply.len < 7) return error.ShortReply;
        return .{
            .num_hosts = reply[4],
            .current_host = reply[5],
            .current_channel = reply[5] + 1,
            .capability_flags = reply[6],
        };
    }

    /// Requests a switch to a 0-based Easy-Switch slot (0..2). The write is
    /// sent exactly once and never retried; afterwards we observe a bounded
    /// window for an acknowledgment, protocol error, or device disconnect.
    pub fn setCurrentHost(self: *Client, change_host_index: u8, slot: u8) !SetHostResult {
        if (change_host_index == 0) return error.InvalidFeatureIndex;

        const sw_id = self.nextSwId();
        const func_sw_id = ((funcChangeHostSetCurrentHost & 0x0F) << 4) | (sw_id & 0x0F);

        var req: [LongReportLen]u8 = @splat(0);
        req[0] = LongReportID;
        req[1] = self.device_index;
        req[2] = change_host_index;
        req[3] = func_sw_id;
        req[4] = slot;

        try self.dev.write(&req);

        var remaining: u32 = 1000;
        while (remaining > 0) : (remaining -= 1) {
            const report = self.dev.read(&self.report_buf, 1) catch |err| switch (err) {
                error.Timeout => continue,
                error.DeviceRemoved => return .{
                    .target_slot = slot,
                    .target_channel = slot + 1,
                    .outcome = .disconnected,
                    .detail = "control endpoint removed after write",
                },
                else => return err,
            };
            if (report.len < ShortReportLen) continue;
            if (report[0] != LongReportID and report[0] != ShortReportID) continue;
            if (report[1] != self.device_index) continue;

            if (report[2] == errorFeatureIndex and report[3] == change_host_index and report[4] == func_sw_id) {
                self.protocol_error = .{
                    .feature_index = change_host_index,
                    .function = funcChangeHostSetCurrentHost,
                    .software_id = sw_id,
                    .code = report[5],
                };
                return error.ProtocolError;
            }
            if (report[2] == change_host_index and report[3] == func_sw_id) {
                return .{
                    .target_slot = slot,
                    .target_channel = slot + 1,
                    .outcome = .acknowledged,
                    .detail = "device acknowledged setCurrentHost",
                };
            }
        }
        return .{
            .target_slot = slot,
            .target_channel = slot + 1,
            .outcome = .timeout,
            .detail = "no reply within observation window after write",
        };
    }

    fn nextSwId(self: *Client) u8 {
        self.sw_id += 1;
        if (self.sw_id == 0 or self.sw_id > 0x0F) self.sw_id = 1;
        return self.sw_id;
    }

    fn request(self: *Client, feature_index: u8, func: u8, params: []const u8) ![]const u8 {
        var attempt: u8 = 0;
        while (attempt < self.max_attempts) : (attempt += 1) {
            if (self.requestOnce(feature_index, func, params)) |reply| {
                return reply;
            } else |err| {
                const retryable = (err == error.Timeout or err == error.Transient);
                if (!retryable or attempt + 1 >= self.max_attempts) return err;
                var i: u32 = 0;
                while (i < 100) : (i += 1) _ = usleep(1000);
            }
        }
        return error.Timeout;
    }

    fn requestOnce(self: *Client, feature_index: u8, func: u8, params: []const u8) ![]const u8 {
        const sw_id = self.nextSwId();
        const func_sw_id = ((func & 0x0F) << 4) | (sw_id & 0x0F);

        var req: [LongReportLen]u8 = @splat(0);
        req[0] = LongReportID;
        req[1] = self.device_index;
        req[2] = feature_index;
        req[3] = func_sw_id;
        if (params.len > 0) {
            const n = @min(params.len, LongReportLen - 4);
            @memcpy(req[4..][0..n], params[0..n]);
        }

        try self.dev.write(&req);

        var remaining: u32 = self.query_timeout_ms;
        while (remaining > 0) : (remaining -= 1) {
            const report = self.dev.read(&self.report_buf, 1) catch |err| switch (err) {
                error.Timeout => continue,
                else => return err,
            };
            if (report.len < ShortReportLen) continue;
            if (report[0] != LongReportID and report[0] != ShortReportID) continue;
            if (report[1] != self.device_index) continue;

            if (report[2] == errorFeatureIndex and report[3] == feature_index and report[4] == func_sw_id) {
                self.protocol_error = .{
                    .feature_index = feature_index,
                    .function = func,
                    .software_id = sw_id,
                    .code = report[5],
                };
                return error.ProtocolError;
            }
            if (report[2] == feature_index and report[3] == func_sw_id) {
                return report;
            }
        }
        return error.Timeout;
    }
};
