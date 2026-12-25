//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Honest registry of datasheet/bringup TBDs (`open_for_sample_receipt`) and
//! Rev 1.1 hardware deltas from `bsikar/ra8-hardware`. Nothing here is invented;
//! every item tracks a real hardware verification gate prior to production lock.

const std = @import("std");

pub const Status = enum(u8) {
    open_for_sample_receipt,
    pending_silicon_bringup,
    rev1_1_delta_locked,
};

pub const TbdItem = struct {
    id: []const u8,
    subsystem: []const u8,
    status: Status,
    summary: []const u8,
};

pub const items = [_]TbdItem{
    .{
        .id = "TBD-EPD-01",
        .subsystem = "epd",
        .status = .open_for_sample_receipt,
        .summary = "Confirm X-N365-NTX-EPD-0 FPC pinout (34p EPD / 10p TP / 6p FL) and exact ED060KHE glass rail currents on received sample.",
    },
    .{
        .id = "TBD-EPD-02",
        .subsystem = "epd",
        .status = .open_for_sample_receipt,
        .summary = "Read per-panel VCOM calibration voltage from ED060KHE barcode label and obtain/calibrate Carta 1300 .wbf waveform LUT.",
    },
    .{
        .id = "TBD-FL-01",
        .subsystem = "frontlight",
        .status = .open_for_sample_receipt,
        .summary = "Bench curve-trace Cool (7-LED) and Warm (6-LED) frontlight strings at 1 mA compliance to lock Vf, topology, Rsense, and OVP.",
    },
    .{
        .id = "TBD-TP-01",
        .subsystem = "touch",
        .status = .open_for_sample_receipt,
        .summary = "Confirm Parade TT21100 ACK at 0x24 and whether VDD_TOUCH_1V8 requires external 1.8 V rail vs internal LDO.",
    },
    .{
        .id = "TBD-BT-01",
        .subsystem = "audio",
        .status = .open_for_sample_receipt,
        .summary = "Measure FSC-BT1058 peak 3.3 V TX current, verify aptX Adaptive/Lossless keys (AT+VER), and check I2S clock phase vs XU316.",
    },
    .{
        .id = "TBD-CAM-01",
        .subsystem = "camera",
        .status = .open_for_sample_receipt,
        .summary = "Confirm J304 FFC orientation for RPi Cam 3 (SC1223 / IMX708) and verify 24 MHz XVCLK PLL register config vs RA8P1 VIN0.",
    },
    .{
        .id = "TBD-CLK-01",
        .subsystem = "clocks_debug",
        .status = .pending_silicon_bringup,
        .summary = "Lock exact RA8P1 PLL1/PLL2 divider registers and SDRAM/OSPI0 drive-strength (PmnPFS.DSCR) tuning on first-article silicon.",
    },
    .{
        .id = "DELTA-CAM-01",
        .subsystem = "camera",
        .status = .rev1_1_delta_locked,
        .summary = "Rear camera upgraded from Pcam 5C (OV5640 0x3C) to RPi Cam 3 (Sony IMX708 0x1A + DW9807 VCM 0x0C); flash TPS61052 (0x33) replaces LM3644 (0x63).",
    },
    .{
        .id = "DELTA-PWR-01",
        .subsystem = "power_2s",
        .status = .rev1_1_delta_locked,
        .summary = "BQ25798 (0x6B) moved to private I2C_PD_LOCAL behind TPS25751 Port A (0x20) I2Cr/I2Cw 4CC proxy; J201 caps battery discharge at <= 3.0 A.",
    },
};

pub fn countByStatus(status: Status) usize {
    var n: usize = 0;
    for (items) |item| {
        if (item.status == status) n += 1;
    }
    return n;
}

test "tbd registry tracks open sample gates and rev1.1 deltas explicitly" {
    try std.testing.expectEqual(@as(usize, 6), countByStatus(.open_for_sample_receipt));
    try std.testing.expectEqual(@as(usize, 1), countByStatus(.pending_silicon_bringup));
    try std.testing.expectEqual(@as(usize, 2), countByStatus(.rev1_1_delta_locked));
}
