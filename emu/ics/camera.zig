//! Rear Camera Subsystem Virtual Stubs (`IIC1_CAM` & `I2C_PWR`):
//! - `Ov5640` (`0x3C`): OV5640 SCCB/I2C camera stub (chip ID `0x5640`).
//! - `Imx708` (`0x1A`): Rev 1.1 Raspberry Pi Camera Module 3 (Sony IMX708)
//!   CSI-2 sensor stub (chip ID `0x0708`, standby/streaming, exposure/gain,
//!   deterministic grayscale checkerboard/gradient frame synthesis, and
//!   calibrated AF sharpness scoring peaking at `optimal_vcm_code`).
//! - `Dw9807` (`0x0C`): Rev 1.1 DW9807 10-bit VCM autofocus actuator stub.
//! - `Tps61052` (`0x33`): Rev 1.1 TPS61052 rear flash/torch LED driver stub.
const std = @import("std");
const i2c = @import("i2c_bus.zig");
const pca9306 = @import("pca9306.zig");

pub const ov5640_address: u7 = 0x3C;
pub const imx708_address: u7 = 0x1A;
pub const dw9807_address: u7 = 0x0C;
pub const tps61052_address: u7 = 0x33;

pub const PatternMode = enum(u8) {
    checkerboard = 0,
    gradient = 1,
};

/// Deterministic unimodal AF contrast/sharpness score peaking at
/// `optimal_code` (0..1023), allowing tap-to-focus sweeps to converge cleanly.
pub fn computeAfSharpness(vcm_code: u10, optimal_code: u10) u32 {
    const diff: u32 = if (vcm_code >= optimal_code)
        @as(u32, vcm_code - optimal_code)
    else
        @as(u32, optimal_code - vcm_code);
    const denom: u32 = 1024 + diff * diff;
    return (100_000 * 1024) / denom;
}

/// Synthesize a deterministic 8-bit grayscale test pattern whose contrast
/// scales with AF focus accuracy (`vcm_code` vs `optimal_code`).
pub fn renderGray8TestPattern(
    dst: []u8,
    width: u16,
    height: u16,
    pattern: PatternMode,
    vcm_code: u10,
    optimal_code: u10,
    frame_idx: u32,
) usize {
    const total = @min(dst.len, @as(usize, width) * @as(usize, height));
    const sharpness = computeAfSharpness(vcm_code, optimal_code); // ~100..100000
    const contrast_scale: u32 = @min(100, @max(12, sharpness / 1000));
    var idx: usize = 0;
    var y: u16 = 0;
    while (y < height and idx < total) : (y += 1) {
        var x: u16 = 0;
        while (x < width and idx < total) : (x += 1) {
            const raw: u32 = switch (pattern) {
                .checkerboard => blk: {
                    const tile = ((x >> 3) ^ (y >> 3)) & 1;
                    break :blk if (tile == 0) 240 else 16;
                },
                .gradient => ((@as(u32, x) * 255) / @max(@as(u32, width -| 1), 1)) ^ ((frame_idx & 0x03) << 1),
            };
            // Blend toward mid-gray (128) when out of focus; crisp full contrast at peak focus
            const centered: i32 = @as(i32, @intCast(raw)) - 128;
            const scaled: i32 = 128 + @divTrunc(centered * @as(i32, @intCast(contrast_scale)), 100);
            dst[idx] = @intCast(std.math.clamp(scaled, 0, 255));
            idx += 1;
        }
    }
    return idx;
}

pub const Ov5640 = struct {
    pub const address: u7 = ov5640_address;
    pub const chip_id_h: u16 = 0x300A;
    pub const chip_id_l: u16 = 0x300B;
    pub const sys_ctrl0: u16 = 0x3008;
    pub const format_ctrl00: u16 = 0x4300;
    pub const pre_isp_test: u16 = 0x503D;

    cam_pwr_en: bool = true,
    isolator: ?*pca9306.Pca9306 = null,
    reg_ptr: u16 = 0,
    reg_sys_ctrl0: u8 = 0x42,
    reg_format: u8 = 0x61,
    reg_test_pattern: u8 = 0x00,
    width: u16 = 640,
    height: u16 = 480,
    frame_counter: u32 = 0,

    pub fn setPower(self: *Ov5640, cam_pwr_en: bool) void {
        self.cam_pwr_en = cam_pwr_en;
    }

    pub fn attachIsolator(self: *Ov5640, iso: *pca9306.Pca9306) void {
        self.isolator = iso;
    }

    pub fn i2cAck(self: *const Ov5640) bool {
        if (self.isolator) |iso| {
            return iso.checkAccess(address) and self.cam_pwr_en;
        }
        return self.cam_pwr_en;
    }

    pub fn isStreaming(self: *const Ov5640) bool {
        return self.cam_pwr_en and ((self.reg_sys_ctrl0 & 0x40) == 0);
    }

    pub fn i2cWrite(self: *Ov5640, data: []const u8) i2c.I2cError!void {
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) return error.BusIsolated;
        }
        if (!self.cam_pwr_en) return error.BusIsolated;
        if (data.len < 2) return error.InvalidLength;
        const base_reg: u16 = (@as(u16, data[0]) << 8) | @as(u16, data[1]);
        self.reg_ptr = base_reg;
        for (data[2..], 0..) |byte, idx| {
            self.writeReg(base_reg +% @as(u16, @truncate(idx)), byte);
        }
    }

    pub fn i2cRead(self: *Ov5640, out: []u8) i2c.I2cError!usize {
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) return error.BusIsolated;
        }
        if (!self.cam_pwr_en) return error.BusIsolated;
        for (out, 0..) |*slot, idx| {
            slot.* = self.readReg(self.reg_ptr +% @as(u16, @truncate(idx)));
        }
        return out.len;
    }

    fn writeReg(self: *Ov5640, addr: u16, val: u8) void {
        switch (addr) {
            sys_ctrl0 => {
                if ((val & 0x80) != 0) {
                    const pwr = self.cam_pwr_en;
                    const iso = self.isolator;
                    self.* = .{ .cam_pwr_en = pwr, .isolator = iso };
                    return;
                }
                self.reg_sys_ctrl0 = val;
            },
            format_ctrl00 => self.reg_format = val,
            pre_isp_test => self.reg_test_pattern = val,
            0x3808 => self.width = (@as(u16, val & 0x0F) << 8) | (self.width & 0xFF),
            0x3809 => self.width = (self.width & 0x0F00) | @as(u16, val),
            0x380A => self.height = (@as(u16, val & 0x0F) << 8) | (self.height & 0xFF),
            0x380B => self.height = (self.height & 0x0F00) | @as(u16, val),
            else => {},
        }
    }

    fn readReg(self: *const Ov5640, addr: u16) u8 {
        return switch (addr) {
            chip_id_h => 0x56,
            chip_id_l => 0x40,
            sys_ctrl0 => self.reg_sys_ctrl0,
            format_ctrl00 => self.reg_format,
            pre_isp_test => self.reg_test_pattern,
            0x3808 => @truncate(self.width >> 8),
            0x3809 => @truncate(self.width & 0xFF),
            0x380A => @truncate(self.height >> 8),
            0x380B => @truncate(self.height & 0xFF),
            else => 0x00,
        };
    }

    pub fn fillTestPatternRow(self: *Ov5640, row_index: u16, dst: []u8) usize {
        for (dst, 0..) |*slot, i| {
            slot.* = @truncate((i +% row_index +% self.frame_counter) & 0xFF);
        }
        return dst.len;
    }
};

pub const Imx708 = struct {
    pub const address: u7 = imx708_address;
    pub const reg_model_id_hi: u16 = 0x0016;
    pub const reg_model_id_lo: u16 = 0x0017;
    pub const reg_mode_select: u16 = 0x0100;
    pub const reg_coarse_exp_hi: u16 = 0x0202;
    pub const reg_coarse_exp_lo: u16 = 0x0203;
    pub const reg_ana_gain_hi: u16 = 0x0204;
    pub const reg_ana_gain_lo: u16 = 0x0205;

    cam_pwr_en: bool = true,
    isolator: ?*pca9306.Pca9306 = null,
    reg_ptr: u16 = 0,
    streaming: bool = false,
    coarse_exposure: u16 = 0x03E8,
    analog_gain: u16 = 0x0070,
    optimal_vcm_code: u10 = 580,
    pattern: PatternMode = .checkerboard,
    frame_counter: u32 = 0,

    pub fn setPower(self: *Imx708, cam_pwr_en: bool) void {
        self.cam_pwr_en = cam_pwr_en;
        if (!cam_pwr_en) self.streaming = false;
    }

    pub fn attachIsolator(self: *Imx708, iso: *pca9306.Pca9306) void {
        self.isolator = iso;
    }

    pub fn setAfTargetCode(self: *Imx708, code: u10) void {
        self.optimal_vcm_code = code;
    }

    pub fn afSharpnessScore(self: *const Imx708, vcm_code: u10) u32 {
        return computeAfSharpness(vcm_code, self.optimal_vcm_code);
    }

    pub fn captureGray8Frame(self: *Imx708, dst: []u8, width: u16, height: u16, vcm_code: u10) usize {
        self.frame_counter += 1;
        return renderGray8TestPattern(dst, width, height, self.pattern, vcm_code, self.optimal_vcm_code, self.frame_counter);
    }

    pub fn i2cAck(self: *const Imx708) bool {
        if (self.isolator) |iso| {
            return iso.checkAccess(address) and self.cam_pwr_en;
        }
        return self.cam_pwr_en;
    }

    pub fn i2cWrite(self: *Imx708, data: []const u8) i2c.I2cError!void {
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) return error.BusIsolated;
        }
        if (!self.cam_pwr_en) return error.BusIsolated;
        if (data.len < 2) return error.InvalidLength;
        self.reg_ptr = (@as(u16, data[0]) << 8) | @as(u16, data[1]);
        for (data[2..], 0..) |byte, idx| {
            const a = self.reg_ptr +% @as(u16, @truncate(idx));
            switch (a) {
                reg_mode_select => self.streaming = (byte & 0x01) != 0,
                reg_coarse_exp_hi => self.coarse_exposure = (@as(u16, byte) << 8) | (self.coarse_exposure & 0xFF),
                reg_coarse_exp_lo => self.coarse_exposure = (self.coarse_exposure & 0xFF00) | @as(u16, byte),
                reg_ana_gain_hi => self.analog_gain = (@as(u16, byte) << 8) | (self.analog_gain & 0xFF),
                reg_ana_gain_lo => self.analog_gain = (self.analog_gain & 0xFF00) | @as(u16, byte),
                else => {},
            }
        }
    }

    pub fn i2cRead(self: *Imx708, out: []u8) i2c.I2cError!usize {
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) return error.BusIsolated;
        }
        if (!self.cam_pwr_en) return error.BusIsolated;
        for (out, 0..) |*slot, idx| {
            const a = self.reg_ptr +% @as(u16, @truncate(idx));
            slot.* = switch (a) {
                reg_model_id_hi => 0x07,
                reg_model_id_lo => 0x08,
                reg_mode_select => if (self.streaming) 0x01 else 0x00,
                reg_coarse_exp_hi => @truncate(self.coarse_exposure >> 8),
                reg_coarse_exp_lo => @truncate(self.coarse_exposure & 0xFF),
                reg_ana_gain_hi => @truncate(self.analog_gain >> 8),
                reg_ana_gain_lo => @truncate(self.analog_gain & 0xFF),
                else => 0x00,
            };
        }
        return out.len;
    }
};

pub const Dw9807 = struct {
    pub const address: u7 = dw9807_address;

    cam_pwr_en: bool = true,
    isolator: ?*pca9306.Pca9306 = null,
    powered_down: bool = true,
    vcm_position: u10 = 512,
    reg_ptr: u8 = 0,

    pub fn setPower(self: *Dw9807, cam_pwr_en: bool) void {
        self.cam_pwr_en = cam_pwr_en;
        if (!cam_pwr_en) self.powered_down = true;
    }

    pub fn attachIsolator(self: *Dw9807, iso: *pca9306.Pca9306) void {
        self.isolator = iso;
    }

    pub fn i2cAck(self: *const Dw9807) bool {
        if (self.isolator) |iso| {
            return iso.checkAccess(address) and self.cam_pwr_en;
        }
        return self.cam_pwr_en;
    }

    pub fn i2cWrite(self: *Dw9807, data: []const u8) i2c.I2cError!void {
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) return error.BusIsolated;
        }
        if (!self.cam_pwr_en) return error.BusIsolated;
        if (data.len == 0) return error.InvalidLength;
        const base_reg = data[0];
        self.reg_ptr = base_reg;
        for (data[1..], 0..) |byte, idx| {
            const r: u8 = base_reg +% @as(u8, @truncate(idx));
            switch (r) {
                0x02 => self.powered_down = (byte & 0x01) != 0,
                0x03 => {
                    const hi: u10 = @as(u10, byte & 0x03) << 8;
                    self.vcm_position = hi | (self.vcm_position & 0x00FF);
                },
                0x04 => {
                    self.vcm_position = (self.vcm_position & 0x0300) | @as(u10, byte);
                },
                else => {},
            }
        }
    }

    pub fn i2cRead(self: *Dw9807, out: []u8) i2c.I2cError!usize {
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) return error.BusIsolated;
        }
        if (!self.cam_pwr_en) return error.BusIsolated;
        for (out, 0..) |*slot, idx| {
            const r = self.reg_ptr +% @as(u8, @truncate(idx));
            slot.* = switch (r) {
                0x02 => if (self.powered_down) 0x01 else 0x00,
                0x03 => @truncate(self.vcm_position >> 8),
                0x04 => @truncate(self.vcm_position & 0xFF),
                else => 0x00,
            };
        }
        return out.len;
    }
};

pub const Tps61052 = struct {
    pub const address: u7 = tps61052_address;

    reg_ctrl0: u8 = 0x00,
    reg_ctrl1: u8 = 0x00,
    reg_ctrl2: u8 = 0x00,
    reg_ptr: u8 = 0,

    pub fn i2cAck(_: *const Tps61052) bool {
        return true;
    }

    pub fn torchEnabled(self: *const Tps61052) bool {
        return ((self.reg_ctrl0 >> 6) & 0x03) == 0x01;
    }

    pub fn flashEnabled(self: *const Tps61052) bool {
        return ((self.reg_ctrl0 >> 6) & 0x03) == 0x02;
    }

    pub fn i2cWrite(self: *Tps61052, data: []const u8) i2c.I2cError!void {
        if (data.len == 0) return error.InvalidLength;
        self.reg_ptr = data[0];
        for (data[1..], 0..) |b, idx| {
            switch (self.reg_ptr +% @as(u8, @truncate(idx))) {
                0x00 => self.reg_ctrl0 = b,
                0x01 => self.reg_ctrl1 = b,
                0x02 => self.reg_ctrl2 = b,
                else => {},
            }
        }
    }

    pub fn i2cRead(self: *Tps61052, out: []u8) i2c.I2cError!usize {
        for (out, 0..) |*slot, idx| {
            slot.* = switch (self.reg_ptr +% @as(u8, @truncate(idx))) {
                0x00 => self.reg_ctrl0,
                0x01 => self.reg_ctrl1,
                0x02 => self.reg_ctrl2,
                else => 0x00,
            };
        }
        return out.len;
    }
};

test "OV5640 and Rev 1.1 IMX708 + DW9807 + TPS61052 support AF sweep peak and test-pattern rendering" {
    var ov = Ov5640{};
    try ov.i2cWrite(&.{ 0x30, 0x0A });
    var id: [2]u8 = undefined;
    _ = try ov.i2cRead(&id);
    try std.testing.expectEqual(@as(u8, 0x56), id[0]);
    try std.testing.expectEqual(@as(u8, 0x40), id[1]);

    var iso = pca9306.Pca9306{};
    var imx = Imx708{};
    var vcm = Dw9807{};
    imx.attachIsolator(&iso);
    vcm.attachIsolator(&iso);

    // Accessing IMX708 while U328 is isolated flags violation
    try std.testing.expectError(error.BusIsolated, imx.i2cWrite(&.{ 0x00, 0x16 }));
    try std.testing.expect(iso.hasViolation());
    try std.testing.expectEqual(imx708_address, iso.last_violating_addr);

    iso.clearFaults();
    iso.setGate(true, true, 0);
    imx.setPower(true);
    vcm.setPower(true);
    imx.setAfTargetCode(620);

    // Sweep DW9807 across 0..1023 and confirm AF sharpness peaks cleanly at 620
    var best_code: u10 = 0;
    var best_score: u32 = 0;
    var c: u32 = 0;
    while (c < 1024) : (c += 4) {
        const code: u10 = @intCast(c);
        const s = imx.afSharpnessScore(code);
        if (s > best_score) {
            best_score = s;
            best_code = code;
        }
    }
    try std.testing.expectEqual(@as(u10, 620), best_code);

    // Synthesize sharp vs blurred checkerboard frames and confirm higher contrast at focus
    var sharp_frame: [32 * 16]u8 = undefined;
    var blur_frame: [32 * 16]u8 = undefined;
    _ = imx.captureGray8Frame(&sharp_frame, 32, 16, 620);
    _ = imx.captureGray8Frame(&blur_frame, 32, 16, 100);
    const sharp_diff = @abs(@as(i32, sharp_frame[0]) - @as(i32, sharp_frame[8]));
    const blur_diff = @abs(@as(i32, blur_frame[0]) - @as(i32, blur_frame[8]));
    try std.testing.expect(sharp_diff > blur_diff);

    var flash = Tps61052{};
    try flash.i2cWrite(&.{ 0x00, 0x45 });
    try std.testing.expect(flash.torchEnabled());
}

test "Camera ICs handle DW9807 burst/split writes, power-loss reset, OV5640 soft-reset burst, and invalid lengths" {
    var iso = pca9306.Pca9306{};
    iso.setGate(true, true, 0);

    var vcm = Dw9807{};
    vcm.attachIsolator(&iso);
    vcm.setPower(true);

    // Burst write from 0x02 (active=0x00) through 0x03 (hi=0x02) and 0x04 (lo=0x6C) -> 620.
    try vcm.i2cWrite(&.{ 0x02, 0x00, 0x02, 0x6C });
    try std.testing.expect(!vcm.powered_down);
    try std.testing.expectEqual(@as(u10, 620), vcm.vcm_position);

    // Split single-byte updates to 0x03 and 0x04 preserve the other byte.
    try vcm.i2cWrite(&.{ 0x03, 0x03 });
    try vcm.i2cWrite(&.{ 0x04, 0x10 });
    try std.testing.expectEqual(@as(u10, 0x310), vcm.vcm_position);

    // Power loss forces powered_down=true and blocks I2C.
    vcm.setPower(false);
    try std.testing.expect(vcm.powered_down);
    try std.testing.expectError(error.BusIsolated, vcm.i2cWrite(&.{ 0x02, 0x00 }));

    // IMX708 burst exposure/gain + short address guard + power-off stops streaming.
    var imx = Imx708{};
    imx.attachIsolator(&iso);
    imx.setPower(true);
    try std.testing.expectError(error.InvalidLength, imx.i2cWrite(&.{0x01}));
    try imx.i2cWrite(&.{ 0x01, 0x00, 0x01 });
    try std.testing.expect(imx.streaming);
    imx.setPower(false);
    try std.testing.expect(!imx.streaming);

    // OV5640 short write guard & soft-reset preserves isolator/power.
    var ov = Ov5640{};
    ov.attachIsolator(&iso);
    try std.testing.expectError(error.InvalidLength, ov.i2cWrite(&.{0x30}));
    try ov.i2cWrite(&.{ 0x30, 0x08, 0x80 });
    try std.testing.expect(ov.i2cAck());

    // TPS61052 empty write rejected and invalid register reads 0x00.
    var flash = Tps61052{};
    try std.testing.expectError(error.InvalidLength, flash.i2cWrite(&.{}));
    try flash.i2cWrite(&.{0x10});
    var fbuf: [1]u8 = undefined;
    _ = try flash.i2cRead(&fbuf);
    try std.testing.expectEqual(@as(u8, 0x00), fbuf[0]);
}
