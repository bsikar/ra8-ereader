//! Maxim MAX17261METD+T virtual 2S ModelGauge m5 EZ Fuel Gauge (`I2C_PWR`
//! @ 0x36, always-on `2S_PACK_AON`, 10 mOhm sense resistor).
//!
//! 16-bit little-endian I2C register file exposing SoC, per-cell & 2S pack
//! voltage, instantaneous/average current, temperature, TTE/TTF, alert pin
//! (`GAUGE_ALERT_N`), and J201 3.0 A continuous discharge cap monitoring.
const std = @import("std");
const i2c = @import("i2c_bus.zig");

pub const address: u7 = 0x36;
pub const default_dev_name: u16 = 0x4033;
pub const j201_max_discharge_ma: u16 = 3000;

pub const reg = struct {
    pub const status: u8 = 0x00;
    pub const valrt_th: u8 = 0x01;
    pub const talrt_th: u8 = 0x02;
    pub const salrt_th: u8 = 0x03;
    pub const rep_cap: u8 = 0x05;
    pub const rep_soc: u8 = 0x06;
    pub const temp: u8 = 0x08;
    pub const vcell: u8 = 0x09;
    pub const current: u8 = 0x0A;
    pub const avg_current: u8 = 0x0B;
    pub const full_cap_rep: u8 = 0x10;
    pub const tte: u8 = 0x11;
    pub const design_cap: u8 = 0x18;
    pub const avg_vcell: u8 = 0x19;
    pub const ttf: u8 = 0x20;
    pub const dev_name: u8 = 0x21;
};

pub const Telemetry = struct {
    soc_pct: u8,
    pack_mv: u16,
    cell_mv: u16,
    current_ma: i16,
    temp_mc: i32,
    remaining_mah: u16,
    design_cap_mah: u16,
    alert_active: bool,
    j201_overcurrent: bool,
};

pub const Max17261 = struct {
    soc_pct: u8 = 82,
    pack_mv: u16 = 7800,
    current_ma: i16 = -280,
    temp_mc: i32 = 26_000,
    design_cap_mah: u16 = 3500,

    reg_salrt_th: u16 = 0xFF0A,
    reg_valrt_th: u16 = 0xFF96,
    reg_talrt_th: u16 = 0x3C00,
    reg_status: u16 = 0x0000,
    reg_ptr: u8 = 0,

    pub fn i2cAck(_: *const Max17261) bool {
        return true;
    }

    pub fn setBattery(self: *Max17261, soc_pct: u8, pack_mv: u16, current_ma: i16, temp_mc: i32) void {
        self.soc_pct = @min(soc_pct, 100);
        self.pack_mv = pack_mv;
        self.current_ma = current_ma;
        self.temp_mc = temp_mc;
        self.refreshAlerts();
    }

    pub fn exceedsJ201DischargeLimit(self: *const Max17261) bool {
        return self.current_ma < -@as(i16, @intCast(j201_max_discharge_ma));
    }

    pub fn alertActive(self: *const Max17261) bool {
        const min_soc: u8 = @truncate(self.reg_salrt_th & 0xFF);
        return self.soc_pct < min_soc or (self.reg_status & 0x0400) != 0;
    }

    pub fn alertNPin(self: *const Max17261) bool {
        return !self.alertActive();
    }

    fn refreshAlerts(self: *Max17261) void {
        const min_soc: u8 = @truncate(self.reg_salrt_th & 0xFF);
        if (self.soc_pct < min_soc) {
            self.reg_status |= 0x0400;
        } else {
            self.reg_status &= ~@as(u16, 0x0400);
        }
    }

    pub fn i2cWrite(self: *Max17261, data: []const u8) i2c.I2cError!void {
        if (data.len == 0) return error.InvalidLength;
        self.reg_ptr = data[0];
        if (data.len >= 3) {
            const word: u16 = @as(u16, data[1]) | (@as(u16, data[2]) << 8);
            self.writeWord(self.reg_ptr, word);
        }
    }

    pub fn i2cRead(self: *Max17261, out: []u8) i2c.I2cError!usize {
        if (out.len < 2) return error.InvalidLength;
        var offset: usize = 0;
        var r = self.reg_ptr;
        while (offset + 1 < out.len) : (offset += 2) {
            const w = self.readWord(r);
            out[offset] = @truncate(w & 0xFF);
            out[offset + 1] = @truncate(w >> 8);
            r +%= 1;
        }
        return offset;
    }

    fn writeWord(self: *Max17261, addr: u8, val: u16) void {
        switch (addr) {
            reg.status => self.reg_status &= val,
            reg.valrt_th => self.reg_valrt_th = val,
            reg.talrt_th => self.reg_talrt_th = val,
            reg.salrt_th => {
                self.reg_salrt_th = val;
                self.refreshAlerts();
            },
            reg.design_cap => self.design_cap_mah = val / 2,
            else => {},
        }
    }

    fn readWord(self: *const Max17261, addr: u8) u16 {
        const cell_mv: u32 = self.pack_mv / 2;
        const vcell_raw: u16 = @intCast(@min((cell_mv * 1000) * 8 / 625, 0xFFFF));
        const curr_raw_i32: i32 = @divTrunc(@as(i32, self.current_ma) * 64, 10);
        const curr_raw: u16 = @bitCast(@as(i16, @intCast(std.math.clamp(curr_raw_i32, -32768, 32767))));
        const temp_raw_i32: i32 = @divTrunc(self.temp_mc * 256, 1000);
        const temp_raw: u16 = @bitCast(@as(i16, @intCast(std.math.clamp(temp_raw_i32, -32768, 32767))));
        const rem_mah: u16 = @intCast((@as(u32, self.design_cap_mah) * self.soc_pct) / 100);

        return switch (addr) {
            reg.status => self.reg_status,
            reg.valrt_th => self.reg_valrt_th,
            reg.talrt_th => self.reg_talrt_th,
            reg.salrt_th => self.reg_salrt_th,
            reg.rep_cap => rem_mah * 2,
            reg.rep_soc => @as(u16, self.soc_pct) << 8,
            reg.temp => temp_raw,
            reg.vcell, reg.avg_vcell => vcell_raw,
            reg.current, reg.avg_current => curr_raw,
            reg.full_cap_rep, reg.design_cap => self.design_cap_mah * 2,
            reg.tte => if (self.current_ma < 0)
                @intCast(@min((@as(u32, rem_mah) * 3600) / (@as(u32, @intCast(-self.current_ma)) * 6), 0xFFFF))
            else
                0xFFFF,
            reg.ttf => if (self.current_ma > 0)
                @intCast(@min((@as(u32, self.design_cap_mah -| rem_mah) * 3600) / (@as(u32, @intCast(self.current_ma)) * 6), 0xFFFF))
            else
                0xFFFF,
            reg.dev_name => default_dev_name,
            else => 0x0000,
        };
    }

    pub fn telemetry(self: *const Max17261) Telemetry {
        return .{
            .soc_pct = self.soc_pct,
            .pack_mv = self.pack_mv,
            .cell_mv = self.pack_mv / 2,
            .current_ma = self.current_ma,
            .temp_mc = self.temp_mc,
            .remaining_mah = @intCast((@as(u32, self.design_cap_mah) * self.soc_pct) / 100),
            .design_cap_mah = self.design_cap_mah,
            .alert_active = self.alertActive(),
            .j201_overcurrent = self.exceedsJ201DischargeLimit(),
        };
    }
};

test "MAX17261 encodes SoC, cell voltage, current, and J201 discharge limit" {
    var fg = Max17261{};
    fg.setBattery(65, 7700, -1200, 28_500);

    try fg.i2cWrite(&.{reg.rep_soc});
    var buf: [2]u8 = undefined;
    _ = try fg.i2cRead(&buf);
    const soc_raw: u16 = @as(u16, buf[0]) | (@as(u16, buf[1]) << 8);
    try std.testing.expectEqual(@as(u8, 65), @as(u8, @truncate(soc_raw >> 8)));

    try fg.i2cWrite(&.{reg.dev_name});
    _ = try fg.i2cRead(&buf);
    const dev: u16 = @as(u16, buf[0]) | (@as(u16, buf[1]) << 8);
    try std.testing.expectEqual(default_dev_name, dev);

    fg.setBattery(5, 6500, -3400, 32_000);
    try std.testing.expect(!fg.alertNPin());
    try std.testing.expect(fg.exceedsJ201DischargeLimit());
}
