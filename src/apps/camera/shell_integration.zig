//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Phase 6 shell integration for the first-party rear Camera app:
//! wires two-stage `fw_os.input_buttons` shutter chords (`shutter_half`
//! `camera_af_lock` / `camera_af_release` + `shutter_full` capture) directly
//! into `CameraCapturePipeline` (`fw_drv_camera`) and logs capture, AF, and
//! thermal events into `fw_os_diagnostics.FlightRecorder`.

const std = @import("std");
const app_mod = @import("app.zig");
const workflow = @import("workflow.zig");

pub const CameraApp = app_mod.CameraApp;

pub const ShutterChordOutcome = struct {
    actions_processed: u16 = 0,
    af_lock_triggered: bool = false,
    af_locked: bool = false,
    af_released: bool = false,
    af_vcm_code: u16 = 0,
    capture_triggered: bool = false,
    capture_succeeded: bool = false,
    jpeg_len: usize = 0,
    events_logged: u8 = 0,
};

/// Comptime-generic bridge wiring `fw_os.input_buttons`, `fw_drv_camera` P3
/// `CameraCapturePipeline`, `fw_os.FsService`, and `fw_os_diagnostics.FlightRecorder`.
pub fn CameraShellBridge(
    comptime Os: type,
    comptime DrvCamera: type,
    comptime Diagnostics: type,
) type {
    const ExifWf = workflow.CameraExifWorkflow(DrvCamera, Os);

    return struct {
        /// Advance `ButtonInputProcessor` and handle two-stage shutter chords:
        /// - `camera_af_lock` (`shutter_half` down): runs `tapToFocus` on `DW9807`
        /// - `camera_af_release` (`shutter_half` released): clears AF lock
        /// - `button.shutter` (`shutter_full` down): executes FsService-gated EXIF capture
        /// Every transition logs a structured event into `FlightRecorder`.
        pub fn processShutterChords(
            comptime cap: usize,
            cam: *CameraApp,
            proc: *Os.ButtonInputProcessor,
            pipe: *DrvCamera.CameraCapturePipeline,
            fs: *Os.FsService,
            rec: *Diagnostics.FlightRecorder(cap),
            raw_mask: u16,
            dt_ms: u32,
            now_ms: u64,
            timestamp_s: u64,
            probe: DrvCamera.burst_pipeline.FocusProbe,
            capture_req: DrvCamera.burst_pipeline.CaptureRequest,
            capture_bufs: *DrvCamera.burst_pipeline.CaptureBuffers,
            low_light: bool,
        ) ShutterChordOutcome {
            _ = proc.update(raw_mask, dt_ms);
            var out = ShutterChordOutcome{};

            while (proc.popAction()) |act| {
                out.actions_processed +|= 1;
                switch (act) {
                    .chord => |c| switch (c) {
                        .camera_af_lock => {
                            out.af_lock_triggered = true;
                            if (ExifWf.runTapToFocus(cam, pipe, probe, low_light, 16)) |code| {
                                out.af_locked = true;
                                out.af_vcm_code = code;
                                _ = rec.record(now_ms, .sensor, .info, 0x01, @intCast(code), "cam_af_lock");
                                out.events_logged +|= 1;
                            } else |_| {
                                out.af_locked = false;
                                _ = rec.record(now_ms, .sensor, .warn, 0x02, 0, "cam_af_fail");
                                out.events_logged +|= 1;
                            }
                        },
                        .camera_af_release => {
                            out.af_released = true;
                            cam.sensor_ctrl.af_state = .idle;
                            _ = rec.record(now_ms, .sensor, .info, 0x03, 0, "cam_af_release");
                            out.events_logged +|= 1;
                        },
                        else => {},
                    },
                    .button => |be| {
                        if (be.pressed and be.button == .shutter) {
                            out.capture_triggered = true;
                            if (ExifWf.captureExifPhoto(cam, pipe, fs, capture_req, capture_bufs, timestamp_s)) |res| {
                                out.capture_succeeded = true;
                                out.jpeg_len = res.jpeg_len;
                                _ = rec.record(
                                    now_ms,
                                    .sensor,
                                    .info,
                                    0x10,
                                    @intCast(@min(res.jpeg_len, std.math.maxInt(i32))),
                                    "cam_capture_ok",
                                );
                                out.events_logged +|= 1;
                            } else |_| {
                                out.capture_succeeded = false;
                                _ = rec.record(now_ms, .sensor, .fault, 0x11, 0, "cam_capture_err");
                                out.events_logged +|= 1;
                            }
                        }
                    },
                    .button_repeat => {},
                }
            }
            return out;
        }

        /// Log rear camera thermal state (`IMX708` / `TPS61052` flash rail) into `FlightRecorder`.
        pub fn logThermalStatus(
            comptime cap: usize,
            rec: *Diagnostics.FlightRecorder(cap),
            cam: *const CameraApp,
            now_ms: u64,
            temp_mc: i32,
        ) Diagnostics.flight_recorder.RecordOutcome {
            const sev: Diagnostics.Severity = switch (cam.sensor_ctrl.thermal) {
                .normal => .info,
                .warm => .warn,
                .hot => .fault,
                .critical => .critical,
            };
            const tag: []const u8 = switch (cam.sensor_ctrl.thermal) {
                .normal => "cam_therm_ok",
                .warm => "cam_flash_lock",
                .hot => "cam_therm_hot",
                .critical => "cam_therm_shut",
            };
            return rec.record(now_ms, .thermal, sev, @backingInt(cam.sensor_ctrl.thermal), temp_mc, tag);
        }
    };
}

test "CameraShellBridge: two-stage shutter_half AF lock/release + shutter_full capture + FlightRecorder" {
    const FakeOs = struct {
        pub const Button = enum(u8) { page_next, page_prev, volume_up, volume_down, home, back, power, play_pause, shutter };
        pub const ButtonEvent = struct { button: Button, pressed: bool, long_press: bool = false };
        pub const SystemChord = enum(u8) { screenshot, camera_af_lock, camera_af_release, power_short_sleep, power_long_shutdown, force_reset, page_both_refresh };
        pub const InputAction = union(enum) { button: ButtonEvent, button_repeat: Button, chord: SystemChord };
        pub const ButtonInputProcessor = struct {
            queue: [4]InputAction = undefined,
            head: usize = 0,
            tail: usize = 0,
            pub fn update(self: *ButtonInputProcessor, raw_mask: u16, _: u32) usize {
                self.head = 0;
                self.tail = 0;
                if ((raw_mask & 0x01) != 0) {
                    self.queue[self.tail] = .{ .chord = .camera_af_lock };
                    self.tail += 1;
                }
                if ((raw_mask & 0x02) != 0) {
                    self.queue[self.tail] = .{ .button = .{ .button = .shutter, .pressed = true } };
                    self.tail += 1;
                }
                if ((raw_mask & 0x04) != 0) {
                    self.queue[self.tail] = .{ .chord = .camera_af_release };
                    self.tail += 1;
                }
                return self.tail;
            }
            pub fn popAction(self: *ButtonInputProcessor) ?InputAction {
                if (self.head >= self.tail) return null;
                const v = self.queue[self.head];
                self.head += 1;
                return v;
            }
        };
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
            pub fn resolve(self: *FsService, _: CallerPrincipal, raw: []const u8, _: OpenMode) !ResolvedPath {
                if (!self.sd_mounted) return error.MediaNotMounted;
                var r = ResolvedPath{ .len = @intCast(raw.len) };
                @memcpy(r.buf[0..raw.len], raw);
                return r;
            }
        };
    };

    const FakeDrvCamera = struct {
        pub const exif = struct {
            pub const Orientation = enum(u16) { normal = 1, rot180 = 3, rot90_cw = 6, rot270_cw = 8 };
            pub const ExifMetadata = struct { orientation: Orientation = .normal, exposure_us: u32 = 5000, iso: u16 = 100, af_vcm_code: u16 = 480 };
            pub fn extractFromJpeg(bytes: []const u8) !ExifMetadata {
                if (bytes.len < 2 or bytes[0] != 0xFF) return error.InvalidJpeg;
                return .{};
            }
        };
        pub const burst_pipeline = struct {
            pub const FlashMode = enum(u8) { off, auto, force_on };
            pub const FocusProbe = struct { target: u16 = 480 };
            pub const PreviewResult = struct { preview_width: u16, preview_height: u16 };
            pub const CaptureRequest = struct { bayer_width: u16 = 64, bayer_height: u16 = 48 };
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
            is_open: bool = true,
            shutdown_count: u32 = 0,
            pub fn open(self: *CameraCapturePipeline) !void {
                self.is_open = true;
            }
            pub fn tapToFocus(_: *CameraCapturePipeline, p: burst_pipeline.FocusProbe, _: bool, _: u16) !u16 {
                return p.target;
            }
            pub fn capturePhoto(self: *CameraCapturePipeline, _: burst_pipeline.CaptureRequest, b: *burst_pipeline.CaptureBuffers) !burst_pipeline.CaptureResult {
                b.out_jpeg[0] = 0xFF;
                b.out_jpeg[1] = 0xD8;
                self.safeShutdown();
                return .{ .jpeg_len = 2, .thumb_jpeg_len = 0, .flash_fired = false, .effective_flash_ma = 0, .locked_vcm_code = 480, .exposure_us = 5000, .iso = 100 };
            }
            pub fn safeShutdown(self: *CameraCapturePipeline) void {
                self.is_open = false;
                self.shutdown_count += 1;
            }
        };
    };

    const FakeDiagnostics = struct {
        pub const EventDomain = enum(u8) { power, thermal, audio_fault, epd_refresh, sensor, wifi, system };
        pub const Severity = enum(u8) { info, warn, fault, critical };
        pub const flight_recorder = struct {
            pub const RecordOutcome = enum(u8) { recorded, coalesced, storm_dropped };
        };
        pub fn FlightRecorder(comptime _: usize) type {
            return struct {
                count: usize = 0,
                last_domain: EventDomain = .system,
                last_severity: Severity = .info,
                pub fn record(self: *@This(), _: u64, d: EventDomain, sev: Severity, _: u16, _: i32, _: []const u8) flight_recorder.RecordOutcome {
                    self.count += 1;
                    self.last_domain = d;
                    self.last_severity = sev;
                    return .recorded;
                }
            };
        }
    };

    const Bridge = CameraShellBridge(FakeOs, FakeDrvCamera, FakeDiagnostics);
    var cam = CameraApp.init();
    cam.onEnter();
    var proc = FakeOs.ButtonInputProcessor{};
    var pipe = FakeDrvCamera.CameraCapturePipeline{};
    var fs = FakeOs.FsService{};
    var rec = FakeDiagnostics.FlightRecorder(16){};
    var jpeg: [16]u8 = @splat(0);
    var thumb: [8]u8 = @splat(0);
    var bufs = FakeDrvCamera.burst_pipeline.CaptureBuffers{ .out_jpeg = &jpeg, .out_thumb_jpeg = &thumb };

    // Half-press locks AF -> full-press captures photo -> release clears AF.
    const o1 = Bridge.processShutterChords(16, &cam, &proc, &pipe, &fs, &rec, 0x03, 20, 1000, 1700000200, .{}, .{}, &bufs, false);
    try std.testing.expect(o1.af_lock_triggered);
    try std.testing.expect(o1.af_locked);
    try std.testing.expectEqual(@as(u16, 480), o1.af_vcm_code);
    try std.testing.expect(o1.capture_triggered);
    try std.testing.expect(o1.capture_succeeded);
    try std.testing.expectEqual(@as(u8, 2), o1.events_logged);

    const o2 = Bridge.processShutterChords(16, &cam, &proc, &pipe, &fs, &rec, 0x04, 20, 1100, 1700000201, .{}, .{}, &bufs, false);
    try std.testing.expect(o2.af_released);
    try std.testing.expectEqual(@import("sensor.zig").AfState.idle, cam.sensor_ctrl.af_state);

    cam.handleAction(.{ .update_thermal = .warm });
    _ = Bridge.logThermalStatus(16, &rec, &cam, 1200, 52_000);
    try std.testing.expectEqual(FakeDiagnostics.EventDomain.thermal, rec.last_domain);
    try std.testing.expectEqual(FakeDiagnostics.Severity.warn, rec.last_severity);
    try std.testing.expectEqual(@as(usize, 4), rec.count);
}
