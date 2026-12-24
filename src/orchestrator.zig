const std = @import("std");
const config = @import("config.zig");
const display = @import("display.zig");
const peripheral = @import("peripheral.zig");
const locking = @import("lock.zig");
const operation = @import("orchestrator/operation.zig");
const state = @import("orchestrator/state.zig");
const device_ops = @import("orchestrator/device_ops.zig");

pub const Component = operation.Component;
pub const ComponentStatus = operation.ComponentStatus;
pub const OverallStatus = operation.OverallStatus;
pub const ComponentResult = operation.ComponentResult;
pub const OperationRecord = operation.OperationRecord;
pub const validateComponents = operation.validateComponents;
pub const parseComponents = operation.parseComponents;
pub const classify = operation.classify;

const idx = operation.idx;
const contains = operation.contains;
const resolveSelection = operation.resolveSelection;
const preflightOverall = operation.preflightOverall;
const overallAfterFailure = operation.overallAfterFailure;

pub const Orchestrator = struct {
    cfg: *const config.Config,
    /// Operation-scoped arena. Reset at the start of every operation; records
    /// returned by `switchHost`/`toggle` are valid until the next operation.
    op_arena: std.heap.ArenaAllocator,
    io: std.Io,
    state_store: state.StateStore,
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
            .op_arena = std.heap.ArenaAllocator.init(gpa),
            .io = io,
            .state_store = state.StateStore.init(gpa, arena, io, state_path),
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
            display_selector = device_ops.preflightDisplay(self.op_arena.allocator(), &self.display_adapter, rec, self.cfg.display.selector.?) catch |err| {
                return self.finalize(rec, preflightOverall(err), err);
            };
        }
        if (rec.components[idx(.mouse)].selected) {
            mouse_session = device_ops.preflightPeripheral(self.op_arena.allocator(), &self.peripheral_manager, rec, .mouse, self.cfg.devices.mouse.selector.?, @intCast(host_spec.channels.mouse.?)) catch |err| {
                return self.finalize(rec, preflightOverall(err), err);
            };
        }
        if (rec.components[idx(.keyboard)].selected) {
            keyboard_session = device_ops.preflightPeripheral(self.op_arena.allocator(), &self.peripheral_manager, rec, .keyboard, self.cfg.devices.keyboard.selector.?, @intCast(host_spec.channels.keyboard.?)) catch |err| {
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
            device_ops.executeDisplay(self.op_arena.allocator(), &self.display_adapter, rec, display_selector.?, @intCast(host_spec.display_input.?)) catch |err| {
                const overall: OverallStatus = if (rec.components[idx(.display)].status == .uncertain) .uncertain else .failed;
                return self.finalize(rec, overall, err);
            };
            self.persistState(rec);
            any_succeeded = true;
        }

        // 2. Mouse
        if (rec.components[idx(.mouse)].selected) {
            device_ops.executePeripheral(self.op_arena.allocator(), rec, .mouse, mouse_session.?, @intCast(host_spec.channels.mouse.?)) catch |err| {
                mouse_session.?.close();
                mouse_session = null;
                return self.finalize(rec, overallAfterFailure(rec, .mouse, any_succeeded), err);
            };
            self.persistState(rec);
            any_succeeded = true;
        }

        // 3. Keyboard
        if (rec.components[idx(.keyboard)].selected) {
            device_ops.executePeripheral(self.op_arena.allocator(), rec, .keyboard, keyboard_session.?, @intCast(host_spec.channels.keyboard.?)) catch |err| {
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
        return operation.nextOperationId(self.op_arena.allocator());
    }

    pub fn finalize(self: *Orchestrator, rec: *OperationRecord, overall: OverallStatus, err: ?anyerror) !*OperationRecord {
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

    fn acquireLock(self: *Orchestrator) !locking.Lock {
        if (self.lock_path.len == 0) return .{ .io = self.io, .file = null };
        return locking.Lock.acquire(self.io, self.lock_path);
    }

    pub fn saveState(self: *Orchestrator, rec: *const OperationRecord) !void {
        return self.state_store.save(rec);
    }

    fn persistState(self: *Orchestrator, rec: *OperationRecord) void {
        self.state_store.persist(rec);
    }

    pub fn loadState(self: *Orchestrator) !?*OperationRecord {
        return self.state_store.load();
    }
};
