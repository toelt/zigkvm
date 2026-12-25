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

const example =
    \\version: 1
    \\local_host: macbook
    \\display:
    \\  backend: m1ddc
    \\  executable: /opt/homebrew/bin/m1ddc
    \\  selector: 93224440-F36A-4FA7-B24B-84CA3174FBAE
    \\devices:
    \\  mouse:
    \\    selector: F7B70B9AC5E36C9B
    \\  keyboard:
    \\    selector: 60BE98955D1721CD
    \\hosts:
    \\  macbook:
    \\    display_input: 17
    \\    channels:
    \\      mouse: 1
    \\      keyboard: 1
    \\  macmini:
    \\    display_input: 18
    \\    channels:
    \\      mouse: 2
    \\      keyboard: 2
    \\switching:
    \\  order: [display, mouse, keyboard]
    \\  require_all_devices: true
    \\hotkey:
    \\  enabled: false
    \\  shortcut: null
    \\  log_results: true
;

test "parse valid config" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try parse(arena.allocator(), example);
    try std.testing.expectEqualStrings("macbook", cfg.local_host);
    try std.testing.expectEqualStrings("93224440-F36A-4FA7-B24B-84CA3174FBAE", cfg.display.selector.?);
    try std.testing.expectEqual(@as(usize, 2), cfg.hosts.len);
    try std.testing.expectEqualStrings("macmini", try cfg.otherHost());
    try std.testing.expect(cfg.hotkey.log_results);

    const mini = cfg.getHost("macmini").?;
    try std.testing.expectEqual(@as(i64, 18), mini.display_input.?);
    try std.testing.expectEqual(@as(i64, 2), mini.channels.mouse.?);
}

test "hotkey result logging is opt-in" {
    const cfg = Config{};
    try std.testing.expect(!cfg.hotkey.log_results);
}

test "reject display input outside i32 range" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const marker = "display_input: 17";
    const index = std.mem.indexOf(u8, example, marker).?;
    const text = try std.fmt.allocPrint(allocator, "{s}display_input: 2147483648{s}", .{
        example[0..index],
        example[index + marker.len ..],
    });
    try std.testing.expectError(error.InvalidDisplayInput, parse(allocator, text));
}

test "session paths preserve defaults and isolate custom configs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    const default_paths = try sessionPaths(allocator, io, "");
    try std.testing.expectEqualStrings(try defaultStatePath(allocator), default_paths.state_path);
    try std.testing.expectEqualStrings(try defaultLockPath(allocator), default_paths.lock_path);
    try std.testing.expectEqualStrings(try defaultDaemonLockPath(allocator), default_paths.daemon_lock_path);
    try std.testing.expectEqualStrings(try defaultSocketPath(allocator), default_paths.socket_path);

    const explicit_default = try sessionPaths(allocator, io, try defaultConfigPath(allocator));
    try std.testing.expectEqualStrings(default_paths.socket_path, explicit_default.socket_path);

    const relative = try sessionPaths(allocator, io, "configs/work.yaml");
    const cwd = try std.process.currentPathAlloc(io, allocator);
    const absolute_config = try std.fs.path.resolveAlloc(allocator, &.{ cwd, "configs/work.yaml" });
    const absolute = try sessionPaths(allocator, io, absolute_config);
    try std.testing.expectEqualStrings(absolute_config, relative.config_id);
    try std.testing.expectEqualStrings(relative.socket_path, absolute.socket_path);
    try std.testing.expectEqualStrings(relative.state_path, absolute.state_path);

    const other = try sessionPaths(allocator, io, "configs/other.yaml");
    try std.testing.expect(!std.mem.eql(u8, relative.socket_path, other.socket_path));
    try std.testing.expect(!std.mem.eql(u8, relative.daemon_lock_path, other.daemon_lock_path));
    try std.testing.expect(!std.mem.eql(u8, relative.lock_path, other.lock_path));
    try std.testing.expect(!std.mem.eql(u8, relative.state_path, other.state_path));
}

test "reject unknown key" {
    const text =
        \\version: 1
        \\local_host: a
        \\bogus: 1
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.UnknownKey, parse(arena.allocator(), text));
}

test "reject duplicate keys and trailing input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try std.testing.expectError(error.DuplicateKey, parse(allocator, "version: 1\nversion: 1\n"));
    try std.testing.expectError(error.InvalidYaml, parse(allocator, "  version: 1\nbogus: 1\n"));
}

test "reject unsupported host topology and switching mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const switch_index = std.mem.indexOf(u8, example, "switching:").?;
    const with_third_host = try std.fmt.allocPrint(
        allocator,
        "{s}  third:\n    display_input: 19\n    channels:\n      mouse: 3\n      keyboard: 3\n{s}",
        .{ example[0..switch_index], example[switch_index..] },
    );
    try std.testing.expectError(error.InvalidHostTopology, parse(allocator, with_third_host));

    const option = "require_all_devices: true";
    const option_index = std.mem.indexOf(u8, example, option).?;
    const without_all_devices = try std.fmt.allocPrint(
        allocator,
        "{s}require_all_devices: false{s}",
        .{ example[0..option_index], example[option_index + option.len ..] },
    );
    try std.testing.expectError(error.UnsupportedSwitchingMode, parse(allocator, without_all_devices));
}

test "reject duplicate channel" {
    const text =
        \\version: 1
        \\local_host: a
        \\display:
        \\  executable: /opt/homebrew/bin/m1ddc
        \\  selector: s
        \\devices:
        \\  mouse:
        \\    selector: m
        \\  keyboard:
        \\    selector: k
        \\hosts:
        \\  a:
        \\    display_input: 1
        \\    channels:
        \\      mouse: 1
        \\      keyboard: 1
        \\  b:
        \\    display_input: 2
        \\    channels:
        \\      mouse: 1
        \\      keyboard: 2
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.DuplicateChannel, parse(arena.allocator(), text));
}
