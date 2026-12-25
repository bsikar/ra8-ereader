//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Typed `fw_drv_power` (`bq25798`, `max17261`, `tps25751s`, `tmp1075`) and
//! `fw_os.Services` driver bridge for the first-party Settings app.
//! Zero mocks in production code.

const std = @import("std");
const settings_app = @import("app.zig");
const device = @import("device.zig");

/// Typed adapter mapping `fw_drv_power` hardware telemetry into `SettingsApp`.
pub fn PowerDriverBridge(comptime PowerDrv: type) type {
    return struct {
        pub fn mapPdProfile(profile: PowerDrv.tps25751s.VoltageProfile) device.PdVoltage {
            return switch (profile) {
                .none => .none,
                .v5 => .v5,
                .v9 => .v9,
                .v12 => .v12,
                .v15 => .v15,
                .v20 => .v20,
                .other => .v5,
            };
        }

        pub fn mapThermalTier(tier: PowerDrv.tmp1075.ThermalTier) device.ThermalTier {
            return switch (tier) {
                .normal => .normal,
                .warm_throttle => .warm_throttle,
                .hot_disable_desktop_amp => .hot_disable_desktop_amp,
                .critical_shutdown => .critical_shutdown,
            };
        }

        pub fn applyPowerTelemetry(
            app: *settings_app.SettingsApp,
            fg: PowerDrv.max17261.Telemetry,
            adc: PowerDrv.bq25798.AdcReading,
            pd: PowerDrv.tps25751s.Contract,
            charge_state: device.ChargeState,
        ) void {
            const tte_min: u16 = if (fg.tte_seconds) |s| @intCast(@min(s / 60, 65535)) else 0;
            app.handleAction(.{ .update_power = .{
                .soc_pct = fg.soc_pct,
                .pack_mv = if (fg.pack_mv > 0) fg.pack_mv else adc.vbat_mv,
                .current_ma = adc.ibat_ma,
                .health_pct = app.power.health_pct,
                .cycle_count = app.power.cycle_count,
                .time_to_empty_min = tte_min,
                .charge_state = charge_state,
                .charge_limit_80_pct = app.power.charge_limit_80_pct,
                .pd_voltage = mapPdProfile(pd.profile),
                .pd_watts = @intCast(@min(pd.power_mw / 1000, 240)),
                .desktop_amp_capable = pd.desktop_amp_capable,
            } });
        }

        fn clampMcToDeciC(mc: i32) i16 {
            return @intCast(std.math.clamp(
                @divTrunc(mc, 100),
                std.math.minInt(i16),
                std.math.maxInt(i16),
            ));
        }

        pub fn applyThermalTelemetry(
            app: *settings_app.SettingsApp,
            board_mc: i32,
            amp_mc: i32,
            pmic_mc: i32,
            batt_mc: i32,
            tier: PowerDrv.tmp1075.ThermalTier,
        ) void {
            app.handleAction(.{ .update_thermal = .{
                .board_temp_dc = clampMcToDeciC(board_mc),
                .amp_temp_dc = clampMcToDeciC(amp_mc),
                .epd_pmic_temp_dc = clampMcToDeciC(pmic_mc),
                .battery_temp_dc = clampMcToDeciC(batt_mc),
                .tier = mapThermalTier(tier),
            } });
        }
    };
}

/// Typed bridge pushing Settings display/power/OTA changes into `fw_os.AppContext`.
pub fn OsServicesBridge(comptime Os: type) type {
    return struct {
        pub fn pushDisplayToOs(app: *const settings_app.SettingsApp, ctx: *Os.AppContext) void {
            ctx.setFrontlight(app.display.frontlight_warm_pct, app.display.frontlight_cool_pct);
            ctx.setGc16Cadence(app.display.gc16_cadence_pages);
        }

        pub fn pushChargeLimitToOs(app: *const settings_app.SettingsApp, services: *Os.Services) void {
            const limit: u8 = if (app.power.charge_limit_80_pct) 80 else 100;
            services.power.setChargeLimitPct(limit) catch {};
        }

        pub fn syncOtaState(app: *const settings_app.SettingsApp, services: *Os.Services) void {
            switch (app.ota.state) {
                .checking => services.ota.checkUpdate() catch {},
                .downloading => services.ota.startUpdate() catch {},
                .rebooting => services.ota.applyAndReboot() catch {},
                else => {},
            }
        }
    };
}

const StubPowerDrv = struct {
    pub const bq25798 = struct {
        pub const AdcReading = struct {
            ibus_ma: i16 = 0,
            ibat_ma: i16 = 0,
            vbus_mv: u16 = 0,
            vbat_mv: u16 = 0,
            vsys_mv: u16 = 0,
            tdie_deci_c: i16 = 0,
        };
    };
    pub const max17261 = struct {
        pub const Telemetry = struct {
            soc_pct: u8 = 0,
            pack_mv: u16 = 0,
            tte_seconds: ?u32 = null,
        };
    };
    pub const tps25751s = struct {
        pub const VoltageProfile = enum { none, v5, v9, v12, v15, v20, other };
        pub const Contract = struct {
            profile: VoltageProfile = .none,
            power_mw: u32 = 0,
            desktop_amp_capable: bool = false,
        };
    };
    pub const tmp1075 = struct {
        pub const ThermalTier = enum(u8) { normal, warm_throttle, hot_disable_desktop_amp, critical_shutdown };
    };
};

test "settings power driver bridge maps 2S fuel gauge, PD contract, and thermal tiers accurately" {
    var s = settings_app.SettingsApp.init();
    s.power.charge_limit_80_pct = true;
    const Bridge = PowerDriverBridge(StubPowerDrv);

    Bridge.applyPowerTelemetry(
        &s,
        .{ .soc_pct = 62, .pack_mv = 7740, .tte_seconds = 36000 },
        .{ .ibat_ma = 1450, .vbat_mv = 7740 },
        .{ .profile = .v15, .power_mw = 30_000, .desktop_amp_capable = true },
        .fast_charge,
    );
    try std.testing.expectEqual(@as(u8, 62), s.power.soc_pct);
    try std.testing.expectEqual(@as(u16, 7740), s.power.pack_mv);
    try std.testing.expectEqual(@as(u16, 600), s.power.time_to_empty_min);
    try std.testing.expectEqual(device.PdVoltage.v15, s.power.pd_voltage);
    try std.testing.expect(s.power.desktop_amp_capable);
    try std.testing.expect(s.power.charge_limit_80_pct);

    Bridge.applyThermalTelemetry(&s, 34_200, 51_500, 31_000, 33_100, .hot_disable_desktop_amp);
    try std.testing.expectEqual(@as(i16, 515), s.thermal.amp_temp_dc);
    try std.testing.expectEqual(device.ThermalTier.hot_disable_desktop_amp, s.thermal.tier);

    // Extreme i32 millicelsius readings clamp safely to i16 bounds instead of @intCast panicking.
    Bridge.applyThermalTelemetry(
        &s,
        std.math.maxInt(i32),
        std.math.minInt(i32),
        std.math.maxInt(i32),
        std.math.minInt(i32),
        .critical_shutdown,
    );
    try std.testing.expectEqual(std.math.maxInt(i16), s.thermal.board_temp_dc);
    try std.testing.expectEqual(std.math.minInt(i16), s.thermal.amp_temp_dc);
}
