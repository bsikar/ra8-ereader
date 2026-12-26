//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Full 1072x1448 16-gray `fw_os.Canvas` renderer for all E-Reader views:
//! library grid/list shelf, reading viewport (LTR/RTL, zoom minimap, HUD),
//! offline Ethos-U55 manga translate bubble overlay with original-text peek,
//! TOC drawer, annotations drawer, reading settings sheet, and OPDS/LAN/KOSync
//! status & conflict modals. Zero heap allocation in production rendering.

const std = @import("std");
const os = @import("fw_os");
const controller_mod = @import("controller.zig");
const library_mod = @import("library.zig");
const reader_mod = @import("reader.zig");
const annotations_mod = @import("annotations.zig");
const translate_mod = @import("translate_overlay.zig");
const sync_mod = @import("sync.zig");
const settings_mod = @import("settings.zig");

pub const ReaderController = controller_mod.ReaderController;
pub const Screen = controller_mod.Screen;

pub const ThemeMode = enum(u8) {
    light = 0,
    dark = 1,
};

pub const Palette = struct {
    bg: os.Gray,
    surface: os.Gray,
    surface_alt: os.Gray,
    fg: os.Gray,
    fg_muted: os.Gray,
    border: os.Gray,
    border_strong: os.Gray,
    accent: os.Gray,
    badge_bg: os.Gray,
    badge_fg: os.Gray,

    pub fn forMode(mode: ThemeMode) Palette {
        return switch (mode) {
            .light => .{
                .bg = os.WHITE,
                .surface = os.LIGHT_GRAY,
                .surface_alt = 14,
                .fg = os.BLACK,
                .fg_muted = os.DARK_GRAY,
                .border = os.MID_GRAY,
                .border_strong = os.BLACK,
                .accent = os.DARK_GRAY,
                .badge_bg = os.DARK_GRAY,
                .badge_fg = os.WHITE,
            },
            .dark => .{
                .bg = os.BLACK,
                .surface = os.DARK_GRAY,
                .surface_alt = 2,
                .fg = os.WHITE,
                .fg_muted = os.LIGHT_GRAY,
                .border = os.MID_GRAY,
                .border_strong = os.WHITE,
                .accent = os.LIGHT_GRAY,
                .badge_bg = os.LIGHT_GRAY,
                .badge_fg = os.BLACK,
            },
        };
    }
};

pub const RenderStats = struct {
    draw_ops: u32 = 0,
    oob_draws: u32 = 0,
    theme: ThemeMode = .light,
};

const Painter = struct {
    canvas: *os.Canvas,
    palette: Palette,
    stats: RenderStats,

    fn init(canvas: *os.Canvas, mode: ThemeMode) Painter {
        return .{
            .canvas = canvas,
            .palette = Palette.forMode(mode),
            .stats = .{ .theme = mode },
        };
    }

    fn width(self: *const Painter) u16 {
        return self.canvas.width();
    }

    fn height(self: *const Painter) u16 {
        return self.canvas.height();
    }

    fn clear(self: *Painter) void {
        self.canvas.clear(self.palette.bg);
        self.stats.draw_ops += 1;
    }

    fn checkBounds(self: *Painter, r: os.Rect) bool {
        if (r.w == 0 or r.h == 0) return false;
        const x1: u32 = @as(u32, r.x) + @as(u32, r.w);
        const y1: u32 = @as(u32, r.y) + @as(u32, r.h);
        if (x1 > self.width() or y1 > self.height()) {
            self.stats.oob_draws += 1;
            return false;
        }
        return true;
    }

    fn fillRect(self: *Painter, r: os.Rect, color: os.Gray) void {
        if (!self.checkBounds(r)) return;
        self.canvas.fillRect(r, color);
        self.stats.draw_ops += 1;
    }

    fn strokeRect(self: *Painter, r: os.Rect, thickness: u16, color: os.Gray) void {
        if (!self.checkBounds(r)) return;
        self.canvas.strokeRect(r, thickness, color);
        self.stats.draw_ops += 1;
    }

    fn drawHLine(self: *Painter, x: u16, y: u16, len: u16, color: os.Gray) void {
        if (!self.checkBounds(os.Rect.init(x, y, len, 1))) return;
        self.canvas.drawHLine(x, y, len, color);
        self.stats.draw_ops += 1;
    }

    fn drawVLine(self: *Painter, x: u16, y: u16, len: u16, color: os.Gray) void {
        if (!self.checkBounds(os.Rect.init(x, y, 1, len))) return;
        self.canvas.drawVLine(x, y, len, color);
        self.stats.draw_ops += 1;
    }

    /// Draws text truncated cleanly with "..." to fit `max_w` pixels inside canvas bounds.
    fn drawTextFit(self: *Painter, x: u16, y: u16, max_w: u16, text: []const u8, color: os.Gray, scale_in: u8) void {
        const scale: u16 = if (scale_in == 0) 1 else scale_in;
        const char_w: u16 = 6 * scale;
        const char_h: u16 = 7 * scale;
        if (x >= self.width() or y >= self.height()) return;
        if (@as(u32, y) + @as(u32, char_h) > self.height()) return;
        const avail_w: u16 = @min(max_w, self.width() - x);
        const max_chars: usize = avail_w / char_w;
        if (max_chars == 0 or text.len == 0) return;

        var buf: [128]u8 = undefined;
        const slice = truncateText(text, @min(max_chars, buf.len), &buf);
        const draw_w: u16 = @intCast(slice.len * char_w);
        if (!self.checkBounds(os.Rect.init(x, y, draw_w, char_h))) return;
        self.canvas.drawText(x, y, slice, color, @intCast(scale));
        self.stats.draw_ops += 1;
    }

    fn drawPill(self: *Painter, x: u16, y: u16, w: u16, h: u16, text: []const u8, filled: bool, scale: u8) void {
        const rect = clampRectTo(os.Rect.init(x, y, w, h), self.width(), self.height());
        if (rect.w < 8 or rect.h < 10) return;
        if (filled) {
            self.fillRect(rect, self.palette.badge_bg);
            self.drawTextFit(rect.x + 6, rect.y + (rect.h -| (7 * @as(u16, @max(scale, 1)))) / 2, rect.w -| 12, text, self.palette.badge_fg, scale);
        } else {
            self.fillRect(rect, self.palette.surface_alt);
            self.strokeRect(rect, 1, self.palette.border_strong);
            self.drawTextFit(rect.x + 6, rect.y + (rect.h -| (7 * @as(u16, @max(scale, 1)))) / 2, rect.w -| 12, text, self.palette.fg, scale);
        }
    }

    fn drawProgressBar(self: *Painter, x: u16, y: u16, w: u16, h: u16, permille: u16, rtl: bool) void {
        const rect = clampRectTo(os.Rect.init(x, y, w, h), self.width(), self.height());
        if (rect.w < 4 or rect.h < 2) return;
        self.fillRect(rect, self.palette.surface);
        self.strokeRect(rect, 1, self.palette.border);
        const clamped_p: u32 = @min(permille, 1000);
        const fill_w: u16 = @intCast((@as(u32, rect.w) * clamped_p) / 1000);
        if (fill_w > 0) {
            const fx: u16 = if (rtl) rect.x + (rect.w - fill_w) else rect.x;
            self.fillRect(os.Rect.init(fx, rect.y, fill_w, rect.h), self.palette.fg);
        }
    }
};

pub fn renderScreen(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    return switch (ctrl.screen) {
        .library => renderLibrary(ctrl, canvas, mode, ""),
        .reading => renderReading(ctrl, canvas, mode),
        .toc => renderTocDrawer(ctrl, canvas, mode),
        .annotations => renderAnnotationsDrawer(ctrl, canvas, mode),
        .sync => renderSyncModal(ctrl, canvas, mode),
        .settings => renderSettingsSheet(ctrl, canvas, mode),
        .kosync_conflict => renderKosyncConflictModal(ctrl, canvas, mode),
    };
}

pub fn renderLibrary(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode, search_query: []const u8) RenderStats {
    var p = Painter.init(canvas, mode);
    p.clear();
    const w = p.width();
    const h = p.height();
    if (w < 64 or h < 120) return p.stats;

    // Header + search bar row.
    p.fillRect(os.Rect.init(0, 0, w, 64), p.palette.surface);
    p.drawHLine(0, 63, w, p.palette.border_strong);

    const search_w: u16 = w -| 280;
    if (search_w >= 80) {
        const srect = os.Rect.init(16, 12, search_w, 40);
        p.fillRect(srect, p.palette.bg);
        p.strokeRect(srect, 2, p.palette.border_strong);
        const prompt = if (search_query.len > 0) search_query else "SEARCH LIBRARY...";
        const pcolor = if (search_query.len > 0) p.palette.fg else p.palette.fg_muted;
        p.drawTextFit(srect.x + 12, srect.y + 13, srect.w -| 24, prompt, pcolor, 2);
    }

    const view_label = if (ctrl.shelf.view_mode == .grid) "GRID" else "LIST";
    p.drawPill(w -| 252, 14, 108, 36, view_label, true, 2);
    p.drawPill(w -| 132, 14, 116, 36, sortLabel(ctrl.shelf.sort_key), false, 2);

    // Collection tabs strip.
    p.fillRect(os.Rect.init(0, 64, w, 46), p.palette.surface_alt);
    p.drawHLine(0, 109, w, p.palette.border);
    var tab_x: u16 = 16;
    const all_active = ctrl.shelf.filter == .all;
    p.drawPill(tab_x, 71, 72, 32, "ALL", all_active, 2);
    tab_x += 82;

    for (ctrl.shelf.collections) |col| {
        if (!col.active) continue;
        const tab_w: u16 = @min(@as(u16, @intCast(col.name_len)) * 12 + 24, 180);
        if (@as(u32, tab_x) + @as(u32, tab_w) + 16 > w) break;
        const active = switch (ctrl.shelf.filter) {
            .collection => |cid| cid == col.id,
            else => false,
        };
        p.drawPill(tab_x, 71, tab_w, 32, col.name(), active, 2);
        tab_x += tab_w + 10;
    }

    // Book shelf cards (grid or list).
    const content_top: u16 = 118;
    const footer_h: u16 = 40;
    const avail_h: u16 = h -| (content_top + footer_h);
    var indices: [library_mod.MAX_BOOKS]usize = undefined;
    const total_visible = ctrl.shelf.queryShelf(search_query, &indices);
    const metrics = ctrl.shelf.layoutMetrics(w -| 24, avail_h);
    const per_page: usize = @max(metrics.items_per_page, 1);
    const start = std.math.mul(usize, ctrl.shelf.page_index, per_page) catch total_visible;

    if (total_visible == 0) {
        p.drawTextFit(32, content_top + 48, w -| 64, "NO BOOKS MATCH CURRENT FILTER", p.palette.fg_muted, 2);
    } else if (ctrl.shelf.view_mode == .grid) {
        renderLibraryGrid(&p, ctrl, indices[0..total_visible], start, content_top, metrics);
    } else {
        renderLibraryList(&p, ctrl, indices[0..total_visible], start, content_top, metrics);
    }

    // Footer status bar.
    const fy = h -| footer_h;
    p.drawHLine(0, fy, w, p.palette.border);
    var foot_buf: [64]u8 = undefined;
    const total_pages: usize = @max((total_visible + per_page - 1) / per_page, 1);
    const foot = std.fmt.bufPrint(&foot_buf, "{d} BOOKS | PAGE {d}/{d}", .{
        total_visible,
        ctrl.shelf.page_index +| 1,
        total_pages,
    }) catch "";
    p.drawTextFit(20, fy + 12, w -| 40, foot, p.palette.fg_muted, 2);
    return p.stats;
}

pub fn renderReading(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    var p = Painter.init(canvas, mode);
    p.clear();
    drawReadingContents(&p, ctrl);
    return p.stats;
}

pub fn renderTocDrawer(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    var p = Painter.init(canvas, mode);
    p.clear();
    if (ctrl.engine.book_open) {
        drawReadingContents(&p, ctrl);
    }

    const w = p.width();
    const h = p.height();
    const drawer_w: u16 = @intCast(@min(@max((@as(u32, w) * 3) / 5, 280), @as(u32, w)));
    const drawer_x: u16 = if (ctrl.engine.rtl_active) (w - drawer_w) else 0;
    const drawer = os.Rect.init(drawer_x, 0, drawer_w, h);

    p.fillRect(drawer, p.palette.bg);
    p.strokeRect(drawer, 3, p.palette.border_strong);
    p.fillRect(os.Rect.init(drawer.x + 3, 3, drawer.w -| 6, 56), p.palette.surface);
    p.drawTextFit(drawer.x + 20, 22, drawer.w -| 40, "TABLE OF CONTENTS", p.palette.fg, 2);
    p.drawHLine(drawer.x + 3, 59, drawer.w -| 6, p.palette.border_strong);

    var y: u16 = 72;
    if (ctrl.engine.toc_count == 0) {
        p.drawTextFit(drawer.x + 20, y, drawer.w -| 40, "NO CHAPTERS AVAILABLE", p.palette.fg_muted, 2);
    } else {
        for (ctrl.engine.toc[0..ctrl.engine.toc_count]) |entry| {
            if (@as(u32, y) + 56 > h -| 16) break;
            const active = entry.chapter_index == ctrl.engine.current_chapter;
            const row = os.Rect.init(drawer.x + 12, y, drawer.w -| 24, 48);
            if (active) {
                p.fillRect(row, p.palette.badge_bg);
            } else {
                p.drawHLine(row.x, row.y + row.h - 1, row.w, p.palette.surface);
            }
            const indent: u16 = @as(u16, entry.depth) * 20;
            const text_color = if (active) p.palette.badge_fg else p.palette.fg;
            const tx = row.x + 10 + @min(indent, row.w / 3);
            p.drawTextFit(tx, row.y + 16, row.w -| (100 + indent), entry.title(), text_color, 2);

            var pg_buf: [20]u8 = undefined;
            const pg_txt = std.fmt.bufPrint(&pg_buf, "P.{d}", .{@as(u64, entry.page_index) + 1}) catch "";
            p.drawTextFit(row.x + row.w -| 78, row.y + 16, 70, pg_txt, text_color, 2);
            y += 54;
        }
    }
    return p.stats;
}

pub fn renderAnnotationsDrawer(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    var p = Painter.init(canvas, mode);
    p.clear();
    const w = p.width();
    const h = p.height();
    if (w < 80 or h < 120) return p.stats;

    p.fillRect(os.Rect.init(0, 0, w, 64), p.palette.surface);
    p.drawHLine(0, 63, w, p.palette.border_strong);
    p.drawPill(16, 14, 124, 36, "< BACK", false, 2);
    p.drawTextFit(156, 22, w -| 396, "ANNOTATIONS", p.palette.fg, 2);

    var cnt_buf: [40]u8 = undefined;
    const cnt_txt = std.fmt.bufPrint(&cnt_buf, "BM:{d} HL:{d}", .{
        ctrl.annotations.bookmark_count,
        ctrl.annotations.highlight_count,
    }) catch "";
    p.drawPill(w -| 210, 14, 194, 36, cnt_txt, true, 2);

    var y: u16 = 80;
    p.drawTextFit(20, y, w -| 40, "BOOKMARKS", p.palette.fg_muted, 2);
    y += 28;
    p.drawHLine(20, y, w -| 40, p.palette.border);
    y += 10;

    if (ctrl.annotations.bookmark_count == 0) {
        p.drawTextFit(24, y, w -| 48, "NO BOOKMARKS", p.palette.fg_muted, 1);
        y += 28;
    } else {
        for (ctrl.annotations.bookmarks[0..ctrl.annotations.bookmark_count]) |bm| {
            if (@as(u32, y) + 46 > h / 2) break;
            const row = os.Rect.init(20, y, w -| 40, 40);
            p.fillRect(row, p.palette.surface_alt);
            p.strokeRect(row, 1, p.palette.border);
            var loc_buf: [32]u8 = undefined;
            const loc = std.fmt.bufPrint(&loc_buf, "CH.{d} P.{d}", .{
                @as(u32, bm.chapter_index) + 1,
                @as(u64, bm.page_index) + 1,
            }) catch "";
            p.drawPill(row.x + 8, row.y + 6, 128, 28, loc, false, 1);
            p.drawTextFit(row.x + 148, row.y + 13, row.w -| 160, bm.label(), p.palette.fg, 2);
            y += 48;
        }
    }

    y += 14;
    if (@as(u32, y) + 60 < h) {
        p.drawTextFit(20, y, w -| 40, "HIGHLIGHTS AND NOTES", p.palette.fg_muted, 2);
        y += 28;
        p.drawHLine(20, y, w -| 40, p.palette.border);
        y += 10;

        if (ctrl.annotations.highlight_count == 0) {
            p.drawTextFit(24, y, w -| 48, "NO HIGHLIGHTS", p.palette.fg_muted, 1);
        } else {
            for (ctrl.annotations.highlights[0..ctrl.annotations.highlight_count]) |hl| {
                const row_h: u16 = if (hl.note_len > 0) 86 else 56;
                if (@as(u32, y) + @as(u32, row_h) > h -| 16) break;
                const card = os.Rect.init(20, y, w -| 40, row_h);
                p.fillRect(card, p.palette.surface_alt);
                p.strokeRect(card, 1, p.palette.border_strong);
                p.drawPill(card.x + 10, card.y + 8, 112, 24, hl.color.name(), true, 1);
                p.drawTextFit(card.x + 132, card.y + 12, card.w -| 144, hl.quote(), p.palette.fg, 2);
                if (hl.note_len > 0) {
                    var note_buf: [128]u8 = undefined;
                    const note_line = std.fmt.bufPrint(&note_buf, "NOTE: {s}", .{hl.note()}) catch hl.note();
                    p.drawTextFit(card.x + 16, card.y + 48, card.w -| 32, note_line, p.palette.fg_muted, 2);
                }
                y += row_h + 10;
            }
        }
    }
    return p.stats;
}

pub fn renderSettingsSheet(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    var p = Painter.init(canvas, mode);
    p.clear();
    const w = p.width();
    const h = p.height();
    if (w < 120 or h < 200) return p.stats;

    p.fillRect(os.Rect.init(0, 0, w, 64), p.palette.surface);
    p.drawHLine(0, 63, w, p.palette.border_strong);
    p.drawPill(16, 14, 124, 36, "< BACK", false, 2);
    p.drawTextFit(156, 22, w -| 336, "READING SETTINGS", p.palette.fg, 2);
    p.drawPill(w -| 152, 14, 136, 36, if (mode == .dark) "DARK" else "LIGHT", true, 2);

    const s = ctrl.settings;
    var y: u16 = 84;
    const row_w: u16 = w -| 48;

    // Typography section.
    p.drawTextFit(24, y, row_w, "TYPOGRAPHY", p.palette.fg_muted, 2);
    y += 30;
    const fonts = [_]settings_mod.FontFamily{ .serif, .sans_serif, .monospace, .dyslexic, .cjk_mincho };
    var fx: u16 = 24;
    for (fonts) |fam| {
        const fw: u16 = 176;
        if (@as(u32, fx) + @as(u32, fw) > w -| 16) break;
        p.drawPill(fx, y, fw, 40, fam.label(), s.font_family == fam, 2);
        fx += fw + 12;
    }
    y += 58;

    var val_buf: [64]u8 = undefined;
    const typo = std.fmt.bufPrint(&val_buf, "SIZE: {d} PT   LINE: {d}%   MARGIN: {d} PX", .{
        s.font_size_pt,
        s.line_spacing_pct,
        s.margins.left,
    }) catch "";
    drawSettingsRow(&p, 24, y, row_w -| 180, typo);
    if (w > 220) {
        p.drawPill(w - 196, y + 4, 80, 38, "A-", false, 2);
        p.drawPill(w - 108, y + 4, 84, 38, "A+", true, 2);
    }
    y += 66;

    // Frontlight section.
    p.drawTextFit(24, y, row_w, "DUAL COOL / WARM FRONTLIGHT", p.palette.fg_muted, 2);
    y += 30;
    const fl_label = std.fmt.bufPrint(&val_buf, "PRESET: {s} ({d}% BRIGHT, {d}% WARM)", .{
        s.frontlight.preset.label(),
        s.frontlight.brightness_pct,
        s.frontlight.warmth_pct,
    }) catch "";
    drawSettingsRow(&p, 24, y, row_w, fl_label);
    y += 58;
    const bar_w = row_w -| 268;
    p.drawTextFit(24, y, 160, "BRIGHTNESS", p.palette.fg, 2);
    p.drawProgressBar(200, y + 2, bar_w, 16, @as(u16, s.frontlight.brightness_pct) * 10, false);
    const bp_txt = std.fmt.bufPrint(&val_buf, "{d}%", .{s.frontlight.brightness_pct}) catch "";
    p.drawTextFit(200 +| bar_w +| 14, y, 76, bp_txt, p.palette.fg, 2);
    y += 36;
    p.drawTextFit(24, y, 160, "WARMTH", p.palette.fg, 2);
    p.drawProgressBar(200, y + 2, bar_w, 16, @as(u16, s.frontlight.warmth_pct) * 10, false);
    const wp_txt = std.fmt.bufPrint(&val_buf, "{d}%", .{s.frontlight.warmth_pct}) catch "";
    p.drawTextFit(200 +| bar_w +| 14, y, 76, wp_txt, p.palette.fg, 2);
    y += 52;

    // E-Ink & RTL section.
    if (@as(u32, y) + 120 <= h) {
        p.drawTextFit(24, y, row_w, "DISPLAY AND READING DIRECTION", p.palette.fg_muted, 2);
        y += 30;
        const epd_txt = std.fmt.bufPrint(&val_buf, "GC16 CADENCE: {d} PAGES   RTL DEFAULT: {s}", .{
            s.gc16_cadence,
            if (s.rtl_default) "ON" else "OFF",
        }) catch "";
        drawSettingsRow(&p, 24, y, row_w, epd_txt);
    }
    return p.stats;
}

pub fn renderSyncModal(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    var p = Painter.init(canvas, mode);
    p.clear();
    const w = p.width();
    const h = p.height();
    if (w < 120 or h < 200) return p.stats;

    p.fillRect(os.Rect.init(0, 0, w, 64), p.palette.surface);
    p.drawHLine(0, 63, w, p.palette.border_strong);
    p.drawPill(16, 14, 124, 36, "< BACK", false, 2);
    p.drawTextFit(156, 22, w -| 176, "OPDS / LAN DROP / KOSYNC / USB", p.palette.fg, 2);

    var y: u16 = 80;
    const card_w: u16 = w -| 40;
    var buf: [96]u8 = undefined;

    // LAN drop & USB-MSC status cards.
    const lan_box = os.Rect.init(20, y, card_w, 88);
    p.fillRect(lan_box, p.palette.surface_alt);
    p.strokeRect(lan_box, 2, p.palette.border_strong);
    const lan_txt = std.fmt.bufPrint(&buf, "LAN DROP: {s}  PORT {d}  PIN {d}", .{
        @tagName(ctrl.sync.lan_drop.status),
        ctrl.sync.lan_drop.port,
        ctrl.sync.lan_drop.pin_code,
    }) catch "";
    p.drawTextFit(lan_box.x + 14, lan_box.y + 14, lan_box.w -| 28, lan_txt, p.palette.fg, 2);
    const lan_pct: u16 = @as(u16, ctrl.sync.lan_drop.active_transfer.progressPercent()) * 10;
    p.drawProgressBar(lan_box.x + 14, lan_box.y + 52, lan_box.w -| 28, 16, lan_pct, false);
    y += 102;

    const usb_box = os.Rect.init(20, y, card_w, 64);
    p.fillRect(usb_box, p.palette.surface_alt);
    p.strokeRect(usb_box, 1, p.palette.border);
    const usb_txt = std.fmt.bufPrint(&buf, "USB-MSC: {s}   KOSYNC QUEUED: {d}", .{
        @tagName(ctrl.sync.usb_msc.state),
        ctrl.sync.kosync.dirty_count,
    }) catch "";
    p.drawTextFit(usb_box.x + 14, usb_box.y + 22, usb_box.w -| 28, usb_txt, p.palette.fg, 2);
    y += 80;

    // OPDS 1.2 feed entries.
    const feed_hdr = if (ctrl.sync.opds.feedTitle().len > 0) ctrl.sync.opds.feedTitle() else "OPDS 1.2 CATALOG";
    p.drawTextFit(20, y, card_w, feed_hdr, p.palette.fg_muted, 2);
    y += 28;
    p.drawHLine(20, y, card_w, p.palette.border);
    y += 10;

    if (ctrl.sync.opds.entry_count == 0) {
        p.drawTextFit(24, y, card_w -| 8, "NO OPDS ENTRIES LOADED", p.palette.fg_muted, 2);
    } else {
        for (ctrl.sync.opds.entries[0..ctrl.sync.opds.entry_count]) |entry| {
            if (@as(u32, y) + 64 > h -| 16) break;
            const row = os.Rect.init(20, y, card_w, 56);
            p.fillRect(row, p.palette.surface_alt);
            p.strokeRect(row, 1, p.palette.border);
            const tag = if (entry.kind == .acquisition) "BOOK" else "DIR";
            p.drawPill(row.x + 10, row.y + 12, 72, 32, tag, entry.kind == .acquisition, 2);
            p.drawTextFit(row.x + 96, row.y + 10, row.w -| 220, entry.title(), p.palette.fg, 2);
            p.drawTextFit(row.x + 96, row.y + 34, row.w -| 220, entry.author(), p.palette.fg_muted, 1);
            if (entry.download_state == .downloading) {
                p.drawProgressBar(row.x + row.w -| 112, row.y + 20, 98, 14, @as(u16, entry.download_pct) * 10, false);
            }
            y += 64;
        }
    }
    return p.stats;
}

pub fn renderKosyncConflictModal(ctrl: *const ReaderController, canvas: *os.Canvas, mode: ThemeMode) RenderStats {
    var p = Painter.init(canvas, mode);
    p.clear();
    if (ctrl.engine.book_open) {
        drawReadingContents(&p, ctrl);
    }

    const w = p.width();
    const h = p.height();
    const mw: u16 = @min(w -| 80, 860);
    const mh: u16 = @min(h -| 160, 420);
    const mx: u16 = (w -| mw) / 2;
    const my: u16 = (h -| mh) / 2;
    const box = os.Rect.init(mx, my, mw, mh);

    p.fillRect(box, p.palette.bg);
    p.strokeRect(box, 3, p.palette.border_strong);
    p.fillRect(os.Rect.init(box.x + 3, box.y + 3, box.w -| 6, 54), p.palette.surface);
    p.drawTextFit(box.x + 20, box.y + 20, box.w -| 40, "KOSYNC PROGRESS CONFLICT", p.palette.fg, 2);
    p.drawHLine(box.x + 3, box.y + 57, box.w -| 6, p.palette.border_strong);

    const conf = ctrl.sync.kosync.pending_conflict;
    var buf: [96]u8 = undefined;
    const loc_line = std.fmt.bufPrint(&buf, "LOCAL: P.{d} ({d}%) [{s}]", .{
        @as(u64, conf.local.page_index) + 1,
        conf.local.progress_permille / 10,
        conf.local.deviceName(),
    }) catch "";
    p.drawTextFit(box.x + 24, box.y + 92, box.w -| 48, loc_line, p.palette.fg, 2);

    const rem_line = std.fmt.bufPrint(&buf, "REMOTE: P.{d} ({d}%) [{s}]", .{
        @as(u64, conf.remote.page_index) + 1,
        conf.remote.progress_permille / 10,
        conf.remote.deviceName(),
    }) catch "";
    p.drawTextFit(box.x + 24, box.y + 148, box.w -| 48, rem_line, p.palette.fg, 2);

    const btn_w: u16 = (box.w -| 72) / 2;
    const btn_y: u16 = box.y + box.h -| 76;
    p.drawPill(box.x + 24, btn_y, btn_w, 52, "KEEP LOCAL", false, 2);
    p.drawPill(box.x + 48 + btn_w, btn_y, btn_w, 52, "USE REMOTE", true, 2);
    return p.stats;
}

fn drawReadingContents(p: *Painter, ctrl: *const ReaderController) void {
    const w = p.width();
    const h = p.height();
    if (w < 80 or h < 120) return;

    const m = ctrl.settings.margins.clamped();
    const cw = m.contentWidth(w);
    const ch = m.contentHeight(h);
    const rtl = ctrl.engine.rtl_active;

    // Header strip: title + symmetric RTL/LTR badge + bookmark indicator.
    const header_y: u16 = @min(m.top / 3, 18);
    const dir_tag = if (rtl) "RTL" else "LTR";
    const badge_w: u16 = 72;
    const badge_x: u16 = if (rtl) m.left else (m.left + cw -| badge_w);
    p.drawPill(badge_x, header_y, badge_w, 26, dir_tag, false, 2);

    if (ctrl.shelf.findBook(ctrl.engine.book_id)) |book| {
        const title_x: u16 = if (rtl) m.left + badge_w + 12 else m.left;
        p.drawTextFit(title_x, header_y + 5, cw -| (badge_w + 24), book.title(), p.palette.fg_muted, 2);
    }

    if (ctrl.annotations.isPageBookmarked(ctrl.engine.book_id, ctrl.engine.current_page)) {
        const bm_x: u16 = if (rtl) m.left + 4 else (m.left + cw -| 22);
        p.fillRect(os.Rect.init(bm_x, m.top, 18, 28), p.palette.fg);
    }

    // Main document page frame.
    const page_rect = clampRectTo(os.Rect.init(m.left, m.top, cw, ch), w, h);
    p.strokeRect(page_rect, 2, p.palette.border);

    if (ctrl.engine.mode == .paged_reflow) {
        if (ctrl.page_line_count > 0) {
            drawReflowRealText(p, ctrl, page_rect);
        } else {
            drawReflowPlaceholderLines(p, page_rect, rtl);
        }
    } else {
        drawMangaPanelFrames(p, page_rect, ctrl.engine.mode == .longstrip);
    }

    // Zoom minimap when zoomed in.
    if (ctrl.engine.zoom.isZoomed()) {
        drawZoomMinimap(p, ctrl, page_rect, rtl);
    }

    // Offline Ethos-U55 manga translation bubble overlay + peek popup.
    drawTranslateOverlay(p, ctrl);

    // Footer progress bar (fills left->right in LTR, right->left in RTL).
    if (ctrl.settings.show_progress_bar and h > 48) {
        const fy: u16 = h -| 42;
        p.drawProgressBar(m.left, fy, cw, 8, ctrl.engine.progressPermille(), rtl);

        var pg_buf: [32]u8 = undefined;
        var pct_buf: [16]u8 = undefined;
        const pg_txt = std.fmt.bufPrint(&pg_buf, "P.{d}/{d}", .{
            @as(u64, ctrl.engine.current_page) + 1,
            ctrl.engine.total_pages,
        }) catch "";
        const pct_txt = std.fmt.bufPrint(&pct_buf, "{d}%", .{
            ctrl.engine.progressPermille() / 10,
        }) catch "";

        if (rtl) {
            p.drawTextFit(m.left, fy + 14, 96, pct_txt, p.palette.fg_muted, 2);
            p.drawTextFit(m.left + cw -| 140, fy + 14, 140, pg_txt, p.palette.fg_muted, 2);
        } else {
            p.drawTextFit(m.left, fy + 14, 140, pg_txt, p.palette.fg_muted, 2);
            p.drawTextFit(m.left + cw -| 72, fy + 14, 72, pct_txt, p.palette.fg_muted, 2);
        }
    }

    // Top HUD toolbar overlay when toggled.
    if (ctrl.engine.hud_visible) {
        p.fillRect(os.Rect.init(0, 0, w, 60), p.palette.surface);
        p.drawHLine(0, 59, w, p.palette.border_strong);
        p.drawTextFit(20, 20, w -| 40, "BACK | TOC | ANNOT | TRANSLATE | SYNC | SETTINGS", p.palette.fg, 2);
    }
}

fn drawReflowRealText(p: *Painter, ctrl: *const ReaderController, page: os.Rect) void {
    if (page.w < 64 or page.h < 80) return;
    const pad_x: u16 = 28;
    const text_w: u16 = page.w -| (pad_x * 2);
    var y: u16 = page.y + 30;
    const y_limit: u32 = @as(u32, page.y) + @as(u32, page.h) -| 20;

    if (ctrl.chapterHeading().len > 0 and @as(u32, y) + 34 < y_limit) {
        p.drawTextFit(page.x + pad_x, y, text_w, ctrl.chapterHeading(), p.palette.fg, 3);
        y += 32;
        p.drawHLine(page.x + pad_x, y, @min(text_w, 240), p.palette.border_strong);
        y += 22;
    }

    const scale: u8 = if (ctrl.settings.font_size_pt >= 24) 3 else 2;
    const line_step: u16 = @max((@as(u16, 7 * scale) * ctrl.settings.line_spacing_pct) / 100 + 8, 26);
    const para_gap: u16 = 14;

    for (ctrl.page_lines[0..ctrl.page_line_count]) |*ln| {
        const s_eff: u8 = if (ln.is_heading) 3 else scale;
        const lh: u16 = 7 * @as(u16, s_eff);
        if (@as(u32, y) + lh > y_limit) break;
        p.drawTextFit(page.x + pad_x, y, text_w, ln.text(), p.palette.fg, s_eff);
        y +|= if (ln.is_heading) lh + 16 else line_step;
        if (ln.is_paragraph_end) y +|= para_gap;
    }
}

fn drawReflowPlaceholderLines(p: *Painter, page: os.Rect, rtl: bool) void {
    if (page.w < 48 or page.h < 64) return;
    var y: u16 = page.y + 36;
    var line_idx: u16 = 0;
    while (@as(u32, y) + 28 < @as(u32, page.y) + @as(u32, page.h) and line_idx < 16) : (line_idx += 1) {
        const shrink: u16 = if ((line_idx % 4) == 3) page.w / 4 else 0;
        const lw: u16 = page.w -| (40 + shrink);
        const lx: u16 = if (rtl) (page.x + page.w -| 20 -| lw) else (page.x + 20);
        p.fillRect(os.Rect.init(lx, y, lw, 4), p.palette.surface);
        y += 32;
    }
}

fn drawMangaPanelFrames(p: *Painter, page: os.Rect, is_longstrip: bool) void {
    if (page.w < 64 or page.h < 96) return;
    const pad: u16 = 14;
    const iw = page.w -| (pad * 2);
    const ih = page.h -| (pad * 2);
    const half_h = ih / 2;
    if (is_longstrip) {
        p.strokeRect(os.Rect.init(page.x + pad, page.y + pad, iw, half_h -| 8), 2, p.palette.border_strong);
        p.strokeRect(os.Rect.init(page.x + pad, page.y + pad + half_h + 4, iw, ih -| (half_h + 4)), 2, p.palette.border_strong);
    } else {
        const half_w = iw / 2;
        p.strokeRect(os.Rect.init(page.x + pad, page.y + pad, half_w -| 6, half_h -| 6), 2, p.palette.border_strong);
        p.strokeRect(os.Rect.init(page.x + pad + half_w + 6, page.y + pad, iw -| (half_w + 6), half_h -| 6), 2, p.palette.border_strong);
        p.strokeRect(os.Rect.init(page.x + pad, page.y + pad + half_h + 6, iw, ih -| (half_h + 6)), 2, p.palette.border_strong);
    }
}

fn drawZoomMinimap(p: *Painter, ctrl: *const ReaderController, page: os.Rect, rtl: bool) void {
    const map_w: u16 = 128;
    const map_h: u16 = 164;
    if (page.w < map_w + 24 or page.h < map_h + 24) return;
    const mx: u16 = if (rtl) (page.x + 14) else (page.x + page.w -| (map_w + 14));
    const my: u16 = page.y + page.h -| (map_h + 14);
    const box = os.Rect.init(mx, my, map_w, map_h);

    p.fillRect(box, p.palette.bg);
    p.strokeRect(box, 2, p.palette.border_strong);

    const scale: u32 = @max(ctrl.engine.zoom.scale_pct, 100);
    const vw: u16 = @max(@as(u16, @intCast((@as(u32, map_w - 8) * 100) / scale)), 8);
    const vh: u16 = @max(@as(u16, @intCast((@as(u32, map_h - 26) * 100) / scale)), 8);
    const scaled_full_w: u64 = @max((@as(u64, ctrl.engine.viewport_w) * scale) / 100, 1);
    const scaled_full_h: u64 = @max((@as(u64, ctrl.engine.viewport_h) * scale) / 100, 1);
    const pan_x_u: u64 = @intCast(@max(ctrl.engine.zoom.pan_x, 0));
    const pan_y_u: u64 = @intCast(@max(ctrl.engine.zoom.pan_y, 0));
    const max_vx: u64 = @as(u64, (map_w - 8) -| vw);
    const max_vy: u64 = @as(u64, (map_h - 26) -| vh);
    const vx_off: u16 = @intCast(@min((pan_x_u * @as(u64, map_w - 8)) / scaled_full_w, max_vx));
    const vy_off: u16 = @intCast(@min((pan_y_u * @as(u64, map_h - 26)) / scaled_full_h, max_vy));

    p.fillRect(os.Rect.init(box.x + 4 + vx_off, box.y + 4 + vy_off, vw, vh), p.palette.surface);
    p.strokeRect(os.Rect.init(box.x + 4 + vx_off, box.y + 4 + vy_off, vw, vh), 2, p.palette.fg);

    var z_buf: [16]u8 = undefined;
    const z_txt = std.fmt.bufPrint(&z_buf, "{d}%", .{ctrl.engine.zoom.scale_pct}) catch "";
    p.drawTextFit(box.x + 10, box.y + map_h -| 22, map_w -| 20, z_txt, p.palette.fg, 2);
}

fn drawTranslateOverlay(p: *Painter, ctrl: *const ReaderController) void {
    if (!ctrl.translate.enabled) return;
    const w = p.width();
    const h = p.height();

    if (ctrl.translate.status == .ready) {
        for (ctrl.translate.bubbles[0..ctrl.translate.bubble_count]) |b| {
            const box = clampRectTo(os.Rect.init(b.box.x, b.box.y, b.box.w, b.box.h), w, h);
            if (box.w < 24 or box.h < 24) continue;

            p.fillRect(box, p.palette.bg);
            p.strokeRect(box, 2, p.palette.border_strong);
            p.drawTextFit(box.x + 8, box.y + 8, box.w -| 16, b.translatedText(), p.palette.fg, 1);

            if (ctrl.translate.show_confidence_badges and box.h >= 34) {
                const badge = b.badge();
                p.drawPill(box.x + 6, box.y + box.h -| 22, @min(box.w -| 12, 56), 18, badge.label(), badge == .high, 1);
            }

            // Original-text peek popup when user tapped this bubble.
            if (b.show_original) {
                const pop_w: u16 = @min(@max(box.w, 220), w -| 16);
                const pop_h: u16 = 54;
                const pop_x: u16 = @min(box.x, w -| pop_w);
                const pop_y: u16 = if (box.y >= pop_h + 8)
                    box.y - (pop_h + 6)
                else
                    @min(box.y +| box.h +| 6, h -| pop_h);
                const pop = clampRectTo(os.Rect.init(pop_x, pop_y, pop_w, pop_h), w, h);
                if (pop.w >= 48 and pop.h >= 36) {
                    p.fillRect(pop, p.palette.surface);
                    p.strokeRect(pop, 2, p.palette.border_strong);
                    var hdr_buf: [32]u8 = undefined;
                    const hdr = std.fmt.bufPrint(&hdr_buf, "ORIG [{s}]", .{ctrl.translate.source_lang.isoCode()}) catch "ORIG";
                    p.drawTextFit(pop.x + 8, pop.y + 6, pop.w -| 16, hdr, p.palette.fg_muted, 1);
                    p.drawTextFit(pop.x + 8, pop.y + 24, pop.w -| 16, b.sourceText(), p.palette.fg, 2);
                }
            }
        }
        return;
    }

    // Fallback or active progress banner.
    if (w > 48 and h > 120) {
        const banner = os.Rect.init(24, 68, w -| 48, 44);
        p.fillRect(banner, p.palette.surface);
        p.strokeRect(banner, 2, p.palette.border_strong);
        p.drawTextFit(banner.x + 14, banner.y + 14, banner.w -| 140, ctrl.translate.statusMessage(), p.palette.fg, 2);
        if (ctrl.translate.status == .detecting_bubbles or ctrl.translate.status == .translating) {
            p.drawProgressBar(banner.x + banner.w -| 116, banner.y + 16, 100, 12, @as(u16, ctrl.translate.progress_pct) * 10, false);
        }
    }
}

fn renderLibraryGrid(
    p: *Painter,
    ctrl: *const ReaderController,
    indices: []const usize,
    start: usize,
    top: u16,
    metrics: library_mod.LayoutMetrics,
) void {
    var slot: usize = 0;
    while (slot < metrics.items_per_page and start + slot < indices.len) : (slot += 1) {
        const book = &ctrl.shelf.books[indices[start + slot]];
        const col: u32 = @intCast(slot % @max(metrics.columns, 1));
        const row: u32 = @intCast(slot / @max(metrics.columns, 1));
        const cx_u32: u32 = 12 + col * @as(u32, metrics.cell_width_px) + 10;
        const cy_u32: u32 = @as(u32, top) + row * @as(u32, metrics.cell_height_px) + 8;
        if (cx_u32 >= p.width() or cy_u32 >= p.height() -| 42) continue;
        const cx: u16 = @intCast(cx_u32);
        const cy: u16 = @intCast(cy_u32);
        const cw: u16 = metrics.cell_width_px -| 20;
        const ch: u16 = metrics.cell_height_px -| 16;
        const card = clampRectTo(os.Rect.init(cx, cy, cw, ch), p.width(), p.height() -| 42);
        if (card.w < 48 or card.h < 64) continue;

        p.fillRect(card, p.palette.bg);
        p.strokeRect(card, 2, p.palette.border_strong);

        // Typographic book cover with spine, inner border, and title/author plate.
        const cover_h: u16 = (card.h * 58) / 100;
        const cover = os.Rect.init(card.x + 10, card.y + 10, card.w -| 20, cover_h);
        p.fillRect(cover, p.palette.surface_alt);
        p.strokeRect(cover, 2, p.palette.border_strong);
        p.fillRect(os.Rect.init(cover.x + 2, cover.y + 2, 12, cover.h -| 4), p.palette.border_strong);
        p.drawPill(cover.x + 22, cover.y + 12, @min(cover.w -| 32, 92), 28, book.format.badge(), true, 2);
        const cov_tx = cover.x + 22;
        const cov_tw = cover.w -| 32;
        if (cover.h > 110 and cov_tw > 40) {
            const title_s = book.title();
            const split_at = @min(title_s.len, @max(cov_tw / 12, 1));
            p.drawTextFit(cov_tx, cover.y + 56, cov_tw, title_s[0..split_at], p.palette.fg, 2);
            if (title_s.len > split_at) {
                p.drawTextFit(cov_tx, cover.y + 80, cov_tw, std.mem.trimStart(u8, title_s[split_at..], " "), p.palette.fg, 2);
            }
            p.drawHLine(cov_tx, cover.y + cover.h -| 44, @min(cov_tw, 120), p.palette.border_strong);
            p.drawTextFit(cov_tx, cover.y + cover.h -| 30, cov_tw, book.author(), p.palette.fg_muted, 2);
        }

        // Metadata + progress bar with readable scale=2 labels.
        const meta_y: u16 = cover.y + cover.h + 10;
        p.drawTextFit(card.x + 12, meta_y, card.w -| 24, book.title(), p.palette.fg, 2);
        p.drawTextFit(card.x + 12, meta_y + 24, card.w -| 24, book.author(), p.palette.fg_muted, 2);
        p.drawProgressBar(card.x + 12, card.y + card.h -| 24, card.w -| 84, 12, book.progress_permille, false);

        var pct_buf: [12]u8 = undefined;
        const pct_txt = std.fmt.bufPrint(&pct_buf, "{d}%", .{book.progressPercent()}) catch "";
        p.drawTextFit(card.x + card.w -| 64, card.y + card.h -| 26, 56, pct_txt, p.palette.fg, 2);
    }
}

fn renderLibraryList(
    p: *Painter,
    ctrl: *const ReaderController,
    indices: []const usize,
    start: usize,
    top: u16,
    metrics: library_mod.LayoutMetrics,
) void {
    var slot: usize = 0;
    while (slot < metrics.items_per_page and start + slot < indices.len) : (slot += 1) {
        const book = &ctrl.shelf.books[indices[start + slot]];
        const ry_u32: u32 = @as(u32, top) + @as(u32, @intCast(slot)) * @as(u32, metrics.cell_height_px) + 6;
        if (ry_u32 >= p.height() -| 42) break;
        const ry: u16 = @intCast(ry_u32);
        const row = clampRectTo(os.Rect.init(16, ry, p.width() -| 32, metrics.cell_height_px -| 12), p.width(), p.height() -| 42);
        if (row.w < 120 or row.h < 48) continue;

        p.fillRect(row, p.palette.surface_alt);
        p.strokeRect(row, 1, p.palette.border_strong);

        // Mini cover thumbnail.
        const thumb = os.Rect.init(row.x + 10, row.y + 10, 56, row.h -| 20);
        p.fillRect(thumb, p.palette.surface);
        p.strokeRect(thumb, 1, p.palette.border_strong);
        p.drawTextFit(thumb.x + 6, thumb.y + thumb.h / 2 -| 4, thumb.w -| 12, book.format.badge(), p.palette.fg, 1);

        p.drawTextFit(row.x + 80, row.y + 14, row.w -| 260, book.title(), p.palette.fg, 2);
        p.drawTextFit(row.x + 80, row.y + 42, row.w -| 260, book.author(), p.palette.fg_muted, 2);
        p.drawProgressBar(row.x + row.w -| 164, row.y + 30, 108, 12, book.progress_permille, false);

        var pct_buf: [12]u8 = undefined;
        const pct_txt = std.fmt.bufPrint(&pct_buf, "{d}%", .{book.progressPercent()}) catch "";
        p.drawTextFit(row.x + row.w -| 48, row.y + 28, 40, pct_txt, p.palette.fg, 1);
    }
}

fn drawSettingsRow(p: *Painter, x: u16, y: u16, w: u16, text: []const u8) void {
    const row = os.Rect.init(x, y, w, 46);
    p.fillRect(row, p.palette.surface_alt);
    p.strokeRect(row, 1, p.palette.border);
    p.drawTextFit(row.x + 14, row.y + 16, row.w -| 28, text, p.palette.fg, 2);
}

fn foldAsciiPunct(text: []const u8, out: []u8) usize {
    var i: usize = 0;
    var n: usize = 0;
    while (i < text.len and n < out.len) {
        const b = text[i];
        if (b < 0x80) {
            out[n] = if (b >= 0x20 and b <= 0x7E) b else ' ';
            n += 1;
            i += 1;
        } else if (b == 0xC2 and i + 1 < text.len and text[i + 1] == 0xA0) {
            out[n] = ' ';
            n += 1;
            i += 2;
        } else if (b == 0xE2 and i + 2 < text.len and text[i + 1] == 0x80) {
            const c = text[i + 2];
            if (c == 0x98 or c == 0x99) {
                out[n] = 0x27;
                n += 1;
            } else if (c == 0x9C or c == 0x9D) {
                out[n] = '"';
                n += 1;
            } else if (c == 0x93 or c == 0x94) {
                out[n] = '-';
                n += 1;
                if (c == 0x94 and n < out.len) {
                    out[n] = '-';
                    n += 1;
                }
            } else if (c == 0xA6) {
                for (0..3) |_| {
                    if (n < out.len) {
                        out[n] = '.';
                        n += 1;
                    }
                }
            }
            i += 3;
        } else {
            const seq: usize = std.unicode.utf8ByteSequenceLength(b) catch 1;
            i = @min(i + seq, text.len);
        }
    }
    return n;
}

fn truncateText(text: []const u8, max_chars: usize, buf: []u8) []const u8 {
    const cap = @min(max_chars, buf.len);
    var folded: [160]u8 = undefined;
    const flen = foldAsciiPunct(text, &folded);
    const clean = folded[0..flen];
    if (clean.len <= cap) {
        @memcpy(buf[0..clean.len], clean);
        return buf[0..clean.len];
    }
    if (cap <= 3) {
        @memcpy(buf[0..cap], clean[0..cap]);
        return buf[0..cap];
    }
    const keep = cap - 3;
    @memcpy(buf[0..keep], clean[0..keep]);
    @memcpy(buf[keep .. keep + 3], "...");
    return buf[0 .. keep + 3];
}

fn clampRectTo(r: os.Rect, max_w: u16, max_h: u16) os.Rect {
    if (r.x >= max_w or r.y >= max_h) return os.Rect.init(0, 0, 0, 0);
    return os.Rect.init(r.x, r.y, @min(r.w, max_w - r.x), @min(r.h, max_h - r.y));
}

fn sortLabel(key: library_mod.SortKey) []const u8 {
    return switch (key) {
        .recent => "RECENT",
        .title_asc => "TITLE A-Z",
        .title_desc => "TITLE Z-A",
        .author_asc => "AUTHOR",
        .progress_desc => "PROGRESS",
        .added_desc => "NEWEST",
        .size_desc => "SIZE",
    };
}

test "render all 1072x1448 views with zero OOB draws, non-empty pixels, and deterministic CRC-32" {
    const fb_len: usize = (@as(usize, os.DISPLAY_WIDTH) * @as(usize, os.DISPLAY_HEIGHT)) / 2;
    const fb1 = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb1);
    const fb2 = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb2);

    var ctrl = ReaderController.init();
    const scifi = try ctrl.shelf.createCollection("Sci-Fi");
    _ = try ctrl.shelf.addBook(.{
        .id = 1,
        .title = "Dune Messiah: An Extremely Long Collector Edition Title For Truncation Testing",
        .author = "Frank Herbert",
        .format = .epub,
        .total_pages = 250,
    });
    _ = try ctrl.shelf.addBook(.{
        .id = 2,
        .title = "Akira Vol 1",
        .author = "Katsuhiro Otomo",
        .format = .manga,
        .total_pages = 360,
    });
    try ctrl.shelf.assignToCollection(1, scifi, true);
    _ = try ctrl.shelf.updateProgress(1, 124, 250, 1000);
    _ = try ctrl.annotations.addBookmark(1, 2, 124, "Desert storm", 1010);
    _ = try ctrl.annotations.addHighlight(
        .{ .book_id = 1, .chapter_index = 2, .page_index = 124 },
        .yellow,
        "Arrakis teaches the attitude of the knife.",
        "Key quote",
        1020,
    );
    try ctrl.sync.opds.addCatalog("Demo", "https://opds.example.com/root.xml", false);
    _ = try ctrl.sync.opds.parseAtomFeed(
        "<feed><title>Catalog</title><entry><title>Foundation</title><author><name>Asimov</name></author><link rel=\"http://opds-spec.org/acquisition\" href=\"/f.epub\"/></entry></feed>",
    );
    ctrl.sync.lan_drop.start(8080, 424242);

    try ctrl.openBookById(1);
    try ctrl.engine.addTocEntry("Prologue", 0, 0, 0);
    try ctrl.engine.addTocEntry("Chapter 1", 1, 20, 1);
    ctrl.engine.hud_visible = true;
    ctrl.engine.zoom.setScale(200, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT);

    // Prepare translate bubbles + original peek popup.
    ctrl.translate.enabled = true;
    ctrl.translate.status = .ready;
    ctrl.translate.bubbles[0] = translate_mod.TranslateOverlay.makeBubble(
        1,
        .{ .x = 180, .y = 300, .w = 260, .h = 120 },
        "Nani?!",
        "What?!",
        91,
        true,
    );
    ctrl.translate.bubbles[0].show_original = true;
    ctrl.translate.bubble_count = 1;

    // Prepare KOSync pending conflict.
    ctrl.sync.kosync.policy = .ask_user;
    _ = ctrl.sync.kosync.reconcile(
        sync_mod.ProgressSnapshot.make(1, "h1", 124, 500, 1000, "ereader"),
        sync_mod.ProgressSnapshot.make(1, "h1", 180, 720, 1050, "tablet"),
    );

    const screens = [_]Screen{ .library, .reading, .toc, .annotations, .settings, .sync, .kosync_conflict };
    for (screens) |scr| {
        ctrl.screen = scr;
        var d1 = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
        var c1 = os.Canvas{
            .pixels = fb1,
            .fb_width = os.DISPLAY_WIDTH,
            .fb_height = os.DISPLAY_HEIGHT,
            .format = .gray4_packed,
            .viewport = os.Rect.init(0, 0, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT),
            .dirty = &d1,
        };
        const st1 = renderScreen(&ctrl, &c1, .light);
        try std.testing.expectEqual(@as(u32, 0), st1.oob_draws);
        try std.testing.expect(st1.draw_ops > 5);

        // Verify non-empty (not solid white 0xFF).
        var non_white: usize = 0;
        for (fb1) |byte| {
            if (byte != 0xFF) non_white += 1;
        }
        try std.testing.expect(non_white > 100);

        // Determinism: second render produces identical CRC-32.
        var d2 = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
        var c2 = os.Canvas{
            .pixels = fb2,
            .fb_width = os.DISPLAY_WIDTH,
            .fb_height = os.DISPLAY_HEIGHT,
            .format = .gray4_packed,
            .viewport = os.Rect.init(0, 0, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT),
            .dirty = &d2,
        };
        const st2 = renderScreen(&ctrl, &c2, .light);
        try std.testing.expectEqual(@as(u32, 0), st2.oob_draws);
        try std.testing.expectEqual(framebufferCrc32(fb1), framebufferCrc32(fb2));
    }

    // List view mode also renders cleanly with zero OOB.
    ctrl.shelf.setViewMode(.list);
    var dl = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
    var cl = os.Canvas{
        .pixels = fb1,
        .fb_width = os.DISPLAY_WIDTH,
        .fb_height = os.DISPLAY_HEIGHT,
        .format = .gray4_packed,
        .viewport = os.Rect.init(0, 0, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT),
        .dirty = &dl,
    };
    const st_list = renderLibrary(&ctrl, &cl, .light, "dune");
    try std.testing.expectEqual(@as(u32, 0), st_list.oob_draws);
    try std.testing.expect(st_list.draw_ops > 8);
}

test "render RTL vs LTR progress bar and header badge symmetry" {
    const fb_len: usize = (@as(usize, os.DISPLAY_WIDTH) * @as(usize, os.DISPLAY_HEIGHT)) / 2;
    const fb_ltr = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb_ltr);
    const fb_rtl = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb_rtl);

    var ctrl = ReaderController.init();
    _ = try ctrl.shelf.addBook(.{ .id = 1, .title = "Book", .format = .epub, .total_pages = 100 });
    try ctrl.openBookById(1);
    _ = try ctrl.engine.jumpToPage(24, false, ctrl.settings); // 25% progress

    // LTR render
    ctrl.engine.setRtl(false);
    var d_ltr = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
    var c_ltr = os.Canvas{
        .pixels = fb_ltr,
        .fb_width = os.DISPLAY_WIDTH,
        .fb_height = os.DISPLAY_HEIGHT,
        .format = .gray4_packed,
        .viewport = os.Rect.init(0, 0, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT),
        .dirty = &d_ltr,
    };
    const s_ltr = renderReading(&ctrl, &c_ltr, .light);
    try std.testing.expectEqual(@as(u32, 0), s_ltr.oob_draws);

    // RTL render
    ctrl.engine.setRtl(true);
    var d_rtl = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
    var c_rtl = os.Canvas{
        .pixels = fb_rtl,
        .fb_width = os.DISPLAY_WIDTH,
        .fb_height = os.DISPLAY_HEIGHT,
        .format = .gray4_packed,
        .viewport = os.Rect.init(0, 0, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT),
        .dirty = &d_rtl,
    };
    const s_rtl = renderReading(&ctrl, &c_rtl, .light);
    try std.testing.expectEqual(@as(u32, 0), s_rtl.oob_draws);

    // Footer bar at y = 1448 - 42 + 4 = 1410:
    // At 25% progress, LTR fills left side (x = m.left + 20) black while right side (x = m.left + cw - 20) stays light.
    // In RTL, the exact mirror occurs!
    const m = ctrl.settings.margins.clamped();
    const cw = m.contentWidth(os.DISPLAY_WIDTH);
    const bar_y: u16 = os.DISPLAY_HEIGHT - 42 + 4;
    const left_probe_x: u16 = m.left + 20;
    const right_probe_x: u16 = m.left + cw - 20;

    try std.testing.expectEqual(os.BLACK, c_ltr.getPixel(left_probe_x, bar_y));
    try std.testing.expect(c_ltr.getPixel(right_probe_x, bar_y) != os.BLACK);

    try std.testing.expectEqual(os.BLACK, c_rtl.getPixel(right_probe_x, bar_y));
    try std.testing.expect(c_rtl.getPixel(left_probe_x, bar_y) != os.BLACK);
    try std.testing.expect(framebufferCrc32(fb_ltr) != framebufferCrc32(fb_rtl));
}

test "render Light and Dark mode inversion and viewport-cropped canvas safety" {
    const fb_len: usize = (@as(usize, os.DISPLAY_WIDTH) * @as(usize, os.DISPLAY_HEIGHT)) / 2;
    const fb_light = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb_light);
    const fb_dark = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb_dark);

    var ctrl = ReaderController.init();
    _ = try ctrl.shelf.addBook(.{ .id = 1, .title = "Night Read", .format = .epub, .total_pages = 40 });
    try ctrl.openBookById(1);
    ctrl.translate.enabled = true;
    ctrl.translate.status = .fallback_no_npu;
    _ = ctrl.translate.requestPage(1, 0);

    // Cropped viewport simulating status bar (40px) + mini-player bar (64px) active.
    const vp = os.Rect.init(0, os.STATUS_BAR_HEIGHT, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT - os.STATUS_BAR_HEIGHT - os.MINI_PLAYER_HEIGHT);

    var dl = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
    var cl = os.Canvas{
        .pixels = fb_light,
        .fb_width = os.DISPLAY_WIDTH,
        .fb_height = os.DISPLAY_HEIGHT,
        .format = .gray4_packed,
        .viewport = vp,
        .dirty = &dl,
    };
    const st_l = renderReading(&ctrl, &cl, .light);
    try std.testing.expectEqual(@as(u32, 0), st_l.oob_draws);

    var dd = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
    var cd = os.Canvas{
        .pixels = fb_dark,
        .fb_width = os.DISPLAY_WIDTH,
        .fb_height = os.DISPLAY_HEIGHT,
        .format = .gray4_packed,
        .viewport = vp,
        .dirty = &dd,
    };
    const st_d = renderReading(&ctrl, &cd, .dark);
    try std.testing.expectEqual(@as(u32, 0), st_d.oob_draws);

    // Background corner pixel flips cleanly from WHITE (15) to BLACK (0).
    try std.testing.expectEqual(os.WHITE, cl.getPixel(4, 4));
    try std.testing.expectEqual(os.BLACK, cd.getPixel(4, 4));
    try std.testing.expect(framebufferCrc32(fb_light) != framebufferCrc32(fb_dark));
}

fn framebufferCrc32(bytes: []const u8) u32 {
    var crc: u32 = 0xFFFF_FFFF;
    for (bytes) |b| {
        crc ^= @as(u32, b);
        for (0..8) |_| {
            const mask: u32 = if ((crc & 1) != 0) 0xEDB8_8320 else 0;
            crc = (crc >> 1) ^ mask;
        }
    }
    return ~crc;
}
