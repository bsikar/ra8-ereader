//! TI TLV320ADC5120IRTER virtual 2-ch 120 dB audio capture ADC (`I2C_SENS`
//! @ 0x4E, isolated via U404 PCA9306DCUR gated by `AUDIO_DIG_EN`).
//!
//! Models CTIA 3.5 mm headset mic (CH1) + onboard IM73A135 MEMS mic (CH2),
//! sleep/wake, ASI format/rate, gain/MICBIAS, and `AUDIO_ADC_INT_N` IRQ hook.
const std = @import("std");
const i2c = @import("i2c_bus.zig");

pub const address: u7 = 0x4E;
pub const broadcast_address: u7 = 0x4C;

pub const reg = struct {
    pub const page_cfg: u8 = 0x00;
    pub const sw_reset: u8 = 0x01;
    pub const sleep_cfg: u8 = 0x02;
    pub const shdn_cfg: u8 = 0x05;
    pub const asi_cfg0: u8 = 0x07;
    pub const mst_cfg0: u8 = 0x13;
    pub const bias_cfg: u8 = 0x3B;
    pub const ch1_cfg0: u8 = 0x3C;
    pub const ch1_cfg1: u8 = 0x3D;
    pub const ch2_cfg0: u8 = 0x41;
    pub const ch2_cfg1: u8 = 0x42;
    pub const in_ch_en: u8 = 0x73;
    pub const asi_out_ch_en: u8 = 0x74;
    pub const pwr_cfg: u8 = 0x75;
    pub const dev_sts0: u8 = 0x76;
    pub const dev_sts1: u8 = 0x77;
};

pub const Telemetry = struct {
    powered: bool,
    awake: bool,
    micbias_enabled: bool,
    ch1_ctia_enabled: bool,
    ch2_mems_enabled: bool,
    ch1_gain_db: u8,
    ch2_gain_db: u8,
    sample_rate_hz: u32,
    headset_button_irq: bool,
};

pub const Tlv320adc5120 = struct {
    audio_dig_en: bool = true,
    page: u8 = 0,
    reg_sleep_cfg: u8 = 0x00,
    reg_shdn_cfg: u8 = 0x05,
    reg_asi_cfg0: u8 = 0x30,
    reg_mst_cfg0: u8 = 0x02,
    reg_bias_cfg: u8 = 0x00,
    reg_ch1_cfg0: u8 = 0x00,
    reg_ch1_cfg1: u8 = 0x00,
    reg_ch2_cfg0: u8 = 0x00,
    reg_ch2_cfg1: u8 = 0x00,
    reg_in_ch_en: u8 = 0x00,
    reg_asi_out_en: u8 = 0x00,
    reg_pwr_cfg: u8 = 0x00,
    reg_ptr: u8 = 0,
    headset_button_irq: bool = false,

    pub fn setPower(self: *Tlv320adc5120, audio_dig_en: bool) void {
        self.audio_dig_en = audio_dig_en;
    }

    pub fn i2cAck(self: *const Tlv320adc5120) bool {
        return self.audio_dig_en;
    }

    pub fn triggerHeadsetButtonIrq(self: *Tlv320adc5120, asserted: bool) void {
        self.headset_button_irq = asserted;
    }

    pub fn intNPin(self: *const Tlv320adc5120) bool {
        return !self.headset_button_irq;
    }

    pub fn isAwake(self: *const Tlv320adc5120) bool {
        return self.audio_dig_en and ((self.reg_sleep_cfg & 0x01) != 0);
    }

    pub fn sampleRateHz(self: *const Tlv320adc5120) u32 {
        return switch (self.reg_mst_cfg0 & 0x07) {
            0x00 => 8_000,
            0x01 => 16_000,
            0x02 => 48_000,
            0x03 => 96_000,
            0x04 => 192_000,
            0x05 => 384_000,
            0x06 => 768_000,
            else => 48_000,
        };
    }

    pub fn i2cWrite(self: *Tlv320adc5120, data: []const u8) i2c.I2cError!void {
        if (!self.audio_dig_en) return error.BusIsolated;
        if (data.len == 0) return error.InvalidLength;
        const base_reg = data[0];
        self.reg_ptr = base_reg;
        for (data[1..], 0..) |byte, idx| {
            const target: u8 = base_reg +% @as(u8, @truncate(idx));
            self.writeReg(target, byte);
        }
    }

    pub fn i2cRead(self: *Tlv320adc5120, out: []u8) i2c.I2cError!usize {
        if (!self.audio_dig_en) return error.BusIsolated;
        for (out, 0..) |*slot, idx| {
            const target: u8 = self.reg_ptr +% @as(u8, @truncate(idx));
            slot.* = self.readReg(target);
        }
        return out.len;
    }

    fn writeReg(self: *Tlv320adc5120, addr: u8, val: u8) void {
        if (addr == reg.page_cfg) {
            self.page = val;
            return;
        }
        if (self.page != 0) return;
        switch (addr) {
            reg.sw_reset => {
                if ((val & 0x01) != 0) {
                    const pwr = self.audio_dig_en;
                    self.* = .{ .audio_dig_en = pwr };
                }
            },
            reg.sleep_cfg => self.reg_sleep_cfg = val,
            reg.shdn_cfg => self.reg_shdn_cfg = val,
            reg.asi_cfg0 => self.reg_asi_cfg0 = val,
            reg.mst_cfg0 => self.reg_mst_cfg0 = val,
            reg.bias_cfg => self.reg_bias_cfg = val,
            reg.ch1_cfg0 => self.reg_ch1_cfg0 = val,
            reg.ch1_cfg1 => self.reg_ch1_cfg1 = val,
            reg.ch2_cfg0 => self.reg_ch2_cfg0 = val,
            reg.ch2_cfg1 => self.reg_ch2_cfg1 = val,
            reg.in_ch_en => self.reg_in_ch_en = val,
            reg.asi_out_ch_en => self.reg_asi_out_en = val,
            reg.pwr_cfg => self.reg_pwr_cfg = val,
            else => {},
        }
    }

    fn readReg(self: *const Tlv320adc5120, addr: u8) u8 {
        if (addr == reg.page_cfg) return self.page;
        if (self.page != 0) return 0x00;
        return switch (addr) {
            reg.sleep_cfg => self.reg_sleep_cfg,
            reg.shdn_cfg => self.reg_shdn_cfg,
            reg.asi_cfg0 => self.reg_asi_cfg0,
            reg.mst_cfg0 => self.reg_mst_cfg0,
            reg.bias_cfg => self.reg_bias_cfg,
            reg.ch1_cfg0 => self.reg_ch1_cfg0,
            reg.ch1_cfg1 => self.reg_ch1_cfg1,
            reg.ch2_cfg0 => self.reg_ch2_cfg0,
            reg.ch2_cfg1 => self.reg_ch2_cfg1,
            reg.in_ch_en => self.reg_in_ch_en,
            reg.asi_out_ch_en => self.reg_asi_out_en,
            reg.pwr_cfg => self.reg_pwr_cfg,
            reg.dev_sts0 => if (self.isAwake()) (self.reg_in_ch_en & 0xC0) else 0x00,
            reg.dev_sts1 => if (self.isAwake()) 0xC0 else 0x00,
            else => 0x00,
        };
    }

    pub fn telemetry(self: *const Tlv320adc5120) Telemetry {
        const awake = self.isAwake();
        return .{
            .powered = self.audio_dig_en,
            .awake = awake,
            .micbias_enabled = awake and ((self.reg_pwr_cfg & 0x80) != 0),
            .ch1_ctia_enabled = awake and ((self.reg_in_ch_en & 0x80) != 0),
            .ch2_mems_enabled = awake and ((self.reg_in_ch_en & 0x40) != 0),
            .ch1_gain_db = (self.reg_ch1_cfg1 >> 2) & 0x3F,
            .ch2_gain_db = (self.reg_ch2_cfg1 >> 2) & 0x3F,
            .sample_rate_hz = self.sampleRateHz(),
            .headset_button_irq = self.headset_button_irq,
        };
    }
};

test "TLV320ADC5120 configures CTIA/MEMS capture and headset button IRQ" {
    var adc = Tlv320adc5120{};
    try adc.i2cWrite(&.{ reg.sleep_cfg, 0x81 });
    try adc.i2cWrite(&.{ reg.in_ch_en, 0xC0 });
    try adc.i2cWrite(&.{ reg.pwr_cfg, 0xE0 });
    try adc.i2cWrite(&.{ reg.ch1_cfg1, 18 << 2 });
    try adc.i2cWrite(&.{ reg.mst_cfg0, 0x03 });
    adc.triggerHeadsetButtonIrq(true);

    const t = adc.telemetry();
    try std.testing.expect(t.awake);
    try std.testing.expect(t.micbias_enabled);
    try std.testing.expect(t.ch1_ctia_enabled and t.ch2_mems_enabled);
    try std.testing.expectEqual(@as(u8, 18), t.ch1_gain_db);
    try std.testing.expectEqual(@as(u32, 96_000), t.sample_rate_hz);
    try std.testing.expect(!adc.intNPin());
}

test "TLV320ADC5120 preserves burst address across SW_RESET and enforces page/power isolation" {
    var adc = Tlv320adc5120{};
    adc.setPower(false);
    try std.testing.expect(!adc.i2cAck());
    try std.testing.expectError(error.BusIsolated, adc.i2cWrite(&.{ reg.sleep_cfg, 0x81 }));
    var dummy: [1]u8 = undefined;
    try std.testing.expectError(error.BusIsolated, adc.i2cRead(&dummy));

    adc.setPower(true);
    try std.testing.expectError(error.InvalidLength, adc.i2cWrite(&.{}));

    // Burst starting at SW_RESET (0x01) into SLEEP_CFG (0x02) must not clobber pointer back to 0x00.
    try adc.i2cWrite(&.{ reg.sw_reset, 0x01, 0x81 });
    try std.testing.expect(adc.isAwake());
    try std.testing.expectEqual(@as(u8, 0x81), adc.reg_sleep_cfg);

    // Non-zero page ignores page-0 writes and returns 0x00 for non-page registers.
    try adc.i2cWrite(&.{ reg.page_cfg, 0x02 });
    try adc.i2cWrite(&.{ reg.sleep_cfg, 0x00 });
    try adc.i2cWrite(&.{reg.sleep_cfg});
    _ = try adc.i2cRead(&dummy);
    try std.testing.expectEqual(@as(u8, 0x00), dummy[0]);
    try adc.i2cWrite(&.{ reg.page_cfg, 0x00 });
    try std.testing.expectEqual(@as(u8, 0x81), adc.reg_sleep_cfg);
}
