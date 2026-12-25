//! TI OPT4001DTSR virtual ambient light sensor (`I2C_SENS` @ 0x44).
//!
//! 16-bit big-endian register interface byte-identical with
//! `libs/drivers/fw_drv_sensors/src/als.zig`: device ID `0x0121` (`0x121` in bits
//! [11:0]), exact 4-bit sample CRC over `(exponent, mantissa, counter)`,
//! `0.4375 mlux/code` encoding, threshold comparator flags, active-low
//! `ALS_INT_N` (`P011`), and live `als.lux` / CRC-fault emulator knobs.
const std = @import("std");
const i2c = @import("i2c_bus.zig");

pub const address: u7 = 0x44;
pub const expected_device_id: u12 = 0x121;
pub const default_device_id_word: u16 = 0x0121;

pub const reg = struct {
    pub const result_h: u8 = 0x00;
    pub const result_l: u8 = 0x01;
    pub const threshold_l: u8 = 0x08;
    pub const threshold_h: u8 = 0x09;
    pub const config: u8 = 0x0A;
    pub const flags: u8 = 0x0B;
    pub const status_cfg: u8 = 0x0C;
    pub const device_id: u8 = 0x11;
};

pub const RawResult = struct {
    exponent: u4,
    mantissa: u20,
    hi: u16,
    lo: u16,
    overload: bool,
};

pub const Telemetry = struct {
    milli_lux: u32,
    lux: u32,
    exponent: u4,
    counter: u4,
    config_word: u16,
    int_n_pin: bool,
    overload: bool,
};

/// Compute TI OPT4001 4-bit sample CRC over `(exponent, mantissa, counter)`.
/// Byte-identical to `fw_drv_sensors.als.computeSampleCrc`.
pub fn computeSampleCrc(exponent: u4, mantissa: u20, counter: u4) u4 {
    const r: u20 = mantissa;
    const e: u4 = exponent;
    const c: u4 = counter;

    const x0: u1 = @truncate(@popCount(e) ^ @popCount(r) ^ @popCount(c));
    const x1: u1 = @truncate(
        @popCount(c & 0b1010) ^
            @popCount(r & 0b01010101010101010101) ^
            @popCount(e & 0b1010),
    );
    const x2: u1 = @truncate(
        @popCount(c & 0b1000) ^
            @popCount(r & 0b00010001000100010001) ^
            @popCount(e & 0b1000),
    );
    const x3: u1 = @truncate(
        @popCount(r & 0b00000001000000010000) ^
            @popCount(e & 0b1000),
    );
    return (@as(u4, x3) << 3) | (@as(u4, x2) << 2) | (@as(u4, x1) << 1) | @as(u4, x0);
}

/// Encode `(exponent, mantissa, counter)` into OPT4001 `(RESULT_H, RESULT_L)` words.
pub fn encodeRawResult(exponent: u4, mantissa: u20, counter: u4) RawResult {
    const msb12: u16 = @intCast(mantissa >> 8);
    const lsb8: u16 = @intCast(mantissa & 0xFF);
    const crc = computeSampleCrc(exponent, mantissa, counter);
    return .{
        .exponent = exponent,
        .mantissa = mantissa,
        .hi = (@as(u16, exponent) << 12) | msb12,
        .lo = (lsb8 << 8) | (@as(u16, counter) << 4) | crc,
        .overload = exponent >= 12,
    };
}

/// Encode target ambient milli-lux into auto-ranged OPT4001 `(RESULT_H, RESULT_L)`
/// words matching `0.4375 mlux/code` (`(adc_codes * 4375) / 10_000`).
pub fn encodeMilliLux(milli_lux: u32, counter: u4) RawResult {
    const target_codes: u64 = (@as(u64, milli_lux) * 10_000 + 4374) / 4375;
    var exp: u4 = 0;
    while (exp < 11) : (exp += 1) {
        const shift: u6 = exp;
        const ceil_add: u64 = (@as(u64, 1) << shift) - 1;
        const mant = (target_codes + ceil_add) >> shift;
        if (mant <= 0xFFFFF) {
            return encodeRawResult(exp, @intCast(mant), counter);
        }
    }
    const max_mant = (target_codes + ((@as(u64, 1) << 11) - 1)) >> 11;
    if (max_mant <= 0xFFFFF) {
        return encodeRawResult(11, @intCast(max_mant), counter);
    }
    return encodeRawResult(12, 0xFFFFF, counter);
}

/// Decode OPT4001 `(RESULT_H, RESULT_L)` back into milli-lux for self-tests.
pub fn decodeMilliLux(hi: u16, lo: u16) u32 {
    const exponent: u4 = @truncate(hi >> 12);
    const msb12: u20 = hi & 0x0FFF;
    const lsb8: u20 = (lo >> 8) & 0xFF;
    const mantissa: u20 = (msb12 << 8) | lsb8;
    const shift: u6 = @min(@as(u6, exponent), 11);
    const adc_codes: u64 = @as(u64, mantissa) << shift;
    const mlux_u64: u64 = (adc_codes * 4375) / 10_000;
    return @intCast(@min(mlux_u64, std.math.maxInt(u32)));
}

pub const Opt4001 = struct {
    milli_lux: u32 = 150_000,
    sample_counter: u4 = 0,
    config_word: u16 = 0x3238,
    threshold_l: u16 = 0x0000,
    threshold_h: u16 = 0xBFFF,
    status_cfg: u16 = 0x8011,
    flags: u16 = 0x0004,
    corrupt_crc: bool = false,
    reg_ptr: u8 = 0,

    pub fn i2cAck(_: *const Opt4001) bool {
        return true;
    }

    /// Emulator knob: sets ambient illuminance in whole lux (`als.lux`).
    pub fn setLux(self: *Opt4001, lux: u32) void {
        const mlux: u64 = @as(u64, lux) * 1000;
        self.setMilliLux(@intCast(@min(mlux, std.math.maxInt(u32))));
    }

    /// Emulator knob: sets ambient illuminance in milli-lux.
    pub fn setMilliLux(self: *Opt4001, milli_lux: u32) void {
        self.milli_lux = milli_lux;
        self.sample_counter +%= 1;
        self.updateFlags();
    }

    /// Emulator fault knob: flips LSB of the 4-bit sample CRC when true.
    pub fn injectCrcFault(self: *Opt4001, corrupt: bool) void {
        self.corrupt_crc = corrupt;
    }

    pub fn rawSample(self: *const Opt4001) RawResult {
        var res = encodeMilliLux(self.milli_lux, self.sample_counter);
        if (self.corrupt_crc) {
            res.lo ^= 0x0001;
        }
        return res;
    }

    fn updateFlags(self: *Opt4001) void {
        const res = encodeMilliLux(self.milli_lux, self.sample_counter);
        var f: u16 = 0x0004; // CONVERSION_READY_FLAG
        if (res.overload) f |= 0x0008;
        if (res.hi > self.threshold_h) f |= 0x0002;
        if (res.hi < self.threshold_l) f |= 0x0001;
        self.flags = f;
    }

    /// `ALS_INT_N` (`P011`): active-low by default (`config_word` bit 2 = 0).
    pub fn intNPin(self: *const Opt4001) bool {
        const int_active = (self.flags & 0x0003) != 0;
        const active_high = (self.config_word & 0x0004) != 0;
        return if (active_high) int_active else !int_active;
    }

    fn readWord(self: *const Opt4001, r: u8) u16 {
        return switch (r) {
            reg.result_h => self.rawSample().hi,
            reg.result_l => self.rawSample().lo,
            reg.threshold_l => self.threshold_l,
            reg.threshold_h => self.threshold_h,
            reg.config => self.config_word,
            reg.flags => self.flags,
            reg.status_cfg => self.status_cfg,
            reg.device_id => default_device_id_word,
            else => 0x0000,
        };
    }

    pub fn i2cWrite(self: *Opt4001, data: []const u8) i2c.I2cError!void {
        if (data.len == 0) return error.InvalidLength;
        if (data.len > 1 and (data.len - 1) % 2 != 0) return error.InvalidLength;
        self.reg_ptr = data[0];
        var off: usize = 1;
        var r = self.reg_ptr;
        while (data.len - off >= 2) : (off += 2) {
            const word: u16 = (@as(u16, data[off]) << 8) | @as(u16, data[off + 1]);
            switch (r) {
                reg.threshold_l => {
                    self.threshold_l = word;
                    self.updateFlags();
                },
                reg.threshold_h => {
                    self.threshold_h = word;
                    self.updateFlags();
                },
                reg.config => self.config_word = word,
                reg.status_cfg => self.status_cfg = word,
                else => {},
            }
            r +%= 1;
        }
    }

    pub fn i2cRead(self: *Opt4001, dst: []u8) i2c.I2cError!usize {
        var i: usize = 0;
        while (i < dst.len) {
            const word = self.readWord(self.reg_ptr);
            dst[i] = @truncate(word >> 8);
            i += 1;
            if (i < dst.len) {
                dst[i] = @truncate(word);
                i += 1;
            }
            if (self.reg_ptr == reg.flags) {
                self.flags &= ~@as(u16, 0x0003);
            }
            self.reg_ptr +%= 1;
        }
        return i;
    }

    pub fn telemetry(self: *const Opt4001) Telemetry {
        const res = self.rawSample();
        return .{
            .milli_lux = self.milli_lux,
            .lux = self.milli_lux / 1000,
            .exponent = res.exponent,
            .counter = self.sample_counter,
            .config_word = self.config_word,
            .int_n_pin = self.intNPin(),
            .overload = res.overload,
        };
    }
};

test "OPT4001 serves 0x0121 device ID, valid 4-bit CRC, and exact lux round-trip" {
    var als = Opt4001{};
    var buf: [2]u8 = undefined;

    try als.i2cWrite(&.{reg.device_id});
    try std.testing.expectEqual(@as(usize, 2), try als.i2cRead(&buf));
    const dev_id: u16 = (@as(u16, buf[0]) << 8) | buf[1];
    try std.testing.expectEqual(default_device_id_word, dev_id);
    try std.testing.expectEqual(expected_device_id, @as(u12, @truncate(dev_id & 0x0FFF)));

    const cases = [_]u32{ 0, 1, 25, 140, 500, 2000, 50_000 };
    for (cases) |lux| {
        als.setLux(lux);
        try als.i2cWrite(&.{reg.result_h});
        try std.testing.expectEqual(@as(usize, 2), try als.i2cRead(&buf));
        const hi: u16 = (@as(u16, buf[0]) << 8) | buf[1];
        try als.i2cWrite(&.{reg.result_l});
        try std.testing.expectEqual(@as(usize, 2), try als.i2cRead(&buf));
        const lo: u16 = (@as(u16, buf[0]) << 8) | buf[1];

        const exp: u4 = @truncate(hi >> 12);
        const mant: u20 = (@as(u20, hi & 0x0FFF) << 8) | ((lo >> 8) & 0xFF);
        const cnt: u4 = @truncate((lo >> 4) & 0x0F);
        const crc: u4 = @truncate(lo & 0x0F);
        try std.testing.expectEqual(computeSampleCrc(exp, mant, cnt), crc);
        try std.testing.expectEqual(lux, decodeMilliLux(hi, lo) / 1000);
    }

    // Corrupt CRC knob must flip the transmitted CRC nibble.
    als.setLux(140);
    const clean = als.rawSample();
    als.injectCrcFault(true);
    const bad = als.rawSample();
    try std.testing.expectEqual(clean.lo ^ 0x0001, bad.lo);
}

test "OPT4001 config write/readback and threshold interrupt polarity" {
    var als = Opt4001{};
    try als.i2cWrite(&.{ reg.config, 0x32, 0x38 });
    var buf: [2]u8 = undefined;
    try als.i2cWrite(&.{reg.config});
    try std.testing.expectEqual(@as(usize, 2), try als.i2cRead(&buf));
    try std.testing.expectEqual(@as(u16, 0x3238), (@as(u16, buf[0]) << 8) | buf[1]);

    // Set tight high threshold and cross it -> active-low ALS_INT_N asserts LOW.
    try als.i2cWrite(&.{ reg.threshold_h, 0x10, 0x00 });
    als.setLux(2000);
    try std.testing.expect(!als.intNPin());

    // Reading FLAGS clears threshold latch and releases ALS_INT_N HIGH.
    try als.i2cWrite(&.{reg.flags});
    try std.testing.expectEqual(@as(usize, 2), try als.i2cRead(&buf));
    try std.testing.expect(((@as(u16, buf[0]) << 8) | buf[1]) & 0x0002 != 0);
    try std.testing.expect(als.intNPin());
}

test "OPT4001 multi-word burst write, odd-length guard, CRC fault toggle, and flags clear-on-read" {
    var als = Opt4001{};

    // Multi-word burst write across THRESHOLD_L (0x08), THRESHOLD_H (0x09), CONFIG (0x0A).
    try als.i2cWrite(&.{ reg.threshold_l, 0x00, 0x05, 0x00, 0x10, 0x32, 0x38 });
    try std.testing.expectEqual(@as(u16, 0x0005), als.threshold_l);
    try std.testing.expectEqual(@as(u16, 0x0010), als.threshold_h);
    try std.testing.expectEqual(@as(u16, 0x3238), als.config_word);

    // Odd-length write and empty write rejected.
    try std.testing.expectError(error.InvalidLength, als.i2cWrite(&.{}));
    try std.testing.expectError(error.InvalidLength, als.i2cWrite(&.{ reg.config, 0x32 }));

    // High-threshold breach sets flags bit 1 and asserts active-low ALS_INT_N; reading flags clears it.
    als.setLux(500);
    try std.testing.expect((als.flags & 0x0002) != 0);
    try std.testing.expect(!als.intNPin());
    try als.i2cWrite(&.{reg.flags});
    var fbuf: [2]u8 = undefined;
    _ = try als.i2cRead(&fbuf);
    try std.testing.expect((std.mem.readInt(u16, &fbuf, .big) & 0x0002) != 0);
    try std.testing.expectEqual(@as(u16, 0), als.flags & 0x0003);
    try std.testing.expect(als.intNPin());

    // CRC fault injection flips nibble; invalid register reads 0x0000.
    als.injectCrcFault(true);
    const bad = als.rawSample();
    const exp: u4 = @truncate(bad.hi >> 12);
    const mant: u20 = (@as(u20, bad.hi & 0x0FFF) << 8) | ((bad.lo >> 8) & 0xFF);
    const cnt: u4 = @truncate((bad.lo >> 4) & 0x0F);
    const crc: u4 = @truncate(bad.lo & 0x0F);
    try std.testing.expect(computeSampleCrc(exp, mant, cnt) != crc);

    try als.i2cWrite(&.{0x7F});
    var inv: [2]u8 = undefined;
    _ = try als.i2cRead(&inv);
    try std.testing.expectEqual(@as(u16, 0x0000), std.mem.readInt(u16, &inv, .big));
}

test "OPT4001 rejects empty/odd writes and updates multi-register pairs cleanly" {
    var als = Opt4001{};
    try std.testing.expectError(error.InvalidLength, als.i2cWrite(&.{}));
    try std.testing.expectError(error.InvalidLength, als.i2cWrite(&.{ reg.threshold_l, 0x12 }));
    try als.i2cWrite(&.{ reg.threshold_l, 0x01, 0x02, 0x03, 0x04 });
    try std.testing.expectEqual(@as(u16, 0x0102), als.threshold_l);
    try std.testing.expectEqual(@as(u16, 0x0304), als.threshold_h);
}
