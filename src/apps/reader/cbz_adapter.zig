//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! CBZ / Manga page-index, natural-sort, RTL dual-page spread & gutter-crop
//! adapter with zoom/pan clamping, normalized minimap viewport math, and
//! bounded lookahead page-preload window. Pure freestanding zero-heap Zig.

const std = @import("std");
const reader_mod = @import("reader.zig");

pub const MAX_CBZ_PAGES: usize = 512;
pub const MAX_PAGE_NAME_LEN: usize = 96;
pub const MAX_PRELOAD_WINDOW: usize = 6;
pub const MAX_GUTTER_CROP_PCT: u8 = 20;

pub const CbzError = error{
    ArchiveFull,
    PageOutOfRange,
    SpreadOutOfRange,
    EmptyArchive,
};

pub const SpreadMode = enum(u8) {
    single = 0,
    dual_auto = 1,
    dual_forced = 2,
};

pub const CbzPageEntry = struct {
    name_buf: [MAX_PAGE_NAME_LEN]u8 = @splat(0),
    name_len: u8 = 0,
    archive_offset: u64 = 0,
    compressed_size: u32 = 0,
    width_px: u16 = 0,
    height_px: u16 = 0,

    pub fn name(self: *const CbzPageEntry) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn isLandscape(self: *const CbzPageEntry) bool {
        return self.width_px > self.height_px and self.height_px > 0;
    }
};

pub const SpreadSlot = struct {
    /// Logical first page in reading order.
    primary_page: usize = 0,
    /// Logical second page in reading order (null for cover, trailing odd, or landscape solo).
    secondary_page: ?usize = null,
    /// Visual left page index (swapped vs primary/secondary in RTL mode).
    left_page: ?usize = null,
    /// Visual right page index.
    right_page: ?usize = null,
    is_landscape_solo: bool = false,
    gutter_crop_pct: u8 = 0,
};

pub const CropRect = struct {
    x: u16 = 0,
    y: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,
};

/// Normalized 0..1000 permille rectangle for zoom minimap rendering.
pub const NormalizedViewport = struct {
    x_pm: u16 = 0,
    y_pm: u16 = 0,
    w_pm: u16 = 1000,
    h_pm: u16 = 1000,
};

pub const PreloadWindow = struct {
    pages: [MAX_PRELOAD_WINDOW]usize = @splat(0),
    count: usize = 0,

    pub fn slice(self: *const PreloadWindow) []const usize {
        return self.pages[0..self.count];
    }

    fn pushUnique(self: *PreloadWindow, page_idx: usize) void {
        if (self.count >= MAX_PRELOAD_WINDOW) return;
        for (self.pages[0..self.count]) |existing| {
            if (existing == page_idx) return;
        }
        self.pages[self.count] = page_idx;
        self.count += 1;
    }
};

pub const CbzAdapter = struct {
    pages: [MAX_CBZ_PAGES]CbzPageEntry = @splat(.{}),
    page_count: usize = 0,
    rtl: bool = true,
    spread_mode: SpreadMode = .dual_auto,
    cover_single: bool = true,
    gutter_crop_pct: u8 = 0,
    current_spread: usize = 0,

    pub fn init(rtl: bool) CbzAdapter {
        return .{ .rtl = rtl };
    }

    pub fn reset(self: *CbzAdapter) void {
        self.page_count = 0;
        self.current_spread = 0;
    }

    pub fn addPage(
        self: *CbzAdapter,
        filename: []const u8,
        archive_offset: u64,
        compressed_size: u32,
        width_px: u16,
        height_px: u16,
    ) CbzError!void {
        if (self.page_count >= MAX_CBZ_PAGES) return error.ArchiveFull;
        var entry = CbzPageEntry{
            .archive_offset = archive_offset,
            .compressed_size = compressed_size,
            .width_px = width_px,
            .height_px = height_px,
        };
        const n = utf8SafeLen(filename[0..@min(filename.len, MAX_PAGE_NAME_LEN)]);
        @memcpy(entry.name_buf[0..n], filename[0..n]);
        entry.name_len = @intCast(n);
        self.pages[self.page_count] = entry;
        self.page_count += 1;
    }

    /// Natural-sorts pages by filename so `p2.jpg` comes before `p10.jpg`.
    pub fn sortNatural(self: *CbzAdapter) void {
        var i: usize = 1;
        while (i < self.page_count) : (i += 1) {
            const key = self.pages[i];
            var j: usize = i;
            while (j > 0 and naturalCompare(key.name(), self.pages[j - 1].name()) == .lt) : (j -= 1) {
                self.pages[j] = self.pages[j - 1];
            }
            self.pages[j] = key;
        }
    }

    pub fn setSpreadMode(self: *CbzAdapter, mode: SpreadMode) void {
        const anchor_page = if (self.spreadAt(self.current_spread)) |sp| sp.primary_page else 0;
        self.spread_mode = mode;
        self.current_spread = self.spreadIndexForPage(anchor_page);
    }

    pub fn toggleDualSpread(self: *CbzAdapter) SpreadMode {
        const next: SpreadMode = switch (self.spread_mode) {
            .single => .dual_auto,
            .dual_auto, .dual_forced => .single,
        };
        self.setSpreadMode(next);
        return next;
    }

    pub fn setGutterCropPct(self: *CbzAdapter, pct: u8) void {
        self.gutter_crop_pct = @min(pct, MAX_GUTTER_CROP_PCT);
    }

    pub fn spreadCount(self: *const CbzAdapter) usize {
        if (self.page_count == 0) return 0;
        if (self.spread_mode == .single) return self.page_count;

        var count: usize = 0;
        var idx: usize = 0;
        while (idx < self.page_count) {
            idx += self.stepForPage(idx);
            count += 1;
        }
        return count;
    }

    pub fn spreadAt(self: *const CbzAdapter, spread_idx: usize) ?SpreadSlot {
        if (self.page_count == 0) return null;
        var cur_spread: usize = 0;
        var idx: usize = 0;
        while (idx < self.page_count) {
            const step = self.stepForPage(idx);
            if (cur_spread == spread_idx) {
                const p0 = idx;
                const p1: ?usize = if (step == 2 and self.page_count - idx > 1) idx + 1 else null;
                var slot = SpreadSlot{
                    .primary_page = p0,
                    .secondary_page = p1,
                    .is_landscape_solo = p1 == null and self.pages[p0].isLandscape(),
                    .gutter_crop_pct = self.gutter_crop_pct,
                };
                if (p1) |second| {
                    if (self.rtl) {
                        slot.right_page = p0;
                        slot.left_page = second;
                    } else {
                        slot.left_page = p0;
                        slot.right_page = second;
                    }
                } else {
                    slot.left_page = p0;
                    slot.right_page = null;
                }
                return slot;
            }
            idx += step;
            cur_spread += 1;
        }
        return null;
    }

    pub fn spreadIndexForPage(self: *const CbzAdapter, page_idx: usize) usize {
        if (self.page_count == 0) return 0;
        const target = @min(page_idx, self.page_count - 1);
        var cur_spread: usize = 0;
        var idx: usize = 0;
        while (idx < self.page_count) {
            const step = self.stepForPage(idx);
            if (target >= idx and target < idx + step) return cur_spread;
            idx += step;
            cur_spread += 1;
        }
        return if (cur_spread > 0) cur_spread - 1 else 0;
    }

    pub fn nextSpread(self: *CbzAdapter) bool {
        const total = self.spreadCount();
        if (total == 0 or self.current_spread >= total - 1) return false;
        self.current_spread += 1;
        return true;
    }

    pub fn prevSpread(self: *CbzAdapter) bool {
        if (self.current_spread == 0) return false;
        self.current_spread -= 1;
        return true;
    }

    /// Computes inner-gutter crop rectangle for a left or right page of a dual spread.
    pub fn computeGutterCropRect(self: *const CbzAdapter, page_idx: usize, is_left_slot: bool) CbzError!CropRect {
        if (page_idx >= self.page_count) return error.PageOutOfRange;
        const pg = self.pages[page_idx];
        const w = pg.width_px;
        const h = pg.height_px;
        if (w == 0 or h == 0) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        const pct: u32 = @min(self.gutter_crop_pct, MAX_GUTTER_CROP_PCT);
        const crop_px: u16 = @intCast((@as(u32, w) * pct) / 100);
        const usable_w: u16 = @max(w -| crop_px, 1);
        // Inner gutter is the right edge of the left page, and left edge of the right page.
        return if (is_left_slot)
            .{ .x = 0, .y = 0, .w = usable_w, .h = h }
        else
            .{ .x = @min(crop_px, w - 1), .y = 0, .w = usable_w, .h = h };
    }

    /// Computes normalized 0..1000 minimap viewport bounds for a `reader.ZoomState`.
    pub fn normalizedMinimapViewport(
        zoom: reader_mod.ZoomState,
        viewport_w: u16,
        viewport_h: u16,
    ) NormalizedViewport {
        const scale: u32 = std.math.clamp(@as(u32, zoom.scale_pct), reader_mod.MIN_ZOOM_PCT, reader_mod.MAX_ZOOM_PCT);
        if (scale <= 100 or viewport_w == 0 or viewport_h == 0) return .{};

        const w_pm: u16 = @intCast(std.math.clamp((1000 * 100) / scale, 10, 1000));
        const h_pm: u16 = @intCast(std.math.clamp((1000 * 100) / scale, 10, 1000));

        const scaled_w: u64 = @max((@as(u64, viewport_w) * scale) / 100, 1);
        const scaled_h: u64 = @max((@as(u64, viewport_h) * scale) / 100, 1);
        const px: u64 = @intCast(@max(zoom.pan_x, 0));
        const py: u64 = @intCast(@max(zoom.pan_y, 0));

        const max_x: u64 = 1000 - w_pm;
        const max_y: u64 = 1000 - h_pm;
        const x_pm: u16 = @intCast(@min((px * 1000) / scaled_w, max_x));
        const y_pm: u16 = @intCast(@min((py * 1000) / scaled_h, max_y));
        return .{ .x_pm = x_pm, .y_pm = y_pm, .w_pm = w_pm, .h_pm = h_pm };
    }

    /// Computes bounded preload page indices around the active spread (current + 2 ahead + 1 behind).
    pub fn computePreloadWindow(self: *const CbzAdapter) PreloadWindow {
        var win = PreloadWindow{};
        if (self.page_count == 0) return win;

        if (self.spreadAt(self.current_spread)) |cur| {
            win.pushUnique(cur.primary_page);
            if (cur.secondary_page) |s| win.pushUnique(s);
        }
        if (self.current_spread < std.math.maxInt(usize)) {
            if (self.spreadAt(self.current_spread + 1)) |nxt| {
                win.pushUnique(nxt.primary_page);
                if (nxt.secondary_page) |s| win.pushUnique(s);
            }
        }
        if (self.current_spread > 0) {
            if (self.spreadAt(self.current_spread - 1)) |prev| {
                win.pushUnique(prev.primary_page);
                if (prev.secondary_page) |s| win.pushUnique(s);
            }
        }
        return win;
    }

    fn stepForPage(self: *const CbzAdapter, idx: usize) usize {
        if (self.spread_mode == .single) return 1;
        if (self.cover_single and idx == 0) return 1;
        if (self.page_count - idx <= 1) return 1;
        if (self.spread_mode == .dual_auto) {
            if (self.pages[idx].isLandscape() or self.pages[idx + 1].isLandscape()) return 1;
        }
        return 2;
    }
};

fn naturalCompare(a: []const u8, b: []const u8) std.math.Order {
    var ia: usize = 0;
    var ib: usize = 0;
    while (ia < a.len and ib < b.len) {
        const da = std.ascii.isDigit(a[ia]);
        const db = std.ascii.isDigit(b[ib]);
        if (da and db) {
            const sa = ia;
            while (ia < a.len and std.ascii.isDigit(a[ia])) : (ia += 1) {}
            const sb = ib;
            while (ib < b.len and std.ascii.isDigit(b[ib])) : (ib += 1) {}
            const ord = compareDigitRuns(a[sa..ia], b[sb..ib]);
            if (ord != .eq) return ord;
            continue;
        }
        const ca = std.ascii.toLower(a[ia]);
        const cb = std.ascii.toLower(b[ib]);
        if (ca != cb) return std.math.order(ca, cb);
        ia += 1;
        ib += 1;
    }
    return std.math.order(a.len, b.len);
}

fn compareDigitRuns(a: []const u8, b: []const u8) std.math.Order {
    const ta = std.mem.trimStart(u8, a, "0");
    const tb = std.mem.trimStart(u8, b, "0");
    if (ta.len != tb.len) return std.math.order(ta.len, tb.len);
    return std.mem.order(u8, ta, tb);
}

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
    if (expected <= slice.len - (end - 1)) return slice.len;
    return end - 1;
}

test "CBZ natural sorting, RTL dual-page spread pairing, and landscape solo handling" {
    var cbz = CbzAdapter.init(true);
    try cbz.addPage("ch01_p10.jpg", 4000, 100, 1000, 1400);
    try cbz.addPage("ch01_p2.jpg", 2000, 100, 1000, 1400);
    try cbz.addPage("ch01_p1.jpg", 1000, 100, 1000, 1400);
    try cbz.addPage("ch01_p3.jpg", 3000, 100, 2000, 1400); // landscape double-page spread!
    try cbz.addPage("ch01_p0_cover.jpg", 0, 100, 1000, 1400);
    cbz.sortNatural();

    try std.testing.expectEqualStrings("ch01_p0_cover.jpg", cbz.pages[0].name());
    try std.testing.expectEqualStrings("ch01_p1.jpg", cbz.pages[1].name());
    try std.testing.expectEqualStrings("ch01_p2.jpg", cbz.pages[2].name());
    try std.testing.expectEqualStrings("ch01_p3.jpg", cbz.pages[3].name());
    try std.testing.expectEqualStrings("ch01_p10.jpg", cbz.pages[4].name());

    // Spreads in dual_auto: [0 (cover)], [1, 2], [3 (landscape solo)], [4].
    try std.testing.expectEqual(@as(usize, 4), cbz.spreadCount());

    // Spread 1 pairs pages 1 & 2; in RTL, primary page 1 is on the RIGHT, page 2 on LEFT!
    const sp1 = cbz.spreadAt(1) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?usize, 1), sp1.right_page);
    try std.testing.expectEqual(@as(?usize, 2), sp1.left_page);

    // Spread 2 is landscape solo (page 3).
    const sp2 = cbz.spreadAt(2) orelse return error.TestUnexpectedResult;
    try std.testing.expect(sp2.is_landscape_solo);
    try std.testing.expectEqual(@as(usize, 3), sp2.primary_page);
    try std.testing.expectEqual(@as(?usize, null), sp2.secondary_page);

    // Toggling to single mode anchors on current primary page.
    cbz.current_spread = 1;
    try std.testing.expectEqual(SpreadMode.single, cbz.toggleDualSpread());
    try std.testing.expectEqual(@as(usize, 5), cbz.spreadCount());
    try std.testing.expectEqual(@as(usize, 1), cbz.current_spread);
}

test "CBZ gutter crop rect, zoom minimap normalized math, and preload window" {
    var cbz = CbzAdapter.init(true);
    for (0..6) |i| {
        var buf: [16]u8 = undefined;
        const nm = try std.fmt.bufPrint(&buf, "p{d}.jpg", .{i});
        try cbz.addPage(nm, i * 1000, 500, 1000, 1400);
    }
    cbz.setGutterCropPct(10);

    const left_crop = try cbz.computeGutterCropRect(2, true);
    try std.testing.expectEqual(@as(u16, 0), left_crop.x);
    try std.testing.expectEqual(@as(u16, 900), left_crop.w);

    const right_crop = try cbz.computeGutterCropRect(1, false);
    try std.testing.expectEqual(@as(u16, 100), right_crop.x);
    try std.testing.expectEqual(@as(u16, 900), right_crop.w);

    // Normalized minimap stays strictly within 0..1000 at 250% zoom + max pan.
    var zoom = reader_mod.ZoomState{};
    zoom.setScale(250, 1072, 1448);
    zoom.pan(5000, 5000, 1072, 1448);
    const nv = CbzAdapter.normalizedMinimapViewport(zoom, 1072, 1448);
    try std.testing.expectEqual(@as(u16, 400), nv.w_pm);
    try std.testing.expectEqual(@as(u16, 400), nv.h_pm);
    try std.testing.expect(nv.x_pm + nv.w_pm <= 1000);
    try std.testing.expect(nv.y_pm + nv.h_pm <= 1000);
    try std.testing.expect(nv.x_pm >= 595);

    // Preload window around spread 1 ([1,2]) includes current [1,2], next [3,4], prev [0].
    cbz.current_spread = 1;
    const win = cbz.computePreloadWindow();
    try std.testing.expectEqual(@as(usize, 5), win.count);
    try std.testing.expectEqual(@as(usize, 1), win.pages[0]);
    try std.testing.expectEqual(@as(usize, 2), win.pages[1]);
    try std.testing.expectEqual(@as(usize, 3), win.pages[2]);
}

test "cbz_adapter fault injection: empty archive, capacity full, crop pct overflow, and spread index wrap" {
    var cbz = CbzAdapter.init(true);
    try std.testing.expectEqual(@as(usize, 0), cbz.spreadCount());
    try std.testing.expect(cbz.spreadAt(0) == null);
    try std.testing.expect(!cbz.nextSpread());
    try std.testing.expect(!cbz.prevSpread());
    try std.testing.expectEqual(@as(usize, 0), cbz.computePreloadWindow().slice().len);
    try std.testing.expectError(error.PageOutOfRange, cbz.computeGutterCropRect(0, true));

    // Zero-dimension page crop returns 0x0 without underflow.
    try cbz.addPage("zero.png", 0, 10, 0, 0);
    const zrect = try cbz.computeGutterCropRect(0, false);
    try std.testing.expectEqual(@as(u16, 0), zrect.w);

    // Out-of-range gutter_crop_pct (>100) on max u16 width clamps safely without @intCast overflow.
    try cbz.addPage("huge.png", 10, 100, std.math.maxInt(u16), 1000);
    cbz.gutter_crop_pct = 255;
    const hrect = try cbz.computeGutterCropRect(1, false);
    try std.testing.expect(hrect.x < std.math.maxInt(u16));
    try std.testing.expect(hrect.w >= 1);

    // Extreme current_spread == maxInt(usize) does not overflow nextSpread or computePreloadWindow.
    cbz.current_spread = std.math.maxInt(usize);
    try std.testing.expect(!cbz.nextSpread());
    try std.testing.expectEqual(@as(usize, 0), cbz.computePreloadWindow().slice().len);

    // Minimap viewport clamps zero viewport and negative/huge pan cleanly.
    const zero_vp = CbzAdapter.normalizedMinimapViewport(.{ .scale_pct = 200, .pan_x = -500, .pan_y = 999999 }, 0, 0);
    try std.testing.expectEqual(@as(u16, 1000), zero_vp.w_pm);
    const clamped_vp = CbzAdapter.normalizedMinimapViewport(.{ .scale_pct = 200, .pan_x = -500, .pan_y = 999999 }, 800, 1200);
    try std.testing.expectEqual(@as(u16, 0), clamped_vp.x_pm);
    try std.testing.expectEqual(@as(u16, 500), clamped_vp.y_pm);

    // Fill to MAX_CBZ_PAGES and assert ArchiveFull on overflow.
    cbz.reset();
    for (0..MAX_CBZ_PAGES) |_| {
        try cbz.addPage("p.jpg", 0, 1, 100, 200);
    }
    try std.testing.expectError(error.ArchiveFull, cbz.addPage("overflow.jpg", 0, 1, 100, 200));
}
