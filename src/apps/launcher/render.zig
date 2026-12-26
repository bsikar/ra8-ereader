//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! 1072x1448 16-gray E-Ink Canvas renderer for the first-party Home Launcher.
//! Renders the 2x2 featured core cards (E-Reader, Music, Camera, Settings),
//! discovered MPU-sandboxed `.fwapp` grid tiles with pagination dots, recent
//! activity feed, and pull-down Quick-Toggles Shade with warm/cool sliders.

const std = @import("std");
const launcher_app = @import("app.zig");
const registry = @import("registry.zig");

pub const RenderStats = struct {
    shade_open: bool,
    core_cards_drawn: usize = 0,
    fwapp_tiles_drawn: usize = 0,
};

pub fn Renderer(comptime Os: type) type {
    return struct {
        pub fn draw(app: *const launcher_app.LauncherApp, canvas: *Os.Canvas) RenderStats {
            const w = canvas.width();
            const h = canvas.height();
            canvas.clear(Os.WHITE);

            // 2x2 Core First-Party Featured Cards (top half)
            const card_gap: u16 = 28;
            const card_w: u16 = (w -| (card_gap * 3)) / 2;
            const card_h: u16 = 220;
            var core_drawn: usize = 0;
            for (app.reg.entries[0..@min(app.reg.count, 4)], 0..) |*entry, i| {
                const col: u16 = @intCast(i % 2);
                const row: u16 = @intCast(i / 2);
                const x: u16 = card_gap +| col *| (card_w +| card_gap);
                const y: u16 = 32 +| row *| (card_h +| card_gap);
                const sel = (i == app.reg.selected_index);

                canvas.fillRect(.{ .x = x, .y = y, .w = card_w, .h = card_h }, if (sel) Os.LIGHT_GRAY else Os.WHITE);
                canvas.strokeRect(.{ .x = x, .y = y, .w = card_w, .h = card_h }, if (sel) 4 else 2, Os.BLACK);
                drawCoreGlyph(entry.icon, canvas, x +| 28, y +| 28);
                canvas.drawText(x +| 28, y +| 144, entry.title(), Os.BLACK, 3);
                core_drawn += 1;
            }

            // Third-party MPU-sandboxed .fwapp grid strip
            const fwapp_top: u16 = 32 + (card_h + card_gap) * 2 + 12;
            canvas.drawHLine(24, fwapp_top, w -| 48, Os.DARK_GRAY);
            canvas.drawText(28, fwapp_top +| 14, "APPS (.FWAPP MPU SANDBOX)", Os.DARK_GRAY, 2);

            var fwapp_drawn: usize = 0;
            const tile_w: u16 = (w -| 112) / 3;
            const tile_y: u16 = fwapp_top +| 52;
            for (app.reg.entries[0..app.reg.count], 0..) |*entry, idx| {
                if (entry.kind != .third_party_fwapp) continue;
                if (fwapp_drawn >= 3) break;
                const tx: u16 = 28 +| @as(u16, @intCast(fwapp_drawn)) *| (tile_w +| 28);
                const sel = (idx == app.reg.selected_index);
                canvas.strokeRect(.{ .x = tx, .y = tile_y, .w = tile_w, .h = 148 }, if (sel) 3 else 2, Os.BLACK);
                canvas.drawText(tx +| 16, tile_y +| 20, entry.title(), Os.BLACK, 2);
                canvas.drawText(tx +| 16, tile_y +| 64, entry.version(), Os.DARK_GRAY, 2);
                const badge = if (entry.signature_verified) "MPU VERIFIED" else "DEV UNSIGNED";
                canvas.drawText(tx +| 16, tile_y +| 106, badge, Os.DARK_GRAY, 2);
                fwapp_drawn += 1;
            }
            if (fwapp_drawn == 0) {
                canvas.drawText(28, tile_y +| 36, "Place signed .fwapp modules in /APPS on SD", Os.MID_GRAY, 2);
            }

            // Recent Activity feed (lower third)
            const recent_y: u16 = @intCast((@as(u32, h) * 68) / 100);
            canvas.drawHLine(24, recent_y, w -| 48, Os.BLACK);
            canvas.drawText(28, recent_y +| 16, "RECENT ACTIVITY", Os.BLACK, 2);
            const items = app.recent_feed.slice();
            for (items, 0..) |*item, i| {
                if (i >= 4) break;
                const ry_u32: u32 = @as(u32, recent_y) + 56 + @as(u32, @intCast(i)) * 72;
                if (ry_u32 + 66 > h) break;
                const ry: u16 = @intCast(ry_u32);
                canvas.strokeRect(.{ .x = 28, .y = ry, .w = w -| 56, .h = 64 }, 1, Os.DARK_GRAY);
                canvas.drawText(44, ry +| 10, item.label(), Os.BLACK, 2);
                canvas.drawText(44, ry +| 38, item.subtitle(), Os.DARK_GRAY, 2);
            }
            if (items.len == 0) {
                canvas.drawText(28, recent_y +| 64, "No recent activity yet", Os.MID_GRAY, 2);
            }

            if (app.shade.open) {
                drawQuickShade(app, canvas, w, h);
                return .{
                    .shade_open = true,
                    .core_cards_drawn = core_drawn,
                    .fwapp_tiles_drawn = fwapp_drawn,
                };
            }

            return .{
                .shade_open = false,
                .core_cards_drawn = core_drawn,
                .fwapp_tiles_drawn = fwapp_drawn,
            };
        }

        fn drawCoreGlyph(icon: registry.TileIcon, canvas: *Os.Canvas, x: u16, y: u16) void {
            canvas.strokeRect(.{ .x = x, .y = y, .w = 84, .h = 84 }, 2, Os.BLACK);
            switch (icon) {
                .reader => {
                    canvas.drawVLine(x +| 42, y +| 10, 64, Os.BLACK);
                    canvas.drawHLine(x +| 12, y +| 26, 22, Os.DARK_GRAY);
                    canvas.drawHLine(x +| 50, y +| 26, 22, Os.DARK_GRAY);
                },
                .music => {
                    canvas.fillRect(.{ .x = x +| 18, .y = y +| 52, .w = 18, .h = 16 }, Os.BLACK);
                    canvas.fillRect(.{ .x = x +| 50, .y = y +| 46, .w = 18, .h = 16 }, Os.BLACK);
                    canvas.drawVLine(x +| 34, y +| 16, 40, Os.BLACK);
                    canvas.drawVLine(x +| 66, y +| 16, 36, Os.BLACK);
                    canvas.fillRect(.{ .x = x +| 34, .y = y +| 14, .w = 34, .h = 8 }, Os.BLACK);
                },
                .camera => {
                    canvas.strokeRect(.{ .x = x +| 12, .y = y +| 24, .w = 60, .h = 44 }, 2, Os.BLACK);
                    canvas.strokeRect(.{ .x = x +| 30, .y = y +| 34, .w = 24, .h = 24 }, 2, Os.BLACK);
                },
                .settings => {
                    canvas.strokeRect(.{ .x = x +| 22, .y = y +| 22, .w = 40, .h = 40 }, 3, Os.BLACK);
                    canvas.fillRect(.{ .x = x +| 36, .y = y +| 36, .w = 12, .h = 12 }, Os.BLACK);
                },
                else => {
                    canvas.fillRect(.{ .x = x +| 24, .y = y +| 24, .w = 36, .h = 36 }, Os.DARK_GRAY);
                },
            }
        }

        fn drawQuickShade(app: *const launcher_app.LauncherApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            const shade_h: u16 = @min(h, 480);
            canvas.fillRect(.{ .x = 0, .y = 0, .w = w, .h = shade_h }, Os.LIGHT_GRAY);
            canvas.fillRect(.{ .x = 0, .y = shade_h -| 4, .w = w, .h = 4 }, Os.BLACK);
            canvas.drawText(28, 24, "QUICK TOGGLES", Os.BLACK, 2);
            if (w > 280) {
                canvas.drawText(w - 260, 24, "SWIPE UP TO CLOSE", Os.DARK_GRAY, 2);
            }

            // Warm & Cool Frontlight Sliders with numeric % readouts
            var wbuf: [16]u8 = undefined;
            const wtxt = std.fmt.bufPrint(&wbuf, "{d}%", .{app.shade.frontlight_warm_pct}) catch "";
            canvas.drawText(28, 154, "WARM", Os.BLACK, 2);
            drawSlider(canvas, 148, 148, w -| 268, app.shade.frontlight_warm_pct);
            if (w > 110) canvas.drawText(w - 104, 154, wtxt, Os.BLACK, 2);

            var cbuf: [16]u8 = undefined;
            const ctxt = std.fmt.bufPrint(&cbuf, "{d}%", .{app.shade.frontlight_cool_pct}) catch "";
            canvas.drawText(28, 226, "COOL", Os.BLACK, 2);
            drawSlider(canvas, 148, 220, w -| 268, app.shade.frontlight_cool_pct);
            if (w > 110) canvas.drawText(w - 104, 226, ctxt, Os.BLACK, 2);

            // 4 Quick Toggle Tiles (Wi-Fi, BT, Audio Route, Refresh Mode)
            const tile_w: u16 = (w -| 100) / 4;
            const ty: u16 = 316;
            const tiles = [_]struct { lbl: []const u8, active: bool }{
                .{ .lbl = if (app.shade.wifi_enabled) "WI-FI ON" else "WI-FI OFF", .active = app.shade.wifi_enabled },
                .{ .lbl = if (app.shade.bt_enabled) "BT ON" else "BT OFF", .active = app.shade.bt_enabled },
                .{ .lbl = app.shade.audio_route.label(), .active = app.shade.desktop_amp_active },
                .{ .lbl = app.shade.refresh_mode.label(), .active = false },
            };
            for (tiles, 0..) |t, i| {
                const tx: u16 = 20 +| @as(u16, @intCast(i)) *| (tile_w +| 20);
                if (t.active) {
                    canvas.fillRect(.{ .x = tx, .y = ty, .w = tile_w, .h = 104 }, Os.BLACK);
                    canvas.drawText(tx +| 12, ty +| 40, t.lbl, Os.WHITE, 2);
                } else {
                    canvas.fillRect(.{ .x = tx, .y = ty, .w = tile_w, .h = 104 }, Os.WHITE);
                    canvas.strokeRect(.{ .x = tx, .y = ty, .w = tile_w, .h = 104 }, 2, Os.BLACK);
                    canvas.drawText(tx +| 12, ty +| 40, t.lbl, Os.BLACK, 2);
                }
            }
        }

        fn drawSlider(canvas: *Os.Canvas, x: u16, y: u16, width_px: u16, pct: u8) void {
            canvas.fillRect(.{ .x = x, .y = y, .w = width_px, .h = 32 }, Os.WHITE);
            canvas.strokeRect(.{ .x = x, .y = y, .w = width_px, .h = 32 }, 2, Os.BLACK);
            const fill_w: u16 = @intCast((@as(u32, @min(pct, 100)) * (width_px -| 4)) / 100);
            if (fill_w > 0) {
                canvas.fillRect(.{ .x = x +| 2, .y = y +| 2, .w = fill_w, .h = 28 }, Os.BLACK);
            }
        }
    };
}

const TestFbCanvas = struct {
    pub const BLACK: u4 = 0;
    pub const DARK_GRAY: u4 = 4;
    pub const MID_GRAY: u4 = 8;
    pub const LIGHT_GRAY: u4 = 12;
    pub const WHITE: u4 = 15;
    pub const Rect = struct { x: u16, y: u16, w: u16, h: u16 };

    pub const Canvas = struct {
        w: u16,
        h: u16,
        pixels: []u8,
        oob_writes: u32 = 0,

        pub fn width(self: *const Canvas) u16 {
            return self.w;
        }
        pub fn height(self: *const Canvas) u16 {
            return self.h;
        }
        pub fn clear(self: *Canvas, color: u4) void {
            @memset(self.pixels, (@as(u8, color) << 4) | color);
        }
        pub fn setPixel(self: *Canvas, x: u16, y: u16, color: u4) void {
            if (x >= self.w or y >= self.h) {
                self.oob_writes += 1;
                return;
            }
            const idx: usize = (@as(usize, y) * self.w + x) / 2;
            if (idx >= self.pixels.len) {
                self.oob_writes += 1;
                return;
            }
            if ((x & 1) == 0) {
                self.pixels[idx] = (self.pixels[idx] & 0x0F) | (@as(u8, color) << 4);
            } else {
                self.pixels[idx] = (self.pixels[idx] & 0xF0) | color;
            }
        }
        pub fn fillRect(self: *Canvas, r: Rect, color: u4) void {
            const x1 = @min(@as(u32, r.x) + r.w, self.w);
            const y1 = @min(@as(u32, r.y) + r.h, self.h);
            var y: u32 = r.y;
            while (y < y1) : (y += 1) {
                var x: u32 = r.x;
                while (x < x1) : (x += 1) {
                    self.setPixel(@intCast(x), @intCast(y), color);
                }
            }
        }
        pub fn strokeRect(self: *Canvas, r: Rect, thickness: u16, color: u4) void {
            const t = @max(thickness, 1);
            self.fillRect(.{ .x = r.x, .y = r.y, .w = r.w, .h = @min(t, r.h) }, color);
            self.fillRect(.{ .x = r.x, .y = (r.y +| r.h) -| t, .w = r.w, .h = @min(t, r.h) }, color);
            self.fillRect(.{ .x = r.x, .y = r.y, .w = @min(t, r.w), .h = r.h }, color);
            self.fillRect(.{ .x = (r.x +| r.w) -| t, .y = r.y, .w = @min(t, r.w), .h = r.h }, color);
        }
        pub fn drawHLine(self: *Canvas, x: u16, y: u16, len: u16, color: u4) void {
            self.fillRect(.{ .x = x, .y = y, .w = len, .h = 1 }, color);
        }
        pub fn drawVLine(self: *Canvas, x: u16, y: u16, len: u16, color: u4) void {
            self.fillRect(.{ .x = x, .y = y, .w = 1, .h = len }, color);
        }
        pub fn drawText(self: *Canvas, x: u16, y: u16, text: []const u8, color: u4, scale: u8) void {
            const s: u16 = @max(scale, 1);
            for (text, 0..) |ch, i| {
                const gx: u16 = x +| @as(u16, @intCast(@min(i, std.math.maxInt(u16)))) *| (6 * s);
                if (gx >= self.w) break;
                if (ch != ' ') {
                    self.fillRect(.{ .x = gx, .y = y, .w = 4 * s, .h = 6 * s }, color);
                }
            }
        }
        pub fn crc32(self: *const Canvas) u32 {
            return std.hash.Crc32.hash(self.pixels);
        }
    };
};

test "launcher renderer draws 2x2 core cards, fwapp tiles, recent feed, and quick shade with zero OOB" {
    const buf = try std.testing.allocator.alloc(u8, (1072 * 1408) / 2);
    defer std.testing.allocator.free(buf);
    var canvas = TestFbCanvas.Canvas{ .w = 1072, .h = 1408, .pixels = buf };
    const R = Renderer(TestFbCanvas);

    var home = launcher_app.LauncherApp.init();
    const s1 = R.draw(&home, &canvas);
    try std.testing.expectEqual(@as(usize, 4), s1.core_cards_drawn);
    try std.testing.expectEqual(@as(usize, 0), s1.fwapp_tiles_drawn);
    const crc_base = canvas.crc32();

    home.handleAction(.{ .register_fwapp = .{
        .id = "chess.fwapp",
        .title = "E-Ink Chess",
        .version = "1.0.0",
        .signature_verified = true,
    } });
    home.handleAction(.{ .record_activity = .{
        .kind = .book_read,
        .app_id = "reader",
        .label = "Dune",
        .subtitle = "42%",
        .timestamp_s = 500,
    } });
    const s2 = R.draw(&home, &canvas);
    try std.testing.expectEqual(@as(usize, 1), s2.fwapp_tiles_drawn);
    const crc_with_fwapp = canvas.crc32();

    home.handleAction(.shade_open);
    home.handleAction(.shade_toggle_wifi);
    home.handleAction(.{ .shade_set_warm = 80 });
    const s3 = R.draw(&home, &canvas);
    try std.testing.expect(s3.shade_open);
    const crc_shade = canvas.crc32();

    try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    try std.testing.expect(crc_base != crc_with_fwapp);
    try std.testing.expect(crc_with_fwapp != crc_shade);
}

test "launcher renderer handles narrow canvases across home grid and quick shade with zero OOB" {
    const R = Renderer(TestFbCanvas);
    var home = launcher_app.LauncherApp.init();
    home.handleAction(.{ .register_fwapp = .{
        .id = "notes.fwapp",
        .title = "Notes",
        .version = "1.0.0",
        .signature_verified = true,
    } });
    for (0..4) |i| {
        home.handleAction(.{ .record_activity = .{
            .kind = .book_read,
            .app_id = "reader",
            .label = "Book",
            .subtitle = "Page",
            .timestamp_s = 100 + i,
        } });
    }
    home.shade.frontlight_warm_pct = 255;
    home.shade.frontlight_cool_pct = 255;

    const dims = [_]struct { w: u16, h: u16 }{
        .{ .w = 0, .h = 0 },
        .{ .w = 16, .h = 16 },
        .{ .w = 64, .h = 64 },
        .{ .w = 200, .h = 200 },
    };

    for (dims) |d| {
        const buf_len = (@as(usize, d.w) * d.h + 1) / 2;
        const buf = try std.testing.allocator.alloc(u8, buf_len);
        defer std.testing.allocator.free(buf);
        var canvas = TestFbCanvas.Canvas{ .w = d.w, .h = d.h, .pixels = buf };

        home.shade.open = false;
        _ = R.draw(&home, &canvas);
        home.shade.open = true;
        _ = R.draw(&home, &canvas);
        try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    }
}
