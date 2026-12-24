const std = @import("std");

pub const LogitechVendorID: u16 = 0x046D;

pub const MAX_REPORT_LEN = 64;
pub const QUEUE_CAP = 64;

pub const ReportSlot = struct {
    data: [MAX_REPORT_LEN]u8 = undefined,
    len: usize = 0,
};

pub const DeviceInfo = struct {
    vendor_id: u16 = 0,
    product_id: u16 = 0,
    product: []const u8 = "",
    transport: []const u8 = "",
    serial_number: []const u8 = "",
    physical_device_unique_id: []const u8 = "",
    location_id: u64 = 0,
    primary_usage_page: u16 = 0,
    primary_usage: u16 = 0,
    max_input_report_size: i32 = 0,
    max_output_report_size: i32 = 0,
    max_feature_report_size: i32 = 0,
};

/// HID++ in this project currently supports direct BLE only. Receiver-paired
/// USB slots require a different, explicitly assigned device index.
pub fn isDirectBleTransport(transport: []const u8) bool {
    const direct_ble = [_][]const u8{ "Bluetooth", "Bluetooth HID", "Bluetooth LE", "Bluetooth Low Energy", "BLE" };
    for (direct_ble) |candidate| {
        if (std.ascii.eqlIgnoreCase(transport, candidate)) return true;
    }
    return false;
}
