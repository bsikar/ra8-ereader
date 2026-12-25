//! Shared I2C bus primitives and Rev 1 bus IDs for `bsikar/ra8-ereader`.
const std = @import("std");

pub const BusId = enum(u8) {
    /// IIC2_A (P709 SCL / P708 SDA): TPS25751A (0x20), TPS25751B (0x21),
    /// TPS61052 (0x33), MAX17261 (0x36), TMP1075 (0x49), TPS651851 (0x68).
    i2c_pwr = 0,
    /// IIC0_A (P410 SCL / P409 SDA): LIS2DTW12 (0x18), TT21100 (0x24),
    /// XU316 (0x42), OPT4001 (0x44), ES9039Q2M (0x48), TLV320ADC5120 (0x4E).
    i2c_sens = 1,
    /// IIC1_A (P512 SCL / P511 SDA): IMX708 (0x1A), DW9807 (0x0C), OV5640 (0x3C).
    iic1_cam = 2,
    /// Private TPS25751 Port A local controller bus: CAT24C512 (0x50) + BQ25798 (0x6B).
    i2c_pd_local = 3,
    /// Private TPS25751 Port B local controller bus: CAT24C512 (0x50).
    i2c_pdb_local = 4,
};

pub const I2cError = error{
    Nack,
    BusIsolated,
    InvalidLength,
    UnsupportedCommand,
};

/// Generic byte-stream transaction framing buffer bridging single-byte RIIC
/// callbacks (`write(byte)` / `read(dst)` / `stop()` / `acks()`) to any
/// slice-oriented virtual IC implementing `i2cAck`, `i2cWrite`, and `i2cRead`.
pub fn StreamBridge(comptime DeviceType: type) type {
    return struct {
        const Self = @This();

        device: *DeviceType = undefined,
        tx_buf: [80]u8 = @splat(0),
        tx_len: usize = 0,
        attached: bool = false,

        pub fn bind(self: *Self, dev: *DeviceType) void {
            self.device = dev;
            self.tx_len = 0;
            self.attached = true;
        }

        pub fn onWriteByte(ctx: *anyopaque, byte: u8) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!self.attached) return;
            if (self.tx_len < self.tx_buf.len) {
                self.tx_buf[self.tx_len] = byte;
                self.tx_len += 1;
            }
        }

        pub fn onRead(ctx: *anyopaque, dst: []u8) usize {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!self.attached) return 0;
            if (self.tx_len > 0) {
                self.device.i2cWrite(self.tx_buf[0..self.tx_len]) catch {
                    self.tx_len = 0;
                    return 0;
                };
                self.tx_len = 0;
            }
            return self.device.i2cRead(dst) catch 0;
        }

        pub fn onStop(ctx: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!self.attached) return;
            if (self.tx_len > 0) {
                self.device.i2cWrite(self.tx_buf[0..self.tx_len]) catch {};
                self.tx_len = 0;
            }
        }

        pub fn onAck(ctx: *anyopaque) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!self.attached) return false;
            return self.device.i2cAck();
        }
    };
}

test "BusId covers all five rev1 I2C domains" {
    try std.testing.expectEqual(@as(u8, 0), @backingInt(BusId.i2c_pwr));
    try std.testing.expectEqual(@as(u8, 1), @backingInt(BusId.i2c_sens));
    try std.testing.expectEqual(@as(u8, 2), @backingInt(BusId.iic1_cam));
    try std.testing.expectEqual(@as(u8, 3), @backingInt(BusId.i2c_pd_local));
    try std.testing.expectEqual(@as(u8, 4), @backingInt(BusId.i2c_pdb_local));
}
