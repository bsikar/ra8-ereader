//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! First-party System Settings application controller unifying Wi-Fi,
//! Bluetooth, Display/Frontlight, Power/2S Battery/PD, Storage, Thermal,
//! About/Versions, fw_ota Update, and Factory Reset screens.

const std = @import("std");
const connectivity = @import("connectivity.zig");
const device = @import("device.zig");
const system = @import("system.zig");

pub const Section = enum(u8) {
    root_menu,
    wifi,
    bluetooth,
    display,
    power,
    storage,
    thermal,
    ota,
    about,
    factory_reset,

    pub fn title(self: Section) []const u8 {
        return switch (self) {
            .root_menu => "Settings",
            .wifi => "Wi-Fi (ESP32-C6)",
            .bluetooth => "Bluetooth (FSC-BT1058)",
            .display => "Display & Frontlight",
            .power => "Power & 2S Battery",
            .storage => "Storage (SD & NOR)",
            .thermal => "Thermal Telemetry",
            .ota => "System Update (OTA)",
            .about => "About Device",
            .factory_reset => "Factory Reset",
        };
    }
};

pub const RefreshHint = enum(u8) {
    none,
    fast_du,
    quality_gc16,
};

pub const Action = union(enum) {
    open_section: Section,
    back,
    wifi_toggle,
    wifi_scan,
    wifi_select: usize,
    wifi_connect_selected,
    wifi_disconnect,
    wifi_forget_selected,
    bt_toggle,
    bt_toggle_discover,
    bt_select: usize,
    bt_pair_selected,
    bt_unpair_selected,
    display_cycle_refresh,
    display_set_warm: u8,
    display_set_cool: u8,
    display_set_gc16_cadence: u8,
    display_toggle_dark_mode,
    power_toggle_charge_limit_80,
    storage_safe_eject_sd,
    ota_check,
    ota_apply,
    ota_commit_reboot,
    factory_reset_begin,
    factory_reset_toggle_keep_sd,
    factory_reset_advance,
    factory_reset_confirm,
    factory_reset_cancel,
    update_power: device.PowerStatus,
    update_thermal: device.ThermalTelemetry,
    update_storage: device.StorageInfo,
};

pub const SettingsApp = struct {
    pub const app_id: []const u8 = "settings";
    pub const app_title: []const u8 = "Settings";

    section: Section = .root_menu,
    menu_index: usize = 0,
    wifi: connectivity.WifiSettings = connectivity.WifiSettings.init(),
    bt: connectivity.BluetoothSettings = connectivity.BluetoothSettings.init(),
    display: device.DisplaySettings = .{},
    power: device.PowerStatus = .{},
    storage: device.StorageInfo = .{},
    thermal: device.ThermalTelemetry = .{},
    about: system.AboutInfo = .{},
    ota: system.OtaController = system.OtaController.init(),
    reset: system.FactoryResetController = system.FactoryResetController.init(),
    dirty_refresh: RefreshHint = .quality_gc16,

    pub fn init() SettingsApp {
        return .{};
    }

    pub fn handleAction(self: *SettingsApp, action: Action) void {
        switch (action) {
            .open_section => |sec| {
                self.section = sec;
                if (sec != .factory_reset) {
                    self.reset.cancel();
                }
                self.dirty_refresh = .quality_gc16;
            },
            .back => {
                if (self.section == .factory_reset) {
                    self.reset.cancel();
                }
                self.section = .root_menu;
                self.dirty_refresh = .quality_gc16;
            },
            .wifi_toggle => {
                self.wifi.setEnabled(!self.wifi.enabled);
                self.dirty_refresh = .fast_du;
            },
            .wifi_scan => {
                _ = self.wifi.startScan();
                self.dirty_refresh = .fast_du;
            },
            .wifi_select => |idx| {
                if (idx < self.wifi.ap_count) {
                    self.wifi.selected_index = idx;
                    self.dirty_refresh = .fast_du;
                }
            },
            .wifi_connect_selected => {
                _ = self.wifi.connectSelected();
                self.dirty_refresh = .fast_du;
            },
            .wifi_disconnect => {
                self.wifi.disconnect();
                self.dirty_refresh = .fast_du;
            },
            .wifi_forget_selected => {
                self.wifi.forgetSelected();
                self.dirty_refresh = .fast_du;
            },
            .bt_toggle => {
                self.bt.setEnabled(!self.bt.enabled);
                self.dirty_refresh = .fast_du;
            },
            .bt_toggle_discover => {
                _ = self.bt.setDiscovering(!self.bt.discovering);
                self.dirty_refresh = .fast_du;
            },
            .bt_select => |idx| {
                if (idx < self.bt.device_count) {
                    self.bt.selected_index = idx;
                    self.dirty_refresh = .fast_du;
                }
            },
            .bt_pair_selected => {
                _ = self.bt.beginPairSelected();
                self.dirty_refresh = .fast_du;
            },
            .bt_unpair_selected => {
                _ = self.bt.unpairSelected();
                self.dirty_refresh = .fast_du;
            },
            .display_cycle_refresh => {
                self.display.refresh_pref = self.display.refresh_pref.next();
                self.dirty_refresh = .fast_du;
            },
            .display_set_warm => |pct| {
                self.display.setWarmPct(pct);
                self.dirty_refresh = .fast_du;
            },
            .display_set_cool => |pct| {
                self.display.setCoolPct(pct);
                self.dirty_refresh = .fast_du;
            },
            .display_set_gc16_cadence => |pages| {
                self.display.setGc16Cadence(pages);
                self.dirty_refresh = .fast_du;
            },
            .display_toggle_dark_mode => {
                self.display.dark_mode = !self.display.dark_mode;
                self.dirty_refresh = .quality_gc16;
            },
            .power_toggle_charge_limit_80 => {
                self.power.charge_limit_80_pct = !self.power.charge_limit_80_pct;
                self.dirty_refresh = .fast_du;
            },
            .storage_safe_eject_sd => {
                _ = self.storage.safeEjectSd();
                self.dirty_refresh = .fast_du;
            },
            .ota_check => {
                _ = self.ota.checkForUpdate(self.wifi.state == .connected);
                self.dirty_refresh = .fast_du;
            },
            .ota_apply => {
                _ = self.ota.startDownloadAndApply(&self.power, self.wifi.state == .connected);
                self.dirty_refresh = .fast_du;
            },
            .ota_commit_reboot => {
                _ = self.ota.commitAndReboot(&self.power);
                self.dirty_refresh = .fast_du;
            },
            .factory_reset_begin => {
                self.reset.begin();
                self.dirty_refresh = .fast_du;
            },
            .factory_reset_toggle_keep_sd => {
                self.reset.toggleKeepSdMedia();
                self.dirty_refresh = .fast_du;
            },
            .factory_reset_advance => {
                _ = self.reset.advanceToFinalConfirm();
                self.dirty_refresh = .fast_du;
            },
            .factory_reset_confirm => {
                _ = self.reset.confirmErase();
                self.dirty_refresh = .quality_gc16;
            },
            .factory_reset_cancel => {
                self.reset.cancel();
                self.dirty_refresh = .fast_du;
            },
            .update_power => |pwr| {
                self.power.updateTelemetry(pwr);
                self.dirty_refresh = .fast_du;
            },
            .update_thermal => |th| {
                self.thermal = th;
                self.dirty_refresh = .fast_du;
            },
            .update_storage => |st| {
                self.storage = st;
                self.dirty_refresh = .fast_du;
            },
        }
    }

    pub fn consumeRefreshHint(self: *SettingsApp) RefreshHint {
        const hint = self.dirty_refresh;
        self.dirty_refresh = .none;
        return hint;
    }
};

test "settings navigation across wifi, bt, display, power, storage, thermal, ota, and factory reset" {
    var s = SettingsApp.init();
    s.handleAction(.{ .open_section = .wifi });
    s.handleAction(.wifi_toggle);
    try s.wifi.addScanResult("HomeFiber", -60, 11, .wpa3, false);
    s.handleAction(.wifi_connect_selected);
    s.wifi.onConnected("198.51.100.12");

    s.handleAction(.{ .open_section = .ota });
    s.handleAction(.ota_check);
    s.ota.onCheckComplete(true, "1.2.0", 1500);
    s.handleAction(.ota_apply);
    try std.testing.expectEqual(system.OtaState.downloading, s.ota.state);
    s.ota.onDownloadProgress(100);
    s.ota.onSignatureVerified(true);
    s.handleAction(.ota_commit_reboot);
    try std.testing.expect(s.ota.reboot_requested);

    s.handleAction(.{ .open_section = .display });
    s.handleAction(.{ .display_set_warm = 65 });
    s.handleAction(.display_toggle_dark_mode);
    try std.testing.expect(s.display.dark_mode);
    try std.testing.expectEqual(RefreshHint.quality_gc16, s.consumeRefreshHint());

    // Leaving factory reset mid-confirmation cancels safely.
    s.handleAction(.{ .open_section = .factory_reset });
    s.handleAction(.factory_reset_begin);
    s.handleAction(.factory_reset_advance);
    s.handleAction(.back);
    try std.testing.expectEqual(Section.root_menu, s.section);
    try std.testing.expectEqual(system.FactoryResetStage.idle, s.reset.stage);
}

test "settings exercises bluetooth, power 80% limit, storage eject, thermal, and full reset flow" {
    var s = SettingsApp.init();
    s.handleAction(.{ .open_section = .bluetooth });
    s.handleAction(.bt_toggle);
    s.handleAction(.bt_toggle_discover);
    try s.bt.addDevice(7, "Meze Empyrean BT", .ldac, .discovered);
    s.handleAction(.{ .bt_select = 0 });
    s.handleAction(.bt_pair_selected);
    try std.testing.expectEqual(connectivity.BtPairState.pairing, s.bt.devices[0].state);

    s.handleAction(.{ .open_section = .power });
    s.handleAction(.power_toggle_charge_limit_80);
    s.handleAction(.{ .update_power = .{
        .soc_pct = 45,
        .pack_mv = 7600,
        .charge_state = .fast_charge,
        .pd_voltage = .v20,
        .pd_watts = 45,
    } });
    try std.testing.expect(s.power.charge_limit_80_pct);
    try std.testing.expect(s.power.desktop_amp_capable);

    s.handleAction(.{ .open_section = .storage });
    s.handleAction(.storage_safe_eject_sd);
    try std.testing.expect(!s.storage.sd_mounted);

    s.handleAction(.{ .open_section = .thermal });
    s.handleAction(.{ .update_thermal = .{ .amp_temp_dc = 620, .tier = .hot_disable_desktop_amp } });
    try std.testing.expectEqual(device.ThermalTier.hot_disable_desktop_amp, s.thermal.tier);

    s.handleAction(.{ .open_section = .factory_reset });
    s.handleAction(.factory_reset_begin);
    s.handleAction(.factory_reset_toggle_keep_sd);
    s.handleAction(.factory_reset_advance);
    s.handleAction(.factory_reset_confirm);
    try std.testing.expect(s.reset.wipe_executed);
    try std.testing.expect(!s.reset.keep_sd_media);
}
