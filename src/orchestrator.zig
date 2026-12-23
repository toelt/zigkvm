const std = @import("std");
const config = @import("config.zig");
const display = @import("display.zig");
const peripheral = @import("peripheral.zig");
const locking = @import("lock.zig");

pub const Component = enum { display, mouse, keyboard };

pub const ComponentStatus = enum {
    not_attempted,
    submitted,
    acknowledged,
    failed,
    uncertain,
};

pub const OverallStatus = enum {
    dry_run,
    completed_submission,
    partial,
    failed,
    uncertain,
};

pub const ComponentResult = struct {
    selected: bool = false,
    status: ComponentStatus = .not_attempted,
    target_value: i64 = 0,
    observed_before: []const u8 = "",
    evidence: []const u8 = "",
    err: []const u8 = "",
    duration_ms: i64 = 0,
};

pub const OperationRecord = struct {
    operation_id: []const u8,
    started_at: i64 = 0,
    finished_at: ?i64 = null,
    local_host: []const u8,
    target_host: []const u8,
    dry_run: bool,
    only: []const Component,
    overall: OverallStatus,
    in_progress: bool,
    components: [3]ComponentResult,
    err: []const u8 = "",
    /// Non-empty when the operation outcome could not be persisted. Device
    /// state is still governed by `overall`; only the on-disk record is missing.
    state_error: ?[]const u8 = null,
};

var op_counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

fn idx(c: Component) usize {
    return @intCast(@backingInt(c));
}

fn contains(list: []const Component, c: Component) bool {
    for (list) |x| {
        if (x == c) return true;
    }
    return false;
}

pub fn validateComponents(components: []const Component) !void {
    if (components.len == 0) return error.EmptyComponentList;
    for (components, 0..) |component, index| {
        for (components[0..index]) |previous| {
            if (component == previous) return error.DuplicateComponent;
        }
    }
}

pub fn parseComponents(arena: std.mem.Allocator, raw: []const u8) ![]const Component {
    if (std.mem.trim(u8, raw, " \t").len == 0) return error.EmptyComponentList;
    var out = std.ArrayList(Component).empty;
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |part| {
        const s = std.mem.trim(u8, part, " \t");
        if (s.len == 0) return error.InvalidComponent;
        const c = std.meta.stringToEnum(Component, s) orelse return error.InvalidComponent;
        if (contains(out.items, c)) return error.DuplicateComponent;
        try out.append(arena, c);
    }
    return out.items;
}

fn resolveSelection(arena: std.mem.Allocator, only: []const Component) ![]const Component {
    const order = [_]Component{ .display, .mouse, .keyboard };
    var out = std.ArrayList(Component).empty;
    for (order) |c| {
        if (only.len == 0 or contains(only, c)) try out.append(arena, c);
    }
    return out.items;
}

pub const Orchestrator = struct {
    cfg: *const config.Config,
    gpa: std.mem.Allocator,
    /// Long-lived arena owned by the caller (config, paths, loaded state).
    arena: std.mem.Allocator,
    /// Operation-scoped arena. Reset at the start of every operation; records
    /// returned by `switchHost`/`toggle` are valid until the next operation.
    op_arena: std.heap.ArenaAllocator,
    io: std.Io,
    state_path: []const u8,
    lock_path: []const u8,
    display_adapter: display.Adapter,
    peripheral_manager: peripheral.Manager,

    pub fn init(
        cfg: *const config.Config,
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        io: std.Io,
        state_path: []const u8,
        lock_path: []const u8,
    ) Orchestrator {
        return .{
            .cfg = cfg,
            .gpa = gpa,
            .arena = arena,
            .op_arena = std.heap.ArenaAllocator.init(gpa),
            .io = io,
            .state_path = state_path,
            .lock_path = lock_path,
            .display_adapter = display.Adapter{ .gpa = gpa, .io = io, .executable = cfg.display.executable },
            .peripheral_manager = peripheral.Manager{ .arena = arena },
        };
    }

    pub fn deinit(self: *Orchestrator) void {
        self.op_arena.deinit();
    }

    /// Starts a new operation: frees the previous operation's allocations and
    /// points the peripheral manager at the per-operation arena.
    pub fn beginOperation(self: *Orchestrator) void {
        _ = self.op_arena.reset(.retain_capacity);
        self.peripheral_manager.arena = self.op_arena.allocator();
    }

    pub fn switchHost(self: *Orchestrator, target_host: []const u8, only: []const Component, dry_run: bool) !*OperationRecord {
        var lock = try self.acquireLock();
        defer lock.release();
        return self.switchHostLocked(target_host, only, dry_run);
    }

    /// Executes a switch while the caller holds the operation lock.
    fn switchHostLocked(self: *Orchestrator, target_host: []const u8, only: []const Component, dry_run: bool) !*OperationRecord {
        const host_spec = self.cfg.getHost(target_host) orelse return error.InvalidTarget;
        self.beginOperation();
        const selection = try resolveSelection(self.op_arena.allocator(), only);

        if (std.mem.eql(u8, target_host, self.cfg.local_host)) {
            if (contains(selection, .mouse) or contains(selection, .keyboard)) return error.InvalidTarget;
        }

        const rec = try self.op_arena.allocator().create(OperationRecord);
        rec.* = OperationRecord{
            .operation_id = try self.nextOperationId(),
            .started_at = self.nowMs(),
            .local_host = self.cfg.local_host,
            .target_host = target_host,
            .dry_run = dry_run,
            .only = selection,
            .overall = .failed,
            .in_progress = !dry_run,
            .components = .{
                .{ .selected = contains(selection, .display), .target_value = host_spec.display_input orelse 0 },
                .{ .selected = contains(selection, .mouse), .target_value = host_spec.channels.mouse orelse 0 },
                .{ .selected = contains(selection, .keyboard), .target_value = host_spec.channels.keyboard orelse 0 },
            },
        };

        // Preflight all selected components before any writes.
        var display_selector: ?[]const u8 = null;
        var mouse_session: ?*peripheral.Session = null;
        defer if (mouse_session) |s| s.close();
        var keyboard_session: ?*peripheral.Session = null;
        defer if (keyboard_session) |s| s.close();

        if (rec.components[idx(.display)].selected) {
            display_selector = self.preflightDisplay(rec, self.cfg.display.selector.?) catch |err| {
                return self.finalize(rec, preflightOverall(err), err);
            };
        }
        if (rec.components[idx(.mouse)].selected) {
            mouse_session = self.preflightPeripheral(rec, .mouse, self.cfg.devices.mouse.selector.?, @intCast(host_spec.channels.mouse.?)) catch |err| {
                return self.finalize(rec, preflightOverall(err), err);
            };
        }
        if (rec.components[idx(.keyboard)].selected) {
            keyboard_session = self.preflightPeripheral(rec, .keyboard, self.cfg.devices.keyboard.selector.?, @intCast(host_spec.channels.keyboard.?)) catch |err| {
                return self.finalize(rec, preflightOverall(err), err);
            };
        }

        if (dry_run) return self.finalize(rec, .dry_run, null);

        // Before touching hardware, make sure the operation can be recorded.
        // Nothing has been sent to a device yet, so fail the operation rather
        // than switching without any persistent evidence.
        try self.saveState(rec);

        var any_succeeded = false;

        // 1. Display
        if (rec.components[idx(.display)].selected) {
            self.executeDisplay(rec, display_selector.?, @intCast(host_spec.display_input.?)) catch |err| {
                const overall: OverallStatus = if (rec.components[idx(.display)].status == .uncertain) .uncertain else .failed;
                return self.finalize(rec, overall, err);
            };
            self.persistState(rec);
            any_succeeded = true;
        }

        // 2. Mouse
        if (rec.components[idx(.mouse)].selected) {
            self.executePeripheral(rec, .mouse, mouse_session.?, @intCast(host_spec.channels.mouse.?)) catch |err| {
                mouse_session.?.close();
                mouse_session = null;
                return self.finalize(rec, overallAfterFailure(rec, .mouse, any_succeeded), err);
            };
            self.persistState(rec);
            any_succeeded = true;
        }

        // 3. Keyboard
        if (rec.components[idx(.keyboard)].selected) {
            self.executePeripheral(rec, .keyboard, keyboard_session.?, @intCast(host_spec.channels.keyboard.?)) catch |err| {
                keyboard_session.?.close();
                keyboard_session = null;
                return self.finalize(rec, overallAfterFailure(rec, .keyboard, any_succeeded), err);
            };
            self.persistState(rec);
            any_succeeded = true;
        }

        return self.finalize(rec, .completed_submission, null);
    }

    pub fn toggle(self: *Orchestrator, dry_run: bool) !*OperationRecord {
        const target = self.cfg.otherHost() catch return error.InvalidTarget;
        const local_spec = self.cfg.getHost(self.cfg.local_host).?;
        const target_spec = self.cfg.getHost(target).?;

        // Keep validation and execution under the same lock as a direct switch.
        var lock = try self.acquireLock();
        defer lock.release();
        self.beginOperation();

        // Verify both peripherals are on expected local slots before toggling.
        {
            var session = self.peripheral_manager.resolveAndPreflight(.mouse, self.cfg.devices.mouse.selector.?, @intCast(target_spec.channels.mouse.?)) catch |err| return self.preflightFailureRecord(target, dry_run, err);
            defer session.close();
            if (session.state.host_info.current_channel != local_spec.channels.mouse.?) return error.MixedState;
        }
        {
            var session = self.peripheral_manager.resolveAndPreflight(.keyboard, self.cfg.devices.keyboard.selector.?, @intCast(target_spec.channels.keyboard.?)) catch |err| return self.preflightFailureRecord(target, dry_run, err);
            defer session.close();
            if (session.state.host_info.current_channel != local_spec.channels.keyboard.?) return error.MixedState;
        }

        return self.switchHostLocked(target, &.{}, dry_run);
    }

    fn preflightFailureRecord(self: *Orchestrator, target_host: []const u8, dry_run: bool, err: anyerror) !*OperationRecord {
        const host_spec = self.cfg.getHost(target_host).?;
        const selection = try resolveSelection(self.op_arena.allocator(), &.{});
        const rec = try self.op_arena.allocator().create(OperationRecord);
        rec.* = OperationRecord{
            .operation_id = try self.nextOperationId(),
            .started_at = self.nowMs(),
            .finished_at = self.nowMs(),
            .local_host = self.cfg.local_host,
            .target_host = target_host,
            .dry_run = dry_run,
            .only = selection,
            .overall = if (err == error.WriteUncertain) .uncertain else .failed,
            .in_progress = false,
            .components = .{
                .{ .selected = contains(selection, .display), .target_value = host_spec.display_input orelse 0 },
                .{ .selected = contains(selection, .mouse), .target_value = host_spec.channels.mouse orelse 0 },
                .{ .selected = contains(selection, .keyboard), .target_value = host_spec.channels.keyboard orelse 0 },
            },
            .err = @errorName(err),
        };
        return rec;
    }

    fn nextOperationId(self: *Orchestrator) ![]const u8 {
        const n = op_counter.fetchAdd(1, .monotonic);
        return self.op_arena.allocator().print("op-{d}", .{n});
    }

    fn finalize(self: *Orchestrator, rec: *OperationRecord, overall: OverallStatus, err: ?anyerror) !*OperationRecord {
        rec.overall = overall;
        rec.in_progress = false;
        rec.finished_at = self.nowMs();
        if (err) |e| rec.err = @errorName(e);
        // The operation outcome is already decided; a persistence failure is
        // reported on the record instead of discarding it.
        if (!rec.dry_run) self.persistState(rec);
        return rec;
    }

    fn nowMs(self: *Orchestrator) i64 {
        return std.Io.Timestamp.now(self.io, .real).toMilliseconds();
    }

    fn acquireLock(self: *Orchestrator) locking.Lock.AcquireError!locking.Lock {
        if (self.lock_path.len == 0) return .{ .io = self.io, .file = null };
        return locking.Lock.acquire(self.io, self.lock_path);
    }

    fn saveState(self: *Orchestrator, rec: *const OperationRecord) !void {
        self.writeState(rec) catch return error.StatePersistence;
    }

    /// Persists progress without aborting the operation: a switch already in
    /// flight should finish even if the state file cannot be updated.
    fn persistState(self: *Orchestrator, rec: *OperationRecord) void {
        self.saveState(rec) catch |err| {
            if (rec.state_error == null) rec.state_error = @errorName(err);
            if (@import("builtin").is_test) return;
            var buf: [256]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "state persistence error ({s}): {s}\n", .{ self.state_path, @errorName(err) }) catch return;
            std.Io.File.stderr().writeStreamingAll(self.io, s) catch {};
        };
    }

    fn writeState(self: *Orchestrator, rec: *const OperationRecord) !void {
        if (self.state_path.len == 0) return;
        const json = try std.json.Stringify.valueAlloc(self.gpa, rec, .{
            .whitespace = .indent_2,
            .emit_null_optional_fields = false,
        });
        defer self.gpa.free(json);

        var atomic = try std.Io.Dir.createFileAtomic(std.Io.Dir.cwd(), self.io, self.state_path, .{
            .make_path = true,
            .replace = true,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
        });
        defer atomic.deinit(self.io);
        try atomic.file.writeStreamingAll(self.io, json);
        try atomic.replace(self.io);
    }

    /// Reads the last persisted record, or null when state.json is absent.
    pub fn loadState(self: *Orchestrator) !?*OperationRecord {
        if (self.state_path.len == 0) return null;
        const data = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), self.io, self.state_path, self.gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer self.gpa.free(data);
        const rec = try self.arena.create(OperationRecord);
        rec.* = std.json.parseFromSliceLeaky(OperationRecord, self.arena, data, .{
            .allocate = .alloc_always,
        }) catch return error.CorruptState;
        return rec;
    }

    fn preflightDisplay(self: *Orchestrator, rec: *OperationRecord, selector: []const u8) ![]const u8 {
        const op = self.op_arena.allocator();
        const displays = try self.display_adapter.list(op);
        var found: ?display.Display = null;
        var count: usize = 0;
        for (displays) |d| {
            if (std.mem.eql(u8, d.system_uuid orelse "", selector) or
                std.mem.eql(u8, d.edid_uuid orelse "", selector) or
                std.mem.eql(u8, d.display_id orelse "", selector) or
                std.mem.eql(u8, d.an_serial orelse "", selector))
            {
                found = d;
                count += 1;
            }
        }
        if (count == 0) return error.DisplayNotFound;
        if (count > 1) return error.DisplayAmbiguous;
        const d = found.?;

        const target = d.system_uuid orelse d.display_id orelse selector;
        if (self.display_adapter.getInput(target)) |reading| {
            rec.components[idx(.display)].observed_before = try op.print("input={d} ({s})", .{ reading.vcp, d.product_name });
        } else |_| {
            rec.components[idx(.display)].observed_before = try op.print("{s} (input readback unavailable)", .{d.product_name});
        }
        return target;
    }

    fn preflightPeripheral(self: *Orchestrator, rec: *OperationRecord, comp: Component, selector: []const u8, target_channel: u8) !*peripheral.Session {
        const role: peripheral.Role = switch (comp) {
            .mouse => .mouse,
            .keyboard => .keyboard,
            .display => return error.InvalidComponent,
        };
        const session = try self.peripheral_manager.resolveAndPreflight(role, selector, target_channel);
        const st = &session.state;
        rec.components[idx(comp)].observed_before = try self.op_arena.allocator().print("{s} channel={d}/{d} (ChangeHost=0x{x:0>2})", .{
            st.device.product,
            st.host_info.current_channel,
            st.host_info.num_hosts,
            st.change_host.index,
        });
        return session;
    }

    fn executeDisplay(self: *Orchestrator, rec: *OperationRecord, selector: []const u8, input: i32) !void {
        self.display_adapter.setInput(selector, input) catch |err| {
            const comp = &rec.components[idx(.display)];
            comp.status = if (err == error.Timeout) .uncertain else .failed;
            comp.err = @errorName(err);
            return err;
        };
        rec.components[idx(.display)].status = .submitted;
        rec.components[idx(.display)].evidence = try self.op_arena.allocator().print("m1ddc set input {d} exited 0", .{input});
    }

    fn executePeripheral(self: *Orchestrator, rec: *OperationRecord, comp: Component, session: *peripheral.Session, channel: u8) !void {
        const result = session.switchChannel(channel) catch |err| {
            rec.components[idx(comp)].status = if (err == error.WriteUncertain) .uncertain else .failed;
            rec.components[idx(comp)].err = @errorName(err);
            return err;
        };
        const c = &rec.components[idx(comp)];
        c.status = switch (result.outcome) {
            .acknowledged => .acknowledged,
            .disconnected, .timeout => .submitted,
        };
        c.evidence = try self.op_arena.allocator().print("{s} ({s})", .{ @tagName(result.outcome), result.detail });
    }
};

fn preflightOverall(err: anyerror) OverallStatus {
    return if (err == error.WriteUncertain) .uncertain else .failed;
}

fn overallAfterFailure(rec: *OperationRecord, comp: Component, any_succeeded: bool) OverallStatus {
    if (rec.components[idx(comp)].status == .uncertain) return .uncertain;
    return if (any_succeeded) .partial else .failed;
}

/// Maps an operation outcome to the wire error code shared by the IPC protocol
/// and the CLI exit-code contract.
/// "" | "invalid" | "preflight" | "busy" | "partial" | "uncertain" | "state" | "failed"
pub fn classify(rec: ?*const OperationRecord, err: ?anyerror) []const u8 {
    if (err) |e| {
        return switch (e) {
            error.InvalidTarget, error.MixedState => "invalid",
            error.Busy => "busy",
            error.WriteUncertain => "uncertain",
            // A pre-write persistence failure happens before any device write,
            // so the device state is known and not uncertain.
            error.StatePersistence => "failed",
            else => "failed",
        };
    }
    const r = rec orelse return "failed";
    return switch (r.overall) {
        .dry_run, .completed_submission => if (r.state_error != null) "state" else "",
        .uncertain => "uncertain",
        .partial => "partial",
        .failed => if (isPreflightFailure(r)) "preflight" else "failed",
    };
}

fn isPreflightFailure(r: *const OperationRecord) bool {
    if (r.err.len == 0) return false;
    var any_selected = false;
    for (r.components) |comp| {
        if (!comp.selected) continue;
        any_selected = true;
        if (comp.status != .not_attempted) return false;
    }
    return any_selected;
}

var test_counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

fn tempPath(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    const tmp = std.c.getenv("TMPDIR") orelse "/tmp";
    const n = test_counter.fetchAdd(1, .monotonic);
    return allocator.print("{s}/zigkvm-test-{d}-{s}", .{ std.mem.span(tmp), n, name });
}

test "component lists reject empty, malformed, and duplicate entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const components = try parseComponents(allocator, "display, mouse,keyboard");
    try std.testing.expectEqual(@as(usize, 3), components.len);
    try std.testing.expectError(error.EmptyComponentList, parseComponents(allocator, "  "));
    try std.testing.expectError(error.InvalidComponent, parseComponents(allocator, "display,,mouse"));
    try std.testing.expectError(error.InvalidComponent, parseComponents(allocator, "display,"));
    try std.testing.expectError(error.InvalidComponent, parseComponents(allocator, "display,unknown"));
    try std.testing.expectError(error.DuplicateComponent, parseComponents(allocator, "display,display"));
}

test "state round-trips through saveState/loadState" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const state_path = try tempPath(gpa, "state.json");
    defer gpa.free(state_path);

    const cfg = try arena.create(config.Config);
    cfg.* = .{};
    var orch = Orchestrator.init(cfg, gpa, arena, io, state_path, "");
    defer orch.deinit();

    const rec = try arena.create(OperationRecord);
    rec.* = .{
        .operation_id = "op-1",
        .started_at = 123,
        .finished_at = 456,
        .local_host = "minimachine",
        .target_host = "macbook",
        .dry_run = false,
        .only = &.{ .display, .mouse },
        .overall = .completed_submission,
        .in_progress = false,
        .components = .{
            .{ .selected = true, .status = .submitted, .target_value = 17 },
            .{ .selected = true, .status = .acknowledged, .target_value = 2 },
            .{ .selected = false },
        },
    };

    try orch.saveState(rec);

    const loaded = (try orch.loadState()).?;
    try std.testing.expectEqualStrings("op-1", loaded.operation_id);
    try std.testing.expectEqualStrings("macbook", loaded.target_host);
    try std.testing.expectEqualStrings("minimachine", loaded.local_host);
    try std.testing.expect(loaded.components[0].selected);
    try std.testing.expectEqual(ComponentStatus.submitted, loaded.components[0].status);
    try std.testing.expectEqual(ComponentStatus.acknowledged, loaded.components[1].status);
    try std.testing.expectEqual(@as(i64, 456), loaded.finished_at.?);
    try std.testing.expectEqual(@as(usize, 2), loaded.only.len);
}

test "state persistence failures are surfaced" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const parent = try tempPath(gpa, "state-not-directory");
    defer gpa.free(parent);
    var file = try std.Io.Dir.createFileAbsolute(io, parent, .{});
    file.close(io);
    defer std.Io.Dir.deleteFileAbsolute(io, parent) catch {};

    const state_path = try std.fs.path.join(gpa, &.{ parent, "state.json" });
    defer gpa.free(state_path);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cfg = try arena.create(config.Config);
    cfg.* = .{};
    var orch = Orchestrator.init(cfg, gpa, arena, io, state_path, "");
    defer orch.deinit();

    const rec = try arena.create(OperationRecord);
    rec.* = .{
        .operation_id = "op-state-error",
        .local_host = "a",
        .target_host = "b",
        .dry_run = false,
        .only = &.{},
        .overall = .failed,
        .in_progress = false,
        .components = .{ .{}, .{}, .{} },
    };
    try std.testing.expectError(error.StatePersistence, orch.saveState(rec));
}

test "post-switch state failure keeps the record and reports a state error" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const parent = try tempPath(gpa, "state-finalize-not-directory");
    defer gpa.free(parent);
    var file = try std.Io.Dir.createFileAbsolute(io, parent, .{});
    file.close(io);
    defer std.Io.Dir.deleteFileAbsolute(io, parent) catch {};

    const state_path = try std.fs.path.join(gpa, &.{ parent, "state.json" });
    defer gpa.free(state_path);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cfg = try arena.create(config.Config);
    cfg.* = .{};
    var orch = Orchestrator.init(cfg, gpa, arena, io, state_path, "");
    defer orch.deinit();

    const rec = try arena.create(OperationRecord);
    rec.* = .{
        .operation_id = "op-state-finalize",
        .local_host = "a",
        .target_host = "b",
        .dry_run = false,
        .only = &.{},
        .overall = .failed,
        .in_progress = true,
        .components = .{ .{}, .{}, .{} },
    };

    const out = try orch.finalize(rec, .completed_submission, null);
    try std.testing.expect(!out.in_progress);
    try std.testing.expectEqual(OverallStatus.completed_submission, out.overall);
    try std.testing.expectEqualStrings("StatePersistence", out.state_error.?);
    try std.testing.expectEqualStrings("state", classify(out, null));
}

test "pre-write persistence failure is not device uncertainty" {
    try std.testing.expectEqualStrings("failed", classify(null, error.StatePersistence));
    try std.testing.expectEqualStrings("uncertain", classify(null, error.WriteUncertain));
}

test "toggle acquires operation lock before peripheral validation" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const path = try tempPath(gpa, "toggle-lock");
    defer gpa.free(path);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var held = try locking.Lock.acquire(io, path);
    defer held.release();

    var hosts = [_]config.HostEntry{
        .{ .name = "a", .spec = .{ .display_input = 1, .channels = .{ .mouse = 1, .keyboard = 1 } } },
        .{ .name = "b", .spec = .{ .display_input = 2, .channels = .{ .mouse = 2, .keyboard = 2 } } },
    };
    const cfg = config.Config{
        .local_host = "a",
        .devices = .{
            .mouse = .{ .selector = "missing-mouse" },
            .keyboard = .{ .selector = "missing-keyboard" },
        },
        .hosts = &hosts,
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var orch = Orchestrator.init(&cfg, gpa, arena_state.allocator(), io, "", path);
    defer orch.deinit();

    try std.testing.expectError(error.Busy, orch.toggle(true));
}

test "rejects self-handoff before preflight when selection includes peripherals" {
    var hosts = [_]config.HostEntry{
        .{ .name = "a", .spec = .{ .display_input = 18, .channels = .{ .mouse = 1, .keyboard = 1 } } },
    };
    const cfg = config.Config{
        .local_host = "a",
        .hosts = &hosts,
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var orch = Orchestrator.init(&cfg, std.testing.allocator, arena_state.allocator(), std.testing.io, "", "");
    defer orch.deinit();

    // Omitted --only resolves to all components, so mouse/keyboard must trigger
    // the self-handoff guard without acquiring the lock or touching hardware.
    try std.testing.expectError(error.InvalidTarget, orch.switchHost("a", &.{}, true));
}
