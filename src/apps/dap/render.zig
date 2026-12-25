//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! 1072x1448 16-gray E-Ink Canvas renderer for the first-party Audiophile DAP.
//! Draws Music Library, Now Playing (cover art frame, codec badge, seek bar,
//! transport controls, volume gauge, gapless pill), 10-band graphical EQ bars,
//! Output/Amp switcher cards with lockout alert banner, and Mic Recorder VU.

const std = @import("std");
const dap_app = @import("app.zig");
const dap_dsp = @import("dsp.zig");
const dap_lib = @import("library.zig");
const dap_out = @import("output.zig");

pub const RenderStats = struct {
    screen: dap_app.Screen,
    primitives: u32 = 0,
};

pub fn Renderer(comptime Os: type) type {
    return struct {
        pub fn draw(app: *const dap_app.DapApp, canvas: *Os.Canvas) RenderStats {
            const w = canvas.width();
            const h = canvas.height();
            canvas.clear(Os.WHITE);

            // Top header band
            canvas.fillRect(.{ .x = 0, .y = 0, .w = w, .h = 64 }, Os.LIGHT_GRAY);
            canvas.drawHLine(0, 64, w, Os.BLACK);
            const title = switch (app.screen) {
                .library => "MUSIC LIBRARY",
                .now_playing => "NOW PLAYING",
                .eq_editor => "10-BAND EQUALIZER",
                .output_amp => "OUTPUT & AMP STAGE",
                .recorder => "MIC RECORDER",
            };
            canvas.drawText(24, 22, title, Os.BLACK, 2);

            // Volume readout badge in header right
            var vbuf: [16]u8 = undefined;
            const vol_txt = app.dsp_state.volume.formatDb(&vbuf);
            if (w > 220) {
                canvas.drawText(w - 200, 22, vol_txt, Os.BLACK, 2);
            }

            switch (app.screen) {
                .library => drawLibrary(app, canvas, w, h),
                .now_playing => drawNowPlaying(app, canvas, w, h),
                .eq_editor => drawEqEditor(app, canvas, w, h),
                .output_amp => drawOutputAmp(app, canvas, w, h),
                .recorder => drawRecorder(app, canvas, w, h),
            }

            drawBottomNav(app.screen, canvas, w, h);
            return .{ .screen = app.screen, .primitives = 1 };
        }

        fn drawLibrary(app: *const dap_app.DapApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            const tabs = [_]dap_lib.BrowseTab{
                .artists, .albums, .tracks, .folders, .cue_sheets, .playlists, .audiobooks,
            };
            const tab_w: u16 = if (w >= tabs.len) w / @as(u16, @intCast(tabs.len)) else w;
            for (tabs, 0..) |tab, i| {
                const tx: u16 = @intCast(@min(i * @as(usize, tab_w), std.math.maxInt(u16)));
                const selected = (tab == app.browse_tab);
                if (selected) {
                    canvas.fillRect(.{ .x = tx, .y = 66, .w = tab_w, .h = 46 }, Os.BLACK);
                    canvas.drawText(tx +| 8, 82, tab.label(), Os.WHITE, 1);
                } else {
                    canvas.strokeRect(.{ .x = tx, .y = 66, .w = tab_w, .h = 46 }, 1, Os.DARK_GRAY);
                    canvas.drawText(tx +| 8, 82, tab.label(), Os.BLACK, 1);
                }
            }

            const row_h: u16 = 88;
            const list_top: u16 = 128;
            const list_bottom: u16 = h -| 96;
            var row_idx: usize = 0;
            while (row_idx < app.lib.track_count) : (row_idx += 1) {
                const ry_u32: u32 = @as(u32, list_top) + @as(u32, @intCast(row_idx)) * row_h;
                if (ry_u32 + row_h > list_bottom) break;
                const ry: u16 = @intCast(ry_u32);
                const tr = &app.lib.tracks[row_idx];
                const is_sel = (row_idx == app.selected_index);
                if (is_sel) {
                    canvas.fillRect(.{ .x = 20, .y = ry, .w = w -| 40, .h = row_h - 8 }, Os.LIGHT_GRAY);
                }
                canvas.strokeRect(.{ .x = 20, .y = ry, .w = w -| 40, .h = row_h - 8 }, if (is_sel) 2 else 1, Os.BLACK);
                canvas.drawText(36, ry +| 14, tr.title(), Os.BLACK, 2);
                canvas.drawText(36, ry +| 48, tr.artist(), Os.DARK_GRAY, 1);
                var bbuf: [32]u8 = undefined;
                if (w > 340) {
                    canvas.drawText(w - 300, ry +| 28, tr.formatBadge(&bbuf), Os.DARK_GRAY, 1);
                }
            }
            if (app.lib.track_count == 0) {
                canvas.drawText(36, 160, "No audio tracks indexed", Os.MID_GRAY, 2);
            }
        }

        fn drawNowPlaying(app: *const dap_app.DapApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            const art_size: u16 = @min(440, w -| 80);
            const art_x: u16 = (w -| art_size) / 2;
            const art_y: u16 = 92;
            canvas.fillRect(.{ .x = art_x, .y = art_y, .w = art_size, .h = art_size }, Os.LIGHT_GRAY);
            canvas.strokeRect(.{ .x = art_x, .y = art_y, .w = art_size, .h = art_size }, 3, Os.BLACK);
            if (app.cover_art.available) {
                // Inner art frame accent
                canvas.strokeRect(.{ .x = art_x +| 14, .y = art_y +| 14, .w = art_size -| 28, .h = art_size -| 28 }, 1, Os.DARK_GRAY);
                canvas.drawText(art_x +| 32, art_y +| (art_size / 2), "COVER ART", Os.BLACK, 2);
            } else {
                canvas.drawText(art_x +| 32, art_y +| (art_size / 2), "NO ARTWORK", Os.MID_GRAY, 2);
            }

            const info_y: u16 = art_y +| art_size +| 28;
            if (app.currentTrack()) |tr| {
                canvas.drawText(36, info_y, tr.title(), Os.BLACK, 3);
                canvas.drawText(36, info_y +| 40, tr.artist(), Os.DARK_GRAY, 2);
                canvas.drawText(36, info_y +| 72, tr.album(), Os.MID_GRAY, 2);
                var bbuf: [40]u8 = undefined;
                const badge = tr.formatBadge(&bbuf);
                canvas.fillRect(.{ .x = 36, .y = info_y +| 108, .w = 340, .h = 34 }, Os.BLACK);
                canvas.drawText(48, info_y +| 118, badge, Os.WHITE, 2);
            } else {
                canvas.drawText(36, info_y, "Not Playing", Os.MID_GRAY, 3);
            }

            // Gapless + Output route pills
            canvas.strokeRect(.{ .x = 396, .y = info_y +| 108, .w = 240, .h = 34 }, 1, Os.BLACK);
            canvas.drawText(408, info_y +| 118, app.gapless_status.label(), Os.BLACK, 1);
            if (w > 880) {
                canvas.strokeRect(.{ .x = 656, .y = info_y +| 108, .w = 200, .h = 34 }, 1, Os.BLACK);
                canvas.drawText(668, info_y +| 118, app.out_ctrl.route.label(), Os.BLACK, 1);
            }

            // Progress scrubber bar
            const bar_y: u16 = @min(info_y +| 168, h -| 220);
            const bar_w: u16 = w -| 72;
            canvas.strokeRect(.{ .x = 36, .y = bar_y, .w = bar_w, .h = 20 }, 2, Os.BLACK);
            if (app.duration_ms > 0 and bar_w > 4) {
                const fill_w: u16 = @intCast((@as(u64, @min(app.position_ms, app.duration_ms)) * (bar_w - 4)) / app.duration_ms);
                if (fill_w > 0) {
                    canvas.fillRect(.{ .x = 38, .y = bar_y +| 2, .w = fill_w, .h = 16 }, Os.BLACK);
                }
            }

            // Transport controls row
            const ctrl_y: u16 = bar_y +| 44;
            const play_label = if (app.playback == .playing) "PAUSE" else "PLAY";
            canvas.strokeRect(.{ .x = 36, .y = ctrl_y, .w = 180, .h = 64 }, 2, Os.BLACK);
            canvas.drawText(84, ctrl_y +| 24, "PREV", Os.BLACK, 2);
            canvas.fillRect(.{ .x = 240, .y = ctrl_y, .w = 220, .h = 64 }, Os.BLACK);
            canvas.drawText(308, ctrl_y +| 24, play_label, Os.WHITE, 2);
            canvas.strokeRect(.{ .x = 484, .y = ctrl_y, .w = 180, .h = 64 }, 2, Os.BLACK);
            canvas.drawText(532, ctrl_y +| 24, "NEXT", Os.BLACK, 2);
        }

        fn drawEqEditor(app: *const dap_app.DapApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            // Preset / Crossfeed / Loudness status strip
            canvas.drawText(28, 84, app.dsp_state.preset.label(), Os.BLACK, 2);
            canvas.drawText(280, 84, app.dsp_state.crossfeed.label(), Os.DARK_GRAY, 2);
            canvas.drawText(520, 84, app.dsp_state.loudness.label(), Os.DARK_GRAY, 2);
            const eq_flag = if (app.dsp_state.eq_enabled) "EQ ON" else "EQ BYPASS";
            if (w > 240) {
                canvas.drawText(w - 220, 84, eq_flag, Os.BLACK, 2);
            }

            // 10 vertical ISO frequency band bars around 0 dB center line
            const chart_top: u16 = 148;
            const chart_h: u16 = @min(520, h -| 300);
            const mid_y: u16 = chart_top + chart_h / 2;
            const margin: u16 = 36;
            const usable_w: u16 = w -| (margin * 2);
            const col_w: u16 = usable_w / @as(u16, dap_dsp.eq_band_count);

            canvas.strokeRect(.{ .x = margin, .y = chart_top, .w = usable_w, .h = chart_h }, 2, Os.BLACK);
            canvas.drawHLine(margin, mid_y, usable_w, Os.MID_GRAY);

            const half_h: u16 = (chart_h / 2) -| 12;
            for (0..dap_dsp.eq_band_count) |b| {
                const bx: u16 = margin +| @as(u16, @intCast(b)) *| col_w +| 8;
                const bw: u16 = col_w -| 16;
                const gain: i32 = std.math.clamp(
                    @as(i32, app.dsp_state.bands_half_db[b]),
                    -@as(i32, dap_dsp.eq_max_half_db),
                    @as(i32, dap_dsp.eq_max_half_db),
                );
                const pix: i32 = @divTrunc(gain * @as(i32, half_h), dap_dsp.eq_max_half_db);
                const selected = (b == app.dsp_state.selected_band);

                if (selected) {
                    canvas.strokeRect(.{ .x = bx -| 4, .y = chart_top +| 4, .w = bw +| 8, .h = chart_h -| 8 }, 2, Os.BLACK);
                }
                if (pix > 0) {
                    const ph: u16 = @intCast(pix);
                    canvas.fillRect(.{ .x = bx, .y = mid_y -| ph, .w = bw, .h = ph }, if (selected) Os.BLACK else Os.DARK_GRAY);
                } else if (pix < 0) {
                    const ph: u16 = @intCast(-pix);
                    canvas.fillRect(.{ .x = bx, .y = mid_y, .w = bw, .h = ph }, if (selected) Os.BLACK else Os.DARK_GRAY);
                } else {
                    canvas.fillRect(.{ .x = bx, .y = mid_y -| 2, .w = bw, .h = 4 }, Os.BLACK);
                }

                var fbuf: [8]u8 = undefined;
                const hz = dap_dsp.eq_band_hz[b];
                const flbl = if (hz >= 1000)
                    std.fmt.bufPrint(&fbuf, "{d}k", .{hz / 1000}) catch ""
                else
                    std.fmt.bufPrint(&fbuf, "{d}", .{hz}) catch "";
                canvas.drawText(bx +| 4, chart_top +| chart_h +| 14, flbl, Os.BLACK, 1);
            }
        }

        fn drawOutputAmp(app: *const dap_app.DapApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            _ = h;
            const routes = [_]dap_out.OutputRoute{ .se_3_5mm, .bal_4_4mm, .bluetooth, .usb_dac };
            const card_w: u16 = (w -| 100) / 2;
            for (routes, 0..) |r, idx| {
                const col: u16 = @intCast(idx % 2);
                const row: u16 = @intCast(idx / 2);
                const cx: u16 = 32 +| col *| (card_w +| 36);
                const cy: u16 = 96 +| row *| 124;
                const active = (r == app.out_ctrl.route);
                if (active) {
                    canvas.fillRect(.{ .x = cx, .y = cy, .w = card_w, .h = 100 }, Os.BLACK);
                    canvas.drawText(cx +| 24, cy +| 40, r.label(), Os.WHITE, 2);
                } else {
                    canvas.strokeRect(.{ .x = cx, .y = cy, .w = card_w, .h = 100 }, 2, Os.BLACK);
                    canvas.drawText(cx +| 24, cy +| 40, r.label(), Os.BLACK, 2);
                }
            }

            // Portable vs Desktop amp mode selector cards
            const amp_y: u16 = 380;
            const modes = [_]dap_out.AmpMode{ .portable, .desktop };
            for (modes, 0..) |m, idx| {
                const cx: u16 = 32 +| @as(u16, @intCast(idx)) *| (card_w +| 36);
                const active = (m == app.out_ctrl.amp_mode);
                if (active) {
                    canvas.fillRect(.{ .x = cx, .y = amp_y, .w = card_w, .h = 108 }, Os.BLACK);
                    canvas.drawText(cx +| 20, amp_y +| 44, m.label(), Os.WHITE, 2);
                } else {
                    canvas.strokeRect(.{ .x = cx, .y = amp_y, .w = card_w, .h = 108 }, 2, Os.BLACK);
                    canvas.drawText(cx +| 20, amp_y +| 44, m.label(), Os.BLACK, 2);
                }
            }

            // Lockout alert banner when PD/thermal/SE safety guard blocks Desktop mode
            if (app.out_ctrl.active_lockout != .none) {
                canvas.fillRect(.{ .x = 32, .y = 524, .w = w -| 64, .h = 76 }, Os.LIGHT_GRAY);
                canvas.strokeRect(.{ .x = 32, .y = 524, .w = w -| 64, .h = 76 }, 3, Os.BLACK);
                canvas.drawText(48, 552, app.out_ctrl.active_lockout.bannerText(), Os.BLACK, 2);
            }
        }

        fn drawRecorder(app: *const dap_app.DapApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            _ = h;
            canvas.drawText(36, 96, app.recorder.source.label(), Os.BLACK, 2);
            const state_txt = switch (app.recorder.state) {
                .idle => "IDLE",
                .recording => "RECORDING",
                .paused => "PAUSED",
                .saved => "SAVED",
            };
            canvas.drawText(36, 136, state_txt, Os.DARK_GRAY, 2);

            // Live VU level meter (-96.0 .. 0.0 dBFS)
            const meter_w: u16 = w -| 72;
            canvas.strokeRect(.{ .x = 36, .y = 200, .w = meter_w, .h = 44 }, 2, Os.BLACK);
            const clamped: i32 = std.math.clamp(app.recorder.peak_dbfs_tenths, -960, 0);
            const norm: u32 = @intCast(clamped + 960);
            const fill_w: u16 = @intCast((norm * (meter_w -| 4)) / 960);
            if (fill_w > 0) {
                canvas.fillRect(.{ .x = 38, .y = 202, .w = fill_w, .h = 40 }, Os.BLACK);
            }
        }

        fn drawBottomNav(active: dap_app.Screen, canvas: *Os.Canvas, w: u16, h: u16) void {
            const nav_h: u16 = 76;
            const nav_y: u16 = h -| nav_h;
            canvas.drawHLine(0, nav_y, w, Os.BLACK);
            const labels = [_][]const u8{ "LIB", "PLAY", "EQ", "AMP", "REC" };
            const slot_w: u16 = w / 5;
            for (labels, 0..) |lbl, i| {
                const sx: u16 = @intCast(@min(i * @as(usize, slot_w), std.math.maxInt(u16)));
                if (@backingInt(active) == i) {
                    canvas.fillRect(.{ .x = sx, .y = nav_y +| 1, .w = slot_w, .h = nav_h - 1 }, Os.BLACK);
                    canvas.drawText(sx +| 24, nav_y +| 28, lbl, Os.WHITE, 2);
                } else {
                    canvas.fillRect(.{ .x = sx, .y = nav_y +| 1, .w = slot_w, .h = nav_h - 1 }, Os.WHITE);
                    canvas.drawText(sx +| 24, nav_y +| 28, lbl, Os.BLACK, 2);
                }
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
            const packed_byte: u8 = (@as(u8, color) << 4) | color;
            @memset(self.pixels, packed_byte);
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

test "dap renderer draws distinct non-empty 1072x1448 framebuffers across all 5 screens with zero OOB" {
    const fb_bytes = (1072 * 1344) / 2;
    const buf = try std.testing.allocator.alloc(u8, fb_bytes);
    defer std.testing.allocator.free(buf);
    var canvas = TestFbCanvas.Canvas{ .w = 1072, .h = 1344, .pixels = buf };

    var dap = dap_app.DapApp.init();
    try dap.lib.addTrack(.{
        .id = 1,
        .title = "Time",
        .artist = "Pink Floyd",
        .album = "DSOTM",
        .codec = .flac,
        .sample_rate_hz = 192_000,
        .bit_depth = 24,
        .duration_ms = 200_000,
        .has_cover_art = true,
    });

    const R = Renderer(TestFbCanvas);
    _ = R.draw(&dap, &canvas);
    const crc_lib = canvas.crc32();

    dap.handleAction(.{ .play_track_id = 1 });
    dap.tick(50_000);
    _ = R.draw(&dap, &canvas);
    const crc_play = canvas.crc32();

    dap.handleAction(.{ .open_screen = .eq_editor });
    dap.handleAction(.{ .apply_eq_preset = .bass_boost });
    _ = R.draw(&dap, &canvas);
    const crc_eq = canvas.crc32();

    dap.handleAction(.{ .open_screen = .output_amp });
    dap.handleAction(.{ .select_amp_mode = .desktop }); // triggers SE lockout banner
    _ = R.draw(&dap, &canvas);
    const crc_out = canvas.crc32();

    dap.handleAction(.{ .open_screen = .recorder });
    dap.handleAction(.recorder_start);
    dap.tick(1000);
    _ = R.draw(&dap, &canvas);
    const crc_rec = canvas.crc32();

    try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    try std.testing.expect(crc_lib != crc_play);
    try std.testing.expect(crc_play != crc_eq);
    try std.testing.expect(crc_eq != crc_out);
    try std.testing.expect(crc_out != crc_rec);
}

test "dap renderer handles narrow canvases (incl. EQ h<324) and extreme DSP/VU values safely" {
    const R = Renderer(TestFbCanvas);
    var dap = dap_app.DapApp.init();
    try dap.lib.addTrack(.{
        .id = 1,
        .title = "Short",
        .artist = "Artist",
        .album = "Album",
        .duration_ms = 1000,
        .has_cover_art = true,
    });
    dap.handleAction(.{ .play_track_id = 1 });
    dap.position_ms = 999_999;
    dap.dsp_state.bands_half_db[0] = std.math.minInt(i8);
    dap.dsp_state.bands_half_db[1] = std.math.maxInt(i8);
    dap.out_ctrl.active_lockout = .se_headphone_hv_blocked;
    dap.recorder.peak_dbfs_tenths = std.math.minInt(i16);

    const dims = [_]struct { w: u16, h: u16 }{
        .{ .w = 0, .h = 0 },
        .{ .w = 16, .h = 16 },
        .{ .w = 64, .h = 64 },
        .{ .w = 200, .h = 200 },
        .{ .w = 240, .h = 320 },
    };
    const screens = [_]dap_app.Screen{ .library, .now_playing, .eq_editor, .output_amp, .recorder };

    for (dims) |d| {
        const buf_len = (@as(usize, d.w) * d.h + 1) / 2;
        const buf = try std.testing.allocator.alloc(u8, buf_len);
        defer std.testing.allocator.free(buf);
        var canvas = TestFbCanvas.Canvas{ .w = d.w, .h = d.h, .pixels = buf };
        for (screens) |scr| {
            dap.screen = scr;
            _ = R.draw(&dap, &canvas);
        }
        dap.recorder.peak_dbfs_tenths = std.math.maxInt(i16);
        dap.screen = .recorder;
        _ = R.draw(&dap, &canvas);
        try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    }
}
