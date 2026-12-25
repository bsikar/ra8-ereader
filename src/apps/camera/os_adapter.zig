//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-boilerplate `fw_os.App` adapter for the first-party Camera app
//! (RPi Cam 3 SC1223 / Sony IMX708 + DW9807 VCM AF + TPS61052 flash).
//! Guarantees safe rail shutdown on `onSuspend`, `deinit`, and exit.

const std = @import("std");
const cam_app = @import("app.zig");
const cam_sensor = @import("sensor.zig");
const cam_render = @import("render.zig");

pub fn Adapter(comptime Os: type) type {
    return struct {
        const Self = @This();

        inner: cam_app.CameraApp = cam_app.CameraApp.init(),

        pub fn descriptor() Os.AppDescriptor {
            return .{
                .id = cam_app.CameraApp.app_id,
                .title = cam_app.CameraApp.app_title,
                .icon = .camera,
                .kind = .first_party,
                .memory_budget_kb = 512,
                .keep_alive_background = false,
            };
        }

        pub fn asApp(self: *Self) Os.App {
            return Os.App.from(Self, self, descriptor());
        }

        pub fn init(self: *Self, ctx: *Os.AppContext) anyerror!void {
            _ = ctx;
            self.inner.onEnter();
        }

        pub fn onEvent(self: *Self, ctx: *Os.AppContext, ev: Os.Event) bool {
            switch (ev) {
                .tick => |dt_ms| {
                    self.inner.tick(dt_ms);
                    return self.inner.dirty_refresh != .none;
                },
                .button => |btn| {
                    if (!btn.pressed) return false;
                    switch (btn.button) {
                        .shutter => {
                            if (self.inner.screen == .viewfinder) {
                                self.inner.handleAction(.{ .shutter_press = ctx.uptime_ms / 1000 });
                                return true;
                            }
                            return false;
                        },
                        .volume_up => {
                            if (self.inner.screen == .viewfinder) {
                                self.inner.handleAction(.ev_up);
                            } else {
                                self.inner.handleAction(.gallery_next);
                            }
                            return true;
                        },
                        .volume_down => {
                            if (self.inner.screen == .viewfinder) {
                                self.inner.handleAction(.ev_down);
                            } else {
                                self.inner.handleAction(.gallery_prev);
                            }
                            return true;
                        },
                        .page_next => {
                            if (self.inner.screen == .gallery) {
                                self.inner.handleAction(.gallery_next);
                            } else {
                                self.inner.handleAction(.cycle_flash_mode);
                            }
                            return true;
                        },
                        .page_prev => {
                            if (self.inner.screen == .gallery) {
                                self.inner.handleAction(.gallery_prev);
                            } else {
                                self.inner.handleAction(.cycle_preview_mode);
                            }
                            return true;
                        },
                        .back => {
                            if (self.inner.screen == .gallery) {
                                self.inner.handleAction(.open_viewfinder);
                            } else {
                                self.inner.handleAction(.exit_camera);
                                ctx.goHome() catch {};
                            }
                            return true;
                        },
                        .home => {
                            self.inner.handleAction(.exit_camera);
                            ctx.goHome() catch {};
                            return true;
                        },
                        else => return false,
                    }
                },
                .touch => |t| {
                    if (t.action == .tap and self.inner.screen == .viewfinder) {
                        const vw = @max(ctx.viewport.w, 1);
                        const vh = @max(ctx.viewport.h, 1);
                        if (t.y >= vh -| 120) {
                            if (t.x < vw / 3) {
                                self.inner.handleAction(.open_gallery);
                            } else if (t.x < (@as(u32, vw) * 2) / 3) {
                                self.inner.handleAction(.{ .shutter_press = ctx.uptime_ms / 1000 });
                            } else {
                                self.inner.handleAction(.cycle_flash_mode);
                            }
                            return true;
                        }
                        const x_pct: u8 = @intCast(@min((@as(u32, t.x) * 100) / vw, 100));
                        const y_pct: u8 = @intCast(@min((@as(u32, t.y) * 100) / vh, 100));
                        self.inner.handleAction(.{ .tap_focus = .{ .x_pct = x_pct, .y_pct = y_pct } });
                        return true;
                    }
                    if (self.inner.screen == .gallery) {
                        if (t.action == .swipe_left) {
                            self.inner.handleAction(.gallery_next);
                            return true;
                        }
                        if (t.action == .swipe_right) {
                            self.inner.handleAction(.gallery_prev);
                            return true;
                        }
                    }
                    return false;
                },
                .focus_lost => {
                    self.inner.onSuspend();
                    return false;
                },
                .focus_gained => {
                    self.inner.onResume();
                    return true;
                },
                else => return false,
            }
        }

        pub fn onFrame(self: *Self, ctx: *Os.AppContext, canvas: *Os.Canvas) Os.RefreshMode {
            _ = ctx;
            const hint = self.inner.consumeRefreshHint();
            if (hint == .none) return .none;
            _ = cam_render.Renderer(Os).draw(&self.inner, canvas);
            return switch (hint) {
                .none => .none,
                .fast_du => .du,
                .ultra_a2 => .a2,
                .quality_gc16 => .gc16,
            };
        }

        pub fn onSuspend(self: *Self, ctx: *Os.AppContext) void {
            _ = ctx;
            self.inner.onSuspend();
        }

        pub fn onResume(self: *Self, ctx: *Os.AppContext) void {
            _ = ctx;
            self.inner.onResume();
        }

        pub fn deinit(self: *Self, ctx: *Os.AppContext) void {
            _ = ctx;
            self.inner.deinit();
        }
    };
}

const MockOs = struct {
    pub const BLACK: u4 = 0;
    pub const DARK_GRAY: u4 = 4;
    pub const MID_GRAY: u4 = 8;
    pub const LIGHT_GRAY: u4 = 12;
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
        pub fn fillRect(self: *Canvas, _: Rect, _: u4) void {
            self.draw_calls += 1;
        }
        pub fn drawHLine(self: *Canvas, _: u16, _: u16, _: u16, _: u4) void {
            self.draw_calls += 1;
        }
        pub fn drawVLine(self: *Canvas, _: u16, _: u16, _: u16, _: u4) void {
            self.draw_calls += 1;
        }
        pub fn strokeRect(self: *Canvas, _: Rect, _: u16, _: u4) void {
            self.draw_calls += 1;
        }
        pub fn drawText(self: *Canvas, _: u16, _: u16, _: []const u8, _: u4, _: u8) void {
            self.draw_calls += 1;
        }
    };
    pub const AppContext = struct {
        viewport: Rect = .{ .x = 0, .y = 40, .w = 1072, .h = 1408 },
        uptime_ms: u64 = 50_000,
        went_home: bool = false,
        pub fn goHome(self: *AppContext) Error!void {
            self.went_home = true;
        }
    };
    pub const App = struct {
        desc: AppDescriptor,
        pub fn from(comptime _: type, _: anytype, desc: AppDescriptor) App {
            return .{ .desc = desc };
        }
    };
};

test "camera os_adapter handles shutter button, tap-to-focus, gallery, and safe rail shutdown on home/suspend" {
    var adapter = Adapter(MockOs){};
    var ctx = MockOs.AppContext{};
    var canvas = MockOs.Canvas{};

    try adapter.init(&ctx);
    try std.testing.expect(adapter.inner.sensor_ctrl.rails.isFullyActive());
    try std.testing.expectEqual(MockOs.RefreshMode.gc16, adapter.onFrame(&ctx, &canvas));

    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .shutter, .pressed = true } }));
    try std.testing.expectEqual(@as(usize, 1), adapter.inner.gal.count);

    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 536, .y = 704 } }));
    try std.testing.expectEqual(cam_sensor.AfState.scanning, adapter.inner.sensor_ctrl.af_state);

    // Bottom-left tap opens gallery and safely powers down sensor rails.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 120, .y = 1350 } }));
    try std.testing.expectEqual(cam_app.Screen.gallery, adapter.inner.screen);
    try std.testing.expect(!adapter.inner.sensor_ctrl.rails.isPowered());
    _ = adapter.onFrame(&ctx, &canvas);

    // Back from gallery returns to viewfinder; home exits cleanly.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .back, .pressed = true } }));
    try std.testing.expectEqual(cam_app.Screen.viewfinder, adapter.inner.screen);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .home, .pressed = true } }));
    try std.testing.expect(ctx.went_home);
    try std.testing.expect(!adapter.inner.sensor_ctrl.rails.isPowered());
}

test "camera os_adapter fault injection: OOB maxInt(u16) touch coords, zero viewport, and focus_lost/gained rails" {
    var adapter = Adapter(MockOs){};
    var ctx = MockOs.AppContext{ .viewport = .{ .x = 0, .y = 0, .w = 0, .h = 0 } };
    try adapter.init(&ctx);

    // Zero viewport must never divide by zero.
    _ = adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = std.math.maxInt(u16), .y = 0 } });

    // Extreme OOB touch x=65535 on viewfinder must clamp safely without @intCast overflow!
    ctx.viewport = .{ .x = 0, .y = 0, .w = 1072, .h = 1408 };
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = std.math.maxInt(u16), .y = 500 } }));
    try std.testing.expectEqual(@as(u8, 90), adapter.inner.sensor_ctrl.af_roi.x_pct);

    // focus_lost powers down rails cleanly, focus_gained restores them.
    _ = adapter.onEvent(&ctx, .focus_lost);
    try std.testing.expect(!adapter.inner.sensor_ctrl.rails.isPowered());
    _ = adapter.onEvent(&ctx, .focus_gained);
    try std.testing.expect(adapter.inner.sensor_ctrl.rails.isFullyActive());
}
