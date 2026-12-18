const std = @import("std");

/// A parsed global shortcut: Carbon virtual keycode plus Carbon modifier mask.
pub const Spec = struct {
    raw: []const u8,
    key_code: u32,
    modifiers: u32,
};

// Carbon modifier flags (HIToolbox/Events.h).
pub const mod_cmd: u32 = 1 << 8;
pub const mod_shift: u32 = 1 << 9;
pub const mod_option: u32 = 1 << 11;
pub const mod_control: u32 = 1 << 12;

fn lowerInto(dst: []u8, src: []const u8) []const u8 {
    for (src, 0..) |ch, i| dst[i] = std.ascii.toLower(ch);
    return dst[0..src.len];
}

/// macOS virtual keycodes (HIToolbox/Events.h).
const key_codes = std.StaticStringMap(u32).initComptime(.{
    .{ "a", 0x00 },      .{ "s", 0x01 },     .{ "d", 0x02 },   .{ "f", 0x03 },
    .{ "h", 0x04 },      .{ "g", 0x05 },     .{ "z", 0x06 },   .{ "x", 0x07 },
    .{ "c", 0x08 },      .{ "v", 0x09 },     .{ "b", 0x0B },   .{ "q", 0x0C },
    .{ "w", 0x0D },      .{ "e", 0x0E },     .{ "r", 0x0F },   .{ "y", 0x10 },
    .{ "t", 0x11 },      .{ "1", 0x12 },     .{ "2", 0x13 },   .{ "3", 0x14 },
    .{ "4", 0x15 },      .{ "6", 0x16 },     .{ "5", 0x17 },   .{ "=", 0x18 },
    .{ "9", 0x19 },      .{ "7", 0x1A },     .{ "-", 0x1B },   .{ "8", 0x1C },
    .{ "0", 0x1D },      .{ "]", 0x1E },     .{ "o", 0x1F },   .{ "u", 0x20 },
    .{ "[", 0x21 },      .{ "i", 0x22 },     .{ "p", 0x23 },   .{ "return", 0x24 },
    .{ "enter", 0x24 },  .{ "l", 0x25 },     .{ "j", 0x26 },   .{ "'", 0x27 },
    .{ "k", 0x28 },      .{ ";", 0x29 },     .{ "\\", 0x2A },  .{ ",", 0x2B },
    .{ "/", 0x2C },      .{ "n", 0x2D },     .{ "m", 0x2E },   .{ ".", 0x2F },
    .{ "tab", 0x30 },    .{ "space", 0x31 }, .{ "`", 0x32 },   .{ "delete", 0x33 },
    .{ "escape", 0x35 }, .{ "esc", 0x35 },   .{ "f1", 0x7A },  .{ "f2", 0x78 },
    .{ "f3", 0x63 },     .{ "f4", 0x76 },    .{ "f5", 0x60 },  .{ "f6", 0x61 },
    .{ "f7", 0x62 },     .{ "f8", 0x64 },    .{ "f9", 0x65 },  .{ "f10", 0x6D },
    .{ "f11", 0x67 },    .{ "f12", 0x6F },   .{ "f13", 0x69 }, .{ "printscreen", 0x69 },
    .{ "prtsc", 0x69 },  .{ "f14", 0x6B },   .{ "f15", 0x71 }, .{ "f16", 0x6A },
    .{ "f17", 0x40 },    .{ "f18", 0x4F },   .{ "f19", 0x50 }, .{ "f20", 0x5A },
});

fn keyCode(name: []const u8) ?u32 {
    return key_codes.get(name);
}

fn modifierMask(name: []const u8) ?u32 {
    if (std.mem.eql(u8, name, "cmd") or std.mem.eql(u8, name, "command") or std.mem.eql(u8, name, "super")) return mod_cmd;
    if (std.mem.eql(u8, name, "ctrl") or std.mem.eql(u8, name, "control")) return mod_control;
    if (std.mem.eql(u8, name, "opt") or std.mem.eql(u8, name, "option") or std.mem.eql(u8, name, "alt")) return mod_option;
    if (std.mem.eql(u8, name, "shift")) return mod_shift;
    return null;
}

/// Parses shortcuts like "f13", "printscreen", or "ctrl+opt+cmd+k".
pub fn parseShortcut(allocator: std.mem.Allocator, raw: []const u8) !Spec {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return error.EmptyShortcut;

    var modifiers: u32 = 0;
    var code: ?u32 = null;

    var it = std.mem.splitScalar(u8, trimmed, '+');
    while (it.next()) |part| {
        const tok = std.mem.trim(u8, part, " \t");
        if (tok.len == 0) return error.InvalidShortcut;
        if (tok.len > 64) return error.InvalidShortcut;

        var buf: [64]u8 = undefined;
        const lower = lowerInto(&buf, tok);

        if (modifierMask(lower)) |mask| {
            modifiers |= mask;
            continue;
        }
        if (code != null) return error.MultipleKeys;
        code = keyCode(lower) orelse return error.UnknownKey;
    }

    return .{
        .raw = try allocator.dupe(u8, trimmed),
        .key_code = code orelse return error.MissingKey,
        .modifiers = modifiers,
    };
}

test "parse single key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const spec = try parseShortcut(arena.allocator(), "f13");
    try std.testing.expectEqual(@as(u32, 0x69), spec.key_code);
    try std.testing.expectEqual(@as(u32, 0), spec.modifiers);
    try std.testing.expectEqualStrings("f13", spec.raw);
}

test "parse modifier combo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const spec = try parseShortcut(arena.allocator(), "Ctrl + Opt + Cmd + K");
    try std.testing.expectEqual(@as(u32, 0x28), spec.key_code);
    try std.testing.expectEqual(mod_cmd | mod_option | mod_control, spec.modifiers);
}

test "reject malformed shortcuts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.EmptyShortcut, parseShortcut(a, "   "));
    try std.testing.expectError(error.MissingKey, parseShortcut(a, "ctrl+cmd"));
    try std.testing.expectError(error.UnknownKey, parseShortcut(a, "ctrl+bogus"));
    try std.testing.expectError(error.MultipleKeys, parseShortcut(a, "ctrl+a+b"));
    try std.testing.expectError(error.InvalidShortcut, parseShortcut(a, "ctrl++a"));
}
