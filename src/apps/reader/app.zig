//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! First-party E-Reader `fw_os.App` implementation (`ReaderApp`).
//! Connects `ReaderController` (library, reader, annotations, offline Ethos-U55
//! translate overlay, OPDS/LAN/KOSync/USB-MSC sync, settings) and `render.zig`
//! cleanly to `libs/fw_os/` with zero heap allocation in steady-state tick.

const std = @import("std");
const os = @import("fw_os");
const controller_mod = @import("controller.zig");
const reader_mod = @import("reader.zig");
const render_mod = @import("render.zig");
const translate_mod = @import("translate_overlay.zig");

pub const ReaderController = controller_mod.ReaderController;
pub const Screen = controller_mod.Screen;
pub const RefreshHint = reader_mod.RefreshHint;
pub const ThemeMode = render_mod.ThemeMode;
pub const RenderStats = render_mod.RenderStats;

pub const APP_DESCRIPTOR = os.AppDescriptor{
    .id = "reader",
    .title = "E-Reader",
    .icon = .reader,
    .kind = .first_party,
    .memory_budget_kb = 512,
    .keep_alive_background = false,
};

pub const ReaderApp = struct {
    ctrl: ReaderController = ReaderController.init(),
    theme: ThemeMode = .light,
    initialized: bool = false,
    frame_count: u32 = 0,
    last_render_stats: RenderStats = .{},
    last_tap_ms: u64 = 0,
    last_tap_x: u16 = 0,
    last_tap_y: u16 = 0,

    pub fn create() ReaderApp {
        return .{};
    }

    pub fn asApp(self: *ReaderApp) os.App {
        return os.App.from(ReaderApp, self, APP_DESCRIPTOR);
    }

    pub fn setThemeMode(self: *ReaderApp, mode: ThemeMode) void {
        if (self.theme != mode) {
            self.theme = mode;
            self.ctrl.needs_redraw = true;
            self.ctrl.pending_refresh = .gc16_full;
        }
    }

    pub fn init(self: *ReaderApp, ctx: *os.AppContext) anyerror!void {
        self.ctrl.setViewport(ctx.viewport.w, ctx.viewport.h);
        self.ctrl.setClockSec(ctx.uptime_ms / 1000);
        self.syncHardwareSettings(ctx);
        self.initialized = true;
    }

    pub fn onEvent(self: *ReaderApp, ctx: *os.AppContext, ev: os.Event) bool {
        self.ctrl.setViewport(ctx.viewport.w, ctx.viewport.h);
        self.ctrl.setClockSec(ctx.uptime_ms / 1000);

        const handled: bool = switch (ev) {
            .touch => |t| self.handleTouch(ctx, t),
            .button => |b| self.handleButton(ctx, b),
            .tick => |dt_ms| blk: {
                self.ctrl.onTick(dt_ms);
                break :blk self.ctrl.needs_redraw;
            },
            .memory_pressure => |level| blk: {
                if (level == .critical or level == .low) {
                    self.ctrl.translate.onSuspend();
                }
                break :blk false;
            },
            .focus_gained => blk: {
                self.ctrl.onResume();
                break :blk true;
            },
            .focus_lost => blk: {
                self.ctrl.onSuspend();
                break :blk false;
            },
            .service => false,
        };

        self.syncHardwareSettings(ctx);
        return handled;
    }

    pub fn onFrame(self: *ReaderApp, ctx: *os.AppContext, canvas: *os.Canvas) os.RefreshMode {
        self.ctrl.setViewport(canvas.width(), canvas.height());
        self.syncHardwareSettings(ctx);

        const hint = self.ctrl.takePendingRefresh();
        if (hint == .none) return .none;

        self.frame_count +|= 1;
        self.last_render_stats = render_mod.renderScreen(&self.ctrl, canvas, self.theme);

        const mode = mapRefreshHint(hint);
        canvas.requestRefresh(canvas.bounds(), mode);
        return mode;
    }

    pub fn onSuspend(self: *ReaderApp, ctx: *os.AppContext) void {
        self.ctrl.setClockSec(ctx.uptime_ms / 1000);
        self.ctrl.onSuspend();
    }

    pub fn onResume(self: *ReaderApp, ctx: *os.AppContext) void {
        self.ctrl.setViewport(ctx.viewport.w, ctx.viewport.h);
        self.ctrl.setClockSec(ctx.uptime_ms / 1000);
        self.ctrl.onResume();
        self.syncHardwareSettings(ctx);
    }

    pub fn deinit(self: *ReaderApp, ctx: *os.AppContext) void {
        self.onSuspend(ctx);
        self.initialized = false;
    }

    fn handleTouch(self: *ReaderApp, ctx: *os.AppContext, t: os.TouchEvent) bool {
        return switch (t.action) {
            .tap => blk: {
                const is_double = self.isDoubleTap(ctx.uptime_ms, t.x, t.y);
                self.last_tap_ms = ctx.uptime_ms;
                self.last_tap_x = t.x;
                self.last_tap_y = t.y;
                if (is_double and self.ctrl.screen == .reading) {
                    break :blk self.ctrl.handleDoubleTap(t.x, t.y);
                }
                break :blk self.ctrl.handleTap(t.x, t.y);
            },
            .long_press => blk: {
                if (self.ctrl.screen == .reading) {
                    _ = self.ctrl.toggleCurrentPageBookmark("Quick Bookmark") catch false;
                    break :blk true;
                }
                break :blk false;
            },
            .swipe_left => self.ctrl.handleSwipe(.left),
            .swipe_right => self.ctrl.handleSwipe(.right),
            .swipe_up => self.ctrl.handleSwipe(.up),
            .swipe_down => self.ctrl.handleSwipe(.down),
            .pinch_in, .pinch_out => self.ctrl.handlePinch(t.scale_permille),
            .down, .move, .up, .cancel => false,
        };
    }

    fn handleButton(self: *ReaderApp, ctx: *os.AppContext, b: os.ButtonEvent) bool {
        if (!b.pressed) return false;
        return switch (b.button) {
            .page_next => self.ctrl.handleButton(.page_next),
            .page_prev => self.ctrl.handleButton(.page_prev),
            .back => blk: {
                if (self.ctrl.screen == .library) {
                    ctx.goHome() catch {};
                    break :blk true;
                }
                break :blk self.ctrl.handleButton(.back);
            },
            .home => blk: {
                self.ctrl.onSuspend();
                ctx.goHome() catch {};
                break :blk true;
            },
            .volume_up => self.ctrl.handleButton(.zoom_in),
            .volume_down => self.ctrl.handleButton(.zoom_out),
            .shutter => self.ctrl.handleButton(.translate_toggle),
            .power, .play_pause => false,
        };
    }

    fn isDoubleTap(self: *const ReaderApp, now_ms: u64, x: u16, y: u16) bool {
        if (self.last_tap_ms == 0 or now_ms < self.last_tap_ms) return false;
        if (now_ms - self.last_tap_ms > 380) return false;
        const dx = if (x >= self.last_tap_x) x - self.last_tap_x else self.last_tap_x - x;
        const dy = if (y >= self.last_tap_y) y - self.last_tap_y else self.last_tap_y - y;
        return dx <= 48 and dy <= 48;
    }

    fn syncHardwareSettings(self: *ReaderApp, ctx: *os.AppContext) void {
        if (self.ctrl.frontlight_dirty) {
            const fl = self.ctrl.settings.frontlight;
            const b: u16 = @min(fl.brightness_pct, 100);
            const w: u16 = @min(fl.warmth_pct, 100);
            const warm: u8 = @intCast((b * w) / 100);
            const cool: u8 = @intCast((b * (100 - w)) / 100);
            ctx.setFrontlight(warm, cool);
            self.ctrl.frontlight_dirty = false;
        }
        if (self.ctrl.cadence_dirty) {
            ctx.setGc16Cadence(self.ctrl.settings.gc16_cadence);
            self.ctrl.cadence_dirty = false;
        }
    }
};

fn mapRefreshHint(hint: RefreshHint) os.RefreshMode {
    return switch (hint) {
        .none => .none,
        .a2_pan => .a2,
        .du_fast => .du,
        .gc16_full => .gc16,
    };
}

test "ReaderApp integrates cleanly with fw_os.Os lifecycle, events, and rendering" {
    var runtime = os.Os.init(.{});
    defer runtime.deinit();

    var reader_app = ReaderApp.create();
    _ = try reader_app.ctrl.shelf.addBook(.{
        .id = 1,
        .title = "Dune",
        .author = "Frank Herbert",
        .format = .epub,
        .total_pages = 50,
    });

    _ = try runtime.registerApp(reader_app.asApp());
    try runtime.launchApp("reader");
    try std.testing.expect(reader_app.initialized);

    const t0 = runtime.runTick(16);
    try std.testing.expect(t0.flushed);
    try std.testing.expectEqual(@as(u32, 1), reader_app.frame_count);
    try std.testing.expectEqual(@as(u32, 0), reader_app.last_render_stats.oob_draws);

    try reader_app.ctrl.openBookById(1);
    _ = runtime.runTick(16);
    try std.testing.expectEqual(Screen.reading, reader_app.ctrl.screen);

    try std.testing.expect(runtime.pushButton(.{ .button = .page_next, .pressed = true }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(@as(u32, 1), reader_app.ctrl.engine.current_page);

    try std.testing.expect(runtime.pushTouch(.{ .action = .swipe_left, .x = 500, .y = 700 }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(@as(u32, 2), reader_app.ctrl.engine.current_page);

    try std.testing.expect(runtime.pushButton(.{ .button = .volume_up, .pressed = true }));
    _ = runtime.runTick(16);
    try std.testing.expect(reader_app.ctrl.engine.zoom.isZoomed());

    try std.testing.expect(runtime.pushButton(.{ .button = .shutter, .pressed = true }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(translate_mod.OverlayStatus.fallback_no_npu, reader_app.ctrl.translate.status);
}

test "ReaderApp renders all screens in Light and Dark themes with zero OOB draws" {
    var runtime = os.Os.init(.{});
    defer runtime.deinit();

    var reader_app = ReaderApp.create();
    _ = try reader_app.ctrl.shelf.addBook(.{
        .id = 2,
        .title = "Akira Vol 1",
        .author = "Katsuhiro Otomo",
        .format = .manga,
        .total_pages = 30,
    });
    _ = try runtime.registerApp(reader_app.asApp());
    try runtime.launchApp("reader");
    _ = runtime.runTick(16);

    reader_app.ctrl.updateFrontlightPreset(.night_amber);
    reader_app.ctrl.updateGc16Cadence(9);
    _ = runtime.runTick(16);
    try std.testing.expect(!reader_app.ctrl.frontlight_dirty);
    try std.testing.expect(!reader_app.ctrl.cadence_dirty);

    try reader_app.ctrl.openBookById(2);
    try reader_app.ctrl.engine.addTocEntry("Chapter 1", 0, 0, 0);
    _ = runtime.runTick(16);

    try std.testing.expect(runtime.pushTouch(.{ .action = .long_press, .x = 500, .y = 500 }));
    _ = runtime.runTick(16);
    try std.testing.expect(reader_app.ctrl.annotations.isPageBookmarked(2, 0));

    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = 500, .y = 600 }));
    _ = runtime.runTick(100);
    try std.testing.expect(runtime.pushTouch(.{ .action = .tap, .x = 505, .y = 602 }));
    _ = runtime.runTick(100);
    try std.testing.expect(reader_app.ctrl.engine.zoom.isZoomed());

    // Switch to Dark theme and render all screens.
    reader_app.setThemeMode(.dark);
    for ([_]Screen{ .library, .reading, .toc, .annotations, .sync, .settings, .kosync_conflict }) |scr| {
        reader_app.ctrl.navigate(scr);
        const tick = runtime.runTick(16);
        try std.testing.expect(tick.flushed);
        try std.testing.expectEqual(@as(u32, 0), reader_app.last_render_stats.oob_draws);
        try std.testing.expectEqual(ThemeMode.dark, reader_app.last_render_stats.theme);
    }

    _ = reader_app.ctrl.toggleTranslateOverlay();
    reader_app.ctrl.onSuspend();
    reader_app.ctrl.onResume();
    _ = runtime.runTick(16);
}
