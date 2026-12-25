//! TI TMP1075DGKR virtual audio hot-zone temperature sensor (`I2C_PWR` @ 0x49).
//!
//! 12-bit signed big-endian temperature register (0.0625 C/LSB in bits [15:4])
//! with hardware comparator hysteresis between `HLIM` (default 80 C) and
//! `LLIM` (default 75 C) driving active-low `AUDIO_THERM_ALERT_N` (P108),
//! which hardware-gates `AUDIO_DESK_ACTIVE` (Safety #4).
const std = @import("std");
const i2c = @import("i2c_bus.zig");

pub const address: u7 = 0x49;
pub const default_die_id: u16 = 0x7500;

pub const reg = struct {
    pub const temp: u8 = 0x00;
    pub const cfgr: u8 = 0x01;
    pub const llim: u8 = 0x02;
    pub const hlim: u8 = 0x03;
    pub const die_id: u8 = 0x0F;
};

pub const Telemetry = struct {
    temp_mc: i32,
    hlim_mc: i32,
    llim_mc: i32,
    alert_active: bool,
    alert_n_pin: bool,
};

pub const Tmp1075 = struct {
    temp_mc: i32 = 34_000,
    hlim_mc: i32 = 80_000,
    llim_mc: i32 = 75_000,
    reg_cfgr: u16 = 0x00FF,
    alert_active: bool = false,
    fault_stuck_low: bool = false,
    reg_ptr: u8 = 0,

    pub fn i2cAck(_: *const Tmp1075) bool {
        return true;
    }

    /// Emulator fault knob: simulates stuck-low TMP1075 bus & active-low alarm.
    pub fn setStuckLowFault(self: *Tmp1075, stuck: bool) void {
        self.fault_stuck_low = stuck;
    }

    /// Emulator thermal knob: updates hot-zone temperature in milli-Celsius
    /// and evaluates TMP1075 comparator hysteresis for `AUDIO_THERM_ALERT_N`.
    pub fn setTempMilliC(self: *Tmp1075, temp_mc: i32) void {
        self.temp_mc = std.math.clamp(temp_mc, -55_000, 128_000);
        self.updateAlert();
    }

    pub fn alertNPin(self: *const Tmp1075) bool {
        if (self.fault_stuck_low) return false;
        const polarity_high = (self.reg_cfgr & 0x0400) != 0;
        return if (polarity_high) self.alert_active else !self.alert_active;
    }

    fn updateAlert(self: *Tmp1075) void {
        if (self.temp_mc >= self.hlim_mc) {
            self.alert_active = true;
        } else if (self.temp_mc <= self.llim_mc) {
            self.alert_active = false;
        }
    }

    pub fn encodeTemp12(temp_mc: i32) u16 {
        const counts: i32 = @divTrunc(temp_mc * 16, 1000);
        const clamped: i16 = @intCast(std.math.clamp(counts, -2048, 2047));
        const shifted: i16 = clamped << 4;
        return @bitCast(shifted);
    }

    pub fn decodeTemp12(raw: u16) i32 {
        const signed: i16 = @bitCast(raw);
        const counts: i32 = signed >> 4;
        return @divTrunc(counts * 1000, 16);
    }

    pub fn i2cWrite(self: *Tmp1075, data: []const u8) i2c.I2cError!void {
        if (data.len == 0) return error.InvalidLength;
        self.reg_ptr = data[0];
        if (data.len >= 3) {
            const word: u16 = (@as(u16, data[1]) << 8) | @as(u16, data[2]);
            switch (self.reg_ptr) {
                reg.cfgr => self.reg_cfgr = word,
                reg.llim => {
                    self.llim_mc = decodeTemp12(word);
                    self.updateAlert();
                },
                reg.hlim => {
                    self.hlim_mc = decodeTemp12(word);
                    self.updateAlert();
                },
                else => {},
            }
        }
    }

    pub fn i2cRead(self: *Tmp1075, out: []u8) i2c.I2cError!usize {
        if (out.len < 2) return error.InvalidLength;
        if (self.fault_stuck_low) {
            out[0] = 0x00;
            out[1] = 0x00;
            return 2;
        }
        const word: u16 = switch (self.reg_ptr) {
            reg.temp => encodeTemp12(self.temp_mc),
            reg.cfgr => self.reg_cfgr,
            reg.llim => encodeTemp12(self.llim_mc),
            reg.hlim => encodeTemp12(self.hlim_mc),
            reg.die_id => default_die_id,
            else => 0x0000,
        };
        out[0] = @truncate(word >> 8);
        out[1] = @truncate(word & 0xFF);
        return 2;
    }

    pub fn telemetry(self: *const Tmp1075) Telemetry {
        return .{
            .temp_mc = self.temp_mc,
            .hlim_mc = self.hlim_mc,
            .llim_mc = self.llim_mc,
            .alert_active = self.alert_active or self.fault_stuck_low,
            .alert_n_pin = self.alertNPin(),
        };
    }
};

test "TMP1075 encodes 12-bit temperature and trips AUDIO_THERM_ALERT_N with hysteresis" {
    var therm = Tmp1075{};
    therm.setTempMilliC(42_500);
    try std.testing.expect(therm.alertNPin());

    try therm.i2cWrite(&.{reg.temp});
    var buf: [2]u8 = undefined;
    _ = try therm.i2cRead(&buf);
    const raw: u16 = (@as(u16, buf[0]) << 8) | @as(u16, buf[1]);
    try std.testing.expectEqual(@as(i32, 42_500), Tmp1075.decodeTemp12(raw));

    therm.setTempMilliC(82_000);
    try std.testing.expect(therm.alert_active);
    try std.testing.expect(!therm.alertNPin());

    // Hysteresis holds alert until <= LLIM (75 C)
    therm.setTempMilliC(77_000);
    try std.testing.expect(therm.alert_active);
    therm.setTempMilliC(74_000);
    try std.testing.expect(!therm.alert_active);
    try std.testing.expect(therm.alertNPin());

    therm.setStuckLowFault(true);
    try std.testing.expect(!therm.alertNPin());
    try std.testing.expect(therm.telemetry().alert_active);
    try therm.i2cWrite(&.{reg.die_id});
    _ = try therm.i2cRead(&buf);
    try std.testing.expectEqual(@as(u16, 0x0000), (@as(u16, buf[0]) << 8) | buf[1]);
    therm.setStuckLowFault(false);
    try std.testing.expect(therm.alertNPin());
}
