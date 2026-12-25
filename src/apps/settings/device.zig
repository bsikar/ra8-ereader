//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Hardware-facing device settings and telemetry models for the Settings app:
//! Display refresh/frontlight, 2S battery health & BQ25798/MAX17261/TPS25751S
//! power/PD status, SD/NOR storage usage, and TMP1075 thermal telemetry.

const std = @import("std");

pub const RefreshPreference = enum(u8) {
    quality_gc16,
    balanced_gc4,
    fast_du,
    ultra_a2,

    pub fn label(self: RefreshPreference) []const u8 {
        return switch (self) {
            .quality_gc16 => "GC16 Crisp",
            .balanced_gc4 => "GC4 Balanced",
            .fast_du => "DU Fast",
            .ultra_a2 => "A2 Rapid",
        };
    }

    pub fn next(self: RefreshPreference) RefreshPreference {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

pub const DisplaySettings = struct {
    pub const min_gc16_cadence: u8 = 1;
    pub const max_gc16_cadence: u8 = 30;
    pub const min_sleep_s: u16 = 30;
    pub const max_sleep_s: u16 = 3600;

    refresh_pref: RefreshPreference = .quality_gc16,
    gc16_cadence_pages: u8 = 6,
    frontlight_warm_pct: u8 = 35,
    frontlight_cool_pct: u8 = 35,
    dark_mode: bool = false,
    sleep_timeout_s: u16 = 300,

    pub fn setWarmPct(self: *DisplaySettings, pct: u8) void {
        self.frontlight_warm_pct = @min(pct, 100);
    }

    pub fn setCoolPct(self: *DisplaySettings, pct: u8) void {
        self.frontlight_cool_pct = @min(pct, 100);
    }

    pub fn setGc16Cadence(self: *DisplaySettings, pages: u8) void {
        self.gc16_cadence_pages = std.math.clamp(pages, min_gc16_cadence, max_gc16_cadence);
    }

    pub fn setSleepTimeout(self: *DisplaySettings, seconds: u16) void {
        self.sleep_timeout_s = std.math.clamp(seconds, min_sleep_s, max_sleep_s);
    }
};

pub const ChargeState = enum(u8) {
    discharging,
    trickle,
    fast_charge,
    taper,
    full,
    fault,

    pub fn label(self: ChargeState) []const u8 {
        return switch (self) {
            .discharging => "Discharging",
            .trickle => "Trickle",
            .fast_charge => "Fast Charge",
            .taper => "CV Taper",
            .full => "Full",
            .fault => "Charger Fault",
        };
    }

    pub fn isCharging(self: ChargeState) bool {
        return self == .trickle or self == .fast_charge or self == .taper;
    }
};

pub const PdVoltage = enum(u8) {
    none,
    v5,
    v9,
    v12,
    v15,
    v20,

    pub fn volts(self: PdVoltage) u8 {
        return switch (self) {
            .none => 0,
            .v5 => 5,
            .v9 => 9,
            .v12 => 12,
            .v15 => 15,
            .v20 => 20,
        };
    }
};

pub const PowerStatus = struct {
    // 2S LiPo pack bounds (BQ25798 + MAX17261)
    pub const min_2s_mv: u16 = 6000;
    pub const max_2s_mv: u16 = 8400;

    soc_pct: u8 = 80,
    pack_mv: u16 = 7800,
    cell_delta_mv: u16 = 12,
    current_ma: i16 = -240,
    health_pct: u8 = 99,
    cycle_count: u16 = 14,
    time_to_empty_min: u16 = 720,
    charge_state: ChargeState = .discharging,
    charge_limit_80_pct: bool = false,
    pd_voltage: PdVoltage = .none,
    pd_watts: u16 = 0,
    desktop_amp_capable: bool = false,

    pub fn isLowBatteryWarning(self: *const PowerStatus) bool {
        return !self.charge_state.isCharging() and self.soc_pct <= 15;
    }

    pub fn isCriticalBattery(self: *const PowerStatus) bool {
        return !self.charge_state.isCharging() and self.soc_pct <= 8;
    }

    pub fn allowsOtaUpdate(self: *const PowerStatus) bool {
        if (self.charge_state == .fault) return false;
        return self.soc_pct >= 20 or self.charge_state.isCharging();
    }

    pub fn updateTelemetry(self: *PowerStatus, incoming: PowerStatus) void {
        const keep_limit = self.charge_limit_80_pct;
        self.* = incoming;
        self.charge_limit_80_pct = keep_limit;
        self.soc_pct = @min(self.soc_pct, 100);
        self.health_pct = @min(self.health_pct, 100);
        self.desktop_amp_capable = (self.pd_watts >= 20 and self.pd_voltage != .none);
    }
};

pub const StorageInfo = struct {
    sd_present: bool = true,
    sd_mounted: bool = true,
    sd_total_mib: u32 = 122_880,
    sd_books_mib: u32 = 4_200,
    sd_audio_mib: u32 = 42_500,
    sd_photos_mib: u32 = 640,
    sd_apps_mib: u32 = 128,
    sd_other_mib: u32 = 512,
    nor_total_mib: u32 = 64,
    nor_used_mib: u32 = 22,

    pub fn sdUsedMib(self: *const StorageInfo) u32 {
        const sum = @as(u64, self.sd_books_mib) + self.sd_audio_mib +
            self.sd_photos_mib + self.sd_apps_mib + self.sd_other_mib;
        return @intCast(@min(sum, self.sd_total_mib));
    }

    pub fn sdFreeMib(self: *const StorageInfo) u32 {
        if (!self.sd_mounted) return 0;
        const used = self.sdUsedMib();
        return self.sd_total_mib - used;
    }

    pub fn norFreeMib(self: *const StorageInfo) u32 {
        return self.nor_total_mib - @min(self.nor_used_mib, self.nor_total_mib);
    }

    pub fn safeEjectSd(self: *StorageInfo) bool {
        if (!self.sd_mounted) return false;
        self.sd_mounted = false;
        return true;
    }
};

pub const ThermalTier = enum(u8) {
    normal,
    warm_throttle,
    hot_disable_desktop_amp,
    critical_shutdown,

    pub fn label(self: ThermalTier) []const u8 {
        return switch (self) {
            .normal => "Normal",
            .warm_throttle => "Warm (Throttled)",
            .hot_disable_desktop_amp => "Hot (Desktop Amp Locked)",
            .critical_shutdown => "Critical (Shutdown Pending)",
        };
    }
};

pub const ThermalTelemetry = struct {
    board_temp_dc: i16 = 310,
    amp_temp_dc: i16 = 345,
    epd_pmic_temp_dc: i16 = 290,
    battery_temp_dc: i16 = 305,
    tier: ThermalTier = .normal,

    pub fn peakTempDc(self: *const ThermalTelemetry) i16 {
        return @max(@max(self.board_temp_dc, self.amp_temp_dc), @max(self.epd_pmic_temp_dc, self.battery_temp_dc));
    }

    pub fn formatTempC(temp_dc: i16, out: []u8) []const u8 {
        const neg = temp_dc < 0;
        const abs_dc: u16 = @abs(temp_dc);
        const whole = abs_dc / 10;
        const frac = abs_dc % 10;
        if (neg) {
            return std.fmt.bufPrint(out, "-{d}.{d} C", .{ whole, frac }) catch out[0..0];
        }
        return std.fmt.bufPrint(out, "{d}.{d} C", .{ whole, frac }) catch out[0..0];
    }
};

test "display, 2S power/PD health, SD/NOR storage math, and thermal formatting" {
    var disp = DisplaySettings{};
    disp.setWarmPct(150);
    try std.testing.expectEqual(@as(u8, 100), disp.frontlight_warm_pct);
    disp.setGc16Cadence(0);
    try std.testing.expectEqual(DisplaySettings.min_gc16_cadence, disp.gc16_cadence_pages);

    var pwr = PowerStatus{};
    pwr.charge_limit_80_pct = true;
    pwr.updateTelemetry(.{
        .soc_pct = 12,
        .pack_mv = 7100,
        .charge_state = .discharging,
        .pd_voltage = .none,
        .pd_watts = 0,
    });
    try std.testing.expect(pwr.charge_limit_80_pct);
    try std.testing.expect(pwr.isLowBatteryWarning());
    try std.testing.expect(!pwr.allowsOtaUpdate());
    try std.testing.expect(!pwr.desktop_amp_capable);

    pwr.updateTelemetry(.{
        .soc_pct = 12,
        .pack_mv = 7400,
        .charge_state = .fast_charge,
        .pd_voltage = .v15,
        .pd_watts = 30,
    });
    try std.testing.expect(pwr.allowsOtaUpdate());
    try std.testing.expect(pwr.desktop_amp_capable);

    var st = StorageInfo{};
    try std.testing.expectEqual(@as(u32, 47_980), st.sdUsedMib());
    try std.testing.expectEqual(@as(u32, 74_900), st.sdFreeMib());
    try std.testing.expectEqual(@as(u32, 42), st.norFreeMib());
    try std.testing.expect(st.safeEjectSd());
    try std.testing.expectEqual(@as(u32, 0), st.sdFreeMib());

    const th = ThermalTelemetry{ .amp_temp_dc = 582 };
    var tbuf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("58.2 C", ThermalTelemetry.formatTempC(th.peakTempDc(), &tbuf));
}

test "device boundary hardening: charger fault blocks OTA and formatTempC handles minInt(i16)" {
    const fault_pwr = PowerStatus{
        .soc_pct = 95,
        .charge_state = .fault,
    };
    try std.testing.expect(!fault_pwr.allowsOtaUpdate());

    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("-3276.8 C", ThermalTelemetry.formatTempC(std.math.minInt(i16), &buf));
    try std.testing.expectEqualStrings("3276.7 C", ThermalTelemetry.formatTempC(std.math.maxInt(i16), &buf));
    try std.testing.expectEqualStrings("-0.5 C", ThermalTelemetry.formatTempC(-5, &buf));
    try std.testing.expectEqualStrings("", ThermalTelemetry.formatTempC(std.math.minInt(i16), buf[0..3]));
}
