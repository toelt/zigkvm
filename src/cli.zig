const std = @import("std");
const output = @import("output.zig");

pub const CliOptions = struct {
    dry_run: bool = false,
    json: bool = false,
    config_path: ?[]const u8 = null,
    only_raw: ?[]const u8 = null,
};

pub const CliFlag = enum { dry_run, only, config, json };
pub const CliArgumentError = error{ UnknownFlag, MissingValue, DuplicateFlag, InvalidFlagValue, UnexpectedArgument };

pub fn usage(io: std.Io) !u8 {
    try output.stderrPrint(io, "usage: zigkvm discover [--json]\n", .{});
    try output.stderrPrint(io, "       zigkvm status [--config path] [--json]\n", .{});
    try output.stderrPrint(io, "       zigkvm switch <target-host> [--dry-run] [--only ...] [--config path] [--json]\n", .{});
    try output.stderrPrint(io, "       zigkvm toggle [--dry-run] [--config path] [--json]\n", .{});
    try output.stderrPrint(io, "       zigkvm daemon [--config path]\n", .{});
    return 2;
}

pub fn cliArgumentError(io: std.Io, err: CliArgumentError) !u8 {
    try output.stderrPrint(io, "invalid arguments: {s}\n", .{@errorName(err)});
    return 2;
}

fn cliFlagFromName(name: []const u8) ?CliFlag {
    if (std.mem.eql(u8, name, "dry-run")) return .dry_run;
    if (std.mem.eql(u8, name, "only")) return .only;
    if (std.mem.eql(u8, name, "config")) return .config;
    if (std.mem.eql(u8, name, "json")) return .json;
    return null;
}

fn cliFlagAllowed(allowed: []const CliFlag, flag: CliFlag) bool {
    for (allowed) |candidate| {
        if (candidate == flag) return true;
    }
    return false;
}

fn cliFlagTakesValue(flag: CliFlag) bool {
    return flag == .only or flag == .config;
}

/// Parses one command's flags without ignoring misspellings or malformed values.
pub fn parseCliOptions(args: []const [:0]const u8, allowed: []const CliFlag) CliArgumentError!CliOptions {
    var options: CliOptions = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (!std.mem.startsWith(u8, arg, "--")) return error.UnexpectedArgument;

        const equals = std.mem.indexOfScalar(u8, arg, '=');
        const name = if (equals) |index| arg[0..index] else arg;
        if (name.len <= 2) return error.UnknownFlag;
        const flag = cliFlagFromName(name[2..]) orelse return error.UnknownFlag;
        if (!cliFlagAllowed(allowed, flag)) return error.UnknownFlag;

        if (!cliFlagTakesValue(flag)) {
            if (equals != null) return error.InvalidFlagValue;
            switch (flag) {
                .dry_run => {
                    if (options.dry_run) return error.DuplicateFlag;
                    options.dry_run = true;
                },
                .json => {
                    if (options.json) return error.DuplicateFlag;
                    options.json = true;
                },
                else => unreachable,
            }
            continue;
        }

        var value: []const u8 = undefined;
        if (equals) |index| {
            value = arg[index + 1 ..];
        } else {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            value = args[i];
            if (std.mem.startsWith(u8, value, "--")) return error.MissingValue;
        }
        if (value.len == 0) return error.MissingValue;

        switch (flag) {
            .only => {
                if (options.only_raw != null) return error.DuplicateFlag;
                options.only_raw = value;
            },
            .config => {
                if (options.config_path != null) return error.DuplicateFlag;
                options.config_path = value;
            },
            else => unreachable,
        }
    }
    return options;
}

pub fn exitCodeFor(code: []const u8) u8 {
    if (code.len == 0) return 0;
    if (std.mem.eql(u8, code, "invalid")) return 2;
    if (std.mem.eql(u8, code, "preflight")) return 3;
    if (std.mem.eql(u8, code, "busy")) return 4;
    if (std.mem.eql(u8, code, "partial")) return 5;
    if (std.mem.eql(u8, code, "uncertain")) return 6;
    if (std.mem.eql(u8, code, "state")) return 7;
    return 1;
}

test "CLI options accept valid values and reject malformed flags" {
    const valid_args = [_][:0]const u8{ "--dry-run", "--only=display,mouse", "--config", "cfg.yaml", "--json" };
    const options = try parseCliOptions(&valid_args, &.{ .dry_run, .only, .config, .json });
    try std.testing.expect(options.dry_run);
    try std.testing.expect(options.json);
    try std.testing.expectEqualStrings("display,mouse", options.only_raw.?);
    try std.testing.expectEqualStrings("cfg.yaml", options.config_path.?);

    const unknown = [_][:0]const u8{"--dry-ru"};
    try std.testing.expectError(error.UnknownFlag, parseCliOptions(&unknown, &.{.dry_run}));
    const underscore = [_][:0]const u8{"--dry_run"};
    try std.testing.expectError(error.UnknownFlag, parseCliOptions(&underscore, &.{.dry_run}));
    const missing_only = [_][:0]const u8{"--only"};
    try std.testing.expectError(error.MissingValue, parseCliOptions(&missing_only, &.{.only}));
    const missing_config = [_][:0]const u8{ "--config", "--json" };
    try std.testing.expectError(error.MissingValue, parseCliOptions(&missing_config, &.{ .config, .json }));
    const empty_only = [_][:0]const u8{"--only="};
    try std.testing.expectError(error.MissingValue, parseCliOptions(&empty_only, &.{.only}));
    const duplicate_json = [_][:0]const u8{ "--json", "--json" };
    try std.testing.expectError(error.DuplicateFlag, parseCliOptions(&duplicate_json, &.{.json}));
    const duplicate_config = [_][:0]const u8{ "--config", "a", "--config=b" };
    try std.testing.expectError(error.DuplicateFlag, parseCliOptions(&duplicate_config, &.{.config}));
    const invalid_bool = [_][:0]const u8{"--json=true"};
    try std.testing.expectError(error.InvalidFlagValue, parseCliOptions(&invalid_bool, &.{.json}));
    const positional = [_][:0]const u8{"host"};
    try std.testing.expectError(error.UnexpectedArgument, parseCliOptions(&positional, &.{.json}));
    const disallowed = [_][:0]const u8{ "--only", "display" };
    try std.testing.expectError(error.UnknownFlag, parseCliOptions(&disallowed, &.{.json}));
}
