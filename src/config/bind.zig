const std = @import("std");
const model = @import("model.zig");
const yaml = @import("yaml.zig");

const ConfigError = model.ConfigError;
const Value = yaml.Value;
const MappingEntry = yaml.MappingEntry;
const Config = model.Config;
const DisplayConfig = model.DisplayConfig;
const DeviceSelector = model.DeviceSelector;
const DevicesConfig = model.DevicesConfig;
const HostChannels = model.HostChannels;
const HostSpec = model.HostSpec;
const HostEntry = model.HostEntry;
const SwitchingConfig = model.SwitchingConfig;
const HotkeyConfig = model.HotkeyConfig;

fn asString(v: Value) ConfigError![]const u8 {
    return switch (v) {
        .string => |s| s,
        else => error.InvalidYaml,
    };
}

fn asInt(v: Value) ConfigError!i64 {
    return switch (v) {
        .integer => |n| n,
        else => error.InvalidYaml,
    };
}

fn asBool(v: Value) ConfigError!bool {
    return switch (v) {
        .boolean => |b| b,
        else => error.InvalidYaml,
    };
}

fn asOptionalString(v: Value) ConfigError!?[]const u8 {
    return switch (v) {
        .null_value => null,
        .string => |s| s,
        else => error.InvalidYaml,
    };
}

fn asOptionalInt(v: Value) ConfigError!?i64 {
    return switch (v) {
        .null_value => null,
        .integer => |n| n,
        else => error.InvalidYaml,
    };
}

fn asMapping(v: Value) ConfigError![]MappingEntry {
    const m = switch (v) {
        .mapping => |m| m,
        else => return error.InvalidYaml,
    };
    for (m, 0..) |entry, index| {
        if (entry.key.len == 0) return error.InvalidYaml;
        for (m[0..index]) |previous| {
            if (std.mem.eql(u8, entry.key, previous.key)) return error.DuplicateKey;
        }
    }
    return m;
}

pub fn bindConfig(arena: std.mem.Allocator, root: Value) ConfigError!Config {
    const m = try asMapping(root);
    var cfg = Config{};
    for (m) |entry| {
        if (std.mem.eql(u8, entry.key, "version")) {
            cfg.version = try asInt(entry.value);
        } else if (std.mem.eql(u8, entry.key, "local_host")) {
            cfg.local_host = try asString(entry.value);
        } else if (std.mem.eql(u8, entry.key, "display")) {
            cfg.display = try bindDisplay(entry.value);
        } else if (std.mem.eql(u8, entry.key, "devices")) {
            cfg.devices = try bindDevices(entry.value);
        } else if (std.mem.eql(u8, entry.key, "hosts")) {
            cfg.hosts = try bindHosts(arena, entry.value);
        } else if (std.mem.eql(u8, entry.key, "switching")) {
            cfg.switching = try bindSwitching(arena, entry.value);
        } else if (std.mem.eql(u8, entry.key, "hotkey")) {
            cfg.hotkey = try bindHotkey(entry.value);
        } else return error.UnknownKey;
    }
    return cfg;
}

fn bindDisplay(v: Value) ConfigError!DisplayConfig {
    const m = try asMapping(v);
    var cfg = DisplayConfig{};
    for (m) |entry| {
        if (std.mem.eql(u8, entry.key, "backend")) {
            cfg.backend = try asString(entry.value);
        } else if (std.mem.eql(u8, entry.key, "executable")) {
            cfg.executable = try asString(entry.value);
        } else if (std.mem.eql(u8, entry.key, "selector")) {
            cfg.selector = try asOptionalString(entry.value);
        } else return error.UnknownKey;
    }
    return cfg;
}

fn bindDevices(v: Value) ConfigError!DevicesConfig {
    const m = try asMapping(v);
    var cfg = DevicesConfig{};
    for (m) |entry| {
        if (std.mem.eql(u8, entry.key, "mouse")) {
            cfg.mouse = try bindSelector(entry.value);
        } else if (std.mem.eql(u8, entry.key, "keyboard")) {
            cfg.keyboard = try bindSelector(entry.value);
        } else return error.UnknownKey;
    }
    return cfg;
}

fn bindSelector(v: Value) ConfigError!DeviceSelector {
    const m = try asMapping(v);
    var cfg = DeviceSelector{};
    for (m) |entry| {
        if (std.mem.eql(u8, entry.key, "selector")) {
            cfg.selector = try asOptionalString(entry.value);
        } else return error.UnknownKey;
    }
    return cfg;
}

fn bindHosts(arena: std.mem.Allocator, v: Value) ConfigError![]HostEntry {
    const m = try asMapping(v);
    var list = std.ArrayList(HostEntry).empty;
    for (m) |entry| {
        const spec = try bindHostSpec(entry.value);
        try list.append(arena, .{ .name = entry.key, .spec = spec });
    }
    return list.items;
}

fn bindHostSpec(v: Value) ConfigError!HostSpec {
    const m = try asMapping(v);
    var spec = HostSpec{};
    for (m) |entry| {
        if (std.mem.eql(u8, entry.key, "display_input")) {
            spec.display_input = try asOptionalInt(entry.value);
        } else if (std.mem.eql(u8, entry.key, "channels")) {
            spec.channels = try bindChannels(entry.value);
        } else return error.UnknownKey;
    }
    return spec;
}

fn bindChannels(v: Value) ConfigError!HostChannels {
    const m = try asMapping(v);
    var ch = HostChannels{};
    for (m) |entry| {
        if (std.mem.eql(u8, entry.key, "mouse")) {
            ch.mouse = try asOptionalInt(entry.value);
        } else if (std.mem.eql(u8, entry.key, "keyboard")) {
            ch.keyboard = try asOptionalInt(entry.value);
        } else return error.UnknownKey;
    }
    return ch;
}

fn bindSwitching(arena: std.mem.Allocator, v: Value) ConfigError!SwitchingConfig {
    const m = try asMapping(v);
    var cfg = SwitchingConfig{};
    for (m) |entry| {
        if (std.mem.eql(u8, entry.key, "order")) {
            const items = switch (entry.value) {
                .list => |l| l,
                else => return error.InvalidYaml,
            };
            var order = std.ArrayList([]const u8).empty;
            for (items) |item| {
                try order.append(arena, try asString(item));
            }
            cfg.order = order.items;
        } else if (std.mem.eql(u8, entry.key, "require_all_devices")) {
            cfg.require_all_devices = try asBool(entry.value);
        } else return error.UnknownKey;
    }
    return cfg;
}

fn bindHotkey(v: Value) ConfigError!HotkeyConfig {
    const m = try asMapping(v);
    var cfg = HotkeyConfig{};
    for (m) |entry| {
        if (std.mem.eql(u8, entry.key, "enabled")) {
            cfg.enabled = try asBool(entry.value);
        } else if (std.mem.eql(u8, entry.key, "shortcut")) {
            cfg.shortcut = try asOptionalString(entry.value);
        } else if (std.mem.eql(u8, entry.key, "log_results")) {
            cfg.log_results = try asBool(entry.value);
        } else return error.UnknownKey;
    }
    return cfg;
}
