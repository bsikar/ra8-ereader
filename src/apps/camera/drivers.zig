//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Typed `fw_drv_camera` (`Imx708`, `Dw9807`, `AfController`) and
//! `fw_drv_power` (`tmp1075.ThermalTier`) hardware bridge for the first-party
//! rear Camera app. Zero mocks in production code.

const std = @import("std");
const cam_app = @import("app.zig");
const cam_sensor = @import("sensor.zig");

/// Typed adapter binding `CameraApp` directly to `fw_drv_camera`.
pub fn CameraHardwareBridge(comptime CamDrv: type) type {
    return struct {
        pub fn mapMode(res: cam_sensor.CaptureResolution) CamDrv.imx708.Mode {
            return switch (res) {
                .binned_1536x864 => .binned_1536x864,
                .hd_2304x1296 => .binned_2304x1296,
                .full_4608x2592 => .full_4608x2592,
            };
        }

        /// Executes strict power-up bringup against real `Imx708` + `Dw9807` drivers.
        pub fn bringUp(
            app: *cam_app.CameraApp,
            sensor: *CamDrv.Imx708,
            vcm: *CamDrv.Dw9807,
        ) !u16 {
            try app.sensor_ctrl.powerUp();
            errdefer app.sensor_ctrl.safeShutdown();

            try sensor.powerOn();
            errdefer sensor.powerOff() catch {};

            const chip_id = try sensor.verifyChipId();
            try sensor.configureMode(mapMode(app.sensor_ctrl.resolution));
            try sensor.startStreaming();
            errdefer sensor.stopStreaming() catch {};
            try vcm.wake(.{ .sac_mode = .sac3, .ring_enable = true });
            return chip_id;
        }

        /// Guarantees strict reverse-order shutdown across `Imx708` + `Dw9807` + app state.
        pub fn shutDown(
            app: *cam_app.CameraApp,
            sensor: *CamDrv.Imx708,
            vcm: *CamDrv.Dw9807,
        ) void {
            sensor.stopStreaming() catch {};
            vcm.powerDown() catch {};
            sensor.powerOff() catch {};
            app.sensor_ctrl.safeShutdown();
        }

        /// Starts a single-shot AF sweep on `fw_drv_camera.AfController`.
        pub fn startAutofocus(
            app: *cam_app.CameraApp,
            af: *CamDrv.AfController,
            x_pct: u8,
            y_pct: u8,
            scene_luma: u8,
        ) !bool {
            if (!app.sensor_ctrl.triggerAutofocus(x_pct, y_pct)) return false;
            errdefer app.sensor_ctrl.completeAutofocus(false, 0, app.sensor_ctrl.vcm_dac_code);
            try af.startSingleShot(scene_luma);
            return true;
        }

        /// Steps `fw_drv_camera.AfController` and mirrors lock/fail state + DAC code to `CameraApp`.
        pub fn stepAutofocus(
            app: *cam_app.CameraApp,
            af: *CamDrv.AfController,
            vcm: *const CamDrv.Dw9807,
            metric: CamDrv.af_controller.FrameMetric,
        ) !CamDrv.af_controller.State {
            const st = try af.step(metric);
            if (st == .locked or st == .failed) {
                const pos: u16 = vcm.readPosition() catch 512;
                app.handleAction(.{ .af_complete = .{
                    .locked = (st == .locked),
                    .score = @intCast(@min(metric.contrast_score, 65535)),
                    .dac_code = @intCast(@min(pos, cam_sensor.dw9807_max_dac)),
                } });
            }
            return st;
        }
    };
}

/// Maps `fw_drv_power.tmp1075.ThermalTier` into `CameraApp`'s flash/camera thermal guard.
pub fn ThermalBridge(comptime PowerDrv: type) type {
    return struct {
        pub fn applyThermal(app: *cam_app.CameraApp, tier: PowerDrv.tmp1075.ThermalTier) void {
            const mapped: cam_sensor.ThermalStatus = switch (tier) {
                .normal => .normal,
                .warm_throttle => .warm,
                .hot_disable_desktop_amp => .hot,
                .critical_shutdown => .critical,
            };
            app.handleAction(.{ .update_thermal = mapped });
        }
    };
}

const StubCamDrv = struct {
    pub const imx708 = struct {
        pub const Mode = enum(u8) { full_4608x2592, binned_2304x1296, binned_1536x864, hdr_2304x1296 };
    };
    pub const dw9807 = struct {
        pub const SacMode = enum(u8) { direct, sac2, sac3, sac4 };
        pub const SacConfig = struct { sac_mode: SacMode = .sac3, ring_enable: bool = true };
    };
    pub const af_controller = struct {
        pub const State = enum(u8) { idle, scanning, locked, failed };
        pub const FrameMetric = struct { contrast_score: u32 = 0 };
    };
    pub const Imx708 = struct {
        powered: bool = false,
        streaming: bool = false,
        mode: imx708.Mode = .binned_2304x1296,
        pub fn powerOn(self: *Imx708) !void {
            self.powered = true;
        }
        pub fn powerOff(self: *Imx708) !void {
            self.powered = false;
            self.streaming = false;
        }
        pub fn verifyChipId(_: *const Imx708) !u16 {
            return 0x0708;
        }
        pub fn configureMode(self: *Imx708, m: imx708.Mode) !void {
            self.mode = m;
        }
        pub fn startStreaming(self: *Imx708) !void {
            self.streaming = true;
        }
        pub fn stopStreaming(self: *Imx708) !void {
            self.streaming = false;
        }
    };
    pub const Dw9807 = struct {
        awake: bool = false,
        pos: u16 = 512,
        pub fn wake(self: *Dw9807, _: dw9807.SacConfig) !void {
            self.awake = true;
        }
        pub fn powerDown(self: *Dw9807) !void {
            self.awake = false;
            self.pos = 0;
        }
        pub fn readPosition(self: *const Dw9807) !u16 {
            return self.pos;
        }
    };
    pub const AfController = struct {
        state: af_controller.State = .idle,
        pub fn startSingleShot(self: *AfController, _: u8) !void {
            self.state = .scanning;
        }
        pub fn step(self: *AfController, _: af_controller.FrameMetric) !af_controller.State {
            self.state = .locked;
            return .locked;
        }
    };
};

test "camera hardware bridge sequences bringUp, autofocus lock, and safe shutDown" {
    var cam = cam_app.CameraApp.init();
    var sensor = StubCamDrv.Imx708{};
    var vcm = StubCamDrv.Dw9807{ .pos = 680 };
    var af = StubCamDrv.AfController{};
    const Bridge = CameraHardwareBridge(StubCamDrv);

    const id = try Bridge.bringUp(&cam, &sensor, &vcm);
    try std.testing.expectEqual(@as(u16, 0x0708), id);
    try std.testing.expect(sensor.streaming);
    try std.testing.expect(vcm.awake);
    try std.testing.expect(cam.sensor_ctrl.rails.isFullyActive());

    try std.testing.expect(try Bridge.startAutofocus(&cam, &af, 50, 50, 80));
    const st = try Bridge.stepAutofocus(&cam, &af, &vcm, .{ .contrast_score = 920 });
    try std.testing.expectEqual(StubCamDrv.af_controller.State.locked, st);
    try std.testing.expectEqual(@as(u10, 680), cam.sensor_ctrl.vcm_dac_code);

    Bridge.shutDown(&cam, &sensor, &vcm);
    try std.testing.expect(!sensor.powered);
    try std.testing.expect(!vcm.awake);
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());
}

test "camera hardware bridge fault injection: vcm wake rollback stops streaming and AF start error restores preview" {
    const FaultDrv = struct {
        pub const imx708 = struct {
            pub const Mode = enum(u8) { full_4608x2592, binned_2304x1296, binned_1536x864 };
        };
        pub const dw9807 = struct {
            pub const SacMode = enum(u8) { direct, sac2, sac3, sac4 };
            pub const SacConfig = struct { sac_mode: SacMode = .sac3, ring_enable: bool = true };
        };
        pub const af_controller = struct {
            pub const State = enum(u8) { idle, scanning, locked, failed };
            pub const FrameMetric = struct { contrast_score: u32 = 0 };
        };
        pub const Imx708 = struct {
            powered: bool = false,
            streaming: bool = false,
            stop_calls: u32 = 0,
            power_off_calls: u32 = 0,
            pub fn powerOn(self: *Imx708) !void {
                self.powered = true;
            }
            pub fn powerOff(self: *Imx708) !void {
                self.powered = false;
                self.power_off_calls += 1;
            }
            pub fn verifyChipId(_: *const Imx708) !u16 {
                return 0x0708;
            }
            pub fn configureMode(_: *Imx708, _: imx708.Mode) !void {}
            pub fn startStreaming(self: *Imx708) !void {
                self.streaming = true;
            }
            pub fn stopStreaming(self: *Imx708) !void {
                self.streaming = false;
                self.stop_calls += 1;
            }
        };
        pub const Dw9807 = struct {
            fail_wake: bool = true,
            pub fn wake(self: *Dw9807, _: dw9807.SacConfig) !void {
                if (self.fail_wake) return error.I2cNack;
            }
            pub fn powerDown(_: *Dw9807) !void {}
            pub fn readPosition(_: *const Dw9807) !u16 {
                return 512;
            }
        };
        pub const AfController = struct {
            pub fn startSingleShot(_: *AfController, _: u8) !void {
                return error.VcmBusy;
            }
            pub fn step(_: *AfController, _: af_controller.FrameMetric) !af_controller.State {
                return .failed;
            }
        };
    };

    var cam = cam_app.CameraApp.init();
    var sensor = FaultDrv.Imx708{};
    var vcm = FaultDrv.Dw9807{ .fail_wake = true };
    const Bridge = CameraHardwareBridge(FaultDrv);

    // VCM wake error must stopStreaming, powerOff sensor, and safeShutdown rails.
    try std.testing.expectError(error.I2cNack, Bridge.bringUp(&cam, &sensor, &vcm));
    try std.testing.expectEqual(@as(u32, 1), sensor.stop_calls);
    try std.testing.expectEqual(@as(u32, 1), sensor.power_off_calls);
    try std.testing.expect(!sensor.streaming);
    try std.testing.expect(!sensor.powered);
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());

    // Bring up cleanly, then fail AF start -> sensor_ctrl must roll back to previewing (not stuck focusing).
    vcm.fail_wake = false;
    _ = try Bridge.bringUp(&cam, &sensor, &vcm);
    var af = FaultDrv.AfController{};
    try std.testing.expectError(error.VcmBusy, Bridge.startAutofocus(&cam, &af, 50, 50, 80));
    try std.testing.expectEqual(cam_sensor.SensorState.previewing, cam.sensor_ctrl.state);
    try std.testing.expectEqual(cam_sensor.AfState.failed, cam.sensor_ctrl.af_state);
}
