const std = @import("std");
const operation = @import("operation.zig");

const OperationRecord = operation.OperationRecord;

pub const StateStore = struct {
    gpa: std.mem.Allocator,
    /// Long-lived arena owned by the caller (config, paths, loaded state).
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,

    pub fn init(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, path: []const u8) StateStore {
        return .{ .gpa = gpa, .arena = arena, .io = io, .path = path };
    }

    pub fn save(self: *const StateStore, rec: *const OperationRecord) !void {
        self.write(rec) catch return error.StatePersistence;
    }

    /// Persists progress without aborting the operation: a switch already in
    /// flight should finish even if the state file cannot be updated.
    pub fn persist(self: *const StateStore, rec: *OperationRecord) void {
        self.save(rec) catch |err| {
            if (rec.state_error == null) rec.state_error = @errorName(err);
            if (@import("builtin").is_test) return;
            var buf: [256]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "state persistence error ({s}): {s}\n", .{ self.path, @errorName(err) }) catch return;
            std.Io.File.stderr().writeStreamingAll(self.io, s) catch {};
        };
    }

    fn write(self: *const StateStore, rec: *const OperationRecord) !void {
        if (self.path.len == 0) return;
        const json = try std.json.Stringify.valueAlloc(self.gpa, rec, .{
            .whitespace = .indent_2,
            .emit_null_optional_fields = false,
        });
        defer self.gpa.free(json);

        var atomic = try std.Io.Dir.createFileAtomic(std.Io.Dir.cwd(), self.io, self.path, .{
            .make_path = true,
            .replace = true,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
        });
        defer atomic.deinit(self.io);
        try atomic.file.writeStreamingAll(self.io, json);
        try atomic.replace(self.io);
    }

    /// Reads the last persisted record, or null when state.json is absent.
    pub fn load(self: *const StateStore) !?*OperationRecord {
        if (self.path.len == 0) return null;
        const data = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), self.io, self.path, self.gpa, .unlimited) catch |err| switch (err) {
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
};
