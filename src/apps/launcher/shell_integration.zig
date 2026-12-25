//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Phase 6 shell integration for the first-party Home Launcher:
//! unites `fw_os.status_bar` (`StatusBarController` + `StatusBarModel.fromServices`),
//! `fw_drv_display.compositor` (`Compositor` layering app viewport, status bar,
//! mini audio bar, quick shade, and modal dialog with Light/Dark theme polarity
//! and GC16 full-refresh trigger), and `fw_os.input_buttons` (`ButtonInputProcessor`
//! chords: `power+vol_down` screenshot, `page_top+page_bottom` GC16 refresh,
//! `power_short_sleep`, 3 s `power_long_shutdown`, and 10 s `force_reset`).

const std = @import("std");
const app_mod = @import("app.zig");

pub const LauncherApp = app_mod.LauncherApp;

/// Canonical static layer IDs registered in `fw_drv_display.compositor.Compositor`.
pub const ShellLayerId = struct {
    pub const app_viewport: u8 = 1;
    pub const status_bar: u8 = 2;
    pub const mini_audio_bar: u8 = 3;
    pub const quick_shade: u8 = 4;
    pub const modal_dialog: u8 = 5;
};

pub const ShellChordDispatch = struct {
    actions_processed: u16 = 0,
    screenshot_requested: bool = false,
    gc16_refresh_requested: bool = false,
    sleep_requested: bool = false,
    shutdown_requested: bool = false,
    force_reset_requested: bool = false,
    home_pressed: bool = false,
    back_pressed: bool = false,
};

pub const ShellFrameSummary = struct {
    status_bar_redrawn: bool = false,
    drawn_layers: u8 = 0,
    occluded_layers: u8 = 0,
    backdrop_dim_applied: bool = false,
    dark_inverted: bool = false,
    surface_crc32: u32 = 0,
    gc16_triggered: bool = false,
};

/// Comptime-generic bridge uniting `fw_os` (`status_bar`, `input_buttons`,
/// `Services`, `ui.Theme`, `Canvas`) and `fw_drv_display.compositor` into `LauncherApp`.
pub fn LauncherShellBridge(comptime Os: type, comptime DrvDisplay: type) type {
    return struct {
        pub const LayerCallbacks = struct {
            app_ctx: ?*anyopaque = null,
            app_draw: DrvDisplay.compositor.LayerDrawFn,
            status_ctx: ?*anyopaque = null,
            status_draw: DrvDisplay.compositor.LayerDrawFn,
            mini_audio_ctx: ?*anyopaque = null,
            mini_audio_draw: DrvDisplay.compositor.LayerDrawFn,
            shade_ctx: ?*anyopaque = null,
            shade_draw: DrvDisplay.compositor.LayerDrawFn,
            modal_ctx: ?*anyopaque = null,
            modal_draw: DrvDisplay.compositor.LayerDrawFn,
        };

        /// Register the 5 standard shell layers (app viewport, status bar,
        /// mini audio bar, quick shade, and modal dialog) into `Compositor`.
        pub fn registerStandardLayers(
            comp: *DrvDisplay.compositor.Compositor,
            screen_w: u16,
            screen_h: u16,
            status_h: u16,
            mini_h: u16,
            cb: LayerCallbacks,
        ) !void {
            const safe_status_h: u16 = @min(status_h, screen_h);
            const body_h: u16 = screen_h - safe_status_h;
            const safe_mini_h: u16 = @min(mini_h, body_h);
            const mini_y: u16 = screen_h - safe_mini_h;
            const shade_h: u16 = @intCast(@min(@as(u32, screen_h), (@as(u32, screen_h) * 42) / 100));
            const modal_w: u16 = @intCast((@as(u32, screen_w) * 76) / 100);
            const modal_h: u16 = @intCast((@as(u32, screen_h) * 28) / 100);
            const modal_x: u16 = (screen_w - modal_w) / 2;
            const modal_y: u16 = (screen_h - modal_h) / 2;

            try comp.addLayer(.{
                .id = ShellLayerId.app_viewport,
                .role = .app_viewport,
                .bounds = .{ .x = 0, .y = safe_status_h, .w = screen_w, .h = body_h },
                .visible = true,
                .opaque_fill = true,
                .ctx = cb.app_ctx,
                .draw_fn = cb.app_draw,
            });
            try comp.addLayer(.{
                .id = ShellLayerId.status_bar,
                .role = .status_bar,
                .bounds = .{ .x = 0, .y = 0, .w = screen_w, .h = safe_status_h },
                .visible = true,
                .opaque_fill = true,
                .ctx = cb.status_ctx,
                .draw_fn = cb.status_draw,
            });
            try comp.addLayer(.{
                .id = ShellLayerId.mini_audio_bar,
                .role = .mini_audio_bar,
                .bounds = .{ .x = 0, .y = mini_y, .w = screen_w, .h = safe_mini_h },
                .visible = false,
                .opaque_fill = true,
                .ctx = cb.mini_audio_ctx,
                .draw_fn = cb.mini_audio_draw,
            });
            try comp.addLayer(.{
                .id = ShellLayerId.quick_shade,
                .role = .quick_shade,
                .bounds = .{ .x = 0, .y = safe_status_h, .w = screen_w, .h = shade_h },
                .visible = false,
                .opaque_fill = true,
                .backdrop_dim = true,
                .ctx = cb.shade_ctx,
                .draw_fn = cb.shade_draw,
            });
            try comp.addLayer(.{
                .id = ShellLayerId.modal_dialog,
                .role = .modal_dialog,
                .bounds = .{ .x = modal_x, .y = modal_y, .w = modal_w, .h = modal_h },
                .visible = false,
                .opaque_fill = true,
                .backdrop_dim = true,
                .ctx = cb.modal_ctx,
                .draw_fn = cb.modal_draw,
            });
        }

        /// Sync layer visibility and Light/Dark theme polarity into `Compositor`.
        pub fn syncShellLayers(
            comp: *DrvDisplay.compositor.Compositor,
            app: *const LauncherApp,
            show_mini_audio: bool,
            show_modal: bool,
            dark_mode: bool,
        ) !void {
            try comp.setVisible(ShellLayerId.mini_audio_bar, show_mini_audio);
            try comp.setVisible(ShellLayerId.quick_shade, app.shade.open);
            try comp.setVisible(ShellLayerId.modal_dialog, show_modal);
            comp.setTheme(if (dark_mode) .dark else .light);
        }

        /// Refresh `StatusBarModel` via `fromServices`, redraw status bar if
        /// changed, honor GC16 full-refresh triggers, and compose the frame.
        pub fn renderStatusBarAndCompose(
            comp: *DrvDisplay.compositor.Compositor,
            status_ctrl: *Os.StatusBarController,
            services: *const Os.Services,
            fl: Os.FrontlightState,
            hour: u8,
            minute: u8,
            theme: *const Os.ui.Theme,
            status_canvas: *Os.Canvas,
            front_surface: *DrvDisplay.blit.Surface,
            force_gc16: bool,
        ) !ShellFrameSummary {
            const model = Os.StatusBarModel.fromServices(services, fl, hour, minute);
            const redrawn = status_ctrl.renderIfChanged(&model, theme, status_canvas);
            if (redrawn) {
                try comp.markLayerDirty(ShellLayerId.status_bar);
            }
            if (force_gc16) {
                comp.invalidateAll();
            }
            const res = comp.compose(front_surface);
            return .{
                .status_bar_redrawn = redrawn,
                .drawn_layers = res.drawn_layers,
                .occluded_layers = res.occluded_layers,
                .backdrop_dim_applied = res.backdrop_dim_applied,
                .dark_inverted = res.dark_inverted,
                .surface_crc32 = res.surface_crc32,
                .gc16_triggered = force_gc16,
            };
        }

        /// Update `ButtonInputProcessor` and dispatch system chords
        /// (`screenshot`, `page_both_refresh`, `power_short_sleep`,
        /// `power_long_shutdown`, `force_reset`) into Launcher & Compositor.
        pub fn processButtonChords(
            app: *LauncherApp,
            proc: *Os.ButtonInputProcessor,
            comp: *DrvDisplay.compositor.Compositor,
            raw_mask: u16,
            dt_ms: u32,
        ) ShellChordDispatch {
            _ = proc.update(raw_mask, dt_ms);
            var out = ShellChordDispatch{};
            while (proc.popAction()) |act| {
                out.actions_processed +|= 1;
                switch (act) {
                    .chord => |c| switch (c) {
                        .screenshot => {
                            out.screenshot_requested = true;
                        },
                        .page_both_refresh => {
                            out.gc16_refresh_requested = true;
                            comp.invalidateAll();
                            app.handleAction(.shade_full_refresh);
                        },
                        .power_short_sleep => {
                            out.sleep_requested = true;
                            if (app.shade.open) {
                                app.handleAction(.shade_close);
                            }
                        },
                        .power_long_shutdown => {
                            out.shutdown_requested = true;
                        },
                        .force_reset => {
                            out.force_reset_requested = true;
                        },
                        .camera_af_lock, .camera_af_release => {},
                    },
                    .button => |be| if (be.pressed) {
                        if (be.button == .home) {
                            out.home_pressed = true;
                            if (app.shade.open) app.handleAction(.shade_close);
                        } else if (be.button == .back) {
                            out.back_pressed = true;
                            if (app.shade.open) app.handleAction(.shade_close);
                        }
                    },
                    .button_repeat => {},
                }
            }
            return out;
        }
    };
}

test "LauncherShellBridge: 5-layer Compositor, StatusBarController, Light/Dark polarity, and system chords" {
    const FakeOs = struct {
        pub const Services = struct { dummy: u8 = 0 };
        pub const FrontlightState = struct { warm_pct: u8 = 30, cool_pct: u8 = 30 };
        pub const Canvas = struct { paints: u32 = 0 };
        pub const ui = struct {
            pub const Theme = struct { dark: bool = false };
        };
        pub const StatusBarModel = struct {
            hour: u8,
            minute: u8,
            pub fn fromServices(_: *const Services, _: FrontlightState, hour: u8, minute: u8) StatusBarModel {
                return .{ .hour = hour, .minute = minute };
            }
        };
        pub const StatusBarController = struct {
            last_minute: ?u8 = null,
            pub fn renderIfChanged(self: *StatusBarController, m: *const StatusBarModel, _: *const ui.Theme, c: *Canvas) bool {
                if (self.last_minute == m.minute) return false;
                self.last_minute = m.minute;
                c.paints += 1;
                return true;
            }
        };
        pub const Button = enum(u8) { page_next, page_prev, volume_up, volume_down, home, back, power, play_pause, shutter };
        pub const ButtonEvent = struct { button: Button, pressed: bool, long_press: bool = false };
        pub const SystemChord = enum(u8) { screenshot, camera_af_lock, camera_af_release, power_short_sleep, power_long_shutdown, force_reset, page_both_refresh };
        pub const InputAction = union(enum) { button: ButtonEvent, button_repeat: Button, chord: SystemChord };
        pub const ButtonInputProcessor = struct {
            queue: [8]InputAction = undefined,
            head: usize = 0,
            tail: usize = 0,
            pub fn update(self: *ButtonInputProcessor, raw_mask: u16, _: u32) usize {
                self.head = 0;
                self.tail = 0;
                if ((raw_mask & 0x01) != 0) {
                    self.queue[self.tail] = .{ .chord = .screenshot };
                    self.tail += 1;
                }
                if ((raw_mask & 0x02) != 0) {
                    self.queue[self.tail] = .{ .chord = .page_both_refresh };
                    self.tail += 1;
                }
                if ((raw_mask & 0x04) != 0) {
                    self.queue[self.tail] = .{ .chord = .power_short_sleep };
                    self.tail += 1;
                }
                if ((raw_mask & 0x08) != 0) {
                    self.queue[self.tail] = .{ .chord = .power_long_shutdown };
                    self.tail += 1;
                }
                if ((raw_mask & 0x10) != 0) {
                    self.queue[self.tail] = .{ .chord = .force_reset };
                    self.tail += 1;
                }
                return self.tail;
            }
            pub fn popAction(self: *ButtonInputProcessor) ?InputAction {
                if (self.head >= self.tail) return null;
                const v = self.queue[self.head];
                self.head += 1;
                return v;
            }
        };
    };

    const FakeDrvDisplay = struct {
        pub const blit = struct {
            pub const Rect = struct { x: u16, y: u16, w: u16, h: u16 };
            pub const Surface = struct { dummy: u8 = 0 };
        };
        pub const compositor = struct {
            pub const ThemeMode = enum(u8) { light, dark };
            pub const LayerRole = enum(u8) { app_viewport, status_bar, mini_audio_bar, quick_shade, modal_dialog, toast_banner, custom };
            pub const LayerDrawFn = *const fn (ctx: ?*anyopaque, s: *blit.Surface, clip: blit.Rect) void;
            pub const LayerSpec = struct {
                id: u8,
                role: LayerRole = .custom,
                bounds: blit.Rect,
                visible: bool = true,
                opaque_fill: bool = true,
                backdrop_dim: bool = false,
                ctx: ?*anyopaque = null,
                draw_fn: LayerDrawFn,
            };
            pub const ComposeResult = struct {
                drawn_layers: u8 = 0,
                occluded_layers: u8 = 0,
                backdrop_dim_applied: bool = false,
                dark_inverted: bool = false,
                surface_crc32: u32 = 0x1234_5678,
            };
            pub const Compositor = struct {
                specs: [8]LayerSpec = undefined,
                count: usize = 0,
                theme: ThemeMode = .light,
                invalidated: u32 = 0,
                dirty_marks: u32 = 0,
                pub fn addLayer(self: *Compositor, spec: LayerSpec) !void {
                    self.specs[self.count] = spec;
                    self.count += 1;
                }
                pub fn setVisible(self: *Compositor, id: u8, visible: bool) !void {
                    for (self.specs[0..self.count]) |*s| {
                        if (s.id == id) {
                            s.visible = visible;
                            return;
                        }
                    }
                    return error.LayerNotFound;
                }
                pub fn markLayerDirty(self: *Compositor, _: u8) !void {
                    self.dirty_marks += 1;
                }
                pub fn setTheme(self: *Compositor, t: ThemeMode) void {
                    self.theme = t;
                }
                pub fn invalidateAll(self: *Compositor) void {
                    self.invalidated += 1;
                }
                pub fn compose(self: *Compositor, _: *blit.Surface) ComposeResult {
                    var vis: u8 = 0;
                    var dim = false;
                    for (self.specs[0..self.count]) |s| {
                        if (s.visible) {
                            vis += 1;
                            if (s.backdrop_dim) dim = true;
                        }
                    }
                    return .{
                        .drawn_layers = vis,
                        .backdrop_dim_applied = dim,
                        .dark_inverted = self.theme == .dark,
                        .surface_crc32 = 0xA5A5_0000 | @as(u32, vis),
                    };
                }
            };
        };
    };

    const noop = struct {
        fn draw(_: ?*anyopaque, _: *FakeDrvDisplay.blit.Surface, _: FakeDrvDisplay.blit.Rect) void {}
    }.draw;

    const Bridge = LauncherShellBridge(FakeOs, FakeDrvDisplay);
    var comp = FakeDrvDisplay.compositor.Compositor{};
    try Bridge.registerStandardLayers(&comp, 1072, 1448, 48, 88, .{
        .app_draw = noop,
        .status_draw = noop,
        .mini_audio_draw = noop,
        .shade_draw = noop,
        .modal_draw = noop,
    });
    try std.testing.expectEqual(@as(usize, 5), comp.count);

    var app = LauncherApp.init();
    app.handleAction(.shade_open);
    try Bridge.syncShellLayers(&comp, &app, true, true, true);

    var status_ctrl = FakeOs.StatusBarController{};
    var svc = FakeOs.Services{};
    var status_canvas = FakeOs.Canvas{};
    var front = FakeDrvDisplay.blit.Surface{};
    const theme = FakeOs.ui.Theme{ .dark = true };

    const f1 = try Bridge.renderStatusBarAndCompose(&comp, &status_ctrl, &svc, .{}, 14, 30, &theme, &status_canvas, &front, false);
    try std.testing.expect(f1.status_bar_redrawn);
    try std.testing.expectEqual(@as(u8, 5), f1.drawn_layers);
    try std.testing.expect(f1.backdrop_dim_applied);
    try std.testing.expect(f1.dark_inverted);

    var proc = FakeOs.ButtonInputProcessor{};
    const chords = Bridge.processButtonChords(&app, &proc, &comp, 0x1F, 20);
    try std.testing.expect(chords.screenshot_requested);
    try std.testing.expect(chords.gc16_refresh_requested);
    try std.testing.expect(chords.sleep_requested);
    try std.testing.expect(chords.shutdown_requested);
    try std.testing.expect(chords.force_reset_requested);
    try std.testing.expect(!app.shade.open);
    try std.testing.expectEqual(@as(u32, 1), comp.invalidated);
}
