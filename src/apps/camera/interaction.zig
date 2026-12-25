//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Pure-Zig zero-heap touch hit-testing, pinch-zoom preview hook, and
//! `fw_drv_camera` ISP/AE/JPEG contract adapter for the first-party rear Camera
//! app (RPi Cam 3 SC1223 / Sony IMX708 + DW9807 + TPS61052).

const std = @import("std");
const cam_app = @import("app.zig");
const cam_sensor = @import("sensor.zig");

pub const TouchKind = enum(u8) { tap, swipe_left, swipe_right, pinch };

pub const TouchInput = struct {
    kind: TouchKind,
    x: u16 = 0,
    y: u16 = 0,
    scale_permille: u16 = 1000,
    timestamp_s: u64 = 0,
};

pub const HitResult = enum(u8) {
    none,
    hud_preview_cycle,
    hud_ev_step,
    viewfinder_af_roi,
    deck_gallery,
    deck_shutter,
    deck_flash,
    gallery_swipe,
    gallery_thumb,
    modal_cancel,
    modal_confirm_delete,
    pinch_zoom,
};

/// Digital pinch-zoom preview state (1.0x .. 4.0x in permille units).
pub const PreviewZoom = struct {
    pub const min_permille: u16 = 1000;
    pub const max_permille: u16 = 4000;

    zoom_permille: u16 = min_permille,

    pub fn applyPinch(self: *PreviewZoom, delta_scale_permille: u16) u16 {
        const scaled: u32 = (@as(u32, self.zoom_permille) * @max(delta_scale_permille, 100)) / 1000;
        self.zoom_permille = @intCast(std.math.clamp(scaled, min_permille, max_permille));
        return self.zoom_permille;
    }

    pub fn reset(self: *PreviewZoom) void {
        self.zoom_permille = min_permille;
    }

    /// Computes centered sensor crop rectangle for the active digital zoom level.
    pub fn cropRect(self: *const PreviewZoom, full_w: u16, full_h: u16) struct { x: u16, y: u16, w: u16, h: u16 } {
        const z: u32 = std.math.clamp(self.zoom_permille, min_permille, max_permille);
        const min_w: u32 = @min(full_w, 64);
        const min_h: u32 = @min(full_h, 64);
        const cw: u16 = @intCast(@min(@max((@as(u32, full_w) * 1000) / z, min_w), full_w));
        const ch: u16 = @intCast(@min(@max((@as(u32, full_h) * 1000) / z, min_h), full_h));
        const aligned_w: u16 = cw & ~@as(u16, 1);
        const aligned_h: u16 = ch & ~@as(u16, 1);
        return .{
            .x = (full_w -| aligned_w) / 2,
            .y = (full_h -| aligned_h) / 2,
            .w = aligned_w,
            .h = aligned_h,
        };
    }
};

/// Pixel-accurate touch hit-tester matching `src/apps/camera/render.zig` layout.
pub const TouchController = struct {
    pub fn handleTouch(
        app: *cam_app.CameraApp,
        zoom: *PreviewZoom,
        vw: u16,
        vh: u16,
        input: TouchInput,
    ) HitResult {
        if (vw == 0 or vh == 0) return .none;
        return switch (app.screen) {
            .viewfinder => handleViewfinder(app, zoom, vw, vh, input),
            .gallery => handleGallery(app, vw, vh, input),
        };
    }

    fn handleViewfinder(
        app: *cam_app.CameraApp,
        zoom: *PreviewZoom,
        vw: u16,
        vh: u16,
        input: TouchInput,
    ) HitResult {
        if (input.kind == .pinch) {
            _ = zoom.applyPinch(input.scale_permille);
            app.dirty_refresh = .fast_du;
            return .pinch_zoom;
        }
        if (input.kind != .tap) return .none;

        // Top HUD bar (y < 72): left/mid cycles preview mode, right steps EV
        if (input.y < 72) {
            if (input.x >= vw -| 220) {
                app.handleAction(.ev_up);
                return .hud_ev_step;
            }
            app.handleAction(.cycle_preview_mode);
            return .hud_preview_cycle;
        }

        // Bottom control deck (y >= vh - 136): Gallery (left), Shutter (center), Flash (right)
        const bar_y: u16 = vh -| 136;
        if (input.y >= bar_y) {
            if (input.x < 220) {
                app.handleAction(.open_gallery);
                return .deck_gallery;
            }
            if (input.x >= vw -| 220) {
                app.handleAction(.cycle_flash_mode);
                return .deck_flash;
            }
            const sh_x: u16 = (vw -| 104) / 2;
            if (input.x +| 24 >= sh_x and input.x <= sh_x +| 128) {
                app.handleAction(.{ .shutter_press = input.timestamp_s });
                return .deck_shutter;
            }
            return .none;
        }

        // Viewfinder framing box: (24, 88, vw - 48, vh - 244)
        const vf_x: u16 = 24;
        const vf_y: u16 = 88;
        const vf_w: u16 = vw -| 48;
        const vf_h: u16 = vh -| 244;
        if (vf_w > 0 and vf_h > 0 and
            input.x >= vf_x and input.x < vf_x +| vf_w and
            input.y >= vf_y and input.y < vf_y +| vf_h)
        {
            const x_pct: u8 = @intCast(@min((@as(u32, input.x - vf_x) * 100) / vf_w, 100));
            const y_pct: u8 = @intCast(@min((@as(u32, input.y - vf_y) * 100) / vf_h, 100));
            app.handleAction(.{ .tap_focus = .{ .x_pct = x_pct, .y_pct = y_pct } });
            return .viewfinder_af_roi;
        }
        return .none;
    }

    fn handleGallery(app: *cam_app.CameraApp, vw: u16, vh: u16, input: TouchInput) HitResult {
        // Two-step delete modal intercepts all taps when active (matching render.zig)
        if (app.gal.delete_confirm_pending) {
            if (input.kind != .tap) return .none;
            const mw: u16 = @min(620, vw -| 80);
            const mh: u16 = 220;
            const mx: u16 = (vw -| mw) / 2;
            const my: u16 = (vh -| mh) / 2;
            if (input.y >= my +| 120 and input.y <= my +| 184) {
                if (input.x >= mx +| 32 and input.x <= mx +| 252) {
                    app.handleAction(.gallery_cancel_delete);
                    return .modal_cancel;
                }
                if (input.x >= (mx +| mw) -| 252 and input.x <= (mx +| mw) -| 32) {
                    app.handleAction(.gallery_confirm_delete);
                    return .modal_confirm_delete;
                }
            }
            return .none;
        }

        if (input.kind == .swipe_left) {
            app.handleAction(.gallery_next);
            return .gallery_swipe;
        }
        if (input.kind == .swipe_right) {
            app.handleAction(.gallery_prev);
            return .gallery_swipe;
        }
        if (input.kind == .tap) {
            const ph: u16 = vh -| 380;
            const strip_y: u16 = 92 +| ph +| 68;
            if (input.y >= strip_y and input.y < strip_y +| 96 and input.x >= 32) {
                const idx = (input.x - 32) / 156;
                if (idx < app.gal.count) {
                    app.gal.selected_index = idx;
                    app.dirty_refresh = .quality_gc16;
                    return .gallery_thumb;
                }
            }
        }
        return .none;
    }
};

pub const JpegCaptureMeta = struct {
    width: u16,
    height: u16,
    quality_pct: u8 = 88,
    ev_thirds: i8 = 0,
    exposure_lines: u16 = 400,
    ana_gain_milli: u32 = 1000,
    vcm_dac_code: u10 = 512,
    flash_fired: bool = false,
};

/// Typed ISP/AE/JPEG contract adapter for `fw_drv_camera.Imx708`.
pub fn IspAeAdapter(comptime CamDrv: type) type {
    return struct {
        /// Computes a monotonic `Imx708.AeUpdate` from scene luma (0..255) and EV bias thirds.
        pub fn computeAeUpdate(scene_luma: u8, ev_thirds: i8) CamDrv.imx708.AeUpdate {
            const base_lines: i32 = if (scene_luma < 40)
                1200
            else if (scene_luma < 100)
                600
            else
                250;
            // Each +1/3 EV increases exposure by ~26% (factor 5/4 approximation, zero float).
            var lines: i32 = base_lines;
            var steps = std.math.clamp(ev_thirds, cam_sensor.ev_min_thirds, cam_sensor.ev_max_thirds);
            while (steps > 0) : (steps -= 1) {
                lines = @divTrunc(lines * 5, 4);
            }
            while (steps < 0) : (steps += 1) {
                lines = @divTrunc(lines * 4, 5);
            }
            const clamped_lines: u16 = @intCast(std.math.clamp(lines, 16, 4096));
            const ana_gain_milli: u32 = if (scene_luma < 40) 4000 else if (scene_luma < 100) 2000 else 1000;
            return .{
                .exposure_lines = clamped_lines,
                .ana_gain_milli = ana_gain_milli,
            };
        }

        pub fn applyAeAndBuildMeta(
            app: *const cam_app.CameraApp,
            sensor: *CamDrv.Imx708,
            scene_luma: u8,
        ) !JpegCaptureMeta {
            const ae = computeAeUpdate(scene_luma, app.sensor_ctrl.ev_thirds);
            try sensor.applyAeUpdate(ae);
            return .{
                .width = app.sensor_ctrl.resolution.width(),
                .height = app.sensor_ctrl.resolution.height(),
                .ev_thirds = app.sensor_ctrl.ev_thirds,
                .exposure_lines = ae.exposure_lines,
                .ana_gain_milli = ae.ana_gain_milli,
                .vcm_dac_code = app.sensor_ctrl.vcm_dac_code,
                .flash_fired = app.sensor_ctrl.flash.strobe_active or app.sensor_ctrl.flash.torch_active,
            };
        }
    };
}

test "camera interaction maps tap-to-focus ROI, deck shutter/flash/gallery, pinch zoom, and delete modal" {
    var cam = cam_app.CameraApp.init();
    var zoom = PreviewZoom{};
    cam.onEnter();

    // Tap center of viewfinder -> AF ROI ~50%, 50%
    try std.testing.expectEqual(HitResult.viewfinder_af_roi, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = 536,
        .y = 670,
    }));
    try std.testing.expectEqual(cam_sensor.AfState.scanning, cam.sensor_ctrl.af_state);
    try std.testing.expect(cam.sensor_ctrl.af_roi.x_pct >= 45 and cam.sensor_ctrl.af_roi.x_pct <= 55);

    // Pinch 2.0x -> crop rectangle halves width & height cleanly.
    try std.testing.expectEqual(HitResult.pinch_zoom, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .pinch,
        .scale_permille = 2000,
    }));
    const crop = zoom.cropRect(2304, 1296);
    try std.testing.expectEqual(@as(u16, 1152), crop.w);
    try std.testing.expectEqual(@as(u16, 648), crop.h);

    // Deck shutter saves photo, deck gallery opens gallery, modal confirm deletes it.
    try std.testing.expectEqual(HitResult.deck_shutter, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = 536,
        .y = 1340,
        .timestamp_s = 123,
    }));
    try std.testing.expectEqual(@as(usize, 1), cam.gal.count);

    try std.testing.expectEqual(HitResult.deck_gallery, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = 100,
        .y = 1340,
    }));
    try std.testing.expectEqual(cam_app.Screen.gallery, cam.screen);

    cam.handleAction(.gallery_request_delete);
    // Delete button at right side of centered 620x220 modal.
    try std.testing.expectEqual(HitResult.modal_confirm_delete, TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{
        .kind = .tap,
        .x = 700,
        .y = 740,
    }));
    try std.testing.expectEqual(@as(usize, 0), cam.gal.count);
}

test "camera interaction fault injection: zero zoom_permille, tiny frames, maxInt(u16) touch, and extreme EV AE bounds" {
    // Corrupt zero zoom_permille must not divide by zero, and crop never exceeds full_w/full_h.
    const bad_zoom = PreviewZoom{ .zoom_permille = 0 };
    const c_zero = bad_zoom.cropRect(0, 0);
    try std.testing.expectEqual(@as(u16, 0), c_zero.w);
    try std.testing.expectEqual(@as(u16, 0), c_zero.h);

    const c_small = bad_zoom.cropRect(33, 19);
    try std.testing.expect(c_small.w <= 33 and (c_small.w & 1) == 0);
    try std.testing.expect(c_small.h <= 19 and (c_small.h & 1) == 0);

    // Extreme OOB touch coordinates must not panic on u16 addition.
    var cam = cam_app.CameraApp.init();
    var zoom = PreviewZoom{};
    cam.onEnter();
    _ = TouchController.handleTouch(&cam, &zoom, 1072, 1408, .{ .kind = .tap, .x = std.math.maxInt(u16), .y = std.math.maxInt(u16) });
    _ = TouchController.handleTouch(&cam, &zoom, 0, 0, .{ .kind = .tap, .x = 10, .y = 10 });

    // Extreme EV thirds (+127 / -128) clamp cleanly without i32 overflow in IspAeAdapter.
    const FakeDrv = struct {
        pub const imx708 = struct {
            pub const AeUpdate = struct { exposure_lines: u16, ana_gain_milli: u32 };
        };
    };
    const Ae = IspAeAdapter(FakeDrv);
    const ae_hi = Ae.computeAeUpdate(10, std.math.maxInt(i8));
    const ae_lo = Ae.computeAeUpdate(250, std.math.minInt(i8));
    try std.testing.expect(ae_hi.exposure_lines <= 4096 and ae_hi.exposure_lines >= 16);
    try std.testing.expect(ae_lo.exposure_lines <= 4096 and ae_lo.exposure_lines >= 16);
    try std.testing.expect(ae_hi.exposure_lines > ae_lo.exposure_lines);
}
