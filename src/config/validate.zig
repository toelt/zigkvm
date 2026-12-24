const std = @import("std");
const model = @import("model.zig");

const Config = model.Config;
const ConfigError = model.ConfigError;

const default_order = [_][]const u8{ "display", "mouse", "keyboard" };

fn orderEquals(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

pub fn validate(cfg: *Config) ConfigError!void {
    if (cfg.version != 1) return error.UnsupportedVersion;

    cfg.local_host = std.mem.trim(u8, cfg.local_host, " \t");
    if (cfg.local_host.len == 0) return error.MissingLocalHost;

    if (cfg.display.backend.len > 0 and !std.mem.eql(u8, cfg.display.backend, "m1ddc")) return error.UnsupportedBackend;
    if (std.mem.trim(u8, cfg.display.executable, " \t").len == 0) return error.MissingExecutable;
    if (!std.fs.path.isAbsolute(cfg.display.executable)) return error.RelativeExecutable;
    if (cfg.display.selector == null or std.mem.trim(u8, cfg.display.selector.?, " \t").len == 0) return error.MissingDisplaySelector;

    if (cfg.devices.mouse.selector == null or std.mem.trim(u8, cfg.devices.mouse.selector.?, " \t").len == 0) return error.MissingMouseSelector;
    if (cfg.devices.keyboard.selector == null or std.mem.trim(u8, cfg.devices.keyboard.selector.?, " \t").len == 0) return error.MissingKeyboardSelector;
    if (std.mem.eql(u8, std.mem.trim(u8, cfg.devices.mouse.selector.?, " \t"), std.mem.trim(u8, cfg.devices.keyboard.selector.?, " \t"))) return error.DuplicateSelectors;

    if (cfg.hosts.len != 2) return error.InvalidHostTopology;
    if (cfg.getHost(cfg.local_host) == null) return error.UnknownLocalHost;

    var mouse_slots = [4]?[]const u8{ null, null, null, null };
    var keyboard_slots = [4]?[]const u8{ null, null, null, null };

    for (cfg.hosts, 0..) |entry, index| {
        for (cfg.hosts[0..index]) |previous| {
            if (std.mem.eql(u8, entry.name, previous.name)) return error.DuplicateKey;
        }
        if (entry.name.len == 0 or std.mem.indexOfAny(u8, entry.name, " \t\n") != null) return error.InvalidHostName;
        const display_input = entry.spec.display_input orelse return error.MissingDisplayInput;
        if (display_input <= 0) return error.MissingDisplayInput;
        if (display_input > std.math.maxInt(i32)) return error.InvalidDisplayInput;
        const mc = entry.spec.channels.mouse orelse return error.InvalidChannel;
        const kc = entry.spec.channels.keyboard orelse return error.InvalidChannel;
        if (mc < 1 or mc > 3) return error.InvalidChannel;
        if (kc < 1 or kc > 3) return error.InvalidChannel;
        const mi: usize = @intCast(mc);
        const ki: usize = @intCast(kc);
        if (mouse_slots[mi] != null) return error.DuplicateChannel;
        mouse_slots[mi] = entry.name;
        if (keyboard_slots[ki] != null) return error.DuplicateChannel;
        keyboard_slots[ki] = entry.name;
    }

    if (cfg.switching.order.len == 0) {
        cfg.switching.order = &default_order;
    } else if (!orderEquals(cfg.switching.order, &default_order)) {
        return error.InvalidSwitchOrder;
    }
    // Partial switching is not implemented; reject the option rather than
    // silently ignoring it.
    if (!cfg.switching.require_all_devices) return error.UnsupportedSwitchingMode;

    if (cfg.hotkey.enabled and (cfg.hotkey.shortcut == null or std.mem.trim(u8, cfg.hotkey.shortcut.?, " \t").len == 0)) return error.MissingHotkeyShortcut;
}
