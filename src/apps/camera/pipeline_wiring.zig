//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Phase-3 wiring for the first-party rear Camera app:
//! - `ViewfinderPipelineBridge(fw_drv_display)`: routes live 8-bit grayscale
//!   camera frames through `DisplayPipeline.drawGray8AndMarkDirty` using
//!   preview-mode-matched dithering (`bayer_8x8` 1-bit for A2, `blue_noise_8x8`
//!   4-bit for DU, `floyd_steinberg_serpentine` 4-bit for GC16) + zero-heap
//!   surface rotation via `blit.rotateSurface`.
//! - `PersistenceBridge(fw_os)`: persists preview mode, resolution, EV bias,
//!   and safe flash preference in `fw_os.StateStore`.
//! - `UiShell(fw_os)`: wires `fw_os.ui.ModalDialog` (delete confirmation),
//!   `ToastQueue` (save/thermal/SD notices), and `GridView` (gallery grid).

const std = @import("std");
const cam_app = @import("app.zig");
const cam_sensor = @import("sensor.zig");

pub const StoreKeys = struct {
    pub const namespace_id: u8 = 0x30;
    pub const preview_mode_local: u8 = 0x01;
    pub const resolution_local: u8 = 0x02;
    pub const ev_thirds_local: u8 = 0x03;
    pub const flash_mode_local: u8 = 0x04;
};

/// Bridges live grayscale camera viewfinder frames into `fw_drv_display.pipeline.DisplayPipeline`.
pub fn ViewfinderPipelineBridge(comptime DispDrv: type) type {
    return struct {
        pub const DitherProfile = struct {
            algo: DispDrv.dither.Algorithm,
            depth: DispDrv.dither.OutputDepth,
            hint: DispDrv.waveform_sched.UpdateHint,
        };

        pub fn profileForPreview(mode: cam_sensor.PreviewMode, now_ms: u64) DitherProfile {
            return switch (mode) {
                .a2_8hz_fast => .{
                    .algo = .bayer_8x8,
                    .depth = .binary_1bit,
                    .hint = .{ .preferred_mode = .a2, .is_panning = true, .timestamp_ms = now_ms },
                },
                .du_4hz_dither => .{
                    .algo = .blue_noise_8x8,
                    .depth = .gray4_16,
                    .hint = .{ .preferred_mode = .du, .is_panning = false, .timestamp_ms = now_ms },
                },
                .gc16_1hz_detail => .{
                    .algo = .floyd_steinberg_serpentine,
                    .depth = .gray4_16,
                    .hint = .{ .preferred_mode = .gc16, .has_dark_to_light = true, .timestamp_ms = now_ms },
                },
            };
        }

        pub fn submitViewfinderGray8(
            app: *const cam_app.CameraApp,
            pipe: *DispDrv.pipeline.DisplayPipeline,
            dst_surface: *DispDrv.blit.Surface,
            dst_x: u16,
            dst_y: u16,
            src_gray8: []const u8,
            src_stride: usize,
            w: u16,
            h: u16,
            tile_buf: []u8,
            scratch: ?*DispDrv.dither.ErrorScratch,
            now_ms: u64,
        ) !void {
            const prof = profileForPreview(app.sensor_ctrl.preview_mode, now_ms);
            try pipe.drawGray8AndMarkDirty(
                dst_surface,
                dst_x,
                dst_y,
                src_gray8,
                src_stride,
                w,
                h,
                prof.algo,
                prof.depth,
                tile_buf,
                scratch,
                prof.hint,
            );
        }

        pub fn rotateFrame(
            src: *const DispDrv.blit.Surface,
            dst: *DispDrv.blit.Surface,
            rot: DispDrv.blit.Rotation,
        ) !void {
            try DispDrv.blit.rotateSurface(src, dst, rot);
        }
    };
}

/// Persists camera preferences in `fw_os.StateStore`. Never restores `.torch`
/// active across cold boots so the flash LED stays safely off on startup.
pub fn PersistenceBridge(comptime Os: type) type {
    return struct {
        pub fn save(app: *const cam_app.CameraApp, store: *Os.StateStore) !void {
            _ = try store.putU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.preview_mode_local), @backingInt(app.sensor_ctrl.preview_mode));
            _ = try store.putU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.resolution_local), @backingInt(app.sensor_ctrl.resolution));
            _ = try store.putI32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.ev_thirds_local), app.sensor_ctrl.ev_thirds);
            const saved_flash: cam_sensor.FlashMode = if (app.sensor_ctrl.flash.mode == .torch) .off else app.sensor_ctrl.flash.mode;
            _ = try store.putU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.flash_mode_local), @backingInt(saved_flash));
        }

        pub fn load(app: *cam_app.CameraApp, store: *const Os.StateStore) void {
            if (store.getU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.preview_mode_local))) |pm| {
                if (pm < 3) app.sensor_ctrl.preview_mode = @fromBackingInt(@intCast(pm));
            }
            if (store.getU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.resolution_local))) |res| {
                if (res < 3) app.sensor_ctrl.resolution = @fromBackingInt(@intCast(res));
            }
            if (store.getI32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.ev_thirds_local))) |ev| {
                app.sensor_ctrl.ev_thirds = @intCast(std.math.clamp(ev, cam_sensor.ev_min_thirds, cam_sensor.ev_max_thirds));
            }
            if (store.getU32(Os.StateKey.appKey(StoreKeys.namespace_id, StoreKeys.flash_mode_local))) |fm| {
                if (fm < 3) {
                    _ = app.sensor_ctrl.flash.setMode(@fromBackingInt(@intCast(fm)), app.sensor_ctrl.thermal);
                }
            }
        }
    };
}

/// Wires `fw_os.ui` (`ModalDialog`, `ToastQueue`, `GridView`) into the Camera app.
pub fn UiShell(comptime Os: type) type {
    return struct {
        const Self = @This();

        gallery_grid: Os.ui.GridView = .{ .columns = 3, .cell_height = 200 },
        delete_modal: Os.ui.ModalDialog = .{},
        toasts: Os.ui.ToastQueue = .{},
        theme_mode: Os.ui.ThemeMode = .light,

        pub fn promptDelete(self: *Self, app: *cam_app.CameraApp) void {
            if (app.gal.requestDeleteSelected()) {
                self.delete_modal.openConfirm("DELETE PHOTO", "Permanently remove this capture from SD?");
            }
        }

        pub fn syncNoticeToast(self: *Self, app: *const cam_app.CameraApp) void {
            const msg: ?[]const u8 = switch (app.notice) {
                .none => null,
                .saved_ok => "Photo saved to SD",
                .sd_not_mounted => "SD card not mounted",
                .storage_full => "SD storage full",
                .gallery_full => "Gallery index full",
                .flash_thermal_locked => "Flash locked: thermal limit",
                .camera_thermal_shutdown => "Camera off: thermal critical",
                .photo_deleted => "Photo deleted",
            };
            if (msg) |m| _ = self.toasts.push(m, 2500);
        }

        pub fn handleTouch(self: *Self, app: *cam_app.CameraApp, viewport: Os.Rect, touch: Os.TouchEvent) bool {
            if (self.delete_modal.isOpen()) {
                const res = self.delete_modal.handleTouch(viewport, touch);
                switch (res) {
                    .confirmed => {
                        app.handleAction(.gallery_confirm_delete);
                        self.syncNoticeToast(app);
                        return true;
                    },
                    .cancelled, .dismissed => {
                        app.handleAction(.gallery_cancel_delete);
                        return true;
                    },
                    else => return res != .none,
                }
            }
            if (app.screen == .gallery and touch.action == .tap) {
                self.gallery_grid.item_count = app.gal.count;
                const grid_rect = Os.Rect{
                    .x = 0,
                    .y = 72,
                    .w = viewport.w,
                    .h = viewport.h -| 100,
                };
                if (self.gallery_grid.hitTest(grid_rect, touch.x, touch.y)) |idx| {
                    if (idx < app.gal.count) {
                        app.gal.selected_index = idx;
                        app.dirty_refresh = .quality_gc16;
                        return true;
                    }
                }
            }
            return false;
        }

        pub fn tick(self: *Self, dt_ms: u32) bool {
            return self.toasts.tick(dt_ms);
        }

        pub fn renderOverlays(self: *const Self, canvas: *Os.Canvas) Os.RefreshMode {
            const theme = Os.ui.Theme.forMode(self.theme_mode);
            var mode: Os.RefreshMode = .none;
            if (self.toasts.current() != null) {
                mode = self.toasts.render(canvas, &theme);
            }
            if (self.delete_modal.isOpen()) {
                mode = self.delete_modal.render(canvas, &theme);
            }
            return mode;
        }
    };
}

const StubStore = struct {
    pub const StateKey = struct {
        pub fn appKey(ns: u8, local: u8) u16 {
            return (@as(u16, ns) << 8) | local;
        }
    };
    pub const StateStore = struct {
        keys: [8]u16 = @splat(0),
        uvals: [8]u32 = @splat(0),
        len: usize = 0,
        ev: ?i32 = null,
        pub fn putU32(self: *StateStore, k: u16, v: u32) !bool {
            for (0..self.len) |i| {
                if (self.keys[i] == k) {
                    self.uvals[i] = v;
                    return true;
                }
            }
            self.keys[self.len] = k;
            self.uvals[self.len] = v;
            self.len += 1;
            return true;
        }
        pub fn getU32(self: *const StateStore, k: u16) ?u32 {
            for (0..self.len) |i| {
                if (self.keys[i] == k) return self.uvals[i];
            }
            return null;
        }
        pub fn putI32(self: *StateStore, _: u16, v: i32) !bool {
            self.ev = v;
            return true;
        }
        pub fn getI32(self: *const StateStore, _: u16) ?i32 {
            return self.ev;
        }
    };
};

test "camera persistence saves preview/resolution/ev and never restores torch across cold boot" {
    var cam1 = cam_app.CameraApp.init();
    cam1.sensor_ctrl.preview_mode = .gc16_1hz_detail;
    cam1.sensor_ctrl.resolution = .full_4608x2592;
    cam1.sensor_ctrl.adjustEvThirds(-3);
    _ = cam1.sensor_ctrl.flash.setMode(.torch, .normal);

    var store = StubStore.StateStore{};
    try PersistenceBridge(StubStore).save(&cam1, &store);

    var cam2 = cam_app.CameraApp.init();
    PersistenceBridge(StubStore).load(&cam2, &store);
    try std.testing.expectEqual(cam_sensor.PreviewMode.gc16_1hz_detail, cam2.sensor_ctrl.preview_mode);
    try std.testing.expectEqual(cam_sensor.CaptureResolution.full_4608x2592, cam2.sensor_ctrl.resolution);
    try std.testing.expectEqual(@as(i8, -3), cam2.sensor_ctrl.ev_thirds);
    try std.testing.expectEqual(cam_sensor.FlashMode.off, cam2.sensor_ctrl.flash.mode);
    try std.testing.expect(!cam2.sensor_ctrl.flash.torch_active);
}
