const std = @import("std");
const model = @import("config/model.zig");
const paths = @import("config/paths.zig");
const yaml = @import("config/yaml.zig");
const binder = @import("config/bind.zig");
const validation = @import("config/validate.zig");

pub const ConfigError = model.ConfigError;
pub const DisplayConfig = model.DisplayConfig;
pub const DeviceSelector = model.DeviceSelector;
pub const DevicesConfig = model.DevicesConfig;
pub const HostChannels = model.HostChannels;
pub const HostSpec = model.HostSpec;
pub const HostEntry = model.HostEntry;
pub const SwitchingConfig = model.SwitchingConfig;
pub const HotkeyConfig = model.HotkeyConfig;
pub const Config = model.Config;
pub const SessionPaths = paths.SessionPaths;

pub const supportDir = paths.supportDir;
pub const defaultConfigPath = paths.defaultConfigPath;
pub const defaultStatePath = paths.defaultStatePath;
pub const defaultLockPath = paths.defaultLockPath;
pub const defaultDaemonLockPath = paths.defaultDaemonLockPath;
pub const defaultSocketPath = paths.defaultSocketPath;
pub const sessionPaths = paths.sessionPaths;

pub fn load(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ConfigError!Config {
    const data = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, path, allocator, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        else => return error.ReadError,
    };
    return parse(allocator, data);
}

pub fn parse(allocator: std.mem.Allocator, text: []const u8) ConfigError!Config {
    const root = try yaml.parseYaml(allocator, text);
    var cfg = try binder.bindConfig(allocator, root);
    try validation.validate(&cfg);
    return cfg;
}
