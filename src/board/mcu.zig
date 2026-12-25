//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Renesas RA8P1 (`R7KA8P1KFLCAC#UC0`, BGA289 12x12 mm) MCU identity,
//! package coordinate types, port identifiers, and voltage domains.
//! Derived read-only from `bsikar/ra8-hardware` `specs/ra8p1_pinmux.json` (v1.1.0).

const std = @import("std");

pub const part_number: []const u8 = "R7KA8P1KFLCAC#UC0";
pub const package_name: []const u8 = "PLBG0289JA-A (P-LFBGA289-12x12-0.65)";
pub const spec_schema_version: []const u8 = "1.1.0";
pub const spec_issue: []const u8 = "RA8HW-78";
pub const spec_updated_date: []const u8 = "2026-12-18";

pub const total_balls: usize = 289;
pub const port_balls: usize = 199;
pub const dedicated_balls: usize = 90;

/// Valid BGA289 rows (17 rows: A..U omitting I, O, Q, S).
pub const bga_rows: [17]u8 = .{
    'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'J', 'K', 'L', 'M', 'N', 'P', 'R', 'T', 'U',
};

pub const bga_cols: u8 = 17;

/// Physical BGA289 ball coordinate (row letter A..U excluding I/O/Q/S, column 1..17).
pub const Ball = struct {
    row: u8,
    col: u8,

    pub fn init(row: u8, col: u8) Ball {
        return .{ .row = row, .col = col };
    }

    pub fn isValid(self: Ball) bool {
        if (self.col < 1 or self.col > bga_cols) return false;
        for (bga_rows) |r| {
            if (r == self.row) return true;
        }
        return false;
    }

    /// Unique dense index in `0..288` for O(1) duplicate and overlap checks.
    pub fn denseIndex(self: Ball) ?u16 {
        if (self.col < 1 or self.col > bga_cols) return null;
        for (bga_rows, 0..) |r, idx| {
            if (r == self.row) {
                return @as(u16, @intCast(idx)) * bga_cols + @as(u16, self.col - 1);
            }
        }
        return null;
    }

    pub fn eql(a: Ball, b: Ball) bool {
        return a.row == b.row and a.col == b.col;
    }
};

/// RA8P1 GPIO port identifier (`P000..P915`, `PA00..PA15`, `PB00..PB07`, `PC00..PC15`, `PD00..PD07`).
pub const PortId = struct {
    /// Port bank index: 0..9 for P0..P9, 10=PA, 11=PB, 12=PC, 13=PD.
    bank: u4,
    /// Pin index within bank: 0..15.
    pin: u4,

    pub fn init(bank: u4, pin: u4) PortId {
        return .{ .bank = bank, .pin = pin };
    }

    /// Canonical 16-bit RA8 HAL port/pin encoding `(bank << 8) | pin`.
    pub fn raw(self: PortId) u16 {
        return (@as(u16, self.bank) << 8) | @as(u16, self.pin);
    }

    /// Dense index in `0..223` (`bank * 16 + pin`).
    pub fn denseIndex(self: PortId) u8 {
        return @as(u8, self.bank) * 16 + @as(u8, self.pin);
    }

    pub fn isValid(self: PortId) bool {
        return self.bank <= 0xD;
    }

    pub fn eql(a: PortId, b: PortId) bool {
        return a.bank == b.bank and a.pin == b.pin;
    }
};

/// On-chip RA8P1 power supply domains (`specs/ra8p1_pinmux.json` `voltage_domains`).
pub const IoDomain = enum(u8) {
    /// `+3V3_MCU`: 3.30 V nominal (3.20..3.40 V). Both VCC and VCC2 MUST stay
    /// >= 3.00 V for 16-bit SDRAM (IS42S16320F-6BLI; RA8P1 Datasheet Table 2.2/2.4).
    v3v3_mcu,
    /// `+1V8_MIPI_HOST`: 1.80 V nominal (1.75..1.85 V), ball R2 (`VCC18_MIPI`),
    /// sourced from LT3042IMSE#PBF gated by `CAM_PWR_EN`.
    v1v8_mipi_host,
    /// `+3V3_AON`: 3.30 V nominal (3.20..3.40 V), ball M16 (`VBATT`),
    /// preserves RTC and `SOMCR.SODRV` across main rail power-off.
    v3v3_aon,
};

pub const VoltageSpec = struct {
    domain: IoDomain,
    name: []const u8,
    nominal_mv: u16,
    min_mv: u16,
    max_mv: u16,
    /// Minimum required voltage for 16-bit SDRAM operation where applicable.
    sdram_min_mv: ?u16 = null,
};

pub const voltage_domains: [3]VoltageSpec = .{
    .{
        .domain = .v3v3_mcu,
        .name = "+3V3_MCU",
        .nominal_mv = 3300,
        .min_mv = 3200,
        .max_mv = 3400,
        .sdram_min_mv = 3000,
    },
    .{
        .domain = .v1v8_mipi_host,
        .name = "+1V8_MIPI_HOST",
        .nominal_mv = 1800,
        .min_mv = 1750,
        .max_mv = 1850,
    },
    .{
        .domain = .v3v3_aon,
        .name = "+3V3_AON",
        .nominal_mv = 3300,
        .min_mv = 3200,
        .max_mv = 3400,
    },
};

comptime {
    for (voltage_domains, 0..) |spec, idx| {
        if (@backingInt(spec.domain) != idx) @compileError("mcu.voltage_domains order must match IoDomain enum");
    }
}

pub fn voltageSpec(domain: IoDomain) VoltageSpec {
    return switch (domain) {
        .v3v3_mcu => voltage_domains[0],
        .v1v8_mipi_host => voltage_domains[1],
        .v3v3_aon => voltage_domains[2],
    };
}

/// External signal voltage / isolation class on the board side of a port ball.
pub const ExternalDomain = enum(u8) {
    v3v3,
    /// 1.8 V external peripheral behind `Ioff`-rated level translator (`PCA9306` / `SN74AXC1T45`).
    v1v8_translated,
    /// 3.3 V power-gated external peripheral behind `Ioff`-rated buffer (`SN74AXC8T245`).
    v3v3_isolated_ioff,
    unused,
};

/// Dedicated (non-GPIO) ball electrical domain class.
pub const DedicatedDomain = enum(u8) {
    v3v3_mcu,
    v1v8_mipi_host,
    v3v3_aon,
    gnd,
    core_cap,
    dcdc_ind,
    mipi_phy,
    usbhs_phy,
};

test "bga289 ball grid covers 17x17 = 289 unique coordinates" {
    var seen: [total_balls]bool = @splat(false);
    for (bga_rows) |r| {
        var c: u8 = 1;
        while (c <= bga_cols) : (c += 1) {
            const b = Ball.init(r, c);
            try std.testing.expect(b.isValid());
            const idx = b.denseIndex() orelse return error.TestUnexpectedResult;
            try std.testing.expect(!seen[idx]);
            seen[idx] = true;
        }
    }
    for (seen) |v| try std.testing.expect(v);
    try std.testing.expect(!Ball.init('I', 1).isValid());
    try std.testing.expect(!Ball.init('O', 5).isValid());
    try std.testing.expect(!Ball.init('Q', 5).isValid());
    try std.testing.expect(!Ball.init('S', 5).isValid());
    try std.testing.expect(!Ball.init('A', 0).isValid());
    try std.testing.expect(!Ball.init('A', 18).isValid());
}

test "voltage domains satisfy min <= nominal <= max and SDRAM >= 3.0V rule" {
    for (voltage_domains) |v| {
        try std.testing.expect(v.min_mv <= v.nominal_mv);
        try std.testing.expect(v.nominal_mv <= v.max_mv);
    }
    const mcu_rail = voltageSpec(.v3v3_mcu);
    const sdram_min = mcu_rail.sdram_min_mv orelse return error.TestUnexpectedResult;
    try std.testing.expect(mcu_rail.min_mv >= sdram_min);
    for ([_]IoDomain{ .v3v3_mcu, .v1v8_mipi_host, .v3v3_aon }) |dom| {
        try std.testing.expectEqual(dom, voltageSpec(dom).domain);
    }
}
