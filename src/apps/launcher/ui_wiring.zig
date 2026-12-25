//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Phase-3 wiring for the first-party Home Launcher app:
//! - `PersistenceBridge(fw_os)`: persists `LAST_APP_ID`, frontlight warm/cool,
//!   audio route, and developer unsigned `.fwapp` flag in `fw_os.StateStore`.
//! - `UiShell(fw_os)`: wires `fw_os.ui.GridView`, `ListView`, `QuickShade`,
//!   and `ToastQueue` directly into `LauncherApp`.

const std = @import("std");
const launcher_app = @import("app.zig");
const quick_shade = @import("quick_shade.zig");

pub const StoreKeys = struct {
    pub const namespace_id: u8 = 0x10;
    pub const dev_unsigned_local: u8 = 0x01;
    pub const refresh_mode_local: u8 = 0x02;
};

/// Persists and restores Home Launcher state via `fw_os.StateStore`.
pub fn PersistenceBridge(comptime Os: type) type {
    return struct {
        pub fn save(app: *const launcher_app.LauncherApp, store: *Os.StateStore, last_launched_id: ?[]const u8) !void {
            if (last_launched_id) |id| {
                _ = try store.putString(Os.StateKey.LAST_APP_ID, id);
            }
            _ = try store.putU32(Os.StateKey.FRONTLIGHT_WARM, app.shade.frontlight_warm_pct);
            _ = try store.putU32(Os.StateKey.FRONTLIGHT_COOL, app.shade.frontlight_cool_pct);
            _ = try store.putU32(Os.StateKey.AUDIO_ROUTE, @backingInt(app.shade.audio_route));
            _ = try store.putBool(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.dev_unsigned_local), app.reg.allow_unsigned_dev_apps);
            _ = try store.putU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.refresh_mode_local), @backingInt(app.shade.refresh_mode));
        }

        pub fn load(app: *launcher_app.LauncherApp, store: *const Os.StateStore) ?[]const u8 {
            if (store.getU32(Os.StateKey.FRONTLIGHT_WARM)) |w| {
                app.shade.setWarmPct(@intCast(@min(w, 100)));
            }
            if (store.getU32(Os.StateKey.FRONTLIGHT_COOL)) |c| {
                app.shade.setCoolPct(@intCast(@min(c, 100)));
            }
            if (store.getU32(Os.StateKey.AUDIO_ROUTE)) |r| {
                if (r < 4) app.shade.audio_route = @fromBackingInt(@intCast(r));
            }
            if (store.getBool(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.dev_unsigned_local))) |dev| {
                app.reg.allow_unsigned_dev_apps = dev;
            }
            if (store.getU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.refresh_mode_local))) |rm| {
                if (rm < 4) app.shade.refresh_mode = @fromBackingInt(@intCast(rm));
            }
            return store.getString(Os.StateKey.LAST_APP_ID);
        }
    };
}

/// Wires `fw_os.ui` (`GridView`, `ListView`, `QuickShade`, `ToastQueue`) into `LauncherApp`.
pub fn UiShell(comptime Os: type) type {
    return struct {
        const Self = @This();

        app_grid: Os.ui.GridView = .{ .columns = 3, .cell_height = 220 },
        recent_list: Os.ui.ListView = .{ .row_height = 72 },
        quick_shade: Os.ui.QuickShade = .{},
        toasts: Os.ui.ToastQueue = .{},
        theme_mode: Os.ui.ThemeMode = .light,

        pub fn shadeSnapshot(self: *const Self, app: *const launcher_app.LauncherApp) Os.ui.ShadeSnapshot {
            return .{
                .warm = app.shade.frontlight_warm_pct,
                .cool = app.shade.frontlight_cool_pct,
                .theme_mode = self.theme_mode,
                .wifi_enabled = app.shade.wifi_enabled,
                .bt_enabled = app.shade.bt_enabled,
                .audio_route = switch (app.shade.audio_route) {
                    .se_3_5mm => .se_3_5mm,
                    .bal_4_4mm => .bal_4_4mm,
                    .bluetooth => .bluetooth,
                    .usb_dac => .usb_dac,
                },
            };
        }

        pub fn openShade(self: *Self, app: *launcher_app.LauncherApp) void {
            self.quick_shade.openShade();
            app.handleAction(.shade_open);
        }

        pub fn handleTouch(
            self: *Self,
            app: *launcher_app.LauncherApp,
            ctx: *Os.AppContext,
            viewport: Os.Rect,
            touch: Os.TouchEvent,
        ) bool {
            if (self.quick_shade.isOpen()) {
                const snap = self.shadeSnapshot(app);
                const act = self.quick_shade.handleTouch(viewport, touch, snap);
                switch (act) {
                    .none => return false,
                    .dismissed => {
                        app.handleAction(.shade_close);
                        return true;
                    },
                    .set_frontlight => |fl| {
                        app.handleAction(.{ .shade_set_warm = fl.warm });
                        app.handleAction(.{ .shade_set_cool = fl.cool });
                        ctx.setFrontlight(fl.warm, fl.cool);
                        return true;
                    },
                    .toggle_dark_mode => {
                        self.theme_mode = self.theme_mode.toggled();
                        app.dirty_refresh = .quality_gc16;
                        return true;
                    },
                    .toggle_wifi => {
                        app.handleAction(.shade_toggle_wifi);
                        _ = self.toasts.push(if (app.shade.wifi_enabled) "Wi-Fi Enabled" else "Wi-Fi Disabled", 2000);
                        return true;
                    },
                    .toggle_bt => {
                        app.handleAction(.shade_toggle_bt);
                        _ = self.toasts.push(if (app.shade.bt_enabled) "Bluetooth Enabled" else "Bluetooth Disabled", 2000);
                        return true;
                    },
                    .cycle_audio_route => {
                        app.handleAction(.shade_cycle_audio_route);
                        _ = self.toasts.push(app.shade.audio_route.label(), 2000);
                        return true;
                    },
                    .force_gc16 => {
                        app.handleAction(.shade_full_refresh);
                        ctx.requestRefresh(.gc16);
                        return true;
                    },
                }
            }

            if (touch.action == .swipe_down and touch.y < 140) {
                self.openShade(app);
                return true;
            }

            if (touch.action == .tap) {
                self.app_grid.item_count = app.reg.count;
                const grid_h: u16 = @intCast((@as(u32, viewport.h) * 65) / 100);
                const grid_rect = Os.Rect{ .x = 0, .y = 32, .w = viewport.w, .h = grid_h };
                if (self.app_grid.hitTest(grid_rect, touch.x, touch.y)) |idx| {
                    app.handleAction(.{ .select_tile_index = idx });
                    app.handleAction(.launch_selected);
                    if (app.consumeLaunchIntent()) |target_id| {
                        ctx.launchApp(target_id) catch {};
                        _ = self.toasts.push("Launching app...", 1500);
                    }
                    return true;
                }

                self.recent_list.item_count = app.recent_feed.count;
                const recent_y: u16 = @intCast((@as(u32, viewport.h) * 68) / 100 + 52);
                const recent_rect = Os.Rect{ .x = 0, .y = recent_y, .w = viewport.w, .h = viewport.h -| recent_y };
                if (self.recent_list.hitTest(recent_rect, touch.x, touch.y)) |ridx| {
                    app.handleAction(.{ .launch_recent_index = ridx });
                    if (app.consumeLaunchIntent()) |target_id| {
                        ctx.launchApp(target_id) catch {};
                    }
                    return true;
                }
            }
            return false;
        }

        pub fn tick(self: *Self, dt_ms: u32) bool {
            return self.toasts.tick(dt_ms);
        }

        pub fn renderOverlays(self: *const Self, app: *const launcher_app.LauncherApp, canvas: *Os.Canvas) Os.RefreshMode {
            const theme = Os.ui.Theme.forMode(self.theme_mode);
            var mode: Os.RefreshMode = .none;
            if (self.quick_shade.isOpen()) {
                mode = self.quick_shade.render(canvas, &theme, self.shadeSnapshot(app));
            }
            if (self.toasts.current() != null) {
                mode = self.toasts.render(canvas, &theme);
            }
            return mode;
        }
    };
}

const StubStore = struct {
    pub const StateKey = struct {
        pub const FRONTLIGHT_WARM: u16 = 0x0002;
        pub const FRONTLIGHT_COOL: u16 = 0x0003;
        pub const LAST_APP_ID: u16 = 0x0005;
        pub const AUDIO_ROUTE: u16 = 0x0008;
        pub fn appKey(ns: u8, local: u8) u16 {
            return (@as(u16, ns) << 8) | local;
        }
    };
    pub const StateStore = struct {
        keys: [12]u16 = @splat(0),
        vals: [12]u32 = @splat(0),
        len: usize = 0,
        last_app_buf: [32]u8 = @splat(0),
        last_app_len: usize = 0,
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
        pub fn putString(self: *StateStore, _: u16, s: []const u8) !bool {
            const n = @min(s.len, 32);
            @memcpy(self.last_app_buf[0..n], s[0..n]);
            self.last_app_len = n;
            return true;
        }
        pub fn getString(self: *const StateStore, _: u16) ?[]const u8 {
            if (self.last_app_len == 0) return null;
            return self.last_app_buf[0..self.last_app_len];
        }
    };
};

test "launcher persistence saves and restores last app id, frontlight, route, and dev flag" {
    var home1 = launcher_app.LauncherApp.init();
    home1.shade.setWarmPct(60);
    home1.shade.setCoolPct(20);
    home1.shade.audio_route = .usb_dac;
    home1.shade.refresh_mode = .du;
    home1.reg.allow_unsigned_dev_apps = true;

    var store = StubStore.StateStore{};
    try PersistenceBridge(StubStore).save(&home1, &store, "dap");

    var home2 = launcher_app.LauncherApp.init();
    const last_id = PersistenceBridge(StubStore).load(&home2, &store) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("dap", last_id);
    try std.testing.expectEqual(@as(u8, 60), home2.shade.frontlight_warm_pct);
    try std.testing.expectEqual(@as(u8, 20), home2.shade.frontlight_cool_pct);
    try std.testing.expectEqual(quick_shade.AudioRoute.usb_dac, home2.shade.audio_route);
    try std.testing.expectEqual(quick_shade.RefreshMode.du, home2.shade.refresh_mode);
    try std.testing.expect(home2.reg.allow_unsigned_dev_apps);
}
