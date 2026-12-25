//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! EPUB, CBZ, CBR, Manga (RTL), and Longstrip reader state machine.
//! Handles tap zones, swipe gestures, hardware buttons, pinch/double-tap zoom,
//! TOC jumping with return history, progress save/resume, and E-Ink refresh planning.

const std = @import("std");
const settings_mod = @import("settings.zig");

pub const ReaderSettings = settings_mod.ReaderSettings;
pub const TapZoneLayout = settings_mod.TapZoneLayout;
pub const DISPLAY_WIDTH_PX = settings_mod.DISPLAY_WIDTH_PX;
pub const DISPLAY_HEIGHT_PX = settings_mod.DISPLAY_HEIGHT_PX;

pub const MAX_TOC_ENTRIES: usize = 64;
pub const MAX_JUMP_HISTORY: usize = 16;
pub const MAX_TOC_TITLE_LEN: usize = 64;
pub const MIN_ZOOM_PCT: u16 = 100;
pub const MAX_ZOOM_PCT: u16 = 400;
pub const DOUBLE_TAP_ZOOM_PCT: u16 = 200;

pub const ReaderError = error{
    NoBookOpen,
    InvalidPage,
    TocFull,
    TocIndexOutOfBounds,
    JumpHistoryEmpty,
};

pub const DocumentFormat = enum(u8) {
    epub = 0,
    cbz = 1,
    cbr = 2,
    manga = 3,
    longstrip = 4,
    pdf = 5,
    txt = 6,
};

pub const ReadingMode = enum(u8) {
    paged_reflow = 0,
    paged_fixed = 1,
    manga_rtl = 2,
    longstrip = 3,

    pub fn fromFormat(fmt: DocumentFormat, rtl_default: bool) ReadingMode {
        return switch (fmt) {
            .manga => .manga_rtl,
            .longstrip => .longstrip,
            .cbz, .cbr, .pdf => if (rtl_default) .manga_rtl else .paged_fixed,
            .epub, .txt => .paged_reflow,
        };
    }
};

pub const RefreshHint = enum(u8) {
    none = 0,
    a2_pan = 1,
    du_fast = 2,
    gc16_full = 3,
};

pub const HardwareButton = enum(u8) {
    page_next = 0,
    page_prev = 1,
    menu = 2,
    back = 3,
    zoom_in = 4,
    zoom_out = 5,
    translate_toggle = 6,
};

pub const SwipeDirection = enum(u8) {
    left = 0,
    right = 1,
    up = 2,
    down = 3,
};

pub const ReaderAction = enum(u8) {
    none = 0,
    page_changed = 1,
    scrolled = 2,
    zoom_changed = 3,
    hud_toggled = 4,
    translate_toggled = 5,
    exit_to_library = 6,
    reached_book_start = 7,
    reached_book_end = 8,
};

pub const TocEntry = struct {
    chapter_index: u16 = 0,
    page_index: u32 = 0,
    depth: u8 = 0,
    title_buf: [MAX_TOC_TITLE_LEN]u8 = @splat(0),
    title_len: u8 = 0,

    pub fn title(self: *const TocEntry) []const u8 {
        return self.title_buf[0..self.title_len];
    }
};

pub const SavedPosition = struct {
    book_id: u32 = 0,
    chapter_index: u16 = 0,
    page_index: u32 = 0,
    scroll_y_px: u32 = 0,
    progress_permille: u16 = 0,
    timestamp_s: u64 = 0,
};

pub const ZoomState = struct {
    scale_pct: u16 = MIN_ZOOM_PCT,
    pan_x: i32 = 0,
    pan_y: i32 = 0,
    pinch_active: bool = false,
    pinch_base_scale: u16 = MIN_ZOOM_PCT,
    pinch_start_dist: u16 = 0,

    pub fn reset(self: *ZoomState) void {
        self.scale_pct = MIN_ZOOM_PCT;
        self.pan_x = 0;
        self.pan_y = 0;
        self.pinch_active = false;
    }

    pub fn isZoomed(self: ZoomState) bool {
        return self.scale_pct > MIN_ZOOM_PCT;
    }

    pub fn setScale(self: *ZoomState, new_scale_pct: u16, viewport_w: u16, viewport_h: u16) void {
        self.scale_pct = std.math.clamp(new_scale_pct, MIN_ZOOM_PCT, MAX_ZOOM_PCT);
        self.clampPan(viewport_w, viewport_h);
    }

    pub fn stepZoom(self: *ZoomState, delta_pct: i16, viewport_w: u16, viewport_h: u16) void {
        const next: i32 = @as(i32, self.scale_pct) + @as(i32, delta_pct);
        self.setScale(@intCast(std.math.clamp(next, MIN_ZOOM_PCT, MAX_ZOOM_PCT)), viewport_w, viewport_h);
    }

    pub fn doubleTapToggle(self: *ZoomState, tap_x: u16, tap_y: u16, viewport_w: u16, viewport_h: u16) void {
        if (self.isZoomed()) {
            self.reset();
            return;
        }
        self.scale_pct = DOUBLE_TAP_ZOOM_PCT;
        const scaled_x: i32 = @intCast((@as(u32, tap_x) * @as(u32, self.scale_pct)) / 100);
        const scaled_y: i32 = @intCast((@as(u32, tap_y) * @as(u32, self.scale_pct)) / 100);
        self.pan_x = scaled_x - @as(i32, viewport_w / 2);
        self.pan_y = scaled_y - @as(i32, viewport_h / 2);
        self.clampPan(viewport_w, viewport_h);
    }

    pub fn pinchBegin(self: *ZoomState, finger_distance_px: u16) void {
        self.pinch_active = true;
        self.pinch_base_scale = self.scale_pct;
        self.pinch_start_dist = @max(finger_distance_px, 1);
    }

    pub fn pinchUpdate(self: *ZoomState, finger_distance_px: u16, viewport_w: u16, viewport_h: u16) void {
        if (!self.pinch_active) return;
        const dist: u32 = @max(finger_distance_px, 1);
        const raw: u32 = (@as(u32, self.pinch_base_scale) * dist) / @as(u32, self.pinch_start_dist);
        self.setScale(@intCast(std.math.clamp(raw, MIN_ZOOM_PCT, MAX_ZOOM_PCT)), viewport_w, viewport_h);
    }

    pub fn pinchEnd(self: *ZoomState) void {
        self.pinch_active = false;
    }

    pub fn pan(self: *ZoomState, dx: i32, dy: i32, viewport_w: u16, viewport_h: u16) void {
        if (!self.isZoomed()) return;
        self.pan_x +|= dx;
        self.pan_y +|= dy;
        self.clampPan(viewport_w, viewport_h);
    }

    pub fn clampPan(self: *ZoomState, viewport_w: u16, viewport_h: u16) void {
        const scaled_w: i32 = @intCast((@as(u32, viewport_w) * @as(u32, self.scale_pct)) / 100);
        const scaled_h: i32 = @intCast((@as(u32, viewport_h) * @as(u32, self.scale_pct)) / 100);
        const max_x: i32 = @max(scaled_w - @as(i32, viewport_w), 0);
        const max_y: i32 = @max(scaled_h - @as(i32, viewport_h), 0);
        self.pan_x = std.math.clamp(self.pan_x, 0, max_x);
        self.pan_y = std.math.clamp(self.pan_y, 0, max_y);
    }
};

pub const OpenBookParams = struct {
    book_id: u32,
    format: DocumentFormat,
    total_pages: u32,
    page_height_px: u32 = DISPLAY_HEIGHT_PX,
    rtl_override: ?bool = null,
    resume_pos: ?SavedPosition = null,
};

pub const ReaderEngine = struct {
    book_open: bool = false,
    book_id: u32 = 0,
    format: DocumentFormat = .epub,
    mode: ReadingMode = .paged_reflow,
    rtl_active: bool = false,
    total_pages: u32 = 1,
    current_page: u32 = 0,
    current_chapter: u16 = 0,
    page_height_px: u32 = DISPLAY_HEIGHT_PX,
    scroll_y_px: u32 = 0,
    viewport_w: u16 = DISPLAY_WIDTH_PX,
    viewport_h: u16 = DISPLAY_HEIGHT_PX,
    hud_visible: bool = false,
    zoom: ZoomState = .{},
    toc: [MAX_TOC_ENTRIES]TocEntry = @splat(.{}),
    toc_count: usize = 0,
    jump_history: [MAX_JUMP_HISTORY]u32 = @splat(0),
    jump_history_len: usize = 0,
    pages_since_gc16: u16 = 0,
    last_refresh_hint: RefreshHint = .none,
    progress_dirty: bool = false,

    pub fn init() ReaderEngine {
        return .{};
    }

    pub fn openBook(self: *ReaderEngine, params: OpenBookParams, settings: ReaderSettings) void {
        self.book_open = true;
        self.book_id = params.book_id;
        self.format = params.format;
        self.total_pages = @max(params.total_pages, 1);
        self.page_height_px = @max(params.page_height_px, 1);
        self.mode = ReadingMode.fromFormat(params.format, settings.rtl_default);
        self.rtl_active = if (params.rtl_override) |ov|
            ov
        else
            (self.mode == .manga_rtl or (settings.rtl_default and self.mode != .longstrip));
        self.hud_visible = false;
        self.zoom.reset();
        self.toc_count = 0;
        self.jump_history_len = 0;
        self.pages_since_gc16 = 0;
        self.last_refresh_hint = .gc16_full;

        if (params.resume_pos) |pos| {
            if (pos.book_id == params.book_id) {
                self.current_page = @min(pos.page_index, self.total_pages - 1);
                self.current_chapter = pos.chapter_index;
                self.scroll_y_px = @min(pos.scroll_y_px, self.page_height_px - 1);
            } else {
                self.current_page = 0;
                self.current_chapter = 0;
                self.scroll_y_px = 0;
            }
        } else {
            self.current_page = 0;
            self.current_chapter = 0;
            self.scroll_y_px = 0;
        }
        self.progress_dirty = false;
    }

    pub fn closeBook(self: *ReaderEngine, now_ts: u64) ?SavedPosition {
        if (!self.book_open) return null;
        const snap = self.capturePosition(now_ts);
        self.book_open = false;
        self.hud_visible = false;
        self.zoom.reset();
        return snap;
    }

    pub fn setRtl(self: *ReaderEngine, rtl: bool) void {
        self.rtl_active = rtl;
        if (self.format == .cbz or self.format == .cbr or self.format == .manga) {
            self.mode = if (rtl) .manga_rtl else .paged_fixed;
        }
    }

    pub fn setLongstrip(self: *ReaderEngine, enable: bool) void {
        if (enable) {
            self.mode = .longstrip;
            self.rtl_active = false;
        } else {
            self.mode = if (self.format == .manga) .manga_rtl else .paged_fixed;
            self.rtl_active = (self.mode == .manga_rtl);
            self.scroll_y_px = 0;
        }
    }

    pub fn addTocEntry(self: *ReaderEngine, title_text: []const u8, chapter_index: u16, page_index: u32, depth: u8) ReaderError!void {
        if (self.toc_count >= MAX_TOC_ENTRIES) return error.TocFull;
        var entry = TocEntry{
            .chapter_index = chapter_index,
            .page_index = @min(page_index, self.total_pages - 1),
            .depth = @min(depth, 3),
        };
        const n = utf8SafeLen(title_text[0..@min(title_text.len, MAX_TOC_TITLE_LEN)]);
        @memcpy(entry.title_buf[0..n], title_text[0..n]);
        entry.title_len = @intCast(n);
        self.toc[self.toc_count] = entry;
        self.toc_count += 1;
    }

    pub fn jumpToToc(self: *ReaderEngine, toc_idx: usize) ReaderError!ReaderAction {
        if (!self.book_open) return error.NoBookOpen;
        if (toc_idx >= self.toc_count) return error.TocIndexOutOfBounds;
        const target = self.toc[toc_idx];
        self.pushJumpHistory(self.current_page);
        self.current_page = @min(target.page_index, self.total_pages - 1);
        self.current_chapter = target.chapter_index;
        self.scroll_y_px = 0;
        self.zoom.reset();
        self.hud_visible = false;
        self.pages_since_gc16 = 0;
        self.last_refresh_hint = .gc16_full;
        self.progress_dirty = true;
        return .page_changed;
    }

    pub fn jumpToPage(self: *ReaderEngine, page_index: u32, record_history: bool, settings: ReaderSettings) ReaderError!ReaderAction {
        if (!self.book_open) return error.NoBookOpen;
        if (page_index >= self.total_pages) return error.InvalidPage;
        if (record_history and page_index != self.current_page) {
            self.pushJumpHistory(self.current_page);
        }
        self.current_page = page_index;
        self.scroll_y_px = 0;
        self.zoom.reset();
        self.syncChapterFromToc();
        self.recordPageTurnRefresh(settings, true);
        self.progress_dirty = true;
        return .page_changed;
    }

    pub fn jumpBack(self: *ReaderEngine) ReaderError!ReaderAction {
        if (!self.book_open) return error.NoBookOpen;
        if (self.jump_history_len == 0) return error.JumpHistoryEmpty;
        self.jump_history_len -= 1;
        self.current_page = @min(self.jump_history[self.jump_history_len], self.total_pages - 1);
        self.scroll_y_px = 0;
        self.zoom.reset();
        self.syncChapterFromToc();
        self.pages_since_gc16 = 0;
        self.last_refresh_hint = .gc16_full;
        self.progress_dirty = true;
        return .page_changed;
    }

    pub fn nextPage(self: *ReaderEngine, settings: ReaderSettings) ReaderAction {
        if (!self.book_open) return .none;
        if (self.current_page + 1 >= self.total_pages) return .reached_book_end;
        const prev_chapter = self.current_chapter;
        self.current_page += 1;
        self.scroll_y_px = 0;
        self.zoom.reset();
        self.syncChapterFromToc();
        self.recordPageTurnRefresh(settings, self.current_chapter != prev_chapter);
        self.progress_dirty = true;
        return .page_changed;
    }

    pub fn prevPage(self: *ReaderEngine, settings: ReaderSettings) ReaderAction {
        if (!self.book_open) return .none;
        if (self.current_page == 0) return .reached_book_start;
        const prev_chapter = self.current_chapter;
        self.current_page -= 1;
        self.scroll_y_px = 0;
        self.zoom.reset();
        self.syncChapterFromToc();
        self.recordPageTurnRefresh(settings, self.current_chapter != prev_chapter);
        self.progress_dirty = true;
        return .page_changed;
    }

    /// Scrolls vertically in `.longstrip` mode (automatically stitching across pages).
    pub fn scrollVertical(self: *ReaderEngine, delta_y_px: i32, settings: ReaderSettings) ReaderAction {
        if (!self.book_open) return .none;
        if (self.zoom.isZoomed()) {
            self.zoom.pan(0, delta_y_px, self.viewport_w, self.viewport_h);
            self.last_refresh_hint = if (settings.a2_for_scroll) .a2_pan else .du_fast;
            return .scrolled;
        }
        if (self.mode != .longstrip) {
            return if (delta_y_px > 0) self.nextPage(settings) else self.prevPage(settings);
        }

        const total_h: i64 = @as(i64, self.total_pages) * @as(i64, self.page_height_px);
        const cur_global: i64 = @as(i64, self.current_page) * @as(i64, self.page_height_px) + @as(i64, self.scroll_y_px);
        const max_global: i64 = @max(total_h - 1, 0);
        const next_global: i64 = std.math.clamp(cur_global + @as(i64, delta_y_px), 0, max_global);

        const next_page: u32 = @intCast(@divFloor(next_global, @as(i64, self.page_height_px)));
        const next_scroll: u32 = @intCast(@mod(next_global, @as(i64, self.page_height_px)));

        if (next_page == self.current_page and next_scroll == self.scroll_y_px) {
            return if (delta_y_px > 0) .reached_book_end else .reached_book_start;
        }
        const page_changed = next_page != self.current_page;
        self.current_page = next_page;
        self.scroll_y_px = next_scroll;
        self.syncChapterFromToc();
        self.progress_dirty = true;
        if (page_changed) {
            self.recordPageTurnRefresh(settings, false);
        } else {
            self.last_refresh_hint = if (settings.a2_for_scroll) .a2_pan else .du_fast;
        }
        return .scrolled;
    }

    /// Handles single-tap screen coordinates using tap-zone layout and RTL direction.
    pub fn handleTap(self: *ReaderEngine, x: u16, y: u16, settings: ReaderSettings) ReaderAction {
        if (!self.book_open) return .none;
        const w: u32 = @max(self.viewport_w, 1);
        const h: u32 = @max(self.viewport_h, 1);

        // Top 10% band always toggles the reading HUD for quick access.
        if (@as(u32, y) * 10 < h) {
            self.hud_visible = !self.hud_visible;
            self.last_refresh_hint = if (self.hud_visible) .du_fast else .gc16_full;
            return .hud_toggled;
        }

        const x_pct: u32 = (@as(u32, x) * 100) / w;
        const zone: enum { left, center, right } = switch (settings.tap_zone_layout) {
            .standard => if (x_pct < 30) .left else if (x_pct >= 70) .right else .center,
            .left_handed => if (x_pct < 35) .right else if (x_pct >= 70) .left else .center,
            .one_hand_right => if (x_pct < 25) .center else if (x_pct < 55) .left else .right,
            .edges_only => if (x_pct < 20) .left else if (x_pct >= 80) .right else .center,
        };

        if (zone == .center) {
            self.hud_visible = !self.hud_visible;
            self.last_refresh_hint = if (self.hud_visible) .du_fast else .gc16_full;
            return .hud_toggled;
        }

        if (self.hud_visible) {
            self.hud_visible = false;
        }

        if (self.mode == .longstrip) {
            const step: i32 = @intCast(@max((@as(u32, self.viewport_h) * 3) / 4, 1));
            return self.scrollVertical(if (zone == .right) step else -step, settings);
        }

        const go_next = if (self.rtl_active) (zone == .left) else (zone == .right);
        return if (go_next) self.nextPage(settings) else self.prevPage(settings);
    }

    pub fn handleDoubleTap(self: *ReaderEngine, x: u16, y: u16) ReaderAction {
        if (!self.book_open) return .none;
        self.zoom.doubleTapToggle(x, y, self.viewport_w, self.viewport_h);
        self.last_refresh_hint = .gc16_full;
        return .zoom_changed;
    }

    pub fn handleSwipe(self: *ReaderEngine, dir: SwipeDirection, settings: ReaderSettings) ReaderAction {
        if (!self.book_open) return .none;
        if (self.zoom.isZoomed()) {
            const pan_step: i32 = 180;
            switch (dir) {
                .left => self.zoom.pan(pan_step, 0, self.viewport_w, self.viewport_h),
                .right => self.zoom.pan(-pan_step, 0, self.viewport_w, self.viewport_h),
                .up => self.zoom.pan(0, pan_step, self.viewport_w, self.viewport_h),
                .down => self.zoom.pan(0, -pan_step, self.viewport_w, self.viewport_h),
            }
            self.last_refresh_hint = if (settings.a2_for_scroll) .a2_pan else .du_fast;
            return .scrolled;
        }

        return switch (dir) {
            .left => if (self.rtl_active) self.prevPage(settings) else self.nextPage(settings),
            .right => if (self.rtl_active) self.nextPage(settings) else self.prevPage(settings),
            .up => self.scrollVertical(@intCast(@max((@as(u32, self.viewport_h) * 3) / 4, 1)), settings),
            .down => self.scrollVertical(-@as(i32, @intCast(@max((@as(u32, self.viewport_h) * 3) / 4, 1))), settings),
        };
    }

    pub fn handleHardwareButton(self: *ReaderEngine, btn: HardwareButton, settings: ReaderSettings) ReaderAction {
        if (!self.book_open) return .none;
        return switch (btn) {
            .page_next => if (self.mode == .longstrip)
                self.scrollVertical(@intCast(@max((@as(u32, self.viewport_h) * 3) / 4, 1)), settings)
            else
                self.nextPage(settings),
            .page_prev => if (self.mode == .longstrip)
                self.scrollVertical(-@as(i32, @intCast(@max((@as(u32, self.viewport_h) * 3) / 4, 1))), settings)
            else
                self.prevPage(settings),
            .menu => blk: {
                self.hud_visible = !self.hud_visible;
                self.last_refresh_hint = if (self.hud_visible) .du_fast else .gc16_full;
                break :blk .hud_toggled;
            },
            .back => blk: {
                if (self.hud_visible) {
                    self.hud_visible = false;
                    self.last_refresh_hint = .gc16_full;
                    break :blk .hud_toggled;
                }
                if (self.zoom.isZoomed()) {
                    self.zoom.reset();
                    self.last_refresh_hint = .gc16_full;
                    break :blk .zoom_changed;
                }
                break :blk .exit_to_library;
            },
            .zoom_in => blk: {
                self.zoom.stepZoom(25, self.viewport_w, self.viewport_h);
                self.last_refresh_hint = .du_fast;
                break :blk .zoom_changed;
            },
            .zoom_out => blk: {
                self.zoom.stepZoom(-25, self.viewport_w, self.viewport_h);
                self.last_refresh_hint = if (self.zoom.isZoomed()) .du_fast else .gc16_full;
                break :blk .zoom_changed;
            },
            .translate_toggle => .translate_toggled,
        };
    }

    pub fn progressPermille(self: *const ReaderEngine) u16 {
        if (!self.book_open or self.total_pages == 0) return 0;
        if (self.total_pages == 1) return 1000;
        return @intCast(@min(((@as(u64, self.current_page) + 1) * 1000) / @as(u64, self.total_pages), 1000));
    }

    pub fn capturePosition(self: *const ReaderEngine, now_ts: u64) SavedPosition {
        return .{
            .book_id = self.book_id,
            .chapter_index = self.current_chapter,
            .page_index = self.current_page,
            .scroll_y_px = self.scroll_y_px,
            .progress_permille = self.progressPermille(),
            .timestamp_s = now_ts,
        };
    }

    pub fn markProgressSaved(self: *ReaderEngine) void {
        self.progress_dirty = false;
    }

    fn pushJumpHistory(self: *ReaderEngine, page_index: u32) void {
        if (self.jump_history_len < MAX_JUMP_HISTORY) {
            self.jump_history[self.jump_history_len] = page_index;
            self.jump_history_len += 1;
            return;
        }
        for (0..MAX_JUMP_HISTORY - 1) |i| {
            self.jump_history[i] = self.jump_history[i + 1];
        }
        self.jump_history[MAX_JUMP_HISTORY - 1] = page_index;
    }

    fn syncChapterFromToc(self: *ReaderEngine) void {
        if (self.toc_count == 0) return;
        var matched: u16 = self.toc[0].chapter_index;
        for (self.toc[0..self.toc_count]) |entry| {
            if (entry.page_index <= self.current_page) {
                matched = entry.chapter_index;
            }
        }
        self.current_chapter = matched;
    }

    fn recordPageTurnRefresh(self: *ReaderEngine, settings: ReaderSettings, force_gc16: bool) void {
        self.pages_since_gc16 +|= 1;
        if (force_gc16 or settings.shouldTriggerGc16(self.pages_since_gc16) or !settings.fast_du_turns) {
            self.pages_since_gc16 = 0;
            self.last_refresh_hint = .gc16_full;
        } else {
            self.last_refresh_hint = .du_fast;
        }
    }
};

fn utf8SafeLen(slice: []const u8) usize {
    if (slice.len == 0) return 0;
    var end = slice.len;
    var cont: usize = 0;
    while (end > 0 and (slice[end - 1] & 0xC0) == 0x80 and cont < 4) {
        end -= 1;
        cont += 1;
    }
    if (end == 0) return 0;
    const expected: usize = std.unicode.utf8ByteSequenceLength(slice[end - 1]) catch return end - 1;
    if ((end - 1) + expected <= slice.len) return slice.len;
    return end - 1;
}

test "reader LTR EPUB tap zones, swipe, hardware buttons, and GC16 cadence" {
    var settings = ReaderSettings.defaults();
    settings.setGc16Cadence(3);

    var eng = ReaderEngine.init();
    eng.openBook(.{ .book_id = 1, .format = .epub, .total_pages = 10 }, settings);
    try std.testing.expect(!eng.rtl_active);
    try std.testing.expectEqual(@as(u32, 0), eng.current_page);

    // Tap right zone advances page in LTR.
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleTap(900, 700, settings));
    try std.testing.expectEqual(@as(u32, 1), eng.current_page);
    try std.testing.expectEqual(RefreshHint.du_fast, eng.last_refresh_hint);

    // Swipe left advances page in LTR.
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleSwipe(.left, settings));
    try std.testing.expectEqual(@as(u32, 2), eng.current_page);
    try std.testing.expectEqual(RefreshHint.du_fast, eng.last_refresh_hint);

    // 3rd turn hits GC16 cadence!
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleHardwareButton(.page_next, settings));
    try std.testing.expectEqual(@as(u32, 3), eng.current_page);
    try std.testing.expectEqual(RefreshHint.gc16_full, eng.last_refresh_hint);

    // Center tap toggles HUD.
    try std.testing.expectEqual(ReaderAction.hud_toggled, eng.handleTap(536, 724, settings));
    try std.testing.expect(eng.hud_visible);
    try std.testing.expectEqual(ReaderAction.hud_toggled, eng.handleHardwareButton(.back, settings));
    try std.testing.expect(!eng.hud_visible);
}

test "reader RTL manga mode swaps tap zones and swipes but keeps hardware next logical" {
    const settings = ReaderSettings.defaults();
    var eng = ReaderEngine.init();
    eng.openBook(.{ .book_id = 2, .format = .manga, .total_pages = 20 }, settings);
    try std.testing.expect(eng.rtl_active);
    try std.testing.expectEqual(ReadingMode.manga_rtl, eng.mode);

    // In RTL manga mode, tapping LEFT advances forward!
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleTap(120, 700, settings));
    try std.testing.expectEqual(@as(u32, 1), eng.current_page);

    // Swiping RIGHT advances forward in RTL!
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleSwipe(.right, settings));
    try std.testing.expectEqual(@as(u32, 2), eng.current_page);

    // Hardware page_next still moves forward logically.
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleHardwareButton(.page_next, settings));
    try std.testing.expectEqual(@as(u32, 3), eng.current_page);

    // Tapping RIGHT goes backward in RTL.
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleTap(950, 700, settings));
    try std.testing.expectEqual(@as(u32, 2), eng.current_page);
}

test "reader pinch zoom, double-tap zoom, pan clamping, and longstrip scrolling" {
    const settings = ReaderSettings.defaults();
    var eng = ReaderEngine.init();
    eng.openBook(.{ .book_id = 3, .format = .cbz, .total_pages = 5 }, settings);

    // Pinch zoom 100% -> 250%.
    eng.zoom.pinchBegin(100);
    eng.zoom.pinchUpdate(250, DISPLAY_WIDTH_PX, DISPLAY_HEIGHT_PX);
    eng.zoom.pinchEnd();
    try std.testing.expectEqual(@as(u16, 250), eng.zoom.scale_pct);

    // Swiping while zoomed pans instead of turning page.
    try std.testing.expectEqual(ReaderAction.scrolled, eng.handleSwipe(.left, settings));
    try std.testing.expectEqual(@as(u32, 0), eng.current_page);
    try std.testing.expect(eng.zoom.pan_x > 0);

    // Double-tap resets zoom to 100%.
    try std.testing.expectEqual(ReaderAction.zoom_changed, eng.handleDoubleTap(500, 600));
    try std.testing.expect(!eng.zoom.isZoomed());
    try std.testing.expectEqual(@as(i32, 0), eng.zoom.pan_x);

    // Longstrip stitches continuous scroll across page boundaries.
    eng.openBook(.{ .book_id = 4, .format = .longstrip, .total_pages = 3, .page_height_px = 1000 }, settings);
    try std.testing.expectEqual(ReaderAction.scrolled, eng.scrollVertical(1250, settings));
    try std.testing.expectEqual(@as(u32, 1), eng.current_page);
    try std.testing.expectEqual(@as(u32, 250), eng.scroll_y_px);
}

test "reader TOC jump, return history, and progress save/resume" {
    const settings = ReaderSettings.defaults();
    var eng = ReaderEngine.init();
    eng.openBook(.{ .book_id = 5, .format = .epub, .total_pages = 100 }, settings);
    try eng.addTocEntry("Prologue", 0, 0, 0);
    try eng.addTocEntry("Chapter 1", 1, 10, 0);
    try eng.addTocEntry("Chapter 2", 2, 55, 0);

    _ = try eng.jumpToPage(12, false, settings);
    try std.testing.expectEqual(@as(u16, 1), eng.current_chapter);

    _ = try eng.jumpToToc(2);
    try std.testing.expectEqual(@as(u32, 55), eng.current_page);
    try std.testing.expectEqual(@as(u16, 2), eng.current_chapter);

    _ = try eng.jumpBack();
    try std.testing.expectEqual(@as(u32, 12), eng.current_page);
    try std.testing.expectEqual(@as(u16, 1), eng.current_chapter);

    const saved = eng.closeBook(7777).?;
    try std.testing.expect(!eng.book_open);
    try std.testing.expectEqual(@as(u32, 12), saved.page_index);
    try std.testing.expectEqual(@as(u64, 7777), saved.timestamp_s);

    eng.openBook(.{ .book_id = 5, .format = .epub, .total_pages = 100, .resume_pos = saved }, settings);
    try std.testing.expectEqual(@as(u32, 12), eng.current_page);
    try std.testing.expectEqual(@as(u16, 1), eng.current_chapter);
}

test "reader CBR format, alternate tap layouts, bounds, and jump history FIFO" {
    var settings = ReaderSettings.defaults();
    settings.tap_zone_layout = .left_handed;

    var eng = ReaderEngine.init();
    eng.openBook(.{ .book_id = 8, .format = .cbr, .total_pages = 30 }, settings);
    try std.testing.expectEqual(ReadingMode.paged_fixed, eng.mode);
    try std.testing.expectEqual(ReaderAction.reached_book_start, eng.prevPage(settings));

    // Left-handed layout: tapping left advances forward in LTR!
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleTap(100, 700, settings));
    try std.testing.expectEqual(@as(u32, 1), eng.current_page);

    // Zoom in with hardware button, back resets zoom first, second back exits.
    try std.testing.expectEqual(ReaderAction.zoom_changed, eng.handleHardwareButton(.zoom_in, settings));
    try std.testing.expect(eng.zoom.isZoomed());
    try std.testing.expectEqual(ReaderAction.zoom_changed, eng.handleHardwareButton(.back, settings));
    try std.testing.expect(!eng.zoom.isZoomed());
    try std.testing.expectEqual(ReaderAction.exit_to_library, eng.handleHardwareButton(.back, settings));

    // Jump history ring shifts cleanly when exceeding MAX_JUMP_HISTORY.
    for (0..MAX_JUMP_HISTORY + 4) |i| {
        _ = try eng.jumpToPage(@intCast(i + 2), true, settings);
    }
    try std.testing.expectEqual(MAX_JUMP_HISTORY, eng.jump_history_len);
    _ = try eng.jumpBack();
    try std.testing.expectEqual(MAX_JUMP_HISTORY - 1, eng.jump_history_len);

    // End bound check
    _ = try eng.jumpToPage(29, false, settings);
    try std.testing.expectEqual(ReaderAction.reached_book_end, eng.nextPage(settings));
}
