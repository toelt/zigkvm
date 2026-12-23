const std = @import("std");

const default_order = [_][]const u8{ "display", "mouse", "keyboard" };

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

pub fn supportDir(allocator: std.mem.Allocator) ![]const u8 {
    const home = std.c.getenv("HOME") orelse return error.MissingHome;
    return std.fs.path.join(allocator, &.{ std.mem.span(home), "Library", "Application Support", "ZigKVM" });
}

pub fn defaultConfigPath(allocator: std.mem.Allocator) ![]const u8 {
    const dir = try supportDir(allocator);
    return std.fs.path.join(allocator, &.{ dir, "config.yaml" });
}

pub fn defaultStatePath(allocator: std.mem.Allocator) ![]const u8 {
    const dir = try supportDir(allocator);
    return std.fs.path.join(allocator, &.{ dir, "state.json" });
}

/// Single-owner switch lock, held for the duration of one switch operation.
pub fn defaultLockPath(allocator: std.mem.Allocator) ![]const u8 {
    const dir = try supportDir(allocator);
    return std.fs.path.join(allocator, &.{ dir, "lock" });
}

/// Single-instance lock for the `daemon` command.
pub fn defaultDaemonLockPath(allocator: std.mem.Allocator) ![]const u8 {
    const dir = try supportDir(allocator);
    return std.fs.path.join(allocator, &.{ dir, "daemon.lock" });
}

/// Per-user Unix-domain socket used by the `daemon` command.
pub fn defaultSocketPath(allocator: std.mem.Allocator) ![]const u8 {
    const dir = try supportDir(allocator);
    return std.fs.path.join(allocator, &.{ dir, "daemon.sock" });
}

/// Files and IPC identity associated with one configuration file. The default
/// configuration retains its original paths; custom configurations get isolated
/// paths so they cannot accidentally share a daemon, lock, or state file.
pub const SessionPaths = struct {
    config_id: []const u8,
    config_path: []const u8,
    state_path: []const u8,
    lock_path: []const u8,
    daemon_lock_path: []const u8,
    socket_path: []const u8,
};

fn absolutePath(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolveAlloc(allocator, &.{path});
    const cwd = try std.process.currentPathAlloc(io, allocator);
    return std.fs.path.resolveAlloc(allocator, &.{ cwd, path });
}

pub fn sessionPaths(allocator: std.mem.Allocator, io: std.Io, config_path: []const u8) !SessionPaths {
    const default_path = try defaultConfigPath(allocator);
    const requested_path = if (config_path.len == 0) default_path else config_path;
    const path = try absolutePath(allocator, io, requested_path);
    const canonical_default_path = try absolutePath(allocator, io, default_path);
    const dir = try supportDir(allocator);

    if (std.mem.eql(u8, path, canonical_default_path)) {
        return .{
            .config_id = path,
            .config_path = path,
            .state_path = try std.fs.path.join(allocator, &.{ dir, "state.json" }),
            .lock_path = try std.fs.path.join(allocator, &.{ dir, "lock" }),
            .daemon_lock_path = try std.fs.path.join(allocator, &.{ dir, "daemon.lock" }),
            .socket_path = try std.fs.path.join(allocator, &.{ dir, "daemon.sock" }),
        };
    }

    // Use a fixed-size, short filename rather than putting the config path in
    // the Unix socket path, which has a small platform limit.
    const hash_a = std.hash.Wyhash.hash(0, path);
    const hash_b = std.hash.Wyhash.hash(1, path);
    const id = try std.fmt.allocPrint(allocator, "{x:0>16}{x:0>16}", .{ hash_a, hash_b });
    return .{
        .config_id = path,
        .config_path = path,
        .state_path = try std.fs.path.join(allocator, &.{ dir, try std.fmt.allocPrint(allocator, "state-{s}.json", .{id}) }),
        .lock_path = try std.fs.path.join(allocator, &.{ dir, try std.fmt.allocPrint(allocator, "lock-{s}", .{id}) }),
        .daemon_lock_path = try std.fs.path.join(allocator, &.{ dir, try std.fmt.allocPrint(allocator, "daemon-{s}.lock", .{id}) }),
        .socket_path = try std.fs.path.join(allocator, &.{ dir, try std.fmt.allocPrint(allocator, "daemon-{s}.sock", .{id}) }),
    };
}

pub fn load(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ConfigError!Config {
    const data = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, path, allocator, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        else => return error.ReadError,
    };
    return parse(allocator, data);
}

pub fn parse(allocator: std.mem.Allocator, text: []const u8) ConfigError!Config {
    const root = try parseYaml(allocator, text);
    return bindConfig(allocator, root);
}

// --- YAML value model (strict block-mapping subset) ---

const Value = union(enum) {
    null_value,
    boolean: bool,
    integer: i64,
    string: []const u8,
    list: []Value,
    mapping: []MappingEntry,
};

const MappingEntry = struct {
    key: []const u8,
    value: Value,
};

const Line = struct {
    indent: usize,
    content: []const u8,
};

fn parseYaml(arena: std.mem.Allocator, text: []const u8) ConfigError!Value {
    var lines = std.ArrayList(Line).empty;

    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const stripped = stripComment(raw);
        const trimmed = std.mem.trim(u8, stripped, " \t\r");
        if (trimmed.len == 0) continue;
        try lines.append(arena, .{ .indent = countIndent(raw), .content = trimmed });
    }
    if (lines.items.len == 0) return error.InvalidYaml;

    var p = Parser{ .arena = arena, .lines = lines.items, .pos = 0 };
    const root = try p.parseMapping(lines.items[0].indent);
    if (p.pos != lines.items.len) return error.InvalidYaml;
    return root;
}

const Parser = struct {
    arena: std.mem.Allocator,
    lines: []Line,
    pos: usize,

    fn peek(self: *Parser) ?Line {
        if (self.pos < self.lines.len) return self.lines[self.pos];
        return null;
    }

    fn parseMapping(self: *Parser, indent: usize) ConfigError!Value {
        var entries = std.ArrayList(MappingEntry).empty;
        while (self.peek()) |line| {
            if (line.indent < indent) break;
            if (line.indent > indent) return error.InvalidYaml;
            const kv = splitKeyValue(line.content) orelse return error.InvalidYaml;
            self.pos += 1;

            var value: Value = undefined;
            if (kv.value.len > 0) {
                value = try self.parseScalar(kv.value);
            } else if (self.peek()) |next| {
                if (next.indent > indent) {
                    value = try self.parseMapping(next.indent);
                } else {
                    value = .null_value;
                }
            } else {
                value = .null_value;
            }
            try entries.append(self.arena, .{ .key = kv.key, .value = value });
        }
        return .{ .mapping = entries.items };
    }

    fn parseScalar(self: *Parser, text: []const u8) ConfigError!Value {
        if (text.len == 0) return .null_value;
        if (std.mem.eql(u8, text, "null") or std.mem.eql(u8, text, "~")) return .null_value;
        if (std.mem.eql(u8, text, "true")) return .{ .boolean = true };
        if (std.mem.eql(u8, text, "false")) return .{ .boolean = false };
        if (text[0] == '"' or text[0] == '\'') return .{ .string = try self.unquote(text) };
        if (text[0] == '[') return .{ .list = try self.parseFlowList(text) };
        if (std.fmt.parseInt(i64, text, 10)) |n| {
            return .{ .integer = n };
        } else |_| {
            return .{ .string = text };
        }
    }

    fn unquote(self: *Parser, text: []const u8) ConfigError![]const u8 {
        if (text.len < 2) return error.InvalidYaml;
        const q = text[0];
        if (text[text.len - 1] != q) return error.InvalidYaml;
        return self.arena.dupe(u8, text[1 .. text.len - 1]);
    }

    fn parseFlowList(self: *Parser, text: []const u8) ConfigError![]Value {
        if (text.len < 2 or text[text.len - 1] != ']') return error.InvalidYaml;
        const inner = std.mem.trim(u8, text[1 .. text.len - 1], " \t");
        if (inner.len == 0) return &.{};
        var list = std.ArrayList(Value).empty;
        var it = std.mem.splitScalar(u8, inner, ',');
        while (it.next()) |item| {
            const s = std.mem.trim(u8, item, " \t");
            if (s.len == 0) return error.InvalidYaml;
            try list.append(self.arena, try self.parseScalar(s));
        }
        return list.items;
    }
};

fn countIndent(line: []const u8) usize {
    var i: usize = 0;
    while (i < line.len and line[i] == ' ') : (i += 1) {}
    return i;
}

fn stripComment(line: []const u8) []const u8 {
    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const ch = line[i];
        if (in_double) {
            if (ch == '"') in_double = false;
        } else if (in_single) {
            if (ch == '\'') in_single = false;
        } else if (ch == '"') {
            in_double = true;
        } else if (ch == '\'') {
            in_single = true;
        } else if (ch == '#' and (i == 0 or line[i - 1] == ' ' or line[i - 1] == '\t')) {
            return line[0..i];
        }
    }
    return line;
}

fn splitKeyValue(content: []const u8) ?struct { key: []const u8, value: []const u8 } {
    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i < content.len) : (i += 1) {
        const ch = content[i];
        if (in_double) {
            if (ch == '"') in_double = false;
        } else if (in_single) {
            if (ch == '\'') in_single = false;
        } else if (ch == '"') {
            in_double = true;
        } else if (ch == '\'') {
            in_single = true;
        } else if (ch == ':') {
            return .{
                .key = std.mem.trim(u8, content[0..i], " \t"),
                .value = std.mem.trim(u8, content[i + 1 ..], " \t"),
            };
        }
    }
    return null;
}

// --- Binding: Value tree -> Config ---

fn orderEquals(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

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

fn bindConfig(arena: std.mem.Allocator, root: Value) ConfigError!Config {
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
    try validate(&cfg);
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
        } else return error.UnknownKey;
    }
    return cfg;
}

// --- Validation ---

fn validate(cfg: *Config) ConfigError!void {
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

// --- Tests ---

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
;

test "parse valid config" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try parse(arena.allocator(), example);
    try std.testing.expectEqualStrings("macbook", cfg.local_host);
    try std.testing.expectEqualStrings("93224440-F36A-4FA7-B24B-84CA3174FBAE", cfg.display.selector.?);
    try std.testing.expectEqual(@as(usize, 2), cfg.hosts.len);
    try std.testing.expectEqualStrings("macmini", try cfg.otherHost());

    const mini = cfg.getHost("macmini").?;
    try std.testing.expectEqual(@as(i64, 18), mini.display_input.?);
    try std.testing.expectEqual(@as(i64, 2), mini.channels.mouse.?);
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
    const without_all_devices = try std.fmt.allocPrint(allocator, "{s}require_all_devices: false{s}", .{
        example[0..option_index],
        example[option_index + option.len ..],
    });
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
