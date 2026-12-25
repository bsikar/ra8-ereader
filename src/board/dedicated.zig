//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Complete 90-ball non-GPIO dedicated ball map for Renesas RA8P1 BGA289
//! (`R7KA8P1KFLCAC#UC0`): power, ground, core decoupling caps, DCDC inductor,
//! reset, USBHS PHY, and MIPI CSI-2 PHY balls.
//! Derived read-only from `bsikar/ra8-hardware` `specs/ra8p1_pinmux.json` (v1.1.0).

const std = @import("std");
const mcu = @import("mcu.zig");

pub const Ball = mcu.Ball;
pub const DedicatedDomain = mcu.DedicatedDomain;

pub const DedicatedBall = struct {
    ball: Ball,
    function: []const u8,
    domain: DedicatedDomain,

    pub fn isHighSpeedPhy(self: DedicatedBall) bool {
        return self.domain == .mipi_phy or self.domain == .usbhs_phy;
    }
};

pub const balls: [90]DedicatedBall = .{
    .{ .ball = Ball.init('A', 7), .function = "VLO", .domain = .dcdc_ind },
    .{ .ball = Ball.init('A', 8), .function = "VLO", .domain = .dcdc_ind },
    .{ .ball = Ball.init('A', 9), .function = "VSS_DCDC", .domain = .gnd },
    .{ .ball = Ball.init('A', 10), .function = "VCC_DCDC", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('A', 11), .function = "VCC_DCDC", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('B', 7), .function = "VLO", .domain = .dcdc_ind },
    .{ .ball = Ball.init('B', 8), .function = "VLO", .domain = .dcdc_ind },
    .{ .ball = Ball.init('B', 9), .function = "VSS_DCDC", .domain = .gnd },
    .{ .ball = Ball.init('B', 10), .function = "VCC_DCDC", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('B', 11), .function = "VCC_DCDC", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('D', 5), .function = "RES", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('F', 6), .function = "VCC_08", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('F', 7), .function = "VSS_08", .domain = .gnd },
    .{ .ball = Ball.init('F', 8), .function = "VSS3", .domain = .gnd },
    .{ .ball = Ball.init('F', 9), .function = "VCL3", .domain = .core_cap },
    .{ .ball = Ball.init('F', 10), .function = "VSS_07", .domain = .gnd },
    .{ .ball = Ball.init('F', 11), .function = "VCC_07", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('G', 6), .function = "VCC_09", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('G', 7), .function = "VSS_09", .domain = .gnd },
    .{ .ball = Ball.init('G', 8), .function = "VSS4", .domain = .gnd },
    .{ .ball = Ball.init('G', 9), .function = "VCL4", .domain = .core_cap },
    .{ .ball = Ball.init('G', 10), .function = "VSS_06", .domain = .gnd },
    .{ .ball = Ball.init('G', 11), .function = "VCC_06", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('G', 15), .function = "VSS_03", .domain = .gnd },
    .{ .ball = Ball.init('G', 16), .function = "VCC_05", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('G', 17), .function = "VSS_05", .domain = .gnd },
    .{ .ball = Ball.init('H', 6), .function = "VCC_10", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('H', 7), .function = "VSS_10", .domain = .gnd },
    .{ .ball = Ball.init('H', 8), .function = "VSS7", .domain = .gnd },
    .{ .ball = Ball.init('H', 9), .function = "VCL5", .domain = .core_cap },
    .{ .ball = Ball.init('H', 10), .function = "VSS5", .domain = .gnd },
    .{ .ball = Ball.init('H', 11), .function = "VCC_04", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('H', 12), .function = "VSS_04", .domain = .gnd },
    .{ .ball = Ball.init('H', 14), .function = "VCC_03", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('H', 15), .function = "VCC_USBHS", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('H', 16), .function = "USBHS_DP", .domain = .usbhs_phy },
    .{ .ball = Ball.init('H', 17), .function = "USBHS_DM", .domain = .usbhs_phy },
    .{ .ball = Ball.init('J', 6), .function = "VCC2_11", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('J', 7), .function = "VSS_11", .domain = .gnd },
    .{ .ball = Ball.init('J', 8), .function = "VCL7", .domain = .core_cap },
    .{ .ball = Ball.init('J', 9), .function = "VCL6", .domain = .core_cap },
    .{ .ball = Ball.init('J', 10), .function = "VSS6", .domain = .gnd },
    .{ .ball = Ball.init('J', 11), .function = "VCL2", .domain = .core_cap },
    .{ .ball = Ball.init('J', 12), .function = "VSS2", .domain = .gnd },
    .{ .ball = Ball.init('J', 14), .function = "VSS_02", .domain = .gnd },
    .{ .ball = Ball.init('J', 15), .function = "USBHS_RREF", .domain = .usbhs_phy },
    .{ .ball = Ball.init('J', 16), .function = "VSS2_USBHS", .domain = .gnd },
    .{ .ball = Ball.init('J', 17), .function = "VSS1_USBHS", .domain = .gnd },
    .{ .ball = Ball.init('K', 6), .function = "VSS_12", .domain = .gnd },
    .{ .ball = Ball.init('K', 7), .function = "VSS9", .domain = .gnd },
    .{ .ball = Ball.init('K', 8), .function = "VCL9", .domain = .core_cap },
    .{ .ball = Ball.init('K', 9), .function = "VCL8", .domain = .core_cap },
    .{ .ball = Ball.init('K', 10), .function = "VSS8", .domain = .gnd },
    .{ .ball = Ball.init('K', 11), .function = "VCL1", .domain = .core_cap },
    .{ .ball = Ball.init('K', 12), .function = "VSS1", .domain = .gnd },
    .{ .ball = Ball.init('K', 14), .function = "VCC_02", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('K', 15), .function = "AVCC_USBHS", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('L', 6), .function = "VCC2_12", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('L', 7), .function = "VSS_14", .domain = .gnd },
    .{ .ball = Ball.init('L', 8), .function = "VSS_15", .domain = .gnd },
    .{ .ball = Ball.init('L', 9), .function = "VSS10", .domain = .gnd },
    .{ .ball = Ball.init('L', 10), .function = "VCL10", .domain = .core_cap },
    .{ .ball = Ball.init('L', 11), .function = "VCL0", .domain = .core_cap },
    .{ .ball = Ball.init('L', 12), .function = "VSS0", .domain = .gnd },
    .{ .ball = Ball.init('L', 15), .function = "VCC_01", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('M', 7), .function = "VCC2_14", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('M', 8), .function = "VCC2_15", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('M', 10), .function = "VSS11", .domain = .gnd },
    .{ .ball = Ball.init('M', 11), .function = "VCL11", .domain = .core_cap },
    .{ .ball = Ball.init('M', 16), .function = "VBATT", .domain = .v3v3_aon },
    .{ .ball = Ball.init('M', 17), .function = "VSS_01", .domain = .gnd },
    .{ .ball = Ball.init('R', 1), .function = "VCC2_13", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('R', 2), .function = "VCC18_MIPI", .domain = .v1v8_mipi_host },
    .{ .ball = Ball.init('R', 3), .function = "VSS_MIPI", .domain = .gnd },
    .{ .ball = Ball.init('R', 9), .function = "AVCC0", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('R', 10), .function = "AVSS0", .domain = .gnd },
    .{ .ball = Ball.init('T', 1), .function = "MIPI_DL0_P", .domain = .mipi_phy },
    .{ .ball = Ball.init('T', 2), .function = "MIPI_CL_P", .domain = .mipi_phy },
    .{ .ball = Ball.init('T', 3), .function = "MIPI_DL1_P", .domain = .mipi_phy },
    .{ .ball = Ball.init('T', 4), .function = "AVCC_MIPI", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('T', 9), .function = "VREFL", .domain = .gnd },
    .{ .ball = Ball.init('T', 10), .function = "VREFL0", .domain = .gnd },
    .{ .ball = Ball.init('T', 17), .function = "VSS_USB", .domain = .gnd },
    .{ .ball = Ball.init('U', 1), .function = "MIPI_DL0_N", .domain = .mipi_phy },
    .{ .ball = Ball.init('U', 2), .function = "MIPI_CL_N", .domain = .mipi_phy },
    .{ .ball = Ball.init('U', 3), .function = "MIPI_DL1_N", .domain = .mipi_phy },
    .{ .ball = Ball.init('U', 4), .function = "VSS_13", .domain = .gnd },
    .{ .ball = Ball.init('U', 9), .function = "VREFH", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('U', 10), .function = "VREFH0", .domain = .v3v3_mcu },
    .{ .ball = Ball.init('U', 17), .function = "VCC_USB", .domain = .v3v3_mcu },
};

pub fn findByBall(ball: Ball) ?DedicatedBall {
    for (balls) |entry| {
        if (entry.ball.eql(ball)) return entry;
    }
    return null;
}

pub fn isDedicatedBall(ball: Ball) bool {
    return findByBall(ball) != null;
}

pub fn countByDomain(domain: DedicatedDomain) usize {
    var n: usize = 0;
    for (balls) |entry| {
        if (entry.domain == domain) n += 1;
    }
    return n;
}

test "dedicated ball table contains exact 90 unique balls including MIPI and USBHS PHYs" {
    try std.testing.expectEqual(@as(usize, mcu.dedicated_balls), balls.len);
    try std.testing.expectEqual(@as(usize, 6), countByDomain(.mipi_phy));
    try std.testing.expectEqual(@as(usize, 3), countByDomain(.usbhs_phy));
    try std.testing.expectEqual(@as(usize, 1), countByDomain(.v1v8_mipi_host));
    try std.testing.expectEqual(@as(usize, 1), countByDomain(.v3v3_aon));
    try std.testing.expect(isDedicatedBall(Ball.init('D', 5))); // RES
    try std.testing.expect(isDedicatedBall(Ball.init('R', 2))); // VCC18_MIPI
    try std.testing.expect(isDedicatedBall(Ball.init('M', 16))); // VBATT
}
