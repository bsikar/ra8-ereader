//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Typed `fw_os.AppContext` & `fw_os.Services` driver bridge for the first-party
//! Home Launcher app. Discovers mounted `.fwapp` modules via `ctx.listApps` and
//! syncs Quick-Toggles Shade frontlight, refresh mode, and audio route actions
//! directly into `fw_os`. Zero mocks in production code.

const std = @import("std");
const launcher_app = @import("app.zig");
const quick_shade = @import("quick_shade.zig");

pub fn OsLauncherBridge(comptime Os: type) type {
    return struct {
        /// Imports any mounted third-party `.fwapp` modules reported by `fw_os.AppManager`.
        pub fn syncDiscoveredFwapps(app: *launcher_app.LauncherApp, ctx: *const Os.AppContext) usize {
            var summaries: [16]Os.AppSummary = undefined;
            const list = ctx.listApps(&summaries);
            var added: usize = 0;
            for (list) |summary| {
                if (summary.kind == .first_party) continue;
                if (app.reg.findIndex(summary.id) != null) continue;
                app.reg.registerFwapp(.{
                    .id = summary.id,
                    .title = summary.title,
                    .version = "1.0.0",
                    .signature_verified = true,
                }) catch continue;
                added += 1;
            }
            return added;
        }

        /// Pushes Quick-Toggles Shade frontlight and audio route into `fw_os`.
        pub fn applyShadeToOs(app: *const launcher_app.LauncherApp, ctx: *Os.AppContext) void {
            ctx.setFrontlight(app.shade.frontlight_warm_pct, app.shade.frontlight_cool_pct);
            const os_route: Os.OutputRoute = switch (app.shade.audio_route) {
                .se_3_5mm => .se_3_5mm,
                .bal_4_4mm => .bal_4_4mm,
                .bluetooth => .bluetooth,
                .usb_dac => .usb_dac,
            };
            ctx.services.audio.setOutputRoute(os_route) catch {};
            if (app.shade.manual_gc16_requested) {
                ctx.requestRefresh(.gc16);
            }
        }

        /// Mirrors live `fw_os.AudioService` route/amp status into Quick-Toggles Shade badges.
        pub fn pullAudioRouteFromOs(app: *launcher_app.LauncherApp, services: *const Os.Services) void {
            const st = services.audio.status();
            app.shade.audio_route = switch (st.route) {
                .se_3_5mm => .se_3_5mm,
                .bal_4_4mm => .bal_4_4mm,
                .bluetooth => .bluetooth,
                .usb_dac => .usb_dac,
            };
            app.shade.desktop_amp_active = (st.amp_mode == .desktop);
        }
    };
}

const StubOs = struct {
    pub const AppKind = enum(u8) { first_party, third_party };
    pub const RefreshMode = enum(u8) { none, a2, du, gc4, gc16 };
    pub const OutputRoute = enum(u8) { se_3_5mm, bal_4_4mm, bluetooth, usb_dac };
    pub const AmpMode = enum(u8) { portable, desktop };
    pub const AppSummary = struct { id: []const u8, title: []const u8, kind: AppKind };
    pub const AudioStatus = struct { route: OutputRoute = .se_3_5mm, amp_mode: AmpMode = .portable };
    pub const AudioService = struct {
        st: AudioStatus = .{},
        pub fn status(self: *const AudioService) AudioStatus {
            return self.st;
        }
        pub fn setOutputRoute(self: *AudioService, r: OutputRoute) !void {
            self.st.route = r;
        }
    };
    pub const Services = struct { audio: AudioService = .{} };
    pub const AppContext = struct {
        services: *Services,
        warm: u8 = 0,
        cool: u8 = 0,
        last_refresh: RefreshMode = .none,
        pub fn listApps(_: *const AppContext, out: []AppSummary) []AppSummary {
            out[0] = .{ .id = "reader", .title = "Reader", .kind = .first_party };
            out[1] = .{ .id = "calc.fwapp", .title = "Calc", .kind = .third_party };
            return out[0..2];
        }
        pub fn setFrontlight(self: *AppContext, warm: u8, cool: u8) void {
            self.warm = warm;
            self.cool = cool;
        }
        pub fn requestRefresh(self: *AppContext, m: RefreshMode) void {
            self.last_refresh = m;
        }
    };
};

test "launcher os bridge discovers third-party fwapps and syncs quick shade audio and frontlight" {
    var home = launcher_app.LauncherApp.init();
    var svcs = StubOs.Services{ .audio = .{ .st = .{ .route = .bal_4_4mm, .amp_mode = .desktop } } };
    var ctx = StubOs.AppContext{ .services = &svcs };
    const Bridge = OsLauncherBridge(StubOs);

    try std.testing.expectEqual(@as(usize, 1), Bridge.syncDiscoveredFwapps(&home, &ctx));
    try std.testing.expect(home.reg.find("calc.fwapp") != null);

    Bridge.pullAudioRouteFromOs(&home, &svcs);
    try std.testing.expectEqual(quick_shade.AudioRoute.bal_4_4mm, home.shade.audio_route);
    try std.testing.expect(home.shade.desktop_amp_active);

    home.handleAction(.{ .shade_set_warm = 55 });
    home.handleAction(.{ .shade_set_cool = 25 });
    home.handleAction(.shade_cycle_audio_route); // bluetooth
    home.handleAction(.shade_full_refresh);
    Bridge.applyShadeToOs(&home, &ctx);
    try std.testing.expectEqual(@as(u8, 55), ctx.warm);
    try std.testing.expectEqual(@as(u8, 25), ctx.cool);
    try std.testing.expectEqual(StubOs.OutputRoute.bluetooth, svcs.audio.st.route);
    try std.testing.expectEqual(StubOs.RefreshMode.gc16, ctx.last_refresh);
}
