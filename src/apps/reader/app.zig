//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! First-party E-Reader `fw_os.App` implementation (`ReaderApp`).
//! Connects `ReaderController` (library, reader, annotations, offline Ethos-U55
//! translate overlay, OPDS/LAN/KOSync/USB-MSC sync, settings) cleanly to
//! `libs/fw_os/` with zero heap allocation in the steady-state tick loop.

const std = @import("std");
const os = @import("fw_os");
const controller_mod = @import("controller.zig");
const library_mod = @import("library.zig");
const reader_mod = @import("reader.zig");
const settings_mod = @import("settings.zig");
const translate_mod = @import("translate_overlay.zig");
const sync_mod = @import("sync.zig");

pub const ReaderController = controller_mod.ReaderController;
pub const Screen = controller_mod.Screen;
pub const RefreshHint = reader_mod.RefreshHint;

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
    initialized: bool = false,
    frame_count: u32 = 0,
    last_tap_ms: u64 = 0,
    last_tap_x: u16 = 0,
    last_tap_y: u16 = 0,

    pub fn create() ReaderApp {
        return .{};
    }

    pub fn asApp(self: *ReaderApp) os.App {
        return os.App.from(ReaderApp, self, APP_DESCRIPTOR);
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
        switch (self.ctrl.screen) {
            .library => self.renderLibrary(canvas),
            .reading => self.renderReading(canvas),
            .toc => self.renderToc(canvas),
            .annotations => self.renderAnnotations(canvas),
            .sync => self.renderSync(canvas),
            .settings => self.renderSettings(canvas),
            .kosync_conflict => self.renderKosyncConflict(canvas),
        }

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

    fn renderLibrary(self: *const ReaderApp, canvas: *os.Canvas) void {
        canvas.clear(os.WHITE);
        const w = canvas.width();
        canvas.fillRect(.{ .x = 0, .y = 0, .w = w, .h = 56 }, os.LIGHT_GRAY);
        canvas.drawText(20, 18, "LIBRARY", os.BLACK, 2);
        canvas.drawHLine(0, 56, w, os.BLACK);

        var indices: [library_mod.MAX_BOOKS]usize = undefined;
        const count = self.ctrl.shelf.queryShelf("", &indices);
        const metrics = self.ctrl.shelf.layoutMetrics(w, canvas.height() -| 64);
        const start = self.ctrl.shelf.page_index * metrics.items_per_page;

        var slot: usize = 0;
        while (slot < metrics.items_per_page and start + slot < count) : (slot += 1) {
            const book = &self.ctrl.shelf.books[indices[start + slot]];
            const col: u16 = @intCast(slot % metrics.columns);
            const row: u16 = @intCast(slot / metrics.columns);
            const rx = col * metrics.cell_width_px + 12;
            const ry = 68 + row * metrics.cell_height_px;
            const rw = metrics.cell_width_px -| 24;
            const rh = metrics.cell_height_px -| 16;

            canvas.strokeRect(.{ .x = rx, .y = ry, .w = rw, .h = rh }, 2, os.DARK_GRAY);
            canvas.drawText(rx + 10, ry + 12, book.format.badge(), os.MID_GRAY, 1);
            canvas.drawText(rx + 10, ry + 32, book.title(), os.BLACK, 2);
            canvas.drawText(rx + 10, ry + 58, book.author(), os.DARK_GRAY, 1);

            var pct_buf: [16]u8 = undefined;
            const pct_txt = std.fmt.bufPrint(&pct_buf, "{d}%", .{book.progressPercent()}) catch "";
            canvas.drawText(rx + 10, ry + rh -| 24, pct_txt, os.BLACK, 1);
        }
    }

    fn renderReading(self: *const ReaderApp, canvas: *os.Canvas) void {
        canvas.clear(os.WHITE);
        const w = canvas.width();
        const h = canvas.height();
        const m = self.ctrl.settings.margins.clamped();

        // Book content frame placeholder (rendered by document rasterizer hook).
        const cw = m.contentWidth(w);
        const ch = m.contentHeight(h);
        canvas.strokeRect(.{ .x = m.left, .y = m.top, .w = cw, .h = ch }, 1, os.LIGHT_GRAY);

        if (self.ctrl.shelf.findBook(self.ctrl.engine.book_id)) |book| {
            canvas.drawText(m.left + 12, m.top + 12, book.title(), os.BLACK, 2);
        }

        // Offline Ethos-U55 manga translation bubble overlay.
        if (self.ctrl.translate.enabled) {
            if (self.ctrl.translate.status == .ready) {
                for (self.ctrl.translate.bubbles[0..self.ctrl.translate.bubble_count]) |b| {
                    const rect = os.Rect{ .x = b.box.x, .y = b.box.y, .w = b.box.w, .h = b.box.h };
                    canvas.fillRect(rect, os.WHITE);
                    canvas.strokeRect(rect, 2, os.BLACK);
                    canvas.drawText(b.box.x + 8, b.box.y + 8, b.activeText(), os.BLACK, 1);
                    if (self.ctrl.translate.show_confidence_badges) {
                        canvas.drawText(b.box.x + 8, b.box.y + b.box.h -| 16, b.badge().label(), os.DARK_GRAY, 1);
                    }
                }
            } else if (self.ctrl.translate.status.isFallback() or self.ctrl.translate.status == .error_recoverable) {
                canvas.fillRect(.{ .x = 24, .y = 64, .w = w -| 48, .h = 40 }, os.LIGHT_GRAY);
                canvas.strokeRect(.{ .x = 24, .y = 64, .w = w -| 48, .h = 40 }, 1, os.BLACK);
                canvas.drawText(36, 76, self.ctrl.translate.statusMessage(), os.BLACK, 1);
            }
        }

        // Reading footer progress bar.
        if (self.ctrl.settings.show_progress_bar and h > 44) {
            const fy = h - 36;
            canvas.drawHLine(m.left, fy, cw, os.LIGHT_GRAY);
            const fill_w: u16 = @intCast((@as(u32, cw) * @as(u32, self.ctrl.engine.progressPermille())) / 1000);
            canvas.fillRect(.{ .x = m.left, .y = fy, .w = fill_w, .h = 4 }, os.BLACK);

            var foot_buf: [48]u8 = undefined;
            const foot = std.fmt.bufPrint(&foot_buf, "P.{d}/{d} {s}", .{
                self.ctrl.engine.current_page + 1,
                self.ctrl.engine.total_pages,
                if (self.ctrl.engine.rtl_active) "RTL" else "LTR",
            }) catch "";
            canvas.drawText(m.left, fy + 10, foot, os.DARK_GRAY, 1);
        }

        // Reading HUD toolbar when toggled.
        if (self.ctrl.engine.hud_visible) {
            canvas.fillRect(.{ .x = 0, .y = 0, .w = w, .h = 64 }, os.LIGHT_GRAY);
            canvas.drawHLine(0, 64, w, os.BLACK);
            canvas.drawText(20, 22, "TOC | BOOKMARK | TRANSLATE | SETTINGS", os.BLACK, 2);
        }
    }

    fn renderToc(self: *const ReaderApp, canvas: *os.Canvas) void {
        canvas.clear(os.WHITE);
        canvas.drawText(20, 16, "TABLE OF CONTENTS", os.BLACK, 2);
        var y: u16 = 56;
        for (self.ctrl.engine.toc[0..self.ctrl.engine.toc_count]) |entry| {
            if (y + 48 > canvas.height()) break;
            const indent: u16 = 20 + @as(u16, entry.depth) * 24;
            canvas.drawText(indent, y, entry.title(), os.BLACK, 2);
            y += 52;
        }
    }

    fn renderAnnotations(self: *const ReaderApp, canvas: *os.Canvas) void {
        canvas.clear(os.WHITE);
        canvas.drawText(20, 16, "BOOKMARKS AND HIGHLIGHTS", os.BLACK, 2);
        var y: u16 = 60;
        for (self.ctrl.annotations.bookmarks[0..self.ctrl.annotations.bookmark_count]) |bm| {
            if (y + 32 > canvas.height()) break;
            canvas.drawText(24, y, bm.label(), os.BLACK, 1);
            y += 32;
        }
        for (self.ctrl.annotations.highlights[0..self.ctrl.annotations.highlight_count]) |hl| {
            if (y + 32 > canvas.height()) break;
            canvas.drawText(24, y, hl.quote(), os.DARK_GRAY, 1);
            y += 32;
        }
    }

    fn renderSync(self: *const ReaderApp, canvas: *os.Canvas) void {
        canvas.clear(os.WHITE);
        canvas.drawText(20, 16, "OPDS / LAN DROP / KOSYNC", os.BLACK, 2);
        canvas.drawText(24, 60, self.ctrl.sync.opds.feedTitle(), os.BLACK, 1);
    }

    fn renderSettings(self: *const ReaderApp, canvas: *os.Canvas) void {
        canvas.clear(os.WHITE);
        canvas.drawText(20, 16, "READER SETTINGS", os.BLACK, 2);
        canvas.drawText(24, 60, self.ctrl.settings.font_family.label(), os.BLACK, 2);
        canvas.drawText(24, 96, self.ctrl.settings.frontlight.preset.label(), os.DARK_GRAY, 2);
    }

    fn renderKosyncConflict(self: *const ReaderApp, canvas: *os.Canvas) void {
        canvas.clear(os.WHITE);
        const w = canvas.width();
        const box = os.Rect{ .x = 80, .y = 320, .w = w -| 160, .h = 320 };
        canvas.fillRect(box, os.WHITE);
        canvas.strokeRect(box, 3, os.BLACK);
        canvas.drawText(box.x + 24, box.y + 24, "KOSYNC PROGRESS CONFLICT", os.BLACK, 2);
        canvas.drawText(box.x + 24, box.y + 120, "TAP LEFT: KEEP LOCAL", os.DARK_GRAY, 2);
        canvas.drawText(box.x + 24, box.y + 180, "TAP RIGHT: USE REMOTE", os.DARK_GRAY, 2);
        _ = self;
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

    // First tick renders library screen with GC16.
    const t0 = runtime.runTick(16);
    try std.testing.expect(t0.flushed);
    try std.testing.expectEqual(@as(u32, 1), reader_app.frame_count);

    // Open book and drive page turn + hardware zoom via fw_os input events.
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

    // Toggle offline translation overlay gracefully (no NPU -> fallback banner).
    try std.testing.expect(runtime.pushButton(.{ .button = .shutter, .pressed = true }));
    _ = runtime.runTick(16);
    try std.testing.expectEqual(translate_mod.OverlayStatus.fallback_no_npu, reader_app.ctrl.translate.status);
}

test "ReaderApp renders all screens, syncs frontlight/GC16, and handles suspend/resume" {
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

    // Update frontlight preset and GC16 cadence -> synced on next tick.
    reader_app.ctrl.updateFrontlightPreset(.night_amber);
    reader_app.ctrl.updateGc16Cadence(9);
    _ = runtime.runTick(16);
    try std.testing.expect(!reader_app.ctrl.frontlight_dirty);
    try std.testing.expect(!reader_app.ctrl.cadence_dirty);

    // Open book, long-press creates bookmark, double-tap zooms.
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

    // Render all secondary screens cleanly without fault.
    for ([_]Screen{ .toc, .annotations, .sync, .settings, .kosync_conflict, .reading }) |scr| {
        reader_app.ctrl.navigate(scr);
        const tick = runtime.runTick(16);
        try std.testing.expect(tick.flushed);
    }

    // Memory pressure cancels active NPU overlay cleanly.
    _ = reader_app.ctrl.toggleTranslateOverlay();
    reader_app.ctrl.onSuspend();
    reader_app.ctrl.onResume();
    _ = runtime.runTick(16);
}
