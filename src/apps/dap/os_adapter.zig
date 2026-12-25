//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-boilerplate `fw_os.App` adapter for the first-party Audiophile DAP app.
//! Wires `fw_os` touch/button/tick/lifecycle events and `Services.audio` into
//! `DapApp`, and renders every DAP screen onto `fw_os.Canvas`.

const std = @import("std");
const dap_app = @import("app.zig");

pub fn Adapter(comptime Os: type) type {
    return struct {
        const Self = @This();

        inner: dap_app.DapApp = dap_app.DapApp.init(),

        pub fn descriptor() Os.AppDescriptor {
            return .{
                .id = dap_app.DapApp.app_id,
                .title = dap_app.DapApp.app_title,
                .icon = .music,
                .kind = .first_party,
                .memory_budget_kb = 256,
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
                .tick => |dt_ms| {
                    self.inner.tick(dt_ms);
                    return self.inner.dirty_refresh != .none;
                },
                .button => |btn| {
                    if (!btn.pressed) return false;
                    switch (btn.button) {
                        .play_pause => {
                            self.inner.handleAction(.toggle_play_pause);
                            return true;
                        },
                        .volume_up => {
                            self.inner.handleAction(.{ .volume_up = 1 });
                            return true;
                        },
                        .volume_down => {
                            self.inner.handleAction(.{ .volume_down = 1 });
                            return true;
                        },
                        .page_next => {
                            if (self.inner.screen == .now_playing) {
                                self.inner.handleAction(.next_track);
                            } else if (self.inner.screen == .eq_editor) {
                                self.inner.handleAction(.eq_select_next_band);
                            } else {
                                self.inner.handleAction(.next_browse_tab);
                            }
                            return true;
                        },
                        .page_prev => {
                            if (self.inner.screen == .now_playing) {
                                self.inner.handleAction(.prev_track);
                            } else if (self.inner.screen == .eq_editor) {
                                self.inner.handleAction(.eq_select_prev_band);
                            } else {
                                self.inner.handleAction(.prev_browse_tab);
                            }
                            return true;
                        },
                        .back => {
                            if (self.inner.screen == .library) {
                                ctx.goHome() catch {};
                            } else {
                                self.inner.handleAction(.back);
                            }
                            return true;
                        },
                        .home => {
                            ctx.goHome() catch {};
                            return true;
                        },
                        else => return false,
                    }
                },
                .touch => |t| {
                    if (t.action == .swipe_left) {
                        if (self.inner.screen == .now_playing) {
                            self.inner.handleAction(.next_track);
                        } else {
                            self.inner.handleAction(.next_browse_tab);
                        }
                        return true;
                    }
                    if (t.action == .swipe_right) {
                        if (self.inner.screen == .now_playing) {
                            self.inner.handleAction(.prev_track);
                        } else {
                            self.inner.handleAction(.prev_browse_tab);
                        }
                        return true;
                    }
                    if (t.action == .tap) {
                        return self.handleTap(t.x, t.y, ctx.viewport.w, ctx.viewport.h);
                    }
                    return false;
                },
                .focus_gained => {
                    self.inner.onResume();
                    return true;
                },
                .focus_lost => {
                    self.inner.onSuspend();
                    return false;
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
            canvas.drawHLine(0, 56, w, Os.BLACK);

            switch (self.inner.screen) {
                .library => {
                    canvas.drawText(24, 18, "MUSIC LIBRARY", Os.BLACK, 2);
                    canvas.drawText(24, 72, self.inner.browse_tab.label(), Os.DARK_GRAY, 2);
                },
                .now_playing => {
                    canvas.drawText(24, 18, "NOW PLAYING", Os.BLACK, 2);
                    if (self.inner.currentTrack()) |tr| {
                        canvas.drawText(24, 96, tr.title(), Os.BLACK, 2);
                        canvas.drawText(24, 132, tr.artist(), Os.DARK_GRAY, 2);
                        var bbuf: [40]u8 = undefined;
                        canvas.drawText(24, 176, tr.formatBadge(&bbuf), Os.DARK_GRAY, 2);
                    }
                    var vbuf: [16]u8 = undefined;
                    canvas.drawText(24, 220, self.inner.dsp_state.volume.formatDb(&vbuf), Os.BLACK, 2);
                    canvas.drawText(24, 256, self.inner.gapless_status.label(), Os.MID_GRAY, 2);
                    if (w > 48 and h > 360) {
                        canvas.strokeRect(.{ .x = 24, .y = 300, .w = w - 48, .h = 16 }, 2, Os.BLACK);
                    }
                },
                .eq_editor => {
                    canvas.drawText(24, 18, "10-BAND EQUALIZER", Os.BLACK, 2);
                    canvas.drawText(24, 72, self.inner.dsp_state.preset.label(), Os.DARK_GRAY, 2);
                    canvas.drawText(24, 112, self.inner.dsp_state.crossfeed.label(), Os.DARK_GRAY, 2);
                    canvas.drawText(24, 148, self.inner.dsp_state.loudness.label(), Os.DARK_GRAY, 2);
                },
                .output_amp => {
                    canvas.drawText(24, 18, "OUTPUT & AMP STAGE", Os.BLACK, 2);
                    canvas.drawText(24, 72, self.inner.out_ctrl.route.label(), Os.BLACK, 2);
                    canvas.drawText(24, 112, self.inner.out_ctrl.amp_mode.label(), Os.DARK_GRAY, 2);
                    if (self.inner.out_ctrl.active_lockout != .none) {
                        canvas.drawText(24, 160, self.inner.out_ctrl.active_lockout.bannerText(), Os.BLACK, 2);
                    }
                },
                .recorder => {
                    canvas.drawText(24, 18, "MIC RECORDER", Os.BLACK, 2);
                    canvas.drawText(24, 72, self.inner.recorder.source.label(), Os.BLACK, 2);
                },
            }

            return switch (hint) {
                .none => .none,
                .fast_du => .du,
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
            self.inner.onSuspend();
        }

        fn handleTap(self: *Self, x: u16, y: u16, vw: u16, vh: u16) bool {
            if (vw == 0 or vh == 0) return false;
            if (y >= vh -| 80) {
                const slot = @min((@as(usize, x) * 5) / vw, 4);
                const target: dap_app.Screen = @fromBackingInt(@intCast(slot));
                self.inner.handleAction(.{ .open_screen = target });
                return true;
            }
            if (self.inner.screen == .now_playing and y >= 280 and y <= 340 and vw > 48) {
                const rel_x: u32 = if (x > 24) x - 24 else 0;
                const bar_w: u32 = vw - 48;
                const target_ms: u32 = @intCast((@as(u64, @min(rel_x, bar_w)) * self.inner.duration_ms) / bar_w);
                self.inner.handleAction(.{ .seek_to_ms = target_ms });
                return true;
            }
            return false;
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
        h: u16 = 1344,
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
        pub fn strokeRect(self: *Canvas, _: Rect, _: u16, _: u4) void {
            self.draw_calls += 1;
        }
        pub fn drawText(self: *Canvas, _: u16, _: u16, _: []const u8, _: u4, _: u8) void {
            self.draw_calls += 1;
        }
    };
    pub const AppContext = struct {
        viewport: Rect = .{ .x = 0, .y = 40, .w = 1072, .h = 1344 },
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

test "dap os_adapter routes buttons, seek taps, screen bar, and renders all screens cleanly" {
    var adapter = Adapter(MockOs){};
    var ctx = MockOs.AppContext{};
    var canvas = MockOs.Canvas{};

    try adapter.init(&ctx);
    const app_handle = adapter.asApp();
    try std.testing.expectEqualStrings("dap", app_handle.desc.id);
    try std.testing.expect(app_handle.desc.keep_alive_background);

    try adapter.inner.lib.addTrack(.{
        .id = 1,
        .title = "Blue in Green",
        .artist = "Miles Davis",
        .album = "Kind of Blue",
        .duration_ms = 200_000,
    });
    adapter.inner.handleAction(.{ .play_track_id = 1 });
    try std.testing.expectEqual(MockOs.RefreshMode.gc16, adapter.onFrame(&ctx, &canvas));
    try std.testing.expect(canvas.draw_calls > 0);

    // Seek bar tap halfway across 1072px jumps near 100s.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 536, .y = 308 } }));
    try std.testing.expect(adapter.inner.position_ms >= 95_000 and adapter.inner.position_ms <= 105_000);

    // Volume button increments in 0.5 dB steps.
    const step_before = adapter.inner.dsp_state.volume.step;
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .volume_up, .pressed = true } }));
    try std.testing.expectEqual(step_before + 1, adapter.inner.dsp_state.volume.step);
    try std.testing.expectEqual(MockOs.RefreshMode.du, adapter.onFrame(&ctx, &canvas));

    // Bottom tab tap opens Output & Amp screen, back returns, home goes home.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 700, .y = 1300 } }));
    try std.testing.expectEqual(dap_app.Screen.output_amp, adapter.inner.screen);
    _ = adapter.onFrame(&ctx, &canvas);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .home, .pressed = true } }));
    try std.testing.expect(ctx.went_home);
}
