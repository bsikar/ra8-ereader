//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Phase-3 wiring for the first-party System Settings app:
//! - `PersistenceBridge(fw_os)`: persists display theme, warm/cool frontlight,
//!   GC16 cadence, refresh pref, sleep timeout, Wi-Fi/BT toggles, and 80%
//!   charge limit in `fw_os.StateStore`.
//! - `UiShell(fw_os)`: wires `fw_os.ui.ListView`, `VirtualKeyboard` (WPA2/WPA3
//!   passphrase entry with minimum 8-char validator & masking), `ModalDialog`
//!   (Factory Reset confirmation & OTA reboot prompt), and `ToastQueue`.

const std = @import("std");
const settings_app = @import("app.zig");
const device = @import("device.zig");

pub const StoreKeys = struct {
    pub const namespace_id: u8 = 0x40;
    pub const refresh_pref_local: u8 = 0x01;
    pub const sleep_timeout_local: u8 = 0x02;
    pub const wifi_enabled_local: u8 = 0x03;
    pub const bt_enabled_local: u8 = 0x04;
    pub const charge_limit_80_local: u8 = 0x05;
};

pub fn validateWpaPassphrase(text: []const u8) bool {
    return text.len >= 8 and text.len <= 63;
}

/// Persists and restores System Settings via `fw_os.StateStore`.
pub fn PersistenceBridge(comptime Os: type) type {
    return struct {
        pub fn save(app: *const settings_app.SettingsApp, store: *Os.StateStore) !void {
            _ = try store.putU32(Os.StateKey.THEME_MODE, if (app.display.dark_mode) 1 else 0);
            _ = try store.putU32(Os.StateKey.FRONTLIGHT_WARM, app.display.frontlight_warm_pct);
            _ = try store.putU32(Os.StateKey.FRONTLIGHT_COOL, app.display.frontlight_cool_pct);
            _ = try store.putU32(Os.StateKey.EPD_GC16_CADENCE, app.display.gc16_cadence_pages);
            _ = try store.putU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.refresh_pref_local), @backingInt(app.display.refresh_pref));
            _ = try store.putU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.sleep_timeout_local), app.display.sleep_timeout_s);
            _ = try store.putBool(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.wifi_enabled_local), app.wifi.enabled);
            _ = try store.putBool(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.bt_enabled_local), app.bt.enabled);
            _ = try store.putBool(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.charge_limit_80_local), app.power.charge_limit_80_pct);
        }

        pub fn load(app: *settings_app.SettingsApp, store: *const Os.StateStore) void {
            if (store.getU32(Os.StateKey.THEME_MODE)) |tm| {
                app.display.dark_mode = (tm != 0);
            }
            if (store.getU32(Os.StateKey.FRONTLIGHT_WARM)) |w| {
                app.display.setWarmPct(@intCast(@min(w, 100)));
            }
            if (store.getU32(Os.StateKey.FRONTLIGHT_COOL)) |c| {
                app.display.setCoolPct(@intCast(@min(c, 100)));
            }
            if (store.getU32(Os.StateKey.EPD_GC16_CADENCE)) |cad| {
                app.display.setGc16Cadence(@intCast(@min(cad, 255)));
            }
            if (store.getU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.refresh_pref_local))) |rp| {
                if (rp < 4) app.display.refresh_pref = @fromBackingInt(@intCast(rp));
            }
            if (store.getU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.sleep_timeout_local))) |st| {
                app.display.setSleepTimeout(@intCast(@min(st, 65535)));
            }
            if (store.getBool(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.wifi_enabled_local))) |we| {
                app.wifi.setEnabled(we);
            }
            if (store.getBool(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.bt_enabled_local))) |be| {
                app.bt.setEnabled(be);
            }
            if (store.getBool(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.charge_limit_80_local))) |cl| {
                app.power.charge_limit_80_pct = cl;
            }
        }
    };
}

/// Wires `fw_os.ui` (`ListView`, `VirtualKeyboard`, `ModalDialog`, `ToastQueue`)
/// into the Settings app.
pub fn UiShell(comptime Os: type) type {
    return struct {
        const Self = @This();

        pub const ModalPurpose = enum(u8) { none, factory_reset, ota_reboot };

        menu_list: Os.ui.ListView = .{ .item_count = 9, .row_height = 96 },
        keyboard: Os.ui.VirtualKeyboard = .{},
        modal: Os.ui.ModalDialog = .{},
        modal_purpose: ModalPurpose = .none,
        toasts: Os.ui.ToastQueue = .{},
        last_submitted_pass_len: usize = 0,

        pub fn openWifiPassphraseKeyboard(self: *Self) void {
            self.keyboard.openFor("Wi-Fi Passphrase", "", .{
                .max_len = 63,
                .password_mask = true,
                .validator = validateWpaPassphrase,
            });
        }

        pub fn openFactoryResetConfirm(self: *Self, app: *settings_app.SettingsApp) void {
            app.handleAction(.factory_reset_begin);
            app.handleAction(.factory_reset_advance);
            self.modal_purpose = .factory_reset;
            self.modal.openConfirm("FACTORY RESET", "Erase all settings and pairing keys?");
        }

        pub fn openOtaRebootConfirm(self: *Self) void {
            self.modal_purpose = .ota_reboot;
            self.modal.openConfirm("APPLY OTA UPDATE", "Reboot and switch to verified inactive bank?");
        }

        pub fn handleTouch(self: *Self, app: *settings_app.SettingsApp, viewport: Os.Rect, touch: Os.TouchEvent) bool {
            if (self.keyboard.isOpen()) {
                const ev = self.keyboard.handleTouch(viewport, touch);
                switch (ev) {
                    .submitted => {
                        self.last_submitted_pass_len = self.keyboard.text().len;
                        app.handleAction(.wifi_connect_selected);
                        _ = self.toasts.push("Connecting to Wi-Fi...", 2500);
                        return true;
                    },
                    .cancelled => {
                        _ = self.toasts.push("Wi-Fi login cancelled", 2000);
                        return true;
                    },
                    else => return ev != .none,
                }
            }
            if (self.modal.isOpen()) {
                const res = self.modal.handleTouch(viewport, touch);
                switch (res) {
                    .confirmed => {
                        if (self.modal_purpose == .factory_reset) {
                            app.handleAction(.factory_reset_confirm);
                            _ = self.toasts.push("Factory reset scheduled", 3000);
                        } else if (self.modal_purpose == .ota_reboot) {
                            app.handleAction(.ota_commit_reboot);
                            _ = self.toasts.push("Rebooting for OTA...", 3000);
                        }
                        self.modal_purpose = .none;
                        return true;
                    },
                    .cancelled, .dismissed => {
                        if (self.modal_purpose == .factory_reset) {
                            app.handleAction(.factory_reset_cancel);
                        }
                        self.modal_purpose = .none;
                        return true;
                    },
                    else => return res != .none,
                }
            }
            if (app.section == .root_menu and touch.action == .tap) {
                const list_rect = Os.Rect{ .x = 0, .y = 80, .w = viewport.w, .h = viewport.h -| 80 };
                if (self.menu_list.hitTest(list_rect, touch.x, touch.y)) |idx| {
                    const sections = [_]settings_app.Section{
                        .wifi, .bluetooth, .display, .power, .storage, .thermal, .ota, .about, .factory_reset,
                    };
                    if (idx < sections.len) {
                        app.menu_index = idx;
                        app.handleAction(.{ .open_section = sections[idx] });
                        return true;
                    }
                }
            }
            return false;
        }

        pub fn tick(self: *Self, dt_ms: u32) bool {
            return self.toasts.tick(dt_ms);
        }

        pub fn renderOverlays(self: *const Self, app: *const settings_app.SettingsApp, canvas: *Os.Canvas) Os.RefreshMode {
            const theme = Os.ui.Theme.forMode(if (app.display.dark_mode) .dark else .light);
            if (app.section == .root_menu) {
                const list_rect = Os.Rect{ .x = 0, .y = 80, .w = canvas.width(), .h = canvas.height() -| 80 };
                self.menu_list.renderScrollbar(canvas, list_rect, &theme);
            }
            var mode: Os.RefreshMode = .none;
            if (self.toasts.current() != null) {
                mode = self.toasts.render(canvas, &theme);
            }
            if (self.keyboard.isOpen()) {
                mode = self.keyboard.render(canvas, &theme);
            }
            if (self.modal.isOpen()) {
                mode = self.modal.render(canvas, &theme);
            }
            return mode;
        }
    };
}

const StubStore = struct {
    pub const StateKey = struct {
        pub const THEME_MODE: u16 = 0x0001;
        pub const FRONTLIGHT_WARM: u16 = 0x0002;
        pub const FRONTLIGHT_COOL: u16 = 0x0003;
        pub const EPD_GC16_CADENCE: u16 = 0x0006;
        pub fn appKey(ns: u8, local: u8) u16 {
            return (@as(u16, ns) << 8) | local;
        }
    };
    pub const StateStore = struct {
        keys: [16]u16 = @splat(0),
        vals: [16]u32 = @splat(0),
        len: usize = 0,
        pub fn putU32(self: *StateStore, k: u16, v: u32) !bool {
            for (0..self.len) |i| {
                if (self.keys[i] == k) {
                    self.vals[i] = v;
                    return true;
                }
            }
            self.keys[self.len] = k;
            self.vals[self.len] = v;
            self.len += 1;
            return true;
        }
        pub fn getU32(self: *const StateStore, k: u16) ?u32 {
            for (0..self.len) |i| {
                if (self.keys[i] == k) return self.vals[i];
            }
            return null;
        }
        pub fn putBool(self: *StateStore, k: u16, v: bool) !bool {
            return self.putU32(k, if (v) 1 else 0);
        }
        pub fn getBool(self: *const StateStore, k: u16) ?bool {
            const v = self.getU32(k) orelse return null;
            return v != 0;
        }
    };
};

test "settings persistence round-trips display, radios, and 80% battery limit; wpa validator checks length" {
    try std.testing.expect(!validateWpaPassphrase("short"));
    try std.testing.expect(validateWpaPassphrase("validpass123"));

    var s1 = settings_app.SettingsApp.init();
    s1.display.dark_mode = true;
    s1.display.setWarmPct(72);
    s1.display.setCoolPct(18);
    s1.display.setGc16Cadence(10);
    s1.display.refresh_pref = .fast_du;
    s1.display.setSleepTimeout(600);
    s1.wifi.setEnabled(true);
    s1.bt.setEnabled(true);
    s1.power.charge_limit_80_pct = true;

    var store = StubStore.StateStore{};
    try PersistenceBridge(StubStore).save(&s1, &store);

    var s2 = settings_app.SettingsApp.init();
    PersistenceBridge(StubStore).load(&s2, &store);
    try std.testing.expect(s2.display.dark_mode);
    try std.testing.expectEqual(@as(u8, 72), s2.display.frontlight_warm_pct);
    try std.testing.expectEqual(@as(u8, 18), s2.display.frontlight_cool_pct);
    try std.testing.expectEqual(@as(u8, 10), s2.display.gc16_cadence_pages);
    try std.testing.expectEqual(device.RefreshPreference.fast_du, s2.display.refresh_pref);
    try std.testing.expectEqual(@as(u16, 600), s2.display.sleep_timeout_s);
    try std.testing.expect(s2.wifi.enabled);
    try std.testing.expect(s2.bt.enabled);
    try std.testing.expect(s2.power.charge_limit_80_pct);
}
