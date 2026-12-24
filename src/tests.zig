test {
    // Compile the executable entry point and its command modules.
    _ = @import("main.zig");
    _ = @import("cli.zig");
    _ = @import("config.zig");
    _ = @import("config/tests.zig");
    _ = @import("display.zig");
    _ = @import("hid.zig");
    _ = @import("hid/tests.zig");
    _ = @import("hidpp.zig");
    _ = @import("peripheral.zig");
    _ = @import("orchestrator.zig");
    _ = @import("orchestrator/tests.zig");
    _ = @import("lock.zig");
    _ = @import("hotkey.zig");
    _ = @import("hotkey_darwin.zig");
    _ = @import("service.zig");
    _ = @import("service/tests.zig");
    _ = @import("service/integration_test.zig");
}
