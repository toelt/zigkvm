const std = @import("std");
const cli = @import("cli.zig");
const output = @import("output.zig");
const discover_command = @import("commands/discover.zig");
const status_command = @import("commands/status.zig");
const switch_command = @import("commands/switch.zig");
const daemon_command = @import("commands/daemon.zig");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) return cli.usage(io);

    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "discover")) {
        const options = cli.parseCliOptions(args[2..], &.{.json}) catch |err| return cli.cliArgumentError(io, err);
        return discover_command.run(gpa, io, arena, options.json);
    }
    if (std.mem.eql(u8, cmd, "status")) {
        const options = cli.parseCliOptions(args[2..], &.{ .config, .json }) catch |err| return cli.cliArgumentError(io, err);
        return status_command.run(gpa, io, arena, options);
    }
    if (std.mem.eql(u8, cmd, "switch")) {
        if (args.len < 3 or args[2].len == 0 or std.mem.startsWith(u8, args[2], "--")) {
            try output.stderrPrint(io, "usage: zigkvm switch <target-host> [--dry-run] [--only display,mouse,keyboard]\n", .{});
            return 2;
        }
        const options = cli.parseCliOptions(args[3..], &.{ .dry_run, .only, .config, .json }) catch |err| return cli.cliArgumentError(io, err);
        return switch_command.run(gpa, io, arena, .{ .target = args[2] }, options);
    }
    if (std.mem.eql(u8, cmd, "toggle")) {
        const options = cli.parseCliOptions(args[2..], &.{ .dry_run, .config, .json }) catch |err| return cli.cliArgumentError(io, err);
        return switch_command.run(gpa, io, arena, .toggle, options);
    }
    if (std.mem.eql(u8, cmd, "daemon")) {
        const options = cli.parseCliOptions(args[2..], &.{.config}) catch |err| return cli.cliArgumentError(io, err);
        return daemon_command.run(gpa, io, arena, options);
    }
    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "-h") or std.mem.eql(u8, cmd, "--help")) return cli.usage(io);

    try output.stderrPrint(io, "unknown command: {s}\n", .{cmd});
    return cli.usage(io);
}
