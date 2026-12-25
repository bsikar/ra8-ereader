//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Complete clock tree for the RA8P1 ereader board.
//! Derived read-only from `bsikar/ra8-hardware` `specs/ra8p1_pinmux.json` (v1.1.0).

const std = @import("std");
const mcu = @import("mcu.zig");

pub const Ball = mcu.Ball;
pub const PortId = mcu.PortId;

/// Main 24.000 MHz crystal oscillator (`Y1`, Murata `XRCGB24M000F3M19R0`).
pub const main_osc = struct {
    pub const part_number: []const u8 = "Murata XRCGB24M000F3M19R0";
    pub const cap_part_number: []const u8 = "TDK C1005NP01H080D050BA";
    pub const frequency_hz: u32 = 24_000_000;
    pub const extal_port: PortId = PortId.init(0x2, 12); // P212 / K17
    pub const extal_ball: Ball = Ball.init('K', 17);
    pub const xtal_port: PortId = PortId.init(0x2, 13); // P213 / K16
    pub const xtal_ball: Ball = Ball.init('K', 16);
    pub const load_capacitance_pf_x10: u16 = 60;
    pub const external_cap_pf_x10: u16 = 80;
    pub const stray_capacitance_pf_x10: u16 = 20;
    pub const esr_max_ohm: u16 = 100;
    pub const drive_max_uw: u16 = 300;

    pub fn effectiveLoadPfX10() u16 {
        return (external_cap_pf_x10 / 2) + stray_capacitance_pf_x10;
    }
};

/// 32.768 kHz RTC sub-oscillator (`Y2`, Abracon `ABS07-LR-32.768KHZ-6-1-T`).
pub const sub_osc = struct {
    pub const part_number: []const u8 = "Abracon ABS07-LR-32.768KHZ-6-1-T";
    pub const cap_part_number: []const u8 = "TDK C1005NP01H040C050BA";
    pub const frequency_hz: u32 = 32_768;
    pub const xcin_port: PortId = PortId.init(0x2, 15); // P215 / L17
    pub const xcin_ball: Ball = Ball.init('L', 17);
    pub const xcout_port: PortId = PortId.init(0x2, 14); // P214 / L16
    pub const xcout_ball: Ball = Ball.init('L', 16);
    pub const domain: mcu.IoDomain = .v3v3_aon;
    pub const vbatt_ball: Ball = Ball.init('M', 16);
    pub const load_capacitance_pf_x10: u16 = 60;
    pub const external_cap_pf_x10: u16 = 40;
    pub const stray_capacitance_pf_x10: u16 = 40;
    pub const somcr_sodrv: u2 = 0b10;

    pub fn effectiveLoadPfX10() u16 {
        return (external_cap_pf_x10 / 2) + stray_capacitance_pf_x10;
    }
};

/// Dedicated 24.000 MHz crystal for the Microchip `USB2512B-AEZG` 2-port HS hub.
pub const usb_hub_osc = struct {
    pub const consumer: []const u8 = "USB2512B-AEZG";
    pub const frequency_hz: u32 = 24_000_000;
    pub const supply_rail: []const u8 = "+3V3_USB";
    pub const mcu_clock_dependency: bool = false;
};

/// Dual ultra-low-phase-noise audio master clock bank (`+3V3_AUDIO_DIG`).
pub const audio_mclk = struct {
    pub const family_44k1_hz: u32 = 45_158_400;
    pub const family_48k_hz: u32 = 49_152_000;
    pub const supply_rail: []const u8 = "+3V3_AUDIO_DIG";
    pub const selector_port: PortId = PortId.init(0x7, 11); // P711 / N15
    pub const selector_ball: Ball = Ball.init('N', 15);
    pub const sel_44k1_level: bool = false;
    pub const sel_48k_level: bool = true;
    pub const ra8p1_ssi_max_bclk_hz: u32 = 12_500_000;
    pub const ra8p1_ssi_max_sample_rate_hz: u32 = 192_000;

    pub const Family = enum(u1) {
        family_44k1 = 0,
        family_48k = 1,
    };

    pub fn familyForSampleRate(sample_rate_hz: u32) ?Family {
        if (sample_rate_hz == 0) return null;
        if (sample_rate_hz % 44_100 == 0) return .family_44k1;
        if (sample_rate_hz % 48_000 == 0) return .family_48k;
        return null;
    }

    pub fn frequencyHz(family: Family) u32 {
        return switch (family) {
            .family_44k1 => family_44k1_hz,
            .family_48k => family_48k_hz,
        };
    }
};

/// Rear camera clock (onboard 24.000 MHz XVCLK on RPi Camera Module 3 / Sony IMX708).
pub const camera_clock = struct {
    pub const sensor: []const u8 = "Sony IMX708 (RPi Camera Module 3 SC1223)";
    pub const onboard_xvclk_hz: u32 = 24_000_000;
    pub const host_mclk_required: bool = false;
    pub const mipi_ddr_clock_hz: u32 = 336_000_000;
    pub const mipi_csi2_lanes: u8 = 2;
    pub const mipi_csi2_bitrate_mbps_per_lane: u16 = 672;
    pub const ra8p1_mipi_hs_rx_max_mbps_per_lane: u16 = 720;
};

/// On-chip RA8P1 bus clock limits & bringup lock status.
/// Exact PLL1/PLL2 divider registers are TBD pending silicon bringup (`tbds.zig`).
pub const ra8p1_limits = struct {
    pub const iic_fast_mode_hz: u32 = 400_000;
    pub const sdram_sdclk_port: PortId = PortId.init(0xA, 15);
    pub const ospi0_sclk_port: PortId = PortId.init(0x8, 8);
    pub const epd_ckh_port: PortId = PortId.init(0x5, 15);
    pub const pll_divider_table_locked: bool = false;
};

test "crystal load capacitance calculations match target 6.0 pF CL" {
    try std.testing.expectEqual(main_osc.load_capacitance_pf_x10, main_osc.effectiveLoadPfX10());
    try std.testing.expectEqual(sub_osc.load_capacitance_pf_x10, sub_osc.effectiveLoadPfX10());
}

test "audio clock bank selects 44.1 kHz and 48 kHz families cleanly" {
    try std.testing.expectEqual(@as(?audio_mclk.Family, .family_44k1), audio_mclk.familyForSampleRate(44_100));
    try std.testing.expectEqual(@as(?audio_mclk.Family, .family_44k1), audio_mclk.familyForSampleRate(176_400));
    try std.testing.expectEqual(@as(?audio_mclk.Family, .family_48k), audio_mclk.familyForSampleRate(48_000));
    try std.testing.expectEqual(@as(?audio_mclk.Family, .family_48k), audio_mclk.familyForSampleRate(192_000));
    try std.testing.expectEqual(@as(?audio_mclk.Family, null), audio_mclk.familyForSampleRate(0));
    try std.testing.expectEqual(@as(u32, 45_158_400), audio_mclk.frequencyHz(.family_44k1));
    try std.testing.expectEqual(@as(u32, 49_152_000), audio_mclk.frequencyHz(.family_48k));
    try std.testing.expect(192_000 * 64 <= audio_mclk.ra8p1_ssi_max_bclk_hz);
}

test "camera MIPI CSI-2 lane rate stays within RA8P1 HS-RX limit" {
    try std.testing.expect(!camera_clock.host_mclk_required);
    try std.testing.expect(camera_clock.mipi_csi2_bitrate_mbps_per_lane <= camera_clock.ra8p1_mipi_hs_rx_max_mbps_per_lane);
    try std.testing.expectEqual(@as(u32, 672_000_000), camera_clock.mipi_ddr_clock_hz * 2);
}
