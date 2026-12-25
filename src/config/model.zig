const std = @import("std");

pub const ConfigError = error{
    OutOfMemory,
    FileNotFound,
    ReadError,
    MissingHome,
    InvalidYaml,
    DuplicateKey,
    UnknownKey,
    UnsupportedVersion,
    MissingLocalHost,
    UnsupportedBackend,
    MissingExecutable,
    RelativeExecutable,
    MissingDisplaySelector,
    MissingMouseSelector,
    MissingKeyboardSelector,
    DuplicateSelectors,
    NotEnoughHosts,
    InvalidHostTopology,
    UnknownLocalHost,
    InvalidHostName,
    MissingDisplayInput,
    InvalidDisplayInput,
    InvalidChannel,
    DuplicateChannel,
    InvalidSwitchOrder,
    UnsupportedSwitchingMode,
    MissingHotkeyShortcut,
};

pub const DisplayConfig = struct {
    backend: []const u8 = "",
    executable: []const u8 = "",
    selector: ?[]const u8 = null,
};

pub const DeviceSelector = struct {
    selector: ?[]const u8 = null,
};

pub const DevicesConfig = struct {
    mouse: DeviceSelector = .{},
    keyboard: DeviceSelector = .{},
};

pub const HostChannels = struct {
    mouse: ?i64 = null,
    keyboard: ?i64 = null,
};

pub const HostSpec = struct {
    display_input: ?i64 = null,
    channels: HostChannels = .{},
};

pub const HostEntry = struct {
    name: []const u8,
    spec: HostSpec,
};

pub const SwitchingConfig = struct {
    order: []const []const u8 = &.{},
    require_all_devices: bool = true,
};

pub const HotkeyConfig = struct {
    enabled: bool = false,
    shortcut: ?[]const u8 = null,
    /// Temporary diagnostics for shortcut delivery and operation results.
    log_results: bool = false,
};

pub const Config = struct {
    version: i64 = 1,
    local_host: []const u8 = "",
    display: DisplayConfig = .{},
    devices: DevicesConfig = .{},
    hosts: []HostEntry = &.{},
    switching: SwitchingConfig = .{},
    hotkey: HotkeyConfig = .{},

    pub fn getHost(self: *const Config, name: []const u8) ?HostSpec {
        for (self.hosts) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.spec;
        }
        return null;
    }

    pub fn otherHost(self: *const Config) ![]const u8 {
        if (self.hosts.len != 2) return error.NotEnoughHosts;
        for (self.hosts) |entry| {
            if (!std.mem.eql(u8, entry.name, self.local_host)) return entry.name;
        }
        return error.UnknownLocalHost;
    }
};
