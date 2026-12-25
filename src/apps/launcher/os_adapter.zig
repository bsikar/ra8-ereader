//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-boilerplate `fw_os.App` adapter for the first-party Home Launcher app.
//! Dispatches app grid launches through `AppContext.launchApp`, synchronizes
//! frontlight sliders via `AppContext.setFrontlight`, and renders the 3x3
//! app grid, recent activity strip, and pull-down quick-toggles shade.

const std = @import("std");
const launcher_app = @import("app.zig");

pub fn Adapter(comptime Os: type) type {
    return struct {
        const Self = @This();

        inner: launcher_app.LauncherApp = launcher_app.LauncherApp.init(),

        pub fn descriptor() Os.AppDescriptor {
            return .{
                .id = launcher_app.LauncherApp.app_id,
                .title = launcher_app.LauncherApp.app_title,
                .icon = .launcher,
                .kind = .first_party,
                .memory_budget_kb = 192,
                .keep_alive_background = true,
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
                        .page_next => {
                            self.inner.handleAction(.next_page);
                            return true;
                        },
                        .page_prev => {
                            self.inner.handleAction(.prev_page);
                            return true;
                        },
                        .home => {
                            if (self.inner.shade.open) {
                                self.inner.handleAction(.shade_close);
                                return true;
                            }
                            return false;
                        },
                        .back => {
                            if (self.inner.shade.open) {
                                self.inner.handleAction(.shade_close);
                                return true;
                            }
                            return false;
                        },
                        else => return false,
                    }
                },
                .touch => |t| {
                    if (t.action == .swipe_down and t.y < 140) {
                        self.inner.handleAction(.shade_open);
                        return true;
                    }
                    if (t.action == .swipe_up and self.inner.shade.open) {
                        self.inner.handleAction(.shade_close);
                        return true;
                    }
                    if (t.action == .swipe_left and !self.inner.shade.open) {
                        self.inner.handleAction(.next_page);
                        return true;
                    }
                    if (t.action == .swipe_right and !self.inner.shade.open) {
                        self.inner.handleAction(.prev_page);
                        return true;
                    }
                    if (t.action == .tap) {
                        if (self.inner.shade.open) {
                            return self.handleShadeTap(ctx, t.x, t.y, ctx.viewport.w);
                        }
                        if (self.inner.hitTestGridTile(t.x, t.y, ctx.viewport.w, ctx.viewport.h)) |idx| {
                            self.inner.handleAction(.{ .select_tile_index = idx });
                            self.inner.handleAction(.launch_selected);
                            if (self.inner.consumeLaunchIntent()) |target_id| {
                                ctx.launchApp(target_id) catch {};
                            }
                            return true;
                        }
                    }
                    return false;
                },
                .focus_gained => {
                    self.inner.shade.setOpen(false);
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
            const h = canvas.height();
            canvas.clear(Os.WHITE);

            if (self.inner.shade.open) {
                canvas.fillRect(.{ .x = 0, .y = 0, .w = w, .h = @min(h, 460) }, Os.LIGHT_GRAY);
                canvas.drawText(24, 24, "QUICK TOGGLES", Os.BLACK, 2);
                canvas.drawText(24, 96, self.inner.shade.audio_route.label(), Os.BLACK, 2);
                canvas.drawText(24, 140, self.inner.shade.refresh_mode.label(), Os.DARK_GRAY, 2);
            } else {
                const page_entries = self.inner.reg.pageSlice();
                const cols: u16 = self.inner.reg.grid_cols;
                const cell_w = if (cols > 0) w / cols else w;
                for (page_entries, 0..) |*entry, i| {
                    const col: u16 = @intCast(i % cols);
                    const row: u16 = @intCast(i / cols);
                    const x: u16 = col * cell_w + 24;
                    const y: u16 = 64 + row * 240;
                    canvas.strokeRect(.{ .x = x, .y = y, .w = cell_w -| 48, .h = 180 }, 2, Os.BLACK);
                    canvas.drawText(x + 12, y + 132, entry.title(), Os.BLACK, 2);
                }

                const recent_y: u16 = @intCast((@as(u32, h) * 68) / 100);
                canvas.drawHLine(16, recent_y, w -| 32, Os.DARK_GRAY);
                canvas.drawText(24, recent_y + 16, "RECENT ACTIVITY", Os.DARK_GRAY, 2);
                for (self.inner.recent_feed.slice(), 0..) |*item, i| {
                    if (i >= 3) break;
                    const ry: u16 = @intCast(recent_y + 56 + i * 48);
                    canvas.drawText(24, ry, item.label(), Os.BLACK, 2);
                }
            }

            if (self.inner.shade.consumeManualRefresh()) {
                return .gc16;
            }
            return switch (hint) {
                .none => .none,
                .fast_du => .du,
                .quality_gc16 => .gc16,
            };
        }

        pub fn onSuspend(self: *Self, ctx: *Os.AppContext) void {
            _ = ctx;
            self.inner.shade.setOpen(false);
        }

        pub fn onResume(self: *Self, ctx: *Os.AppContext) void {
            _ = ctx;
            self.inner.dirty_refresh = .quality_gc16;
        }

        pub fn deinit(self: *Self, ctx: *Os.AppContext) void {
            _ = self;
            _ = ctx;
        }

        fn handleShadeTap(self: *Self, ctx: *Os.AppContext, x: u16, y: u16, vw: u16) bool {
            if (vw == 0) return false;
            if (y > 460) {
                self.inner.handleAction(.shade_close);
                return true;
            }
            if (y >= 180 and y < 260) {
                const pct: u8 = @intCast((@as(u32, x) * 100) / vw);
                self.inner.handleAction(.{ .shade_set_warm = pct });
                ctx.setFrontlight(self.inner.shade.frontlight_warm_pct, self.inner.shade.frontlight_cool_pct);
                return true;
            }
            if (y >= 260 and y < 340) {
                const pct: u8 = @intCast((@as(u32, x) * 100) / vw);
                self.inner.handleAction(.{ .shade_set_cool = pct });
                ctx.setFrontlight(self.inner.shade.frontlight_warm_pct, self.inner.shade.frontlight_cool_pct);
                return true;
            }
            if (y >= 340) {
                const quarter = vw / 4;
                if (x < quarter) {
                    self.inner.handleAction(.shade_toggle_wifi);
                } else if (x < quarter * 2) {
                    self.inner.handleAction(.shade_toggle_bt);
                } else if (x < quarter * 3) {
                    self.inner.handleAction(.shade_cycle_audio_route);
                } else {
                    self.inner.handleAction(.shade_cycle_refresh_mode);
                }
                return true;
            }
            return false;
        }
    };
}

const MockOs = struct {
    pub const BLACK: u4 = 0;
    pub const DARK_GRAY: u4 = 4;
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
        pub fn strokeRect(self: *Canvas, _: Rect, _: u16, _: u4) void {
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
        launched_buf: [32]u8 = @splat(0),
        launched_len: usize = 0,
        warm: u8 = 0,
        cool: u8 = 0,
        pub fn launchApp(self: *AppContext, id: []const u8) Error!void {
            const n = @min(id.len, 32);
            @memcpy(self.launched_buf[0..n], id[0..n]);
            self.launched_len = n;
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

test "launcher os_adapter launches tile via AppContext and controls quick shade sliders and toggles" {
    var adapter = Adapter(MockOs){};
    var ctx = MockOs.AppContext{};
    var canvas = MockOs.Canvas{};

    try adapter.init(&ctx);
    try std.testing.expectEqual(MockOs.RefreshMode.gc16, adapter.onFrame(&ctx, &canvas));

    // Tap tile 1 (Music/DAP) in top-middle cell.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 500, .y = 120 } }));
    try std.testing.expectEqualStrings("dap", ctx.launched_buf[0..ctx.launched_len]);

    // Swipe down opens quick toggles shade, sliders & toggles work, swipe up closes.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .swipe_down, .x = 500, .y = 60 } }));
    try std.testing.expect(adapter.inner.shade.open);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 536, .y = 220 } }));
    try std.testing.expectEqual(@as(u8, 50), ctx.warm);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 804, .y = 300 } }));
    try std.testing.expectEqual(@as(u8, 75), ctx.cool);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 100, .y = 380 } }));
    try std.testing.expect(adapter.inner.shade.wifi_enabled);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 350, .y = 380 } }));
    try std.testing.expect(adapter.inner.shade.bt_enabled);
    try std.testing.expectEqual(MockOs.RefreshMode.du, adapter.onFrame(&ctx, &canvas));
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .swipe_up, .x = 500, .y = 200 } }));
    try std.testing.expect(!adapter.inner.shade.open);
}
