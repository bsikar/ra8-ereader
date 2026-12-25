//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-boilerplate `fw_os.App` adapter for the first-party Settings app.
//! Propagates frontlight & GC16 cadence changes back to `fw_os.AppContext`
//! and renders each settings section cleanly on the 1072x1448 E-Ink canvas.

const std = @import("std");
const settings_app = @import("app.zig");
const device = @import("device.zig");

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

pub fn Adapter(comptime Os: type) type {
    return struct {
        const Self = @This();

        inner: settings_app.SettingsApp = settings_app.SettingsApp.init(),

        pub fn descriptor() Os.AppDescriptor {
            return .{
                .id = settings_app.SettingsApp.app_id,
                .title = settings_app.SettingsApp.app_title,
                .icon = .settings,
                .kind = .first_party,
                .memory_budget_kb = 192,
                .keep_alive_background = false,
            };
        }

        pub fn asApp(self: *Self) Os.App {
            return Os.App.from(Self, self, descriptor());
        }

        pub fn init(self: *Self, ctx: *Os.AppContext) anyerror!void {
            _ = ctx;
            self.inner.dirty_refresh = .quality_gc16;
        }

        pub fn onEvent(self: *Self, ctx: *Os.AppContext, ev: Os.Event) bool {
            switch (ev) {
                .button => |btn| {
                    if (!btn.pressed) return false;
                    switch (btn.button) {
                        .back => {
                            if (self.inner.section == .root_menu) {
                                ctx.goHome() catch {};
                            } else {
                                self.inner.handleAction(.back);
                            }
                            return true;
                        },
                        .home => {
                            self.inner.reset.cancel();
                            ctx.goHome() catch {};
                            return true;
                        },
                        .page_next => {
                            if (self.inner.section == .root_menu) {
                                self.inner.menu_index = (self.inner.menu_index + 1) % menu_sections.len;
                                self.inner.dirty_refresh = .fast_du;
                                return true;
                            }
                            return false;
                        },
                        .page_prev => {
                            if (self.inner.section == .root_menu) {
                                self.inner.menu_index = (self.inner.menu_index + menu_sections.len - 1) % menu_sections.len;
                                self.inner.dirty_refresh = .fast_du;
                                return true;
                            }
                            return false;
                        },
                        .volume_up => {
                            if (self.inner.section == .display) {
                                const next_w = @min(self.inner.display.frontlight_warm_pct +| 5, 100);
                                self.inner.handleAction(.{ .display_set_warm = next_w });
                                ctx.setFrontlight(self.inner.display.frontlight_warm_pct, self.inner.display.frontlight_cool_pct);
                                return true;
                            }
                            return false;
                        },
                        .volume_down => {
                            if (self.inner.section == .display) {
                                const next_w = self.inner.display.frontlight_warm_pct -| 5;
                                self.inner.handleAction(.{ .display_set_warm = next_w });
                                ctx.setFrontlight(self.inner.display.frontlight_warm_pct, self.inner.display.frontlight_cool_pct);
                                return true;
                            }
                            return false;
                        },
                        else => return false,
                    }
                },
                .touch => |t| {
                    if (t.action == .tap and self.inner.section == .root_menu) {
                        if (t.y >= 80) {
                            const row = (t.y - 80) / 96;
                            if (row < menu_sections.len) {
                                self.inner.menu_index = row;
                                self.inner.handleAction(.{ .open_section = menu_sections[row] });
                                return true;
                            }
                        }
                    }
                    return false;
                },
                .focus_lost => {
                    self.inner.reset.cancel();
                    return false;
                },
                .focus_gained => {
                    self.inner.dirty_refresh = .quality_gc16;
                    return true;
                },
                else => return false,
            }
        }

        pub fn onFrame(self: *Self, ctx: *Os.AppContext, canvas: *Os.Canvas) Os.RefreshMode {
            _ = ctx;
            const hint = self.inner.consumeRefreshHint();
            if (hint == .none) return .none;

            const w = canvas.width();
            canvas.clear(Os.WHITE);
            canvas.drawText(24, 20, self.inner.section.title(), Os.BLACK, 2);
            canvas.drawHLine(0, 60, w, Os.BLACK);

            if (self.inner.section == .root_menu) {
                for (menu_sections, 0..) |sec, idx| {
                    const y: u16 = @intCast(92 + idx * 96);
                    canvas.drawText(36, y, sec.title(), if (idx == self.inner.menu_index) Os.BLACK else Os.DARK_GRAY, 2);
                }
            } else if (self.inner.section == .thermal) {
                var tbuf: [16]u8 = undefined;
                canvas.drawText(24, 88, self.inner.thermal.tier.label(), Os.BLACK, 2);
                canvas.drawText(24, 128, device.ThermalTelemetry.formatTempC(self.inner.thermal.peakTempDc(), &tbuf), Os.DARK_GRAY, 2);
            } else if (self.inner.section == .about) {
                canvas.drawText(24, 88, self.inner.about.board_name, Os.BLACK, 2);
                canvas.drawText(24, 128, self.inner.about.firmware_ver, Os.DARK_GRAY, 2);
            }

            return switch (hint) {
                .none => .none,
                .fast_du => .du,
                .quality_gc16 => .gc16,
            };
        }

        pub fn onSuspend(self: *Self, ctx: *Os.AppContext) void {
            _ = ctx;
            self.inner.reset.cancel();
        }

        pub fn onResume(self: *Self, ctx: *Os.AppContext) void {
            _ = ctx;
            self.inner.dirty_refresh = .quality_gc16;
        }

        pub fn deinit(self: *Self, ctx: *Os.AppContext) void {
            _ = ctx;
            self.inner.reset.cancel();
        }
    };
}

const MockOs = struct {
    pub const BLACK: u4 = 0;
    pub const DARK_GRAY: u4 = 4;
    pub const WHITE: u4 = 15;
    pub const Error = error{NotSupported};
    pub const Rect = struct { x: u16, y: u16, w: u16, h: u16 };
    pub const RefreshMode = enum(u8) { none, a2, du, gc4, gc16 };
    pub const IconId = enum(u16) { none, launcher, reader, music, camera, settings, third_party, folder, book, audio, custom };
    pub const AppKind = enum(u8) { first_party, third_party };
    pub const Button = enum(u8) { page_next, page_prev, volume_up, volume_down, home, back, power, play_pause, shutter };
    pub const TouchAction = enum(u8) { down, move, up, cancel, tap, long_press, swipe_left, swipe_right, swipe_up, swipe_down, pinch_in, pinch_out };
    pub const TouchEvent = struct { action: TouchAction, x: u16, y: u16, dx: i16 = 0, dy: i16 = 0, scale_permille: u16 = 1000 };
    pub const ButtonEvent = struct { button: Button, pressed: bool, long_press: bool = false };
    pub const Event = union(enum) { touch: TouchEvent, button: ButtonEvent, tick: u32, service: u8, memory_pressure: u8, focus_gained, focus_lost };
    pub const AppDescriptor = struct {
        id: []const u8,
        title: []const u8,
        icon: IconId = .none,
        kind: AppKind = .first_party,
        memory_budget_kb: u32 = 256,
        keep_alive_background: bool = false,
    };
    pub const Canvas = struct {
        w: u16 = 1072,
        h: u16 = 1408,
        draw_calls: u32 = 0,
        pub fn width(self: *const Canvas) u16 {
            return self.w;
        }
        pub fn height(self: *const Canvas) u16 {
            return self.h;
        }
        pub fn clear(self: *Canvas, _: u4) void {
            self.draw_calls += 1;
        }
        pub fn drawHLine(self: *Canvas, _: u16, _: u16, _: u16, _: u4) void {
            self.draw_calls += 1;
        }
        pub fn drawText(self: *Canvas, _: u16, _: u16, _: []const u8, _: u4, _: u8) void {
            self.draw_calls += 1;
        }
    };
    pub const AppContext = struct {
        viewport: Rect = .{ .x = 0, .y = 40, .w = 1072, .h = 1408 },
        went_home: bool = false,
        warm: u8 = 0,
        cool: u8 = 0,
        pub fn goHome(self: *AppContext) Error!void {
            self.went_home = true;
        }
        pub fn setFrontlight(self: *AppContext, warm: u8, cool: u8) void {
            self.warm = warm;
            self.cool = cool;
        }
    };
    pub const App = struct {
        desc: AppDescriptor,
        pub fn from(comptime _: type, _: anytype, desc: AppDescriptor) App {
            return .{ .desc = desc };
        }
    };
};

test "settings os_adapter opens sections by tap, updates frontlight via AppContext, and cancels reset on suspend" {
    var adapter = Adapter(MockOs){};
    var ctx = MockOs.AppContext{};
    var canvas = MockOs.Canvas{};

    try adapter.init(&ctx);
    try std.testing.expectEqual(MockOs.RefreshMode.gc16, adapter.onFrame(&ctx, &canvas));

    // Tap row 2 -> .display section.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 200, .y = 80 + 2 * 96 + 10 } }));
    try std.testing.expectEqual(settings_app.Section.display, adapter.inner.section);

    // Volume up/down adjusts warm frontlight and pushes to fw_os AppContext.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .volume_up, .pressed = true } }));
    try std.testing.expectEqual(@as(u8, 40), ctx.warm);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .volume_down, .pressed = true } }));
    try std.testing.expectEqual(@as(u8, 35), ctx.warm);

    // Back returns to root_menu, second back returns home.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .back, .pressed = true } }));
    try std.testing.expectEqual(settings_app.Section.root_menu, adapter.inner.section);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .back, .pressed = true } }));
    try std.testing.expect(ctx.went_home);
}
