//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! First-party rear RPi Cam 3 (Sony IMX708 @ 0x1A + DW9807 VCM AF @ 0x0C +
//! TPS61052 @ 0x33) point-and-shoot Camera application controller combining
//! live grayscale E-Ink viewfinder, autofocus, EV/flash controls, SD capture
//! save, gallery browse/delete, and guaranteed safe rail shutdown on exit.

const std = @import("std");
const sensor = @import("sensor.zig");
const gallery = @import("gallery.zig");

pub const Screen = enum(u8) {
    viewfinder,
    gallery,
};

pub const StatusNotice = enum(u8) {
    none,
    saved_ok,
    sd_not_mounted,
    storage_full,
    gallery_full,
    flash_thermal_locked,
    camera_thermal_shutdown,
    photo_deleted,
};

pub const RefreshHint = enum(u8) {
    none,
    fast_du,
    ultra_a2,
    quality_gc16,
};

pub const Action = union(enum) {
    open_viewfinder,
    open_gallery,
    shutter_press: u64,
    tap_focus: struct { x_pct: u8, y_pct: u8 },
    af_complete: struct { locked: bool, score: u16, dac_code: u10 = 512 },
    ev_up,
    ev_down,
    cycle_flash_mode,
    cycle_preview_mode,
    set_resolution: sensor.CaptureResolution,
    gallery_next,
    gallery_prev,
    gallery_request_delete,
    gallery_confirm_delete,
    gallery_cancel_delete,
    update_thermal: sensor.ThermalStatus,
    update_storage: gallery.StorageStatus,
    exit_camera,
};

pub const CameraApp = struct {
    pub const app_id: []const u8 = "camera";
    pub const app_title: []const u8 = "Camera";

    screen: Screen = .viewfinder,
    sensor_ctrl: sensor.SensorController = sensor.SensorController.init(),
    gal: gallery.Gallery = gallery.Gallery.init(),
    notice: StatusNotice = .none,
    dirty_refresh: RefreshHint = .quality_gc16,
    exit_requested: bool = false,
    active: bool = false,

    pub fn init() CameraApp {
        return .{};
    }

    pub fn onEnter(self: *CameraApp) void {
        self.active = true;
        self.exit_requested = false;
        self.screen = .viewfinder;
        self.sensor_ctrl.powerUp() catch {
            self.notice = .camera_thermal_shutdown;
        };
        self.dirty_refresh = .quality_gc16;
    }

    /// Always cuts flash and powers down IMX708/DW9807 rails safely when backgrounded.
    pub fn onSuspend(self: *CameraApp) void {
        self.active = false;
        self.sensor_ctrl.safeShutdown();
    }

    pub fn onResume(self: *CameraApp) void {
        self.active = true;
        if (self.screen == .viewfinder) {
            self.sensor_ctrl.powerUp() catch {
                self.notice = .camera_thermal_shutdown;
            };
        }
        self.dirty_refresh = .quality_gc16;
    }

    pub fn deinit(self: *CameraApp) void {
        self.sensor_ctrl.safeShutdown();
        self.active = false;
    }

    pub fn handleAction(self: *CameraApp, action: Action) void {
        switch (action) {
            .open_viewfinder => {
                self.screen = .viewfinder;
                self.gal.cancelDelete();
                self.sensor_ctrl.powerUp() catch {
                    self.notice = .camera_thermal_shutdown;
                };
                self.dirty_refresh = .quality_gc16;
            },
            .open_gallery => {
                // Power down sensor rails while browsing saved photos to save power & heat.
                self.sensor_ctrl.safeShutdown();
                self.screen = .gallery;
                self.dirty_refresh = .quality_gc16;
            },
            .shutter_press => |timestamp_s| {
                if (self.screen != .viewfinder) return;
                if (!self.sensor_ctrl.beginCapture()) {
                    if (!self.sensor_ctrl.thermal.allowsCamera()) {
                        self.notice = .camera_thermal_shutdown;
                    }
                    return;
                }
                const flash_used = self.sensor_ctrl.flash.strobe_active or self.sensor_ctrl.flash.torch_active;
                const saved = self.gal.saveCapture(
                    self.sensor_ctrl.resolution,
                    self.sensor_ctrl.ev_thirds,
                    flash_used,
                    timestamp_s,
                );
                self.sensor_ctrl.finishCaptureToPreview();
                if (saved) |_| {
                    self.notice = .saved_ok;
                } else |err| {
                    self.notice = switch (err) {
                        error.SdNotMounted => .sd_not_mounted,
                        error.StorageFull => .storage_full,
                        error.GalleryFull => .gallery_full,
                    };
                }
                self.dirty_refresh = .quality_gc16;
            },
            .tap_focus => |pt| {
                if (self.screen == .viewfinder) {
                    _ = self.sensor_ctrl.triggerAutofocus(pt.x_pct, pt.y_pct);
                    self.dirty_refresh = .fast_du;
                }
            },
            .af_complete => |res| {
                self.sensor_ctrl.completeAutofocus(res.locked, res.score, res.dac_code);
                self.dirty_refresh = .fast_du;
            },
            .ev_up => {
                self.sensor_ctrl.adjustEvThirds(1);
                self.dirty_refresh = .fast_du;
            },
            .ev_down => {
                self.sensor_ctrl.adjustEvThirds(-1);
                self.dirty_refresh = .fast_du;
            },
            .cycle_flash_mode => {
                const candidate = self.sensor_ctrl.flash.mode.next();
                if (!self.sensor_ctrl.flash.setMode(candidate, self.sensor_ctrl.thermal)) {
                    self.notice = .flash_thermal_locked;
                } else {
                    self.notice = .none;
                }
                self.dirty_refresh = .fast_du;
            },
            .cycle_preview_mode => {
                self.sensor_ctrl.preview_mode = self.sensor_ctrl.preview_mode.next();
                self.dirty_refresh = .fast_du;
            },
            .set_resolution => |res| {
                self.sensor_ctrl.resolution = res;
                self.dirty_refresh = .fast_du;
            },
            .gallery_next => {
                if (self.screen == .gallery) {
                    self.gal.nextPhoto();
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .gallery_prev => {
                if (self.screen == .gallery) {
                    self.gal.prevPhoto();
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .gallery_request_delete => {
                if (self.screen == .gallery) {
                    _ = self.gal.requestDeleteSelected();
                    self.dirty_refresh = .fast_du;
                }
            },
            .gallery_confirm_delete => {
                if (self.screen == .gallery and self.gal.confirmDeleteSelected()) {
                    self.notice = .photo_deleted;
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .gallery_cancel_delete => {
                self.gal.cancelDelete();
                self.dirty_refresh = .fast_du;
            },
            .update_thermal => |status| {
                self.sensor_ctrl.updateThermal(status);
                if (!status.allowsCamera()) {
                    self.notice = .camera_thermal_shutdown;
                } else if (!status.allowsFlash() and self.sensor_ctrl.flash.thermal_locked) {
                    self.notice = .flash_thermal_locked;
                }
                self.dirty_refresh = .fast_du;
            },
            .update_storage => |st| {
                self.gal.storage = st;
            },
            .exit_camera => {
                self.sensor_ctrl.safeShutdown();
                self.exit_requested = true;
                self.active = false;
                self.dirty_refresh = .quality_gc16;
            },
        }
    }

    pub fn tick(self: *CameraApp, dt_ms: u32) void {
        if (!self.active or self.screen != .viewfinder) return;
        if (self.sensor_ctrl.tick(dt_ms)) {
            self.dirty_refresh = switch (self.sensor_ctrl.preview_mode) {
                .a2_8hz_fast => .ultra_a2,
                .du_4hz_dither => .fast_du,
                .gc16_1hz_detail => .quality_gc16,
            };
        }
    }

    pub fn consumeRefreshHint(self: *CameraApp) RefreshHint {
        const hint = self.dirty_refresh;
        self.dirty_refresh = .none;
        return hint;
    }
};

test "camera end-to-end viewfinder, capture save, gallery browse/delete, and safe rail shutdown on exit" {
    var cam = CameraApp.init();
    cam.onEnter();
    try std.testing.expect(cam.sensor_ctrl.rails.isFullyActive());
    try std.testing.expectEqual(sensor.SensorState.previewing, cam.sensor_ctrl.state);

    cam.handleAction(.{ .tap_focus = .{ .x_pct = 50, .y_pct = 50 } });
    cam.handleAction(.{ .af_complete = .{ .locked = true, .score = 900 } });
    cam.handleAction(.ev_up);
    cam.handleAction(.cycle_flash_mode); // auto
    cam.handleAction(.cycle_flash_mode); // on_strobe
    cam.handleAction(.{ .shutter_press = 1_700_000_000 });
    try std.testing.expectEqual(StatusNotice.saved_ok, cam.notice);
    try std.testing.expectEqual(@as(usize, 1), cam.gal.count);
    const saved_photo = cam.gal.current() orelse return error.TestUnexpectedResult;
    try std.testing.expect(saved_photo.flash_fired);

    // Opening gallery safely powers down sensor rails.
    cam.handleAction(.open_gallery);
    try std.testing.expectEqual(Screen.gallery, cam.screen);
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());

    cam.handleAction(.gallery_request_delete);
    cam.handleAction(.gallery_confirm_delete);
    try std.testing.expectEqual(StatusNotice.photo_deleted, cam.notice);
    try std.testing.expectEqual(@as(usize, 0), cam.gal.count);

    // Return to viewfinder, then exit -- rails and torch must be cleanly off.
    cam.handleAction(.open_viewfinder);
    try std.testing.expect(cam.sensor_ctrl.rails.isFullyActive());
    cam.handleAction(.cycle_flash_mode); // torch
    try std.testing.expect(cam.sensor_ctrl.flash.torch_active);
    cam.handleAction(.exit_camera);
    try std.testing.expect(cam.exit_requested);
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());
    try std.testing.expect(!cam.sensor_ctrl.flash.torch_active);
    try std.testing.expectEqual(sensor.SensorState.off, cam.sensor_ctrl.state);
}

test "camera handles thermal critical shutdown, sd errors, preview refresh hints, and suspend/resume rails" {
    var cam = CameraApp.init();
    cam.onEnter();
    cam.handleAction(.cycle_preview_mode); // a2_8hz_fast
    _ = cam.consumeRefreshHint();
    cam.tick(125);
    try std.testing.expectEqual(RefreshHint.ultra_a2, cam.consumeRefreshHint());

    // SD unmounted error surfaces cleanly and returns sensor to preview.
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = false, .free_kb = 0 } });
    cam.handleAction(.{ .shutter_press = 10 });
    try std.testing.expectEqual(StatusNotice.sd_not_mounted, cam.notice);
    try std.testing.expectEqual(sensor.SensorState.previewing, cam.sensor_ctrl.state);

    // Suspend powers down rails, resume powers back up cleanly.
    cam.onSuspend();
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());
    cam.onResume();
    try std.testing.expect(cam.sensor_ctrl.rails.isFullyActive());

    // Thermal critical immediately shuts down rails and blocks new powerUp.
    cam.handleAction(.{ .update_thermal = .critical });
    try std.testing.expectEqual(StatusNotice.camera_thermal_shutdown, cam.notice);
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());
    cam.onResume();
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());
}
