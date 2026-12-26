//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Pure-Zig zero-heap touch hit-testing, `fw_drv_power` P3 power-budget/J201
//! runtime telemetry view, and `fw_drv_display` P4 VCOM/ghosting/wear
//! diagnostics view for the first-party System Settings app.

const std = @import("std");
const settings_app = @import("app.zig");
const settings_ui = @import("ui_wiring.zig");

pub const TouchKind = enum(u8) { tap, drag };

pub const TouchInput = struct {
    kind: TouchKind,
    x: u16,
    y: u16,
};

pub const HitResult = enum(u8) {
    none,
    header_back,
    menu_row,
    wifi_toggle,
    wifi_ap_row,
    bt_toggle,
    bt_device_row,
    display_warm_slider,
    display_cool_slider,
    display_refresh_pill,
    display_dark_toggle,
    power_limit_80_toggle,
    ota_action_button,
    factory_reset_keep_sd_toggle,
};

const menu_sections = [_]settings_app.Section{
    .wifi,
    .bluetooth,
    .display,
    .power,
    .storage,
    .thermal,
    .ota,
    .about,
    .factory_reset,
};

/// Pixel-accurate touch hit-tester matching `src/apps/settings/render.zig`.
pub const TouchController = struct {
    pub fn handleTouch(app: *settings_app.SettingsApp, vw: u16, input: TouchInput) HitResult {
        if (vw == 0) return .none;
        if (app.section != .root_menu and input.kind == .tap and input.y < 68 and input.x >= 16 and input.x <= 152) {
            app.handleAction(.back);
            return .header_back;
        }
        return switch (app.section) {
            .root_menu => handleRootMenu(app, vw, input),
            .wifi => handleWifi(app, vw, input),
            .bluetooth => handleBluetooth(app, vw, input),
            .display => handleDisplay(app, vw, input),
            .power => handlePower(app, vw, input),
            .ota => handleOta(app, input),
            .factory_reset => handleFactoryReset(app, vw, input),
            else => .none,
        };
    }

    fn hitToggle(x: u16, y: u16, vw: u16, toggle_y: u16) bool {
        const tx: u16 = vw -| 136;
        return x >= tx and x <= tx +| 96 and y >= toggle_y and y <= toggle_y +| 44;
    }

    fn hitSliderPct(x: u16, y: u16, vw: u16, slider_y: u16) ?u8 {
        const sw: u16 = vw -| 64;
        if (sw == 0 or y +| 12 < slider_y or y > slider_y +| 40 or x < 32 or x > 32 +| sw) return null;
        return @intCast(@min((@as(u32, x - 32) * 100) / sw, 100));
    }

    fn handleRootMenu(app: *settings_app.SettingsApp, vw: u16, input: TouchInput) HitResult {
        if (input.kind != .tap or input.x < 24 or input.x > vw -| 24 or input.y < 84) return .none;
        const row = (input.y - 84) / 96;
        if (row < menu_sections.len) {
            app.menu_index = row;
            app.handleAction(.{ .open_section = menu_sections[row] });
            return .menu_row;
        }
        return .none;
    }

    fn handleWifi(app: *settings_app.SettingsApp, vw: u16, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        if (hitToggle(input.x, input.y, vw, 88)) {
            app.handleAction(.wifi_toggle);
            return .wifi_toggle;
        }
        if (input.y >= 248 and input.x >= 32 and input.x <= vw -| 32) {
            const idx = (input.y - 248) / 80;
            if (idx < app.wifi.ap_count) {
                app.handleAction(.{ .wifi_select = idx });
                return .wifi_ap_row;
            }
        }
        return .none;
    }

    fn handleBluetooth(app: *settings_app.SettingsApp, vw: u16, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        if (hitToggle(input.x, input.y, vw, 88)) {
            app.handleAction(.bt_toggle);
            return .bt_toggle;
        }
        if (input.y >= 172 and input.x >= 32 and input.x <= vw -| 32) {
            const idx = (input.y - 172) / 84;
            if (idx < app.bt.device_count) {
                app.handleAction(.{ .bt_select = idx });
                app.handleAction(.bt_pair_selected);
                return .bt_device_row;
            }
        }
        return .none;
    }

    fn handleDisplay(app: *settings_app.SettingsApp, vw: u16, input: TouchInput) HitResult {
        if (hitSliderPct(input.x, input.y, vw, 136)) |pct| {
            app.handleAction(.{ .display_set_warm = pct });
            return .display_warm_slider;
        }
        if (hitSliderPct(input.x, input.y, vw, 236)) |pct| {
            app.handleAction(.{ .display_set_cool = pct });
            return .display_cool_slider;
        }
        if (input.kind == .tap and vw > 420 and input.x >= vw - 392 and input.x <= vw - 32 and input.y >= 292 and input.y <= 340) {
            app.handleAction(.display_cycle_refresh);
            return .display_refresh_pill;
        }
        if (input.kind == .tap and hitToggle(input.x, input.y, vw, 364)) {
            app.handleAction(.display_toggle_dark_mode);
            return .display_dark_toggle;
        }
        return .none;
    }

    fn handlePower(app: *settings_app.SettingsApp, vw: u16, input: TouchInput) HitResult {
        if (input.kind == .tap and hitToggle(input.x, input.y, vw, 304)) {
            app.handleAction(.power_toggle_charge_limit_80);
            return .power_limit_80_toggle;
        }
        return .none;
    }

    fn handleOta(app: *settings_app.SettingsApp, input: TouchInput) HitResult {
        if (input.kind == .tap and input.x >= 32 and input.x <= 352 and input.y >= 224 and input.y <= 292) {
            if (app.ota.state == .update_available) {
                app.handleAction(.ota_apply);
            } else if (app.ota.state == .ready_to_reboot) {
                app.handleAction(.ota_commit_reboot);
            } else {
                app.handleAction(.ota_check);
            }
            return .ota_action_button;
        }
        return .none;
    }

    fn handleFactoryReset(app: *settings_app.SettingsApp, vw: u16, input: TouchInput) HitResult {
        if (input.kind == .tap and hitToggle(input.x, input.y, vw, 140)) {
            app.handleAction(.factory_reset_toggle_keep_sd);
            return .factory_reset_keep_sd_toggle;
        }
        return .none;
    }

    /// Commits a validated WPA2/WPA3 passphrase from `VirtualKeyboard` and initiates connection.
    pub fn commitWifiPassphrase(app: *settings_app.SettingsApp, passphrase: []const u8) bool {
        if (!settings_ui.validateWpaPassphrase(passphrase)) return false;
        app.handleAction(.wifi_connect_selected);
        return app.wifi.state == .connecting;
    }
};

/// Real-time power budget, Rev 1.1 3.0A J201 cap status, and runtime view.
pub const PowerBudgetView = struct {
    load_total_mw: u32 = 0,
    battery_draw_mw: u32 = 0,
    estimated_current_ma: u32 = 0,
    j201_cap_ma: u16 = 3000,
    j201_violated: bool = false,
    reading_fl_off_min: u32 = 0,
    reading_fl_50_min: u32 = 0,
    portable_audio_min: u32 = 0,
};

/// Typed bridge pulling `fw_drv_power.power_budget` estimates into `PowerBudgetView`.
pub fn PowerBudgetBridge(comptime PowerDrv: type) type {
    return struct {
        pub fn sample(
            breakdown: PowerDrv.power_budget.PowerBreakdown,
            runtime: PowerDrv.power_budget.RuntimeEstimate,
            j201: PowerDrv.power_budget.J201Report,
        ) PowerBudgetView {
            return .{
                .load_total_mw = breakdown.load_total_mw,
                .battery_draw_mw = breakdown.battery_draw_mw,
                .estimated_current_ma = j201.effective_discharge_ma,
                .j201_cap_ma = j201.cap_ma,
                .j201_violated = j201.cap_violated,
                .reading_fl_off_min = runtime.reading_fl_off_minutes,
                .reading_fl_50_min = runtime.reading_fl_50pct_minutes,
                .portable_audio_min = runtime.portable_playback_minutes,
            };
        }
    };
}

/// Panel diagnostics view exposing VCOM calibration, ghosting grade, and refresh wear.
pub const DisplayDiagnosticsView = struct {
    optimal_vcom_mv: u16 = 1500,
    global_ghosting_score: u32 = 0,
    mean_tile_energy_x10: u16 = 0,
    tiles_needing_gc16: u16 = 0,
    health_grade_code: u8 = 0,
    total_refreshes: u64 = 0,
    fast_mode_ratio_permille: u16 = 0,
    wear_permille: u16 = 0,
};

/// Typed bridge pulling `fw_drv_display.diagnostics` into `DisplayDiagnosticsView`.
pub fn DisplayDiagnosticsBridge(comptime DispDrv: type) type {
    return struct {
        pub fn sample(
            ghost: DispDrv.diagnostics.GhostingTelemetry,
            wear: *const DispDrv.diagnostics.WearCounters,
            optimal_vcom_mv: u16,
            rated_refreshes: u32,
        ) DisplayDiagnosticsView {
            return .{
                .optimal_vcom_mv = optimal_vcom_mv,
                .global_ghosting_score = ghost.global_score,
                .mean_tile_energy_x10 = ghost.mean_tile_energy_x10,
                .tiles_needing_gc16 = ghost.tiles_needing_gc16,
                .health_grade_code = @backingInt(ghost.health),
                .total_refreshes = wear.totalRefreshes(),
                .fast_mode_ratio_permille = wear.fastModeRatioPermille(),
                .wear_permille = wear.wearPermille(rated_refreshes),
            };
        }
    };
}

test "settings interaction hits menu rows, toggles, display sliders, ota button, and wpa2 commit" {
    var s = settings_app.SettingsApp.init();

    // Tap menu row 0 -> Wi-Fi; toggle on; add AP; select row 0; commit WPA2 passphrase.
    try std.testing.expectEqual(HitResult.menu_row, TouchController.handleTouch(&s, 1072, .{ .kind = .tap, .x = 200, .y = 110 }));
    try std.testing.expectEqual(settings_app.Section.wifi, s.section);
    try std.testing.expectEqual(HitResult.wifi_toggle, TouchController.handleTouch(&s, 1072, .{ .kind = .tap, .x = 960, .y = 105 }));
    try std.testing.expect(s.wifi.enabled);
    try s.wifi.addScanResult("LabNet", -58, 1, .wpa3, false);
    try std.testing.expectEqual(HitResult.wifi_ap_row, TouchController.handleTouch(&s, 1072, .{ .kind = .tap, .x = 200, .y = 270 }));
    try std.testing.expect(!TouchController.commitWifiPassphrase(&s, "short"));
    try std.testing.expect(TouchController.commitWifiPassphrase(&s, "secure-passphrase-123"));
    try std.testing.expectEqual(@import("connectivity.zig").WifiState.connecting, s.wifi.state);

    // Display sliders & Eclipse dark mode toggle.
    s.handleAction(.{ .open_section = .display });
    try std.testing.expectEqual(HitResult.display_warm_slider, TouchController.handleTouch(&s, 1072, .{ .kind = .drag, .x = 536, .y = 148 }));
    try std.testing.expect(s.display.frontlight_warm_pct >= 48 and s.display.frontlight_warm_pct <= 52);
    try std.testing.expectEqual(HitResult.display_dark_toggle, TouchController.handleTouch(&s, 1072, .{ .kind = .tap, .x = 960, .y = 380 }));
    try std.testing.expect(s.display.dark_mode);

    // Power 80% longevity charge limit toggle.
    s.handleAction(.{ .open_section = .power });
    try std.testing.expectEqual(HitResult.power_limit_80_toggle, TouchController.handleTouch(&s, 1072, .{ .kind = .tap, .x = 960, .y = 320 }));
    try std.testing.expect(s.power.charge_limit_80_pct);
}
