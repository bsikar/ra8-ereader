//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Phase 5 full E2E capture workflow for the first-party rear Camera app:
//! wires `fw_drv_camera` P3 (`CameraCapturePipeline` + `exif`) and
//! `fw_os.FsService` into `CameraApp` with guaranteed reverse-order rail
//! shutdown on every error path and zero heap allocations.

const std = @import("std");
const app_mod = @import("app.zig");
const gallery_mod = @import("gallery.zig");
const sensor_mod = @import("sensor.zig");

pub const CameraApp = app_mod.CameraApp;

pub const WorkflowError = error{
    PathFormatFailed,
    ExifVerificationFailed,
};

pub const ExifCaptureSummary = struct {
    photo_id: u32 = 0,
    jpeg_len: usize = 0,
    thumb_jpeg_len: usize = 0,
    flash_fired: bool = false,
    effective_flash_ma: u16 = 0,
    locked_vcm_code: u16 = 0,
    exposure_us: u32 = 0,
    iso: u16 = 100,
    orientation_tag: u16 = 1,
    exif_verified: bool = false,
    saved_path_buf: [128]u8 = @splat(0),
    saved_path_len: u8 = 0,
    pipeline_shutdowns: u32 = 0,

    pub fn savedPath(self: *const ExifCaptureSummary) []const u8 {
        return self.saved_path_buf[0..self.saved_path_len];
    }
};

/// Comptime-generic bridge wiring `fw_drv_camera` P3 (`CameraCapturePipeline`
/// + `exif`) and `fw_os.FsService` into `CameraApp`.
pub fn CameraExifWorkflow(comptime DrvCamera: type, comptime Os: type) type {
    return struct {
        pub fn mapFlashMode(mode: sensor_mod.FlashMode) DrvCamera.burst_pipeline.FlashMode {
            return switch (mode) {
                .off => .off,
                .auto => .auto,
                .on_strobe, .torch => .force_on,
            };
        }

        pub fn mapOrientation(angle_deg: u16) DrvCamera.exif.Orientation {
            return switch (angle_deg) {
                90 => .rot90_cw,
                180 => .rot180,
                270 => .rot270_cw,
                else => .normal,
            };
        }

        /// Open `CameraApp` and power up the hardware `CameraCapturePipeline`
        /// (reverse-order rail shutdown runs automatically on any init failure).
        pub fn openSession(
            cam: *CameraApp,
            pipe: *DrvCamera.CameraCapturePipeline,
        ) !void {
            if (!cam.sensor_ctrl.thermal.allowsCamera()) {
                cam.sensor_ctrl.safeShutdown();
                cam.notice = .camera_thermal_shutdown;
                cam.dirty_refresh = .quality_gc16;
                return error.ThermalCritical;
            }
            cam.onEnter();
            pipe.open() catch |err| {
                cam.sensor_ctrl.safeShutdown();
                cam.notice = .camera_thermal_shutdown;
                cam.dirty_refresh = .quality_gc16;
                return err;
            };
            cam.notice = .none;
            cam.dirty_refresh = .fast_du;
        }

        /// Execute one E-Ink viewfinder preview tick and advance `CameraApp` state.
        pub fn runPreviewTick(
            cam: *CameraApp,
            pipe: *DrvCamera.CameraCapturePipeline,
            bayer_width: u16,
            bayer_height: u16,
            bayer_buf: []u8,
            luma_a: []u8,
            luma_b: ?[]u8,
            eink_4bpp_out: []u8,
            eink_stride: usize,
            run_ae: bool,
        ) !DrvCamera.burst_pipeline.PreviewResult {
            const res = try pipe.previewFrame(
                bayer_width,
                bayer_height,
                bayer_buf,
                luma_a,
                luma_b,
                eink_4bpp_out,
                eink_stride,
                run_ae,
            );
            cam.sensor_ctrl.preview_frames_rendered +|= 1;
            cam.dirty_refresh = .fast_du;
            return res;
        }

        /// Execute hybrid PDAF/contrast tap-to-focus on `DW9807` VCM and update
        /// `CameraApp` AF lock state + DAC position.
        pub fn runTapToFocus(
            cam: *CameraApp,
            pipe: *DrvCamera.CameraCapturePipeline,
            probe: DrvCamera.burst_pipeline.FocusProbe,
            low_light: bool,
            max_steps: u16,
        ) !u16 {
            cam.handleAction(.{ .tap_focus = .{ .x_pct = 50, .y_pct = 50 } });
            const vcm_code = pipe.tapToFocus(probe, low_light, max_steps) catch |err| {
                cam.handleAction(.{ .af_complete = .{ .locked = false, .score = 0, .dac_code = 512 } });
                return err;
            };
            const dac10: u10 = @intCast(@min(vcm_code, 1023));
            cam.handleAction(.{ .af_complete = .{ .locked = true, .score = 900, .dac_code = dac10 } });
            return vcm_code;
        }

        /// Authorize `/DCIM/RA8CAM/IMG_XXXX.JPG` via `FsService`, execute full
        /// EXIF 2.32 + thumbnail capture via `CameraCapturePipeline`, verify
        /// embedded APP1 EXIF round-trip, and commit the entry into `Gallery`.
        pub fn captureExifPhoto(
            cam: *CameraApp,
            pipe: *DrvCamera.CameraCapturePipeline,
            fs: *Os.FsService,
            req: DrvCamera.burst_pipeline.CaptureRequest,
            bufs: *DrvCamera.burst_pipeline.CaptureBuffers,
            timestamp_s: u64,
        ) !ExifCaptureSummary {
            var raw_path_buf: [64]u8 = undefined;
            const raw_path = std.fmt.bufPrint(
                &raw_path_buf,
                "/DCIM/RA8CAM/IMG_{d:0>4}.JPG",
                .{cam.gal.next_photo_id},
            ) catch return WorkflowError.PathFormatFailed;

            if (!cam.gal.storage.sd_mounted) {
                cam.notice = .sd_not_mounted;
                cam.dirty_refresh = .quality_gc16;
                return error.SdNotMounted;
            }
            const est_kb = cam.sensor_ctrl.resolution.estimatedJpegKb();
            if (cam.gal.storage.free_kb < gallery_mod.min_free_kb_for_capture or cam.gal.storage.free_kb < est_kb) {
                cam.notice = .storage_full;
                cam.dirty_refresh = .quality_gc16;
                return error.StorageFull;
            }
            if (cam.gal.count >= gallery_mod.max_photos) {
                cam.notice = .gallery_full;
                cam.dirty_refresh = .quality_gc16;
                return error.GalleryFull;
            }

            const resolved = fs.resolve(
                .{ .first_party_app = CameraApp.app_id },
                raw_path,
                .create,
            ) catch |err| {
                cam.notice = .sd_not_mounted;
                cam.dirty_refresh = .quality_gc16;
                return err;
            };

            const cap = pipe.capturePhoto(req, bufs) catch |err| {
                cam.sensor_ctrl.safeShutdown();
                cam.notice = .camera_thermal_shutdown;
                cam.dirty_refresh = .quality_gc16;
                return err;
            };

            if (cap.jpeg_len > bufs.out_jpeg.len) {
                cam.sensor_ctrl.safeShutdown();
                cam.notice = .camera_thermal_shutdown;
                cam.dirty_refresh = .quality_gc16;
                return WorkflowError.ExifVerificationFailed;
            }

            const parsed_exif = DrvCamera.exif.extractFromJpeg(bufs.out_jpeg[0..cap.jpeg_len]) catch {
                cam.sensor_ctrl.safeShutdown();
                cam.notice = .camera_thermal_shutdown;
                cam.dirty_refresh = .quality_gc16;
                return WorkflowError.ExifVerificationFailed;
            };

            const entry = try cam.gal.saveCapture(
                cam.sensor_ctrl.resolution,
                cam.sensor_ctrl.ev_thirds,
                cap.flash_fired,
                timestamp_s,
            );

            var out = ExifCaptureSummary{
                .photo_id = entry.id,
                .jpeg_len = cap.jpeg_len,
                .thumb_jpeg_len = cap.thumb_jpeg_len,
                .flash_fired = cap.flash_fired,
                .effective_flash_ma = cap.effective_flash_ma,
                .locked_vcm_code = cap.locked_vcm_code,
                .exposure_us = cap.exposure_us,
                .iso = cap.iso,
                .orientation_tag = @backingInt(parsed_exif.orientation),
                .exif_verified = parsed_exif.exposure_us == cap.exposure_us and
                    parsed_exif.iso == cap.iso and
                    parsed_exif.af_vcm_code == cap.locked_vcm_code,
                .pipeline_shutdowns = pipe.shutdown_count,
            };
            const sp = resolved.path();
            const n = @min(sp.len, out.saved_path_buf.len);
            @memcpy(out.saved_path_buf[0..n], sp[0..n]);
            out.saved_path_len = @intCast(n);

            cam.notice = .saved_ok;
            cam.dirty_refresh = .quality_gc16;
            return out;
        }

        /// Guarantee safe reverse-order hardware rail shutdown and close app.
        pub fn closeSession(
            cam: *CameraApp,
            pipe: *DrvCamera.CameraCapturePipeline,
        ) void {
            pipe.safeShutdown();
            cam.deinit();
        }
    };
}

test "CameraExifWorkflow: open, preview, AF, FsService-gated EXIF capture, and error safe shutdown" {
    const FakeDrvCamera = struct {
        pub const exif = struct {
            pub const Orientation = enum(u16) {
                normal = 1,
                rot180 = 3,
                rot90_cw = 6,
                rot270_cw = 8,
            };
            pub const ExifMetadata = struct {
                orientation: Orientation = .rot90_cw,
                exposure_us: u32 = 4_000,
                iso: u16 = 200,
                af_vcm_code: u16 = 524,
            };
            pub fn extractFromJpeg(bytes: []const u8) !ExifMetadata {
                if (bytes.len < 4 or bytes[0] != 0xFF or bytes[1] != 0xD8) return error.InvalidJpeg;
                return .{};
            }
        };

        pub const burst_pipeline = struct {
            pub const FlashMode = enum(u8) { off, auto, force_on };
            pub const FocusProbe = struct { vcm_target: u16 = 524 };
            pub const PreviewResult = struct { preview_width: u16, preview_height: u16 };
            pub const CaptureRequest = struct {
                bayer_width: u16,
                bayer_height: u16,
                flash_mode: FlashMode = .auto,
                orientation: exif.Orientation = .rot90_cw,
            };
            pub const CaptureBuffers = struct {
                out_jpeg: []u8,
                out_thumb_jpeg: []u8,
            };
            pub const CaptureResult = struct {
                jpeg_len: usize,
                thumb_jpeg_len: usize,
                flash_fired: bool,
                effective_flash_ma: u16,
                locked_vcm_code: u16,
                exposure_us: u32,
                iso: u16,
            };
        };

        pub const CameraCapturePipeline = struct {
            is_open: bool = false,
            fail_capture: bool = false,
            shutdown_count: u32 = 0,

            pub fn open(self: *CameraCapturePipeline) !void {
                self.is_open = true;
            }
            pub fn previewFrame(
                self: *CameraCapturePipeline,
                w: u16,
                h: u16,
                _: []u8,
                _: []u8,
                _: ?[]u8,
                _: []u8,
                _: usize,
                _: bool,
            ) !burst_pipeline.PreviewResult {
                if (!self.is_open) return error.NotOpen;
                return .{ .preview_width = w / 2, .preview_height = h / 2 };
            }
            pub fn tapToFocus(self: *CameraCapturePipeline, probe: burst_pipeline.FocusProbe, _: bool, _: u16) !u16 {
                if (!self.is_open) return error.NotOpen;
                return probe.vcm_target;
            }
            pub fn capturePhoto(
                self: *CameraCapturePipeline,
                req: burst_pipeline.CaptureRequest,
                bufs: *burst_pipeline.CaptureBuffers,
            ) !burst_pipeline.CaptureResult {
                if (self.fail_capture) {
                    self.safeShutdown();
                    return error.GrabTimeout;
                }
                bufs.out_jpeg[0] = 0xFF;
                bufs.out_jpeg[1] = 0xD8;
                bufs.out_jpeg[2] = 0xFF;
                bufs.out_jpeg[3] = 0xD9;
                bufs.out_thumb_jpeg[0] = 0xFF;
                bufs.out_thumb_jpeg[1] = 0xD8;
                self.safeShutdown();
                return .{
                    .jpeg_len = 4,
                    .thumb_jpeg_len = 2,
                    .flash_fired = req.flash_mode != .off,
                    .effective_flash_ma = 500,
                    .locked_vcm_code = 524,
                    .exposure_us = 4_000,
                    .iso = 200,
                };
            }
            pub fn safeShutdown(self: *CameraCapturePipeline) void {
                self.is_open = false;
                self.shutdown_count += 1;
            }
        };
    };

    const FakeOs = struct {
        pub const OpenMode = enum(u8) { read, write, create, delete };
        pub const CallerPrincipal = union(enum) { first_party_app: []const u8 };
        pub const ResolvedPath = struct {
            buf: [128]u8 = @splat(0),
            len: u8 = 0,
            pub fn path(self: *const ResolvedPath) []const u8 {
                return self.buf[0..self.len];
            }
        };
        pub const FsService = struct {
            sd_mounted: bool = true,
            usb_msc_locked: bool = false,
            pub fn resolve(self: *FsService, _: CallerPrincipal, raw: []const u8, mode: OpenMode) !ResolvedPath {
                if (!self.sd_mounted) return error.MediaNotMounted;
                if (self.usb_msc_locked and mode != .read) return error.PermissionDenied;
                var r = ResolvedPath{ .len = @intCast(raw.len) };
                @memcpy(r.buf[0..raw.len], raw);
                return r;
            }
        };
    };

    const Wf = CameraExifWorkflow(FakeDrvCamera, FakeOs);
    var cam = CameraApp.init();
    var pipe = FakeDrvCamera.CameraCapturePipeline{};
    var fs = FakeOs.FsService{};

    try Wf.openSession(&cam, &pipe);
    try std.testing.expect(pipe.is_open);

    var dummy_buf: [64]u8 = @splat(0);
    const pv = try Wf.runPreviewTick(&cam, &pipe, 64, 48, &dummy_buf, &dummy_buf, null, &dummy_buf, 16, true);
    try std.testing.expectEqual(@as(u16, 32), pv.preview_width);
    try std.testing.expectEqual(@as(u32, 1), cam.sensor_ctrl.preview_frames_rendered);

    const vcm_code = try Wf.runTapToFocus(&cam, &pipe, .{ .vcm_target = 524 }, false, 16);
    try std.testing.expectEqual(@as(u16, 524), vcm_code);
    try std.testing.expectEqual(sensor_mod.AfState.locked, cam.sensor_ctrl.af_state);

    // USB-MSC lock blocks capture BEFORE touching sensor hardware.
    fs.usb_msc_locked = true;
    var jpeg_out: [32]u8 = @splat(0);
    var thumb_out: [16]u8 = @splat(0);
    var bufs = FakeDrvCamera.burst_pipeline.CaptureBuffers{ .out_jpeg = &jpeg_out, .out_thumb_jpeg = &thumb_out };
    try std.testing.expectError(
        error.PermissionDenied,
        Wf.captureExifPhoto(&cam, &pipe, &fs, .{ .bayer_width = 64, .bayer_height = 48 }, &bufs, 1700000000),
    );
    try std.testing.expectEqual(@as(u32, 0), pipe.shutdown_count);

    // Unlock SD -> full EXIF capture succeeds and commits to gallery.
    fs.usb_msc_locked = false;
    const cap = try Wf.captureExifPhoto(&cam, &pipe, &fs, .{ .bayer_width = 64, .bayer_height = 48 }, &bufs, 1700000001);
    try std.testing.expect(cap.exif_verified);
    try std.testing.expectEqual(@as(u16, 6), cap.orientation_tag);
    try std.testing.expectEqualStrings("/DCIM/RA8CAM/IMG_0001.JPG", cap.savedPath());
    try std.testing.expectEqual(@as(usize, 1), cam.gal.count);
    try std.testing.expectEqual(@as(u32, 1), cap.pipeline_shutdowns);

    Wf.closeSession(&cam, &pipe);
    try std.testing.expect(!cam.active);
    try std.testing.expectEqual(@as(u32, 2), pipe.shutdown_count);
}

test "CameraExifWorkflow fault injection: mapFlashMode, thermal open block, OOB jpeg_len, corrupt EXIF, and AF failure rollback" {
    const FaultCam = struct {
        pub const exif = struct {
            pub const Orientation = enum(u16) { normal = 1, rot180 = 3, rot90_cw = 6, rot270_cw = 8 };
            pub const ExifMetadata = struct {
                orientation: Orientation = .normal,
                exposure_us: u32 = 1000,
                iso: u16 = 100,
                af_vcm_code: u16 = 512,
            };
            pub fn extractFromJpeg(bytes: []const u8) !ExifMetadata {
                if (bytes.len < 4 or bytes[0] != 0xFF or bytes[1] != 0xD8) return error.InvalidJpeg;
                return .{};
            }
        };
        pub const burst_pipeline = struct {
            pub const FlashMode = enum(u8) { off, auto, force_on };
            pub const FocusProbe = struct { vcm_target: u16 = 512 };
            pub const PreviewResult = struct { preview_width: u16, preview_height: u16 };
            pub const CaptureRequest = struct { bayer_width: u16, bayer_height: u16 };
            pub const CaptureBuffers = struct { out_jpeg: []u8, out_thumb_jpeg: []u8 };
            pub const CaptureResult = struct {
                jpeg_len: usize,
                thumb_jpeg_len: usize,
                flash_fired: bool,
                effective_flash_ma: u16,
                locked_vcm_code: u16,
                exposure_us: u32,
                iso: u16,
            };
        };
        pub const CameraCapturePipeline = struct {
            is_open: bool = false,
            fail_af: bool = false,
            bogus_len: bool = false,
            corrupt_jpeg: bool = false,
            shutdown_count: u32 = 0,
            pub fn open(self: *CameraCapturePipeline) !void {
                self.is_open = true;
            }
            pub fn previewFrame(_: *CameraCapturePipeline, w: u16, h: u16, _: []u8, _: []u8, _: ?[]u8, _: []u8, _: usize, _: bool) !burst_pipeline.PreviewResult {
                return .{ .preview_width = w, .preview_height = h };
            }
            pub fn tapToFocus(self: *CameraCapturePipeline, probe: burst_pipeline.FocusProbe, _: bool, _: u16) !u16 {
                if (self.fail_af) return error.AfTimeout;
                return probe.vcm_target;
            }
            pub fn capturePhoto(self: *CameraCapturePipeline, _: burst_pipeline.CaptureRequest, bufs: *burst_pipeline.CaptureBuffers) !burst_pipeline.CaptureResult {
                if (self.bogus_len) {
                    return .{ .jpeg_len = bufs.out_jpeg.len + 10, .thumb_jpeg_len = 0, .flash_fired = false, .effective_flash_ma = 0, .locked_vcm_code = 512, .exposure_us = 1000, .iso = 100 };
                }
                if (self.corrupt_jpeg) {
                    @memset(bufs.out_jpeg, 0);
                }
                return .{ .jpeg_len = 4, .thumb_jpeg_len = 0, .flash_fired = false, .effective_flash_ma = 0, .locked_vcm_code = 512, .exposure_us = 1000, .iso = 100 };
            }
            pub fn safeShutdown(self: *CameraCapturePipeline) void {
                self.is_open = false;
                self.shutdown_count += 1;
            }
        };
    };
    const FaultOs = struct {
        pub const OpenMode = enum(u8) { read, write, create, delete };
        pub const CallerPrincipal = union(enum) { first_party_app: []const u8 };
        pub const ResolvedPath = struct {
            pub fn path(_: *const @This()) []const u8 {
                return "/DCIM/RA8CAM/IMG_0001.JPG";
            }
        };
        pub const FsService = struct {
            pub fn resolve(_: *FsService, _: CallerPrincipal, _: []const u8, _: OpenMode) !ResolvedPath {
                return .{};
            }
        };
    };

    const Wf = CameraExifWorkflow(FaultCam, FaultOs);
    // mapFlashMode compiles & maps all 4 FlashMode variants including .on_strobe!
    try std.testing.expectEqual(FaultCam.burst_pipeline.FlashMode.off, Wf.mapFlashMode(.off));
    try std.testing.expectEqual(FaultCam.burst_pipeline.FlashMode.auto, Wf.mapFlashMode(.auto));
    try std.testing.expectEqual(FaultCam.burst_pipeline.FlashMode.force_on, Wf.mapFlashMode(.on_strobe));
    try std.testing.expectEqual(FaultCam.burst_pipeline.FlashMode.force_on, Wf.mapFlashMode(.torch));
    try std.testing.expectEqual(FaultCam.exif.Orientation.rot270_cw, Wf.mapOrientation(270));

    // Thermal critical blocks openSession before touching hardware pipe.
    var cam = CameraApp.init();
    var pipe = FaultCam.CameraCapturePipeline{};
    var fs = FaultOs.FsService{};
    cam.handleAction(.{ .update_thermal = .critical });
    try std.testing.expectError(error.ThermalCritical, Wf.openSession(&cam, &pipe));
    try std.testing.expect(!pipe.is_open);

    // Recover thermal, open, test preview_frames_rendered saturation and AF failure rollback.
    cam.handleAction(.{ .update_thermal = .normal });
    try Wf.openSession(&cam, &pipe);
    cam.sensor_ctrl.preview_frames_rendered = std.math.maxInt(u32);
    var dummy: [16]u8 = @splat(0);
    _ = try Wf.runPreviewTick(&cam, &pipe, 16, 16, &dummy, &dummy, null, &dummy, 8, false);
    try std.testing.expectEqual(std.math.maxInt(u32), cam.sensor_ctrl.preview_frames_rendered);

    pipe.fail_af = true;
    try std.testing.expectError(error.AfTimeout, Wf.runTapToFocus(&cam, &pipe, .{}, false, 8));
    try std.testing.expectEqual(sensor_mod.AfState.failed, cam.sensor_ctrl.af_state);
    try std.testing.expectEqual(sensor_mod.SensorState.previewing, cam.sensor_ctrl.state);

    // StorageFull fails before touching hardware capturePhoto; OOB jpeg_len & corrupt EXIF trigger safeShutdown.
    var jpeg_buf: [16]u8 = @splat(0);
    var thumb_buf: [8]u8 = @splat(0);
    var bufs = FaultCam.burst_pipeline.CaptureBuffers{ .out_jpeg = &jpeg_buf, .out_thumb_jpeg = &thumb_buf };
    cam.gal.storage.free_kb = 100;
    try std.testing.expectError(error.StorageFull, Wf.captureExifPhoto(&cam, &pipe, &fs, .{ .bayer_width = 16, .bayer_height = 16 }, &bufs, 1));
    try std.testing.expect(cam.sensor_ctrl.rails.isFullyActive());

    cam.gal.storage.free_kb = 512_000;
    pipe.bogus_len = true;
    try std.testing.expectError(WorkflowError.ExifVerificationFailed, Wf.captureExifPhoto(&cam, &pipe, &fs, .{ .bayer_width = 16, .bayer_height = 16 }, &bufs, 2));
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());

    try Wf.openSession(&cam, &pipe);
    pipe.bogus_len = false;
    pipe.corrupt_jpeg = true;
    try std.testing.expectError(WorkflowError.ExifVerificationFailed, Wf.captureExifPhoto(&cam, &pipe, &fs, .{ .bayer_width = 16, .bayer_height = 16 }, &bufs, 3));
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());
}
