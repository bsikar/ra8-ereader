//! TI BQ25798RQMR virtual 2S Buck-Boost NVDC Charger (`0x6B` on private
//! `I2C_PD_LOCAL`, accessed by RA8P1 via TPS25751 Port A `I2Cr`/`I2Cw` proxy).
//!
//! Models 2S pack charge limits (6.0..8.4 V, default longevity 8.2 V, max
//! 2.0 A charge), 104JT-025 NTC thermal window (0..45 C charge, -20..60 C
//! discharge), NVDC VSYS derivation, and ADC readback registers.
const std = @import("std");
const i2c = @import("i2c_bus.zig");

pub const address: u7 = 0x6B;
pub const default_part_info: u8 = 0x19;

pub const reg = struct {
    pub const vsysmin: u8 = 0x00;
    pub const vreg_hi: u8 = 0x01;
    pub const vreg_lo: u8 = 0x02;
    pub const ichg_hi: u8 = 0x03;
    pub const ichg_lo: u8 = 0x04;
    pub const vindpm: u8 = 0x05;
    pub const iindpm_hi: u8 = 0x06;
    pub const iindpm_lo: u8 = 0x07;
    pub const charger_ctrl0: u8 = 0x0F;
    pub const charger_ctrl1: u8 = 0x10;
    pub const charger_status0: u8 = 0x1B;
    pub const charger_status1: u8 = 0x1C;
    pub const fault_status0: u8 = 0x20;
    pub const adc_ctrl: u8 = 0x2E;
    pub const ibus_adc_hi: u8 = 0x31;
    pub const ibus_adc_lo: u8 = 0x32;
    pub const ibat_adc_hi: u8 = 0x33;
    pub const ibat_adc_lo: u8 = 0x34;
    pub const vbus_adc_hi: u8 = 0x35;
    pub const vbus_adc_lo: u8 = 0x36;
    pub const vbat_adc_hi: u8 = 0x3B;
    pub const vbat_adc_lo: u8 = 0x3C;
    pub const vsys_adc_hi: u8 = 0x3D;
    pub const vsys_adc_lo: u8 = 0x3E;
    pub const part_info: u8 = 0x48;
};

pub const ChargePhase = enum(u3) {
    not_charging = 0,
    trickle = 1,
    precharge = 2,
    fast_charge = 3,
    taper = 4,
    topoff = 6,
    charge_done = 7,

    pub fn label(self: ChargePhase) []const u8 {
        return switch (self) {
            .not_charging => "not_charging",
            .trickle => "trickle",
            .precharge => "precharge",
            .fast_charge => "fast_charge",
            .taper => "taper",
            .topoff => "topoff",
            .charge_done => "charge_done",
        };
    }
};

pub const Telemetry = struct {
    vbus_mv: u16,
    ibus_ma: u16,
    vbat_mv: u16,
    vsys_mv: u16,
    ibat_ma: i16,
    vreg_mv: u16,
    ichg_limit_ma: u16,
    iindpm_ma: u16,
    charge_enabled: bool,
    ntc_temp_c: i16,
    ntc_charge_inhibited: bool,
    phase: ChargePhase,
};

pub const Bq25798 = struct {
    vreg_mv: u16 = 8200,
    ichg_limit_ma: u16 = 1500,
    vsysmin_mv: u16 = 6000,
    iindpm_ma: u16 = 3000,
    raw_vreg_code: u16 = 820,
    raw_ichg_code: u16 = 150,
    raw_iindpm_code: u16 = 300,
    reg_ctrl0: u8 = 0xA2,
    reg_ctrl1: u8 = 0x85,
    reg_adc_ctrl: u8 = 0x80,

    vbus_mv: u16 = 0,
    ibus_limit_ma: u16 = 0,
    vbat_mv: u16 = 7600,
    load_ma: u16 = 250,
    ntc_temp_c: i16 = 25,

    reg_ptr: u8 = 0,
    int_pending: bool = false,

    pub fn i2cAck(_: *const Bq25798) bool {
        return true;
    }

    pub fn setInputSupply(self: *Bq25798, vbus_mv: u16, max_ma: u16) void {
        if (self.vbus_mv != vbus_mv) self.int_pending = true;
        self.vbus_mv = vbus_mv;
        self.ibus_limit_ma = max_ma;
    }

    pub fn setBatteryState(self: *Bq25798, vbat_mv: u16, ntc_temp_c: i16) void {
        self.vbat_mv = vbat_mv;
        self.ntc_temp_c = ntc_temp_c;
    }

    pub fn isNtcChargeAllowed(self: *const Bq25798) bool {
        return self.ntc_temp_c >= 0 and self.ntc_temp_c <= 45;
    }

    pub fn chargeEnabled(self: *const Bq25798) bool {
        return (self.reg_ctrl0 & 0x20) != 0;
    }

    pub fn phase(self: *const Bq25798) ChargePhase {
        if (self.vbus_mv < 4500 or !self.chargeEnabled() or !self.isNtcChargeAllowed()) {
            return .not_charging;
        }
        if (self.vbat_mv >= self.vreg_mv) return .charge_done;
        if (self.vbat_mv < 5600) return .trickle;
        if (self.vbat_mv < 6200) return .precharge;
        if (self.vbat_mv >= self.vreg_mv -| 150) return .taper;
        return .fast_charge;
    }

    pub fn vsysMilliVolts(self: *const Bq25798) u16 {
        return @max(self.vsysmin_mv, self.vbat_mv);
    }

    /// True when running on battery without VBUS and 2S pack falls below 6.5 V brownout warning.
    pub fn isBrownout(self: *const Bq25798) bool {
        return self.vbus_mv < 4500 and self.vbat_mv < 6500;
    }

    pub fn ibatMilliAmps(self: *const Bq25798) i16 {
        return switch (self.phase()) {
            .not_charging, .charge_done => -@as(i16, @intCast(@min(self.load_ma, 32000))),
            .trickle => 100,
            .precharge => 250,
            .taper => @intCast(@min(self.ichg_limit_ma / 3, 2000)),
            .fast_charge, .topoff => blk: {
                const eff = @min(self.ichg_limit_ma, @min(self.iindpm_ma, self.ibus_limit_ma));
                break :blk @intCast(@min(eff, 2000));
            },
        };
    }

    pub fn ibusMilliAmps(self: *const Bq25798) u16 {
        if (self.vbus_mv < 4500) return 0;
        const ibat = self.ibatMilliAmps();
        const chg_ma: u16 = if (ibat > 0) @intCast(ibat) else 0;
        return @min(self.ibus_limit_ma, @min(self.iindpm_ma, chg_ma + self.load_ma));
    }

    pub fn intNPin(self: *const Bq25798) bool {
        return !self.int_pending;
    }

    pub fn chgStatPin(self: *const Bq25798) bool {
        return switch (self.phase()) {
            .trickle, .precharge, .fast_charge, .taper, .topoff => true,
            .not_charging, .charge_done => false,
        };
    }

    pub fn i2cWrite(self: *Bq25798, data: []const u8) i2c.I2cError!void {
        if (data.len == 0) return error.InvalidLength;
        self.reg_ptr = data[0];
        for (data[1..], 0..) |byte, idx| {
            const target: u8 = self.reg_ptr +% @as(u8, @truncate(idx));
            self.writeReg(target, byte);
        }
    }

    pub fn i2cRead(self: *Bq25798, out: []u8) i2c.I2cError!usize {
        for (out, 0..) |*slot, idx| {
            const target: u8 = self.reg_ptr +% @as(u8, @truncate(idx));
            slot.* = self.readReg(target);
        }
        return out.len;
    }

    fn writeReg(self: *Bq25798, addr: u8, val: u8) void {
        switch (addr) {
            reg.vsysmin => self.vsysmin_mv = 2500 + @as(u16, val & 0x3F) * 250,
            reg.vreg_hi => {
                self.raw_vreg_code = (@as(u16, val & 0x07) << 8) | (self.raw_vreg_code & 0xFF);
                self.vreg_mv = std.math.clamp(self.raw_vreg_code * 10, 6000, 8400);
            },
            reg.vreg_lo => {
                self.raw_vreg_code = (self.raw_vreg_code & 0x0700) | @as(u16, val);
                self.vreg_mv = std.math.clamp(self.raw_vreg_code * 10, 6000, 8400);
            },
            reg.ichg_hi => {
                self.raw_ichg_code = (@as(u16, val & 0x01) << 8) | (self.raw_ichg_code & 0xFF);
                self.ichg_limit_ma = std.math.clamp(self.raw_ichg_code * 10, 50, 2000);
            },
            reg.ichg_lo => {
                self.raw_ichg_code = (self.raw_ichg_code & 0x0100) | @as(u16, val);
                self.ichg_limit_ma = std.math.clamp(self.raw_ichg_code * 10, 50, 2000);
            },
            reg.iindpm_hi => {
                self.raw_iindpm_code = (@as(u16, val & 0x01) << 8) | (self.raw_iindpm_code & 0xFF);
                self.iindpm_ma = std.math.clamp(self.raw_iindpm_code * 10, 100, 3300);
            },
            reg.iindpm_lo => {
                self.raw_iindpm_code = (self.raw_iindpm_code & 0x0100) | @as(u16, val);
                self.iindpm_ma = std.math.clamp(self.raw_iindpm_code * 10, 100, 3300);
            },
            reg.charger_ctrl0 => self.reg_ctrl0 = val,
            reg.charger_ctrl1 => self.reg_ctrl1 = val,
            reg.adc_ctrl => self.reg_adc_ctrl = val,
            else => {},
        }
    }

    fn readReg(self: *Bq25798, addr: u8) u8 {
        const vreg_code: u16 = self.vreg_mv / 10;
        const ichg_code: u16 = self.ichg_limit_ma / 10;
        const iin_code: u16 = self.iindpm_ma / 10;
        const ibat_bits: u16 = @bitCast(self.ibatMilliAmps());
        return switch (addr) {
            reg.vsysmin => @truncate((self.vsysmin_mv -| 2500) / 250),
            reg.vreg_hi => @truncate(vreg_code >> 8),
            reg.vreg_lo => @truncate(vreg_code & 0xFF),
            reg.ichg_hi => @truncate(ichg_code >> 8),
            reg.ichg_lo => @truncate(ichg_code & 0xFF),
            reg.iindpm_hi => @truncate(iin_code >> 8),
            reg.iindpm_lo => @truncate(iin_code & 0xFF),
            reg.charger_ctrl0 => self.reg_ctrl0,
            reg.charger_ctrl1 => self.reg_ctrl1,
            reg.charger_status0 => if (self.vbus_mv >= 4500) 0x09 else 0x00,
            reg.charger_status1 => (@as(u8, @backingInt(self.phase())) << 5) |
                (if (self.vbus_mv >= 4500) @as(u8, 0x04) else 0x00),
            reg.fault_status0 => blk: {
                self.int_pending = false;
                var f: u8 = 0x00;
                if (!self.isNtcChargeAllowed()) f |= 0x01;
                if (self.isBrownout()) f |= 0x08;
                break :blk f;
            },
            reg.adc_ctrl => self.reg_adc_ctrl,
            reg.ibus_adc_hi => @truncate(self.ibusMilliAmps() >> 8),
            reg.ibus_adc_lo => @truncate(self.ibusMilliAmps() & 0xFF),
            reg.ibat_adc_hi => @truncate(ibat_bits >> 8),
            reg.ibat_adc_lo => @truncate(ibat_bits & 0xFF),
            reg.vbus_adc_hi => @truncate(self.vbus_mv >> 8),
            reg.vbus_adc_lo => @truncate(self.vbus_mv & 0xFF),
            reg.vbat_adc_hi => @truncate(self.vbat_mv >> 8),
            reg.vbat_adc_lo => @truncate(self.vbat_mv & 0xFF),
            reg.vsys_adc_hi => @truncate(self.vsysMilliVolts() >> 8),
            reg.vsys_adc_lo => @truncate(self.vsysMilliVolts() & 0xFF),
            reg.part_info => default_part_info,
            else => 0x00,
        };
    }

    pub fn telemetry(self: *const Bq25798) Telemetry {
        return .{
            .vbus_mv = self.vbus_mv,
            .ibus_ma = self.ibusMilliAmps(),
            .vbat_mv = self.vbat_mv,
            .vsys_mv = self.vsysMilliVolts(),
            .ibat_ma = self.ibatMilliAmps(),
            .vreg_mv = self.vreg_mv,
            .ichg_limit_ma = self.ichg_limit_ma,
            .iindpm_ma = self.iindpm_ma,
            .charge_enabled = self.chargeEnabled(),
            .ntc_temp_c = self.ntc_temp_c,
            .ntc_charge_inhibited = !self.isNtcChargeAllowed(),
            .phase = self.phase(),
        };
    }
};

test "BQ25798 clamps 2S charge limits, enforces NTC window, and reports ADC telemetry" {
    var chg = Bq25798{};
    chg.setInputSupply(15000, 3000);
    chg.setBatteryState(7500, 25);

    try chg.i2cWrite(&.{ reg.ichg_hi, 0x00, 250 });
    try std.testing.expectEqual(@as(u16, 2000), chg.ichg_limit_ma);
    try std.testing.expectEqual(ChargePhase.fast_charge, chg.phase());
    try std.testing.expect(chg.chgStatPin());

    chg.setBatteryState(7500, 50);
    try std.testing.expectEqual(ChargePhase.not_charging, chg.phase());
    try std.testing.expect(!chg.chgStatPin());

    try chg.i2cWrite(&.{reg.part_info});
    var buf: [1]u8 = undefined;
    _ = try chg.i2cRead(&buf);
    try std.testing.expectEqual(default_part_info, buf[0]);

    chg.setInputSupply(0, 0);
    chg.setBatteryState(6300, 25);
    try std.testing.expect(chg.isBrownout());
    try chg.i2cWrite(&.{reg.fault_status0});
    _ = try chg.i2cRead(&buf);
    try std.testing.expect((buf[0] & 0x08) != 0);
}

test "BQ25798 big-endian 16-bit VREG/ICHG/IINDPM clamping preserves high byte and handles edge cases" {
    var chg = Bq25798{};

    // Requesting 2560 mA (0x0100 = 256 * 10 mA) must clamp to 2000 mA, not 50 mA.
    try chg.i2cWrite(&.{ reg.ichg_hi, 0x01, 0x00 });
    try std.testing.expectEqual(@as(u16, 2000), chg.ichg_limit_ma);

    // Subsequent valid write of 1000 mA (0x0064 = 100 * 10 mA) applies cleanly.
    try chg.i2cWrite(&.{ reg.ichg_hi, 0x00, 0x64 });
    try std.testing.expectEqual(@as(u16, 1000), chg.ichg_limit_ma);

    // Requesting 10240 mV VREG (0x0400 = 1024 * 10 mV) clamps to 8400 mV.
    try chg.i2cWrite(&.{ reg.vreg_hi, 0x04, 0x00 });
    try std.testing.expectEqual(@as(u16, 8400), chg.vreg_mv);

    // Requesting 5120 mA IINDPM (0x0200 masked to 0x0100 -> 2560 mA, 0x01FF -> 5110 -> 3300 mA).
    try chg.i2cWrite(&.{ reg.iindpm_hi, 0x01, 0xFF });
    try std.testing.expectEqual(@as(u16, 3300), chg.iindpm_ma);

    // Empty write rejected; invalid register reads 0x00; brownout and INT status clear on read.
    try std.testing.expectError(error.InvalidLength, chg.i2cWrite(&.{}));
    try chg.i2cWrite(&.{0x7F});
    var inv: [1]u8 = undefined;
    _ = try chg.i2cRead(&inv);
    try std.testing.expectEqual(@as(u8, 0x00), inv[0]);

    chg.setInputSupply(0, 0);
    chg.setBatteryState(6400, 25);
    try std.testing.expect(chg.isBrownout());
    try std.testing.expect(!chg.chgStatPin());

    chg.setInputSupply(15000, 2000);
    try std.testing.expect(!chg.intNPin());
    var st: [2]u8 = undefined;
    try chg.i2cWrite(&.{reg.charger_status0});
    _ = try chg.i2cRead(&st);
    try std.testing.expect((st[0] & 0x01) != 0);
    var flt: [1]u8 = undefined;
    try chg.i2cWrite(&.{reg.fault_status0});
    _ = try chg.i2cRead(&flt);
    try std.testing.expect(chg.intNPin());
}
