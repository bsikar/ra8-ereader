//! TI TPS651851RSLR virtual EPD HV PMIC (`I2C_PWR` @ 0x68, isolated via U301
//! PCA9306DCUR gated by `PERIPH_5V_EN`).
//!
//! Models HV rail sequencing (+3V3_EPD, VPOS +15V, VNEG -15V, VDDH +22V,
//! VEE -20V), 9-bit VCOM DAC (-5.11..0 V in 10 mV steps), thermistor readback,
//! PG status register, and pin interlocks (`EPD_WAKEUP`, `EPD_PWRUP`,
//! `EPD_VCOM_CTRL`, `EPD_PWRGOOD`, `EPD_INT_N`).
const std = @import("std");
const i2c = @import("i2c_bus.zig");

pub const address: u7 = 0x68;
pub const default_rev_id: u8 = 0x65;

pub const reg = struct {
    pub const tmst_value: u8 = 0x00;
    pub const enable: u8 = 0x01;
    pub const vadj: u8 = 0x02;
    pub const vcom1: u8 = 0x03;
    pub const vcom2: u8 = 0x04;
    pub const int_en1: u8 = 0x05;
    pub const int_en2: u8 = 0x06;
    pub const int1: u8 = 0x07;
    pub const int2: u8 = 0x08;
    pub const upseq0: u8 = 0x09;
    pub const upseq1: u8 = 0x0A;
    pub const dwnseq0: u8 = 0x0B;
    pub const dwnseq1: u8 = 0x0C;
    pub const tmst1: u8 = 0x0D;
    pub const tmst2: u8 = 0x0E;
    pub const pg: u8 = 0x0F;
    pub const revid: u8 = 0x10;
};

pub const enable_bits = struct {
    pub const active: u8 = 1 << 7;
    pub const standby: u8 = 1 << 6;
    pub const v3p3_en: u8 = 1 << 5;
    pub const vcom_en: u8 = 1 << 4;
    pub const vddh_en: u8 = 1 << 3;
    pub const vpos_en: u8 = 1 << 2;
    pub const vee_en: u8 = 1 << 1;
    pub const vneg_en: u8 = 1 << 0;
    pub const all_hv: u8 = v3p3_en | vcom_en | vddh_en | vpos_en | vee_en | vneg_en;
};

pub const pg_bits = struct {
    pub const vb_pg: u8 = 1 << 7;
    pub const vddh_pg: u8 = 1 << 6;
    pub const vn_pg: u8 = 1 << 5;
    pub const vpos_pg: u8 = 1 << 4;
    pub const vee_pg: u8 = 1 << 3;
    pub const vneg_pg: u8 = 1 << 1;
    pub const all_hv_good: u8 = vb_pg | vddh_pg | vn_pg | vpos_pg | vee_pg | vneg_pg;
};

pub const RailTelemetry = struct {
    periph_5v_en: bool,
    awake: bool,
    v3p3_on: bool,
    vpos_mv: i32,
    vneg_mv: i32,
    vddh_mv: i32,
    vee_mv: i32,
    vcom_mv: i32,
    vcom_enabled: bool,
    pwrgood: bool,
    temp_c: i8,
    seq_fault_count: u32,
};

pub const Tps651851 = struct {
    periph_5v_en: bool = true,
    wakeup_pin: bool = false,
    pwrup_pin: bool = false,
    vcom_ctrl_pin: bool = false,

    reg_enable: u8 = 0x00,
    reg_vadj: u8 = 0x03,
    reg_vcom1: u8 = 0x96,
    reg_vcom2: u8 = 0x00,
    reg_int_en1: u8 = 0x3F,
    reg_int_en2: u8 = 0xFF,
    reg_int1: u8 = 0x00,
    reg_int2: u8 = 0x00,
    reg_upseq0: u8 = 0xE4,
    reg_upseq1: u8 = 0x55,
    reg_dwnseq0: u8 = 0x1E,
    reg_dwnseq1: u8 = 0xE0,
    reg_tmst1: u8 = 0x20,
    reg_tmst2: u8 = 0x78,

    panel_temp_c: i8 = 25,
    latched_temp_c: i8 = 25,
    reg_ptr: u8 = 0,
    seq_fault_count: u32 = 0,
    fault_nack: bool = false,

    pub fn setNackFault(self: *Tps651851, nack: bool) void {
        self.fault_nack = nack;
    }

    pub fn setPins(self: *Tps651851, periph_5v_en: bool, wakeup: bool, pwrup: bool, vcom_ctrl: bool) void {
        if (!periph_5v_en and (wakeup or pwrup)) {
            self.seq_fault_count +|= 1;
        }
        if (periph_5v_en and pwrup and !wakeup) {
            self.seq_fault_count +|= 1;
        }
        const prev_pwrup = self.pwrup_pin;
        self.periph_5v_en = periph_5v_en;
        self.wakeup_pin = wakeup and periph_5v_en;
        self.pwrup_pin = pwrup and self.wakeup_pin;
        self.vcom_ctrl_pin = vcom_ctrl and self.wakeup_pin;
        if (!self.wakeup_pin) {
            self.reg_enable &= ~(enable_bits.active | enable_bits.all_hv);
        } else if (self.pwrup_pin) {
            self.reg_enable |= enable_bits.active | enable_bits.v3p3_en |
                enable_bits.vddh_en | enable_bits.vpos_en | enable_bits.vee_en | enable_bits.vneg_en;
            self.reg_enable &= ~enable_bits.standby;
        } else if (prev_pwrup and !self.pwrup_pin) {
            // PWRUP falling edge while WAKEUP stays high returns PMIC to STANDBY.
            self.reg_enable &= ~enable_bits.active;
            self.reg_enable |= enable_bits.standby;
        }
    }

    pub fn setPanelTempC(self: *Tps651851, temp_c: i8) void {
        self.panel_temp_c = temp_c;
        self.latched_temp_c = temp_c;
    }

    pub fn vcomRaw(self: *const Tps651851) u9 {
        return (@as(u9, self.reg_vcom2 & 0x01) << 8) | @as(u9, self.reg_vcom1);
    }

    pub fn vcomMilliVolts(self: *const Tps651851) i32 {
        return -@as(i32, self.vcomRaw()) * 10;
    }

    pub fn isHvActive(self: *const Tps651851) bool {
        if (!self.periph_5v_en or !self.wakeup_pin) return false;
        return self.pwrup_pin or ((self.reg_enable & enable_bits.active) != 0);
    }

    pub fn isVcomActive(self: *const Tps651851) bool {
        if (!self.isHvActive()) return false;
        return self.vcom_ctrl_pin or ((self.reg_enable & enable_bits.vcom_en) != 0);
    }

    pub fn powerGoodByte(self: *const Tps651851) u8 {
        if (!self.isHvActive()) return 0x00;
        var status: u8 = 0;
        const en = if (self.pwrup_pin) enable_bits.all_hv else self.reg_enable;
        if ((en & enable_bits.vpos_en) != 0) status |= pg_bits.vb_pg | pg_bits.vpos_pg;
        if ((en & enable_bits.vneg_en) != 0) status |= pg_bits.vn_pg | pg_bits.vneg_pg;
        if ((en & enable_bits.vddh_en) != 0) status |= pg_bits.vddh_pg;
        if ((en & enable_bits.vee_en) != 0) status |= pg_bits.vee_pg;
        return status;
    }

    pub fn pwrgoodPin(self: *const Tps651851) bool {
        if (self.fault_nack) return false;
        return self.powerGoodByte() == pg_bits.all_hv_good;
    }

    pub fn intNPin(self: *const Tps651851) bool {
        const active = (self.reg_int1 & self.reg_int_en1) != 0 or
            (self.reg_int2 & self.reg_int_en2) != 0;
        return !active;
    }

    pub fn i2cAck(self: *const Tps651851) bool {
        return !self.fault_nack and self.periph_5v_en and self.wakeup_pin;
    }

    pub fn i2cWrite(self: *Tps651851, data: []const u8) i2c.I2cError!void {
        if (!self.periph_5v_en) return error.BusIsolated;
        if (self.fault_nack or !self.wakeup_pin) return error.Nack;
        if (data.len == 0) return error.InvalidLength;
        self.reg_ptr = data[0];
        for (data[1..], 0..) |byte, idx| {
            const target: u8 = self.reg_ptr +% @as(u8, @truncate(idx));
            self.writeReg(target, byte);
        }
    }

    pub fn i2cRead(self: *Tps651851, out: []u8) i2c.I2cError!usize {
        if (!self.periph_5v_en) return error.BusIsolated;
        if (self.fault_nack or !self.wakeup_pin) return error.Nack;
        for (out, 0..) |*slot, idx| {
            const target: u8 = self.reg_ptr +% @as(u8, @truncate(idx));
            slot.* = self.readReg(target);
        }
        return out.len;
    }

    fn writeReg(self: *Tps651851, addr: u8, val: u8) void {
        switch (addr) {
            reg.enable => {
                self.reg_enable = val;
                if ((val & enable_bits.standby) != 0) {
                    self.reg_enable &= ~enable_bits.active;
                }
            },
            reg.vadj => self.reg_vadj = val & 0x07,
            reg.vcom1 => self.reg_vcom1 = val,
            reg.vcom2 => self.reg_vcom2 = val & 0x7F,
            reg.int_en1 => self.reg_int_en1 = val,
            reg.int_en2 => self.reg_int_en2 = val,
            reg.upseq0 => self.reg_upseq0 = val,
            reg.upseq1 => self.reg_upseq1 = val,
            reg.dwnseq0 => self.reg_dwnseq0 = val,
            reg.dwnseq1 => self.reg_dwnseq1 = val,
            reg.tmst1 => {
                self.reg_tmst1 = val & ~@as(u8, 0x80);
                if ((val & 0x80) != 0) {
                    self.latched_temp_c = self.panel_temp_c;
                    self.reg_tmst1 |= 0x20;
                    self.reg_int2 |= 0x01;
                }
            },
            reg.tmst2 => self.reg_tmst2 = val,
            else => {},
        }
    }

    fn readReg(self: *Tps651851, addr: u8) u8 {
        return switch (addr) {
            reg.tmst_value => @bitCast(self.latched_temp_c),
            reg.enable => self.reg_enable,
            reg.vadj => self.reg_vadj,
            reg.vcom1 => self.reg_vcom1,
            reg.vcom2 => self.reg_vcom2,
            reg.int_en1 => self.reg_int_en1,
            reg.int_en2 => self.reg_int_en2,
            reg.int1 => blk: {
                const v = self.reg_int1;
                self.reg_int1 = 0;
                break :blk v;
            },
            reg.int2 => blk: {
                const v = self.reg_int2;
                self.reg_int2 = 0;
                break :blk v;
            },
            reg.upseq0 => self.reg_upseq0,
            reg.upseq1 => self.reg_upseq1,
            reg.dwnseq0 => self.reg_dwnseq0,
            reg.dwnseq1 => self.reg_dwnseq1,
            reg.tmst1 => self.reg_tmst1,
            reg.tmst2 => self.reg_tmst2,
            reg.pg => self.powerGoodByte(),
            reg.revid => default_rev_id,
            else => 0x00,
        };
    }

    pub fn telemetry(self: *const Tps651851) RailTelemetry {
        const pg = self.powerGoodByte();
        const vpos_set: i32 = switch (self.reg_vadj & 0x07) {
            0x03 => 15000,
            0x04 => 14750,
            0x05 => 14500,
            0x06 => 14250,
            0x07 => 14000,
            else => 15000,
        };
        return .{
            .periph_5v_en = self.periph_5v_en,
            .awake = self.wakeup_pin,
            .v3p3_on = self.wakeup_pin and (self.pwrup_pin or (self.reg_enable & enable_bits.v3p3_en) != 0),
            .vpos_mv = if ((pg & pg_bits.vpos_pg) != 0) vpos_set else 0,
            .vneg_mv = if ((pg & pg_bits.vneg_pg) != 0) -vpos_set else 0,
            .vddh_mv = if ((pg & pg_bits.vddh_pg) != 0) 22000 else 0,
            .vee_mv = if ((pg & pg_bits.vee_pg) != 0) -20000 else 0,
            .vcom_mv = if (self.isVcomActive()) self.vcomMilliVolts() else 0,
            .vcom_enabled = self.isVcomActive(),
            .pwrgood = self.pwrgoodPin(),
            .temp_c = self.latched_temp_c,
            .seq_fault_count = self.seq_fault_count,
        };
    }
};

test "TPS651851 isolates I2C when PERIPH_5V_EN is low and sequences HV rails + VCOM" {
    var pmic = Tps651851{};
    pmic.setPins(false, false, false, false);
    try std.testing.expect(!pmic.i2cAck());
    try std.testing.expectError(error.BusIsolated, pmic.i2cWrite(&.{reg.revid}));

    pmic.setPins(true, true, false, false);
    try std.testing.expect(pmic.i2cAck());
    try pmic.i2cWrite(&.{reg.revid});
    var buf: [1]u8 = undefined;
    _ = try pmic.i2cRead(&buf);
    try std.testing.expectEqual(default_rev_id, buf[0]);

    try pmic.i2cWrite(&.{ reg.vcom1, 0x13, 0x01 });
    try std.testing.expectEqual(@as(i32, -2750), pmic.vcomMilliVolts());

    pmic.setPanelTempC(31);
    try pmic.i2cWrite(&.{ reg.tmst1, 0x80 });
    try pmic.i2cWrite(&.{reg.tmst_value});
    _ = try pmic.i2cRead(&buf);
    try std.testing.expectEqual(@as(i8, 31), @as(i8, @bitCast(buf[0])));

    try pmic.i2cWrite(&.{ reg.enable, enable_bits.active | enable_bits.all_hv });
    try std.testing.expect(pmic.pwrgoodPin());
    const t = pmic.telemetry();
    try std.testing.expectEqual(@as(i32, 15000), t.vpos_mv);
    try std.testing.expectEqual(@as(i32, -15000), t.vneg_mv);
    try std.testing.expectEqual(@as(i32, 22000), t.vddh_mv);
    try std.testing.expectEqual(@as(i32, -20000), t.vee_mv);
    try std.testing.expectEqual(@as(i32, -2750), t.vcom_mv);

    pmic.setNackFault(true);
    try std.testing.expect(!pmic.i2cAck());
    try std.testing.expect(!pmic.pwrgoodPin());
    try std.testing.expectError(error.Nack, pmic.i2cWrite(&.{reg.revid}));
    pmic.setNackFault(false);
    try std.testing.expect(pmic.i2cAck());
    try std.testing.expect(pmic.pwrgoodPin());
}

test "TPS651851 PWRUP falling edge powers down HV rails while keeping I2C awake and handles edge cases" {
    var pmic = Tps651851{};

    // Illegal sequence: WAKEUP without PERIPH_5V_EN, and PWRUP without WAKEUP.
    pmic.setPins(false, true, false, false);
    try std.testing.expectEqual(@as(u32, 1), pmic.seq_fault_count);
    pmic.setPins(true, false, true, false);
    try std.testing.expectEqual(@as(u32, 2), pmic.seq_fault_count);
    try std.testing.expectError(error.Nack, pmic.i2cWrite(&.{reg.revid}));

    // Power up HV via PWRUP=1, VCOM_CTRL=1 -> HV + PWRGOOD + VCOM active.
    pmic.setPins(true, true, true, true);
    try std.testing.expect(pmic.isHvActive());
    try std.testing.expect(pmic.pwrgoodPin());
    try std.testing.expect(pmic.isVcomActive());

    // Dropping PWRUP=0 while keeping WAKEUP=1 must enter STANDBY (HV off, I2C awake).
    pmic.setPins(true, true, false, false);
    try std.testing.expect(pmic.i2cAck());
    try std.testing.expect(!pmic.isHvActive());
    try std.testing.expect(!pmic.pwrgoodPin());
    try std.testing.expect(!pmic.isVcomActive());
    try std.testing.expectEqual(@as(u8, 0x00), pmic.powerGoodByte());

    // Multi-byte burst write to VCOM1+VCOM2 (9-bit VCOM = 0x114 = 276 -> -2760 mV) + invalid reg read.
    try pmic.i2cWrite(&.{ reg.vcom1, 0x14, 0x01 });
    try std.testing.expectEqual(@as(i32, -2760), pmic.vcomMilliVolts());
    try pmic.i2cWrite(&.{0x7F});
    var invalid_buf: [1]u8 = undefined;
    _ = try pmic.i2cRead(&invalid_buf);
    try std.testing.expectEqual(@as(u8, 0x00), invalid_buf[0]);

    // Empty write rejected; NACK fault injection blocks I2C and PWRGOOD until cleared.
    try std.testing.expectError(error.InvalidLength, pmic.i2cWrite(&.{}));
    pmic.fault_nack = true;
    try std.testing.expect(!pmic.i2cAck());
    try std.testing.expectError(error.Nack, pmic.i2cRead(&invalid_buf));
    pmic.fault_nack = false;

    // Temperature conversion latches panel_temp_c and asserts/clears INT2 on read.
    pmic.setPanelTempC(29);
    try pmic.i2cWrite(&.{ reg.int_en2, 0x01 });
    try pmic.i2cWrite(&.{ reg.tmst1, 0x80 });
    try std.testing.expect(!pmic.intNPin());
    var int2_val: [1]u8 = undefined;
    try pmic.i2cWrite(&.{reg.int2});
    _ = try pmic.i2cRead(&int2_val);
    try std.testing.expectEqual(@as(u8, 0x01), int2_val[0]);
    try std.testing.expect(pmic.intNPin());
}

test "TPS651851 latches, masks, and clears-on-read IRQ flags and saturates seq_fault_count" {
    var pmic = Tps651851{};
    pmic.setPins(true, true, false, false);
    try std.testing.expect(pmic.intNPin());

    // Trigger thermistor conversion -> latches reg_int2 bit 0 and asserts active-low EPD_INT_N.
    try pmic.i2cWrite(&.{ reg.tmst1, 0x80 });
    try std.testing.expect(!pmic.intNPin());

    // Mask reg_int_en2 = 0 -> EPD_INT_N deasserts while reg_int2 remains latched.
    try pmic.i2cWrite(&.{ reg.int_en2, 0x00 });
    try std.testing.expect(pmic.intNPin());

    // Unmask bit 0 -> EPD_INT_N re-asserts until clear-on-read of reg.int2.
    try pmic.i2cWrite(&.{ reg.int_en2, 0x01 });
    try std.testing.expect(!pmic.intNPin());

    var rx: [1]u8 = undefined;
    try pmic.i2cWrite(&.{reg.int2});
    try std.testing.expectEqual(@as(usize, 1), try pmic.i2cRead(&rx));
    try std.testing.expectEqual(@as(u8, 0x01), rx[0]);
    try std.testing.expect(pmic.intNPin());

    // Second read sees cleared latch.
    try pmic.i2cWrite(&.{reg.int2});
    try std.testing.expectEqual(@as(usize, 1), try pmic.i2cRead(&rx));
    try std.testing.expectEqual(@as(u8, 0x00), rx[0]);

    // seq_fault_count saturates cleanly at maxInt(u32).
    pmic.seq_fault_count = std.math.maxInt(u32);
    pmic.setPins(false, true, false, false);
    try std.testing.expectEqual(std.math.maxInt(u32), pmic.seq_fault_count);
}
