//! STMicro LIS2DTW12TR virtual 3-axis accelerometer (`I2C_SENS` @ 0x18).
//!
//! Register map and 14-bit signed left-justified little-endian axis encoding
//! byte-identical with `libs/drivers/fw_drv_sensors/src/accel.zig`: `0x44` WHO_AM_I,
//! `CTRL1`/`CTRL2` (`IF_ADD_INC`)/`CTRL6` (`FS` 2g/4g/8g/16g), 6-byte burst
//! `OUT_X_L..OUT_Z_H`, and live `accel.orientation` & `accel.drop` knobs.
const std = @import("std");
const i2c = @import("i2c_bus.zig");

pub const address: u7 = 0x18;
pub const expected_who_am_i: u8 = 0x44;

pub const reg = struct {
    pub const out_t_l: u8 = 0x0D;
    pub const out_t_h: u8 = 0x0E;
    pub const who_am_i: u8 = 0x0F;
    pub const ctrl1: u8 = 0x20;
    pub const ctrl2: u8 = 0x21;
    pub const ctrl3: u8 = 0x22;
    pub const ctrl4_int1: u8 = 0x23;
    pub const ctrl5_int2: u8 = 0x24;
    pub const ctrl6: u8 = 0x25;
    pub const out_t: u8 = 0x26;
    pub const status: u8 = 0x27;
    pub const out_x_l: u8 = 0x28;
    pub const out_x_h: u8 = 0x29;
    pub const out_y_l: u8 = 0x2A;
    pub const out_y_h: u8 = 0x2B;
    pub const out_z_l: u8 = 0x2C;
    pub const out_z_h: u8 = 0x2D;
};

pub const FullScale = enum(u2) {
    g2 = 0,
    g4 = 1,
    g8 = 2,
    g16 = 3,

    /// Sensitivity in micro-g per 14-bit LSB (matches `fw_drv_sensors.accel`).
    pub fn ugPerLsb(self: FullScale) i32 {
        return switch (self) {
            .g2 => 244,
            .g4 => 488,
            .g8 => 976,
            .g16 => 1952,
        };
    }
};

pub const OrientationPreset = enum(u8) {
    portrait = 0,
    landscape_cw = 1,
    portrait_inv = 2,
    landscape_ccw = 3,
    flat = 4,

    pub fn label(self: OrientationPreset) []const u8 {
        return switch (self) {
            .portrait => "portrait",
            .landscape_cw => "landscape_cw",
            .portrait_inv => "portrait_inv",
            .landscape_ccw => "landscape_ccw",
            .flat => "flat",
        };
    }

    pub fn gravityMg(self: OrientationPreset) struct { x: i32, y: i32, z: i32 } {
        return switch (self) {
            .portrait => .{ .x = 0, .y = 1000, .z = 50 },
            .landscape_cw => .{ .x = 1000, .y = 0, .z = 50 },
            .portrait_inv => .{ .x = 0, .y = -1000, .z = 50 },
            .landscape_ccw => .{ .x = -1000, .y = 0, .z = 50 },
            .flat => .{ .x = 0, .y = 0, .z = 1000 },
        };
    }
};

pub const DropPhase = enum(u8) {
    none = 0,
    freefall = 1,
    impact = 2,

    pub fn label(self: DropPhase) []const u8 {
        return switch (self) {
            .none => "none",
            .freefall => "freefall",
            .impact => "impact",
        };
    }
};

pub const Telemetry = struct {
    x_mg: i32,
    y_mg: i32,
    z_mg: i32,
    orientation: OrientationPreset,
    drop: DropPhase,
    full_scale: FullScale,
};

/// Encode milli-g into 14-bit left-justified signed LIS2DTW12 word.
/// Byte-identical to `fw_drv_sensors.accel.encodeAxisRaw`.
pub fn encodeAxisRaw(mg: i32, fs: FullScale) u16 {
    const counts_14: i64 = @divTrunc(@as(i64, mg) * 1000, fs.ugPerLsb());
    const clamped: i16 = @intCast(std.math.clamp(counts_14, -8192, 8191));
    return @bitCast(clamped << 2);
}

/// Decode 14-bit left-justified signed LIS2DTW12 word into milli-g.
pub fn decodeAxisMg(raw: u16, fs: FullScale) i32 {
    const signed: i16 = @bitCast(raw);
    const counts_14: i32 = signed >> 2;
    return @divTrunc(counts_14 * fs.ugPerLsb(), 1000);
}

pub const Lis2dtw12 = struct {
    x_mg: i32 = 0,
    y_mg: i32 = 1000,
    z_mg: i32 = 50,
    temp_mc: i32 = 25_000,
    orientation: OrientationPreset = .portrait,
    drop: DropPhase = .none,

    ctrl1: u8 = 0x44, // 50 Hz, high-performance
    ctrl2: u8 = 0x0C, // BDU + IF_ADD_INC
    ctrl3: u8 = 0x00,
    ctrl4_int1: u8 = 0x00,
    ctrl5_int2: u8 = 0x00,
    ctrl6: u8 = 0x14, // +/-4g, low-noise
    reg_ptr: u8 = 0,

    pub fn i2cAck(_: *const Lis2dtw12) bool {
        return true;
    }

    pub fn fullScale(self: *const Lis2dtw12) FullScale {
        return @fromBackingInt(@intCast(@as(u2, @truncate((self.ctrl6 >> 4) & 0x03))));
    }

    /// Emulator knob: sets explicit 3-axis acceleration in milli-g.
    pub fn setAxesMg(self: *Lis2dtw12, x_mg: i32, y_mg: i32, z_mg: i32) void {
        self.x_mg = x_mg;
        self.y_mg = y_mg;
        self.z_mg = z_mg;
    }

    /// Emulator knob (`accel.orientation`): applies gravity vector for a preset.
    pub fn setOrientation(self: *Lis2dtw12, preset: OrientationPreset) void {
        self.orientation = preset;
        self.drop = .none;
        const g = preset.gravityMg();
        self.x_mg = g.x;
        self.y_mg = g.y;
        self.z_mg = g.z;
    }

    /// Emulator knob (`accel.drop`): injects free-fall (<350 mg), high-G impact
    /// (>3500 mg), or restores normal orientation gravity.
    pub fn injectDrop(self: *Lis2dtw12, phase: DropPhase) void {
        self.drop = phase;
        switch (phase) {
            .none => {
                const g = self.orientation.gravityMg();
                self.x_mg = g.x;
                self.y_mg = g.y;
                self.z_mg = g.z;
            },
            .freefall => {
                self.x_mg = 30;
                self.y_mg = 40;
                self.z_mg = 20;
            },
            .impact => {
                self.x_mg = 3700;
                self.y_mg = 900;
                self.z_mg = 400;
            },
        }
    }

    pub fn clearDrop(self: *Lis2dtw12) void {
        if (self.drop != .none) self.injectDrop(.none);
    }

    fn encodeTemp12(self: *const Lis2dtw12) u16 {
        const delta_mc = self.temp_mc - 25_000;
        const counts: i32 = @divTrunc(delta_mc * 16, 1000);
        const clamped: i16 = @intCast(std.math.clamp(counts, -2048, 2047));
        return @bitCast(clamped << 4);
    }

    fn statusByte(self: *const Lis2dtw12) u8 {
        var st: u8 = 0;
        if ((self.ctrl1 & 0xF0) != 0) st |= 0x01; // DRDY
        if (self.drop == .freefall) st |= 0x04; // FF_IA
        return st;
    }

    fn readRegByte(self: *const Lis2dtw12, r: u8) u8 {
        const fs = self.fullScale();
        const rx = encodeAxisRaw(self.x_mg, fs);
        const ry = encodeAxisRaw(self.y_mg, fs);
        const rz = encodeAxisRaw(self.z_mg, fs);
        const rt = self.encodeTemp12();
        return switch (r) {
            reg.out_t_l => @truncate(rt),
            reg.out_t_h => @truncate(rt >> 8),
            reg.who_am_i => expected_who_am_i,
            reg.ctrl1 => self.ctrl1,
            reg.ctrl2 => self.ctrl2,
            reg.ctrl3 => self.ctrl3,
            reg.ctrl4_int1 => self.ctrl4_int1,
            reg.ctrl5_int2 => self.ctrl5_int2,
            reg.ctrl6 => self.ctrl6,
            reg.out_t => @truncate(rt >> 8),
            reg.status => self.statusByte(),
            reg.out_x_l => @truncate(rx),
            reg.out_x_h => @truncate(rx >> 8),
            reg.out_y_l => @truncate(ry),
            reg.out_y_h => @truncate(ry >> 8),
            reg.out_z_l => @truncate(rz),
            reg.out_z_h => @truncate(rz >> 8),
            else => 0x00,
        };
    }

    pub fn i2cWrite(self: *Lis2dtw12, data: []const u8) i2c.I2cError!void {
        if (data.len == 0) return error.InvalidLength;
        self.reg_ptr = data[0];
        var ptr = self.reg_ptr;
        for (data[1..]) |val| {
            switch (ptr) {
                reg.ctrl1 => self.ctrl1 = val,
                reg.ctrl2 => {
                    if ((val & 0x40) != 0) {
                        // DS12107 s7.5: SOFT_RESET restores control registers and self-clears bit 6.
                        self.ctrl1 = 0x44;
                        self.ctrl2 = 0x0C;
                        self.ctrl3 = 0x00;
                        self.ctrl4_int1 = 0x00;
                        self.ctrl5_int2 = 0x00;
                        self.ctrl6 = 0x14;
                    } else {
                        self.ctrl2 = val;
                    }
                },
                reg.ctrl3 => self.ctrl3 = val,
                reg.ctrl4_int1 => self.ctrl4_int1 = val,
                reg.ctrl5_int2 => self.ctrl5_int2 = val,
                reg.ctrl6 => self.ctrl6 = val,
                else => {},
            }
            if ((self.ctrl2 & 0x04) != 0) ptr +%= 1;
        }
    }

    pub fn i2cRead(self: *Lis2dtw12, dst: []u8) i2c.I2cError!usize {
        const auto_inc = (self.ctrl2 & 0x04) != 0;
        for (dst) |*slot| {
            slot.* = self.readRegByte(self.reg_ptr);
            if (auto_inc) self.reg_ptr +%= 1;
        }
        return dst.len;
    }

    pub fn telemetry(self: *const Lis2dtw12) Telemetry {
        return .{
            .x_mg = self.x_mg,
            .y_mg = self.y_mg,
            .z_mg = self.z_mg,
            .orientation = self.orientation,
            .drop = self.drop,
            .full_scale = self.fullScale(),
        };
    }
};

test "LIS2DTW12 serves 0x44 WHO_AM_I and 6-byte burst signed 14-bit axes across FullScale" {
    var acc = Lis2dtw12{};
    var id_buf: [1]u8 = undefined;
    try acc.i2cWrite(&.{reg.who_am_i});
    try std.testing.expectEqual(@as(usize, 1), try acc.i2cRead(&id_buf));
    try std.testing.expectEqual(expected_who_am_i, id_buf[0]);

    // Configure +/-8g with BDU + IF_ADD_INC.
    try acc.i2cWrite(&.{ reg.ctrl2, 0x0C });
    try acc.i2cWrite(&.{ reg.ctrl6, 0x24 });
    try acc.i2cWrite(&.{ reg.ctrl1, 0x44 });
    try std.testing.expectEqual(FullScale.g8, acc.fullScale());

    acc.setAxesMg(-1000, 500, 250);
    var raw: [6]u8 = undefined;
    try acc.i2cWrite(&.{reg.out_x_l});
    try std.testing.expectEqual(@as(usize, 6), try acc.i2cRead(&raw));

    const rx = std.mem.readInt(u16, raw[0..2], .little);
    const ry = std.mem.readInt(u16, raw[2..4], .little);
    const rz = std.mem.readInt(u16, raw[4..6], .little);
    const x_mg = decodeAxisMg(rx, .g8);
    const y_mg = decodeAxisMg(ry, .g8);
    const z_mg = decodeAxisMg(rz, .g8);
    try std.testing.expect(x_mg <= -995 and x_mg >= -1005);
    try std.testing.expect(y_mg >= 495 and y_mg <= 505);
    try std.testing.expect(z_mg >= 245 and z_mg <= 255);
}

test "LIS2DTW12 orientation and drop injection knobs update axes and status" {
    var acc = Lis2dtw12{};
    acc.setOrientation(.landscape_cw);
    try std.testing.expectEqual(@as(i32, 1000), acc.x_mg);
    try std.testing.expectEqual(@as(i32, 0), acc.y_mg);

    acc.injectDrop(.freefall);
    var st: [1]u8 = undefined;
    try acc.i2cWrite(&.{reg.status});
    try std.testing.expectEqual(@as(usize, 1), try acc.i2cRead(&st));
    try std.testing.expect((st[0] & 0x04) != 0);
    try std.testing.expect(acc.x_mg < 100 and acc.y_mg < 100 and acc.z_mg < 100);

    acc.injectDrop(.impact);
    try std.testing.expect(acc.x_mg >= 3500);

    acc.clearDrop();
    try std.testing.expectEqual(DropPhase.none, acc.drop);
    try std.testing.expectEqual(@as(i32, 1000), acc.x_mg);
}

test "LIS2DTW12 extreme i32 encoding, CTRL2 SOFT_RESET self-clear, and IF_ADD_INC=0 burst behavior" {
    try std.testing.expectEqual(@as(u16, 0x7FFC), encodeAxisRaw(std.math.maxInt(i32), .g4));
    try std.testing.expectEqual(@as(u16, 0x8000), encodeAxisRaw(std.math.minInt(i32), .g4));

    var acc = Lis2dtw12{};
    try std.testing.expectError(error.InvalidLength, acc.i2cWrite(&.{}));

    // Disable IF_ADD_INC (bit 2 = 0): repeated read of WHO_AM_I must not auto-increment.
    try acc.i2cWrite(&.{ reg.ctrl2, 0x08 });
    try acc.i2cWrite(&.{reg.who_am_i});
    var who: [3]u8 = undefined;
    _ = try acc.i2cRead(&who);
    try std.testing.expectEqualSlices(u8, &.{ 0x44, 0x44, 0x44 }, &who);

    // Modify CTRL6 then issue CTRL2 SOFT_RESET (0x40): restores defaults and self-clears bit 6.
    try acc.i2cWrite(&.{ reg.ctrl6, 0x34 });
    try std.testing.expectEqual(FullScale.g16, acc.fullScale());
    try acc.i2cWrite(&.{ reg.ctrl2, 0x40 });
    try std.testing.expectEqual(@as(u8, 0x0C), acc.ctrl2);
    try std.testing.expectEqual(FullScale.g4, acc.fullScale());

    // Invalid register reads 0x00.
    try acc.i2cWrite(&.{0x7F});
    var inv: [1]u8 = undefined;
    _ = try acc.i2cRead(&inv);
    try std.testing.expectEqual(@as(u8, 0x00), inv[0]);
}
