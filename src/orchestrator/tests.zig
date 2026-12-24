const std = @import("std");
const config = @import("../config.zig");
const locking = @import("../lock.zig");
const orchestrator = @import("../orchestrator.zig");

const Orchestrator = orchestrator.Orchestrator;
const OperationRecord = orchestrator.OperationRecord;
const ComponentStatus = orchestrator.ComponentStatus;
const OverallStatus = orchestrator.OverallStatus;
const parseComponents = orchestrator.parseComponents;
const classify = orchestrator.classify;

var test_counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

fn tempPath(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    const tmp = std.c.getenv("TMPDIR") orelse "/tmp";
    const n = test_counter.fetchAdd(1, .monotonic);
    return allocator.print("{s}/zigkvm-test-{d}-{s}", .{ std.mem.span(tmp), n, name });
}

fn tempDir(allocator: std.mem.Allocator, io: std.Io, name: []const u8) ![]const u8 {
    const path = try tempPath(allocator, name);
    errdefer allocator.free(path);
    try std.Io.Dir.createDirAbsolute(io, path, std.Io.File.Permissions.fromMode(0o700));
    return path;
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
    const dir = try tempDir(gpa, io, "toggle-lock");
    defer gpa.free(dir);
    defer std.Io.Dir.deleteTree(std.Io.Dir.cwd(), io, dir) catch {};
    const path = try std.fs.path.join(gpa, &.{ dir, "operation.lock" });
    defer gpa.free(path);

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
