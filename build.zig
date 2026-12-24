const std = @import("std");
const Translator = @import("translate_c").Translator;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const translate_c_dep = b.dependency("translate_c", .{});
    const iokit: Translator = .init(translate_c_dep, .{
        .name = "iokit",
        .c_source_file = b.path("src/hid/iokit.h"),
        .target = target,
        .optimize = optimize,
    });
    iokit.mod.linkFramework("IOKit", .{});
    iokit.mod.linkFramework("CoreFoundation", .{});

    const carbon: Translator = .init(translate_c_dep, .{
        .name = "carbon",
        .c_source_file = b.path("src/hotkey/carbon.h"),
        .target = target,
        .optimize = optimize,
    });
    carbon.mod.linkFramework("Carbon", .{});
    carbon.mod.linkFramework("CoreGraphics", .{});
    carbon.mod.linkFramework("CoreFoundation", .{});

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    root_module.addImport("iokit", iokit.mod);
    root_module.addImport("carbon", carbon.mod);

    const exe = b.addExecutable(.{
        .name = "zigkvm",
        .root_module = root_module,
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    const run_step = b.step("run", "Run zigkvm");
    run_step.dependOn(&run.step);

    const test_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_module.addImport("iokit", iokit.mod);
    test_module.addImport("carbon", carbon.mod);

    const tests = b.addTest(.{
        .root_module = test_module,
    });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
