const std = @import("std");

pub const DefaultM1DDCPath = "/opt/homebrew/bin/m1ddc";
/// Bound for a single `m1ddc` invocation. DDC/CI commands can stall on a
/// sleeping or disconnected display; timing out maps to `error.Timeout`,
/// which the orchestrator treats as an `uncertain` outcome.
pub const DefaultTimeoutMs: i64 = 5000;

pub const Display = struct {
    index: i32,
    product_name: []const u8,
    manufacturer: ?[]const u8 = null,
    an_serial: ?[]const u8 = null,
    display_id: ?[]const u8 = null,
    system_uuid: ?[]const u8 = null,
    edid_uuid: ?[]const u8 = null,
    io_location: ?[]const u8 = null,
};

pub const InputReading = struct {
    raw: i32,
    vcp: i32,
};

pub const Adapter = struct {
    executable: []const u8 = DefaultM1DDCPath,
    gpa: std.mem.Allocator,
    io: std.Io,
    timeout: std.Io.Timeout = .{ .duration = .{
        .clock = .awake,
        .raw = std.Io.Duration.fromMilliseconds(DefaultTimeoutMs),
    } },

    pub fn list(self: *Adapter, arena: std.mem.Allocator) ![]Display {
        const out = try self.run(&.{ "display", "list", "detailed" });
        defer self.gpa.free(out);
        return parseDetailedList(arena, out);
    }

    pub fn getInput(self: *Adapter, selector: []const u8) !InputReading {
        const out = try self.run(&.{ "display", selector, "get", "input" });
        defer self.gpa.free(out);
        const raw = std.fmt.parseInt(i32, std.mem.trim(u8, out, " \t\r\n"), 10) catch return error.BadOutput;
        return .{ .raw = raw, .vcp = raw & 0xFF };
    }

    pub fn setInput(self: *Adapter, selector: []const u8, input: i32) !void {
        var buf: [16]u8 = undefined;
        const arg = try std.fmt.bufPrint(&buf, "{d}", .{input});
        const out = try self.run(&.{ "display", selector, "set", "input", arg });
        self.gpa.free(out);
    }

    fn run(self: *Adapter, args: []const []const u8) ![]u8 {
        var argv = std.ArrayList([]const u8).empty;
        defer argv.deinit(self.gpa);
        try argv.append(self.gpa, self.executable);
        for (args) |a| try argv.append(self.gpa, a);

        const result = try std.process.run(self.gpa, self.io, .{
            .argv = argv.items,
            .stdout_limit = std.Io.Limit.limited(64 * 1024),
            .stderr_limit = std.Io.Limit.limited(64 * 1024),
            .timeout = self.timeout,
        });
        defer self.gpa.free(result.stderr);

        if (!result.term.success()) {
            defer self.gpa.free(result.stdout);
            return error.CommandFailed;
        }
        return result.stdout;
    }
};

pub fn parseDetailedList(arena: std.mem.Allocator, output: []const u8) ![]Display {
    var list = std.ArrayList(Display).empty;

    var have_current = false;
    var cur: Display = undefined;

    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;

        if (line[0] == '[') {
            if (have_current) try list.append(arena, cur);
            if (try parseHeaderLine(arena, line)) |d| {
                cur = d;
                have_current = true;
            } else {
                have_current = false;
            }
        } else if (line[0] == '-' and have_current) {
            const body = std.mem.trim(u8, line[1..], " \t");
            if (std.mem.indexOfScalar(u8, body, ':')) |colon| {
                const key = std.mem.trim(u8, body[0..colon], " \t");
                const val = std.mem.trim(u8, body[colon + 1 ..], " \t");
                try applyDetail(arena, &cur, key, val);
            }
        }
    }
    if (have_current) try list.append(arena, cur);

    return list.items;
}

fn parseHeaderLine(arena: std.mem.Allocator, line: []const u8) !?Display {
    const close = std.mem.indexOfScalar(u8, line, ']') orelse return null;
    const idx = std.fmt.parseInt(i32, line[1..close], 10) catch return null;
    var rest = std.mem.trim(u8, line[close + 1 ..], " \t");

    var name = rest;
    var uuid: ?[]const u8 = null;
    if (rest.len > 0 and rest[rest.len - 1] == ')') {
        if (std.mem.lastIndexOfScalar(u8, rest, '(')) |open| {
            uuid = std.mem.trim(u8, rest[open + 1 .. rest.len - 1], " \t");
            name = std.mem.trim(u8, rest[0..open], " \t");
        }
    }
    return Display{
        .index = idx,
        .product_name = try arena.dupe(u8, name),
        .system_uuid = if (uuid) |u| try arena.dupe(u8, u) else null,
    };
}

fn applyDetail(arena: std.mem.Allocator, d: *Display, key: []const u8, val: []const u8) !void {
    if (std.mem.eql(u8, key, "Manufacturer")) {
        d.manufacturer = try arena.dupe(u8, val);
    } else if (std.mem.eql(u8, key, "AN Serial")) {
        d.an_serial = try arena.dupe(u8, val);
    } else if (std.mem.eql(u8, key, "Display ID")) {
        d.display_id = try arena.dupe(u8, val);
    } else if (std.mem.eql(u8, key, "System UUID")) {
        d.system_uuid = try arena.dupe(u8, val);
    } else if (std.mem.eql(u8, key, "EDID UUID")) {
        d.edid_uuid = try arena.dupe(u8, val);
    } else if (std.mem.eql(u8, key, "IO Location")) {
        d.io_location = try arena.dupe(u8, val);
    }
}

test "m1ddc process timeout surfaces as error.Timeout" {
    var adapter = Adapter{
        .executable = "/bin/sleep",
        .gpa = std.testing.allocator,
        .io = std.testing.io,
        .timeout = .{ .duration = .{
            .clock = .awake,
            .raw = std.Io.Duration.fromMilliseconds(100),
        } },
    };
    try std.testing.expectError(error.Timeout, adapter.run(&.{"2"}));
}

test "parse detailed list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out =
        \\[1] DELL S3422DW (93224440-F36A-4FA7-B24B-84CA3174FBAE)
        \\ - Product name:  DELL S3422DW
        \\ - Manufacturer:  DEL
        \\ - AN Serial:     BQ80T63
        \\ - System UUID:   93224440-F36A-4FA7-B24B-84CA3174FBAE
        \\ - EDID UUID:     10AC03D1-0000-0000-081F-010380502178
    ;
    const displays = try parseDetailedList(arena.allocator(), out);
    try std.testing.expectEqual(@as(usize, 1), displays.len);
    try std.testing.expectEqual(@as(i32, 1), displays[0].index);
    try std.testing.expectEqualStrings("DELL S3422DW", displays[0].product_name);
    try std.testing.expectEqualStrings("93224440-F36A-4FA7-B24B-84CA3174FBAE", displays[0].system_uuid.?);
    try std.testing.expectEqualStrings("BQ80T63", displays[0].an_serial.?);
}

test "display json serialization omits null optionals" {
    const d = Display{ .index = 1, .product_name = "DELL S3422DW", .system_uuid = "uuid-123" };
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, d, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(json);

    try std.testing.expect(std.mem.indexOf(u8, json, "\"product_name\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"system_uuid\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"manufacturer\"") == null);
}
