//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! 1072x1448 16-gray E-Ink Canvas renderer for the first-party rear Camera app
//! (RPi Cam 3 SC1223 / Sony IMX708 + DW9807 VCM AF + TPS61052 flash).
//! Draws live viewfinder frame, rule-of-thirds overlay, AF ROI reticle with
//! lock indicator, EV scale, flash/thermal HUD, bottom shutter bar, and
//! Gallery full/grid view with two-step delete confirmation dialog.

const std = @import("std");
const cam_app = @import("app.zig");
const cam_sensor = @import("sensor.zig");

pub const RenderStats = struct {
    screen: cam_app.Screen,
    af_box_drawn: bool = false,
    modal_drawn: bool = false,
};

pub fn Renderer(comptime Os: type) type {
    return struct {
        pub fn draw(app: *const cam_app.CameraApp, canvas: *Os.Canvas) RenderStats {
            const w = canvas.width();
            const h = canvas.height();
            canvas.clear(Os.WHITE);

            switch (app.screen) {
                .viewfinder => return drawViewfinder(app, canvas, w, h),
                .gallery => return drawGallery(app, canvas, w, h),
            }
        }

        fn drawViewfinder(app: *const cam_app.CameraApp, canvas: *Os.Canvas, w: u16, h: u16) RenderStats {
            // Top HUD bar
            canvas.fillRect(.{ .x = 0, .y = 0, .w = w, .h = 72 }, Os.BLACK);
            canvas.drawText(20, 26, "IMX708", Os.WHITE, 2);
            canvas.drawText(176, 26, app.sensor_ctrl.preview_mode.label(), Os.WHITE, 2);
            canvas.drawText(456, 26, app.sensor_ctrl.flash.mode.label(), Os.WHITE, 2);

            var ev_buf: [16]u8 = undefined;
            const ev_str = app.sensor_ctrl.formatEv(&ev_buf);
            if (w > 220) {
                canvas.drawText(w - 190, 26, ev_str, Os.WHITE, 2);
            }

            // Viewfinder framing box with live/synthesized IMX708 grayscale preview
            const vf_x: u16 = 24;
            const vf_y: u16 = 88;
            const vf_w: u16 = w -| 48;
            const vf_h: u16 = h -| 244;
            if (app.has_preview and vf_w >= 32 and vf_h >= 32) {
                drawPreviewFrame(app, canvas, vf_x, vf_y, vf_w, vf_h);
            } else {
                canvas.fillRect(.{ .x = vf_x, .y = vf_y, .w = vf_w, .h = vf_h }, Os.LIGHT_GRAY);
            }
            canvas.strokeRect(.{ .x = vf_x, .y = vf_y, .w = vf_w, .h = vf_h }, 3, Os.BLACK);

            if (vf_w >= 60 and vf_h >= 60) {
                const third_x = vf_w / 3;
                const third_y = vf_h / 3;
                canvas.drawVLine(vf_x + third_x, vf_y, vf_h, Os.MID_GRAY);
                canvas.drawVLine(vf_x + third_x * 2, vf_y, vf_h, Os.MID_GRAY);
                canvas.drawHLine(vf_x, vf_y + third_y, vf_w, Os.MID_GRAY);
                canvas.drawHLine(vf_x, vf_y + third_y * 2, vf_w, Os.MID_GRAY);
            }

            // Autofocus ROI reticle box
            const box_s: u16 = 128;
            const af_x_pct: u32 = @min(app.sensor_ctrl.af_roi.x_pct, 100);
            const af_y_pct: u32 = @min(app.sensor_ctrl.af_roi.y_pct, 100);
            const cx: u16 = vf_x +| @as(u16, @intCast((af_x_pct * vf_w) / 100));
            const cy: u16 = vf_y +| @as(u16, @intCast((af_y_pct * vf_h) / 100));
            const rx: u16 = @max(vf_x, cx -| (box_s / 2));
            const ry: u16 = @max(vf_y, cy -| (box_s / 2));
            const af_thick: u16 = switch (app.sensor_ctrl.af_state) {
                .locked => 4,
                .scanning => 2,
                else => 1,
            };
            canvas.strokeRect(.{ .x = rx, .y = ry, .w = box_s, .h = box_s }, af_thick, Os.BLACK);
            const af_lbl = switch (app.sensor_ctrl.af_state) {
                .idle => "AF",
                .scanning => "AF...",
                .locked => "AF LOCK",
                .failed => "AF FAIL",
            };
            const af_pill_w: u16 = @intCast(@min(af_lbl.len * 12 + 16, 160));
            canvas.fillRect(.{ .x = rx, .y = ry +| box_s +| 6, .w = af_pill_w, .h = 26 }, Os.WHITE);
            canvas.strokeRect(.{ .x = rx, .y = ry +| box_s +| 6, .w = af_pill_w, .h = 26 }, 2, Os.BLACK);
            canvas.drawText(rx +| 8, ry +| box_s +| 12, af_lbl, Os.BLACK, 2);

            // EV bias horizontal gauge bar inside bottom of viewfinder
            const ev_bar_w: u16 = @min(@as(u16, 260), w -| 16);
            const ev_bar_x: u16 = (w -| ev_bar_w) / 2;
            const ev_bar_y: u16 = (vf_y +| vf_h) -| 42;
            canvas.fillRect(.{ .x = ev_bar_x -| 44, .y = ev_bar_y -| 6, .w = ev_bar_w +| 88, .h = 30 }, Os.WHITE);
            canvas.strokeRect(.{ .x = ev_bar_x -| 44, .y = ev_bar_y -| 6, .w = ev_bar_w +| 88, .h = 30 }, 1, Os.BLACK);
            if (ev_bar_x > 36) canvas.drawText(ev_bar_x - 36, ev_bar_y +| 2, "-2", Os.BLACK, 2);
            if (ev_bar_x +| ev_bar_w +| 36 < w) canvas.drawText(ev_bar_x +| ev_bar_w +| 10, ev_bar_y +| 2, "+2", Os.BLACK, 2);
            canvas.strokeRect(.{ .x = ev_bar_x, .y = ev_bar_y, .w = ev_bar_w, .h = 18 }, 1, Os.BLACK);
            const clamped_ev: i32 = std.math.clamp(
                @as(i32, app.sensor_ctrl.ev_thirds),
                cam_sensor.ev_min_thirds,
                cam_sensor.ev_max_thirds,
            );
            const ev_norm: u32 = @intCast(clamped_ev - cam_sensor.ev_min_thirds);
            const ev_span: u32 = @intCast(@as(i32, cam_sensor.ev_max_thirds) - cam_sensor.ev_min_thirds);
            const track_w: u16 = ev_bar_w -| 12;
            const marker_w: u16 = @min(@as(u16, 12), ev_bar_w);
            const marker_x: u16 = ev_bar_x +| @as(u16, @intCast((ev_norm * track_w) / ev_span));
            canvas.fillRect(.{ .x = marker_x, .y = ev_bar_y +| 2, .w = marker_w, .h = 14 }, Os.BLACK);

            // Thermal or SD notice banner
            if (app.notice != .none) {
                const msg = switch (app.notice) {
                    .none => "",
                    .saved_ok => "PHOTO SAVED TO SD",
                    .sd_not_mounted => "SD CARD NOT MOUNTED",
                    .storage_full => "SD STORAGE FULL",
                    .gallery_full => "GALLERY INDEX FULL",
                    .flash_thermal_locked => "FLASH THERMAL LOCKOUT",
                    .camera_thermal_shutdown => "CAMERA THERMAL SHUTDOWN",
                    .photo_deleted => "PHOTO DELETED",
                };
                canvas.fillRect(.{ .x = 40, .y = vf_y + 16, .w = vf_w -| 32, .h = 40 }, Os.WHITE);
                canvas.strokeRect(.{ .x = 40, .y = vf_y + 16, .w = vf_w -| 32, .h = 40 }, 2, Os.BLACK);
                canvas.drawText(56, vf_y + 28, msg, Os.BLACK, 2);
            }

            // Bottom shutter control deck
            const bar_y: u16 = h -| 136;
            canvas.fillRect(.{ .x = 0, .y = bar_y, .w = w, .h = 136 }, Os.WHITE);
            canvas.drawHLine(0, bar_y, w, Os.BLACK);

            // Gallery thumbnail button (left)
            canvas.strokeRect(.{ .x = 36, .y = bar_y +| 24, .w = 156, .h = 88 }, 2, Os.BLACK);
            canvas.drawText(52, bar_y +| 58, "GALLERY", Os.BLACK, 2);

            // Center shutter ring button
            const sh_x: u16 = (w -| 104) / 2;
            canvas.strokeRect(.{ .x = sh_x, .y = bar_y +| 16, .w = 104, .h = 104 }, 4, Os.BLACK);
            canvas.fillRect(.{ .x = sh_x +| 16, .y = bar_y +| 32, .w = 72, .h = 72 }, Os.BLACK);

            // Flash mode toggle button (right)
            if (w > 220) {
                canvas.strokeRect(.{ .x = w - 196, .y = bar_y +| 24, .w = 160, .h = 88 }, 2, Os.BLACK);
                canvas.drawText(w - 176, bar_y +| 58, "FLASH", Os.BLACK, 2);
            }

            return .{ .screen = .viewfinder, .af_box_drawn = true };
        }

        fn drawPreviewFrame(app: *const cam_app.CameraApp, canvas: *Os.Canvas, vf_x: u16, vf_y: u16, vf_w: u16, vf_h: u16) void {
            const pw: u32 = cam_app.CameraApp.preview_w;
            const ph: u32 = cam_app.CameraApp.preview_h;
            if (@hasDecl(Os.Canvas, "blitGray8")) {
                var row_buf: [1072]u8 = undefined;
                const draw_w: u16 = @min(vf_w, @as(u16, @intCast(row_buf.len)));
                var dy: u16 = 0;
                while (dy < vf_h) : (dy += 1) {
                    const sy: usize = (@as(u32, dy) * ph) / vf_h;
                    const row_off = sy * pw;
                    var dx: u16 = 0;
                    while (dx < draw_w) : (dx += 1) {
                        const sx: usize = (@as(u32, dx) * pw) / draw_w;
                        row_buf[dx] = app.preview_luma[row_off + sx];
                    }
                    canvas.blitGray8(.{ .x = vf_x, .y = vf_y +| dy, .w = draw_w, .h = 1 }, row_buf[0..draw_w], draw_w);
                }
            } else {
                const tile: u16 = 16;
                var dy: u16 = 0;
                while (dy < vf_h) : (dy += tile) {
                    const sy: usize = (@as(u32, dy) * ph) / vf_h;
                    const th: u16 = @min(tile, vf_h - dy);
                    var dx: u16 = 0;
                    while (dx < vf_w) : (dx += tile) {
                        const sx: usize = (@as(u32, dx) * pw) / vf_w;
                        const tw: u16 = @min(tile, vf_w - dx);
                        const shade: u4 = @truncate(app.preview_luma[sy * pw + sx] >> 4);
                        canvas.fillRect(.{ .x = vf_x +| dx, .y = vf_y +| dy, .w = tw, .h = th }, shade);
                    }
                }
            }
        }

        fn drawGallery(app: *const cam_app.CameraApp, canvas: *Os.Canvas, w: u16, h: u16) RenderStats {
            canvas.fillRect(.{ .x = 0, .y = 0, .w = w, .h = 68 }, Os.LIGHT_GRAY);
            canvas.drawHLine(0, 68, w, Os.BLACK);
            canvas.drawText(24, 24, "PHOTO GALLERY", Os.BLACK, 2);

            var cbuf: [24]u8 = undefined;
            const cnt = std.fmt.bufPrint(&cbuf, "{d} PHOTOS", .{app.gal.count}) catch "";
            if (w > 240) {
                canvas.drawText(w - 220, 24, cnt, Os.DARK_GRAY, 2);
            }

            if (app.gal.current()) |photo| {
                // Selected photo preview frame
                const px: u16 = 32;
                const py: u16 = 92;
                const pw: u16 = w -| 64;
                const ph: u16 = h -| 380;
                canvas.fillRect(.{ .x = px, .y = py, .w = pw, .h = ph }, Os.LIGHT_GRAY);
                canvas.strokeRect(.{ .x = px, .y = py, .w = pw, .h = ph }, 3, Os.BLACK);
                canvas.drawText(px + 24, py + 28, photo.path(), Os.BLACK, 2);

                var mbuf: [48]u8 = undefined;
                const meta = std.fmt.bufPrint(&mbuf, "{d}x{d}  {d} KB", .{
                    photo.width,
                    photo.height,
                    photo.size_kb,
                }) catch "";
                canvas.drawText(px +| 24, py +| ph +| 24, meta, Os.DARK_GRAY, 2);

                // Filmstrip grid below main preview
                const strip_y: u16 = py +| ph +| 68;
                const thumb_w: u16 = 140;
                const max_thumbs = @min(app.gal.count, 6);
                for (0..max_thumbs) |idx| {
                    const tx: u16 = 32 +| @as(u16, @intCast(idx)) *| (thumb_w + 16);
                    if (@as(u32, tx) + thumb_w > w -| 16) break;
                    const sel = (idx == app.gal.selected_index);
                    canvas.fillRect(.{ .x = tx, .y = strip_y, .w = thumb_w, .h = 96 }, if (sel) Os.MID_GRAY else Os.LIGHT_GRAY);
                    canvas.strokeRect(.{ .x = tx, .y = strip_y, .w = thumb_w, .h = 96 }, if (sel) 4 else 1, Os.BLACK);
                }
            } else {
                canvas.drawText(36, 160, "No captured photos on SD", Os.MID_GRAY, 2);
            }

            // Two-step delete confirmation modal
            if (app.gal.delete_confirm_pending) {
                const mw: u16 = @min(620, w -| 80);
                const mh: u16 = 220;
                const mx: u16 = (w -| mw) / 2;
                const my: u16 = (h -| mh) / 2;
                canvas.fillRect(.{ .x = mx, .y = my, .w = mw, .h = mh }, Os.WHITE);
                canvas.strokeRect(.{ .x = mx, .y = my, .w = mw, .h = mh }, 4, Os.BLACK);
                canvas.drawText(mx +| 32, my +| 36, "DELETE THIS PHOTO?", Os.BLACK, 2);
                canvas.strokeRect(.{ .x = mx +| 32, .y = my +| 120, .w = 220, .h = 64 }, 2, Os.BLACK);
                canvas.drawText(mx +| 76, my +| 144, "CANCEL", Os.BLACK, 2);
                canvas.fillRect(.{ .x = (mx +| mw) -| 252, .y = my +| 120, .w = 220, .h = 64 }, Os.BLACK);
                canvas.drawText((mx +| mw) -| 208, my +| 144, "DELETE", Os.WHITE, 2);
                return .{ .screen = .gallery, .modal_drawn = true };
            }

            return .{ .screen = .gallery };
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
        pub fn blitGray8(self: *Canvas, dst: Rect, src: []const u8, src_stride: u16) void {
            var dy: u16 = 0;
            while (dy < dst.h) : (dy += 1) {
                const off: usize = @as(usize, dy) * @as(usize, src_stride);
                var dx: u16 = 0;
                while (dx < dst.w) : (dx += 1) {
                    if (off + dx >= src.len) break;
                    self.setPixel(dst.x +| dx, dst.y +| dy, @truncate(src[off + dx] >> 4));
                }
            }
        }
        pub fn crc32(self: *const Canvas) u32 {
            return std.hash.Crc32.hash(self.pixels);
        }
    };
};

test "camera renderer produces distinct framebuffers for viewfinder, af-lock, gallery, and delete modal" {
    const buf = try std.testing.allocator.alloc(u8, (1072 * 1408) / 2);
    defer std.testing.allocator.free(buf);
    var canvas = TestFbCanvas.Canvas{ .w = 1072, .h = 1408, .pixels = buf };
    const R = Renderer(TestFbCanvas);

    var cam = cam_app.CameraApp.init();
    cam.onEnter();
    const s1 = R.draw(&cam, &canvas);
    try std.testing.expect(s1.af_box_drawn);
    const crc_vf = canvas.crc32();

    cam.handleAction(.{ .tap_focus = .{ .x_pct = 30, .y_pct = 40 } });
    cam.handleAction(.{ .af_complete = .{ .locked = true, .score = 880, .dac_code = 610 } });
    _ = R.draw(&cam, &canvas);
    const crc_af = canvas.crc32();

    cam.handleAction(.{ .shutter_press = 100 });
    cam.handleAction(.open_gallery);
    const s3 = R.draw(&cam, &canvas);
    try std.testing.expect(!s3.modal_drawn);
    const crc_gal = canvas.crc32();

    cam.handleAction(.gallery_request_delete);
    const s4 = R.draw(&cam, &canvas);
    try std.testing.expect(s4.modal_drawn);
    const crc_del = canvas.crc32();

    try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    try std.testing.expect(crc_vf != crc_af);
    try std.testing.expect(crc_af != crc_gal);
    try std.testing.expect(crc_gal != crc_del);
}

test "camera renderer handles narrow canvases and out-of-range EV/AF ROI without panicking" {
    const R = Renderer(TestFbCanvas);
    var cam = cam_app.CameraApp.init();
    cam.onEnter();
    cam.notice = .flash_thermal_locked;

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

        cam.screen = .viewfinder;
        cam.sensor_ctrl.ev_thirds = std.math.minInt(i8);
        cam.sensor_ctrl.af_roi = .{ .x_pct = 255, .y_pct = 255 };
        _ = R.draw(&cam, &canvas);

        cam.sensor_ctrl.ev_thirds = std.math.maxInt(i8);
        _ = R.draw(&cam, &canvas);

        cam.sensor_ctrl.ev_thirds = 0;
        cam.handleAction(.{ .shutter_press = 100 });
        cam.handleAction(.open_gallery);
        _ = R.draw(&cam, &canvas);
        cam.handleAction(.gallery_request_delete);
        _ = R.draw(&cam, &canvas);
        cam.handleAction(.gallery_cancel_delete);
        cam.handleAction(.open_viewfinder);
        try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    }
}

test "camera viewfinder blits non-flat synthesized IMX708 preview with multiple gray shades" {
    const buf = try std.testing.allocator.alloc(u8, (1072 * 1408) / 2);
    defer std.testing.allocator.free(buf);
    var canvas = TestFbCanvas.Canvas{ .w = 1072, .h = 1408, .pixels = buf };
    const R = Renderer(TestFbCanvas);

    var cam = cam_app.CameraApp.init();
    cam.onEnter();
    try std.testing.expect(cam.has_preview);
    _ = R.draw(&cam, &canvas);
    try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);

    // Sample interior viewfinder rows and confirm > 4 distinct 4-bit gray levels (not flat LIGHT_GRAY).
    var seen: [16]bool = @splat(false);
    var y: usize = 120;
    while (y < 1100) : (y += 32) {
        var x: usize = 60;
        while (x < 1000) : (x += 32) {
            const byte = buf[(y * 1072 + x) / 2];
            const g: u4 = if ((x & 1) == 0) @truncate(byte >> 4) else @truncate(byte & 0x0F);
            seen[g] = true;
        }
    }
    var distinct: usize = 0;
    for (seen) |v| {
        if (v) distinct += 1;
    }
    try std.testing.expect(distinct >= 5);
}
