//! Rear Camera Subsystem Virtual Stubs (`IIC1_CAM` & `I2C_PWR`):
//! - `Ov5640` (`0x3C`): OV5640 SCCB/I2C camera stub (16-bit register addressing,
//!   chip ID `0x5640`, streaming control, synthetic test-pattern frame rows).
//! - `Imx708` (`0x1A`): Rev 1.1 Raspberry Pi Camera Module 3 (Sony IMX708)
//!   CSI-2 camera stub (chip ID `0x0708`, standby/streaming, exposure/gain).
//! - `Dw9807` (`0x0C`): Rev 1.1 DW9807 10-bit VCM autofocus actuator stub.
//! - `Tps61052` (`0x33`): Rev 1.1 TPS61052 rear flash/torch LED driver stub.
const std = @import("std");
const i2c = @import("i2c_bus.zig");

pub const ov5640_address: u7 = 0x3C;
pub const imx708_address: u7 = 0x1A;
pub const dw9807_address: u7 = 0x0C;
pub const tps61052_address: u7 = 0x33;

pub const Ov5640 = struct {
    pub const address: u7 = ov5640_address;
    pub const chip_id_h: u16 = 0x300A;
    pub const chip_id_l: u16 = 0x300B;
    pub const sys_ctrl0: u16 = 0x3008;
    pub const format_ctrl00: u16 = 0x4300;
    pub const pre_isp_test: u16 = 0x503D;

    cam_pwr_en: bool = true,
    reg_ptr: u16 = 0,
    reg_sys_ctrl0: u8 = 0x42, // software power down by default
    reg_format: u8 = 0x61, // RGB565
    reg_test_pattern: u8 = 0x00,
    width: u16 = 640,
    height: u16 = 480,
    frame_counter: u32 = 0,

    pub fn setPower(self: *Ov5640, cam_pwr_en: bool) void {
        self.cam_pwr_en = cam_pwr_en;
    }

    pub fn i2cAck(self: *const Ov5640) bool {
        return self.cam_pwr_en;
    }

    pub fn isStreaming(self: *const Ov5640) bool {
        return self.cam_pwr_en and ((self.reg_sys_ctrl0 & 0x40) == 0);
    }

    pub fn i2cWrite(self: *Ov5640, data: []const u8) i2c.I2cError!void {
        if (!self.cam_pwr_en) return error.BusIsolated;
        if (data.len < 2) return error.InvalidLength;
        self.reg_ptr = (@as(u16, data[0]) << 8) | @as(u16, data[1]);
        for (data[2..], 0..) |byte, idx| {
            self.writeReg(self.reg_ptr +% @as(u16, @truncate(idx)), byte);
        }
    }

    pub fn i2cRead(self: *Ov5640, out: []u8) i2c.I2cError!usize {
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
                    self.* = .{ .cam_pwr_en = pwr };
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
    reg_ptr: u16 = 0,
    streaming: bool = false,
    coarse_exposure: u16 = 0x03E8,
    analog_gain: u16 = 0x0070,

    pub fn setPower(self: *Imx708, cam_pwr_en: bool) void {
        self.cam_pwr_en = cam_pwr_en;
        if (!cam_pwr_en) self.streaming = false;
    }

    pub fn i2cAck(self: *const Imx708) bool {
        return self.cam_pwr_en;
    }

    pub fn i2cWrite(self: *Imx708, data: []const u8) i2c.I2cError!void {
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
    powered_down: bool = true,
    vcm_position: u10 = 512,
    reg_ptr: u8 = 0,

    pub fn setPower(self: *Dw9807, cam_pwr_en: bool) void {
        self.cam_pwr_en = cam_pwr_en;
    }

    pub fn i2cAck(self: *const Dw9807) bool {
        return self.cam_pwr_en;
    }

    pub fn i2cWrite(self: *Dw9807, data: []const u8) i2c.I2cError!void {
        if (!self.cam_pwr_en) return error.BusIsolated;
        if (data.len == 0) return error.InvalidLength;
        self.reg_ptr = data[0];
        if (self.reg_ptr == 0x02 and data.len >= 2) {
            self.powered_down = (data[1] & 0x01) != 0;
        } else if (self.reg_ptr == 0x03 and data.len >= 3) {
            const raw: u16 = (@as(u16, data[1] & 0x03) << 8) | @as(u16, data[2]);
            self.vcm_position = @truncate(raw);
        }
    }

    pub fn i2cRead(self: *Dw9807, out: []u8) i2c.I2cError!usize {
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

test "OV5640 and Rev 1.1 IMX708 + DW9807 + TPS61052 camera stubs respond cleanly" {
    var ov = Ov5640{};
    try ov.i2cWrite(&.{ 0x30, 0x0A });
    var id: [2]u8 = undefined;
    _ = try ov.i2cRead(&id);
    try std.testing.expectEqual(@as(u8, 0x56), id[0]);
    try std.testing.expectEqual(@as(u8, 0x40), id[1]);

    try ov.i2cWrite(&.{ 0x30, 0x08, 0x02 });
    try std.testing.expect(ov.isStreaming());

    var imx = Imx708{};
    try imx.i2cWrite(&.{ 0x00, 0x16 });
    _ = try imx.i2cRead(&id);
    try std.testing.expectEqual(@as(u8, 0x07), id[0]);
    try std.testing.expectEqual(@as(u8, 0x08), id[1]);

    var vcm = Dw9807{};
    try vcm.i2cWrite(&.{ 0x02, 0x00 });
    try vcm.i2cWrite(&.{ 0x03, 0x02, 0x80 });
    try std.testing.expectEqual(@as(u10, 0x280), vcm.vcm_position);

    var flash = Tps61052{};
    try flash.i2cWrite(&.{ 0x00, 0x45 });
    try std.testing.expect(flash.torchEnabled());
}
