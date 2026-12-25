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
        tx_overflow: bool = false,
        attached: bool = false,

        pub fn bind(self: *Self, dev: *DeviceType) void {
            self.device = dev;
            self.tx_len = 0;
            self.tx_overflow = false;
            self.attached = true;
        }

        /// Clear buffered TX bytes and overflow state after a bus abort or arbitration loss.
        pub fn reset(self: *Self) void {
            self.tx_len = 0;
            self.tx_overflow = false;
        }

        pub fn onWriteByte(ctx: *anyopaque, byte: u8) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!self.attached) return;
            if (self.tx_len < self.tx_buf.len) {
                self.tx_buf[self.tx_len] = byte;
                self.tx_len += 1;
            } else {
                self.tx_overflow = true;
            }
        }

        pub fn onRead(ctx: *anyopaque, dst: []u8) usize {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!self.attached) return 0;
            if (self.tx_overflow) {
                self.tx_len = 0;
                self.tx_overflow = false;
                return 0;
            }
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
            if (self.tx_overflow) {
                self.tx_len = 0;
                self.tx_overflow = false;
                return;
            }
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

test "StreamBridge drops oversized write payloads cleanly and recovers for subsequent transfers" {
    const Dummy = struct {
        writes: u32 = 0,
        last_len: usize = 0,
        pub fn i2cAck(_: *const @This()) bool {
            return true;
        }
        pub fn i2cWrite(self: *@This(), data: []const u8) I2cError!void {
            self.writes += 1;
            self.last_len = data.len;
        }
        pub fn i2cRead(_: *@This(), dst: []u8) I2cError!usize {
            @memset(dst, 0x5A);
            return dst.len;
        }
    };

    var dev = Dummy{};
    var br = StreamBridge(Dummy){};
    br.bind(&dev);

    // Feed 85 bytes (> 80 byte buffer): onStop must drop truncated write.
    for (0..85) |i| {
        StreamBridge(Dummy).onWriteByte(@ptrCast(&br), @truncate(i));
    }
    StreamBridge(Dummy).onStop(@ptrCast(&br));
    try std.testing.expectEqual(@as(u32, 0), dev.writes);

    // Next normal repeated-start write+read succeeds.
    StreamBridge(Dummy).onWriteByte(@ptrCast(&br), 0x10);
    StreamBridge(Dummy).onWriteByte(@ptrCast(&br), 0x22);
    var dst: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), StreamBridge(Dummy).onRead(@ptrCast(&br), &dst));
    try std.testing.expectEqual(@as(u32, 1), dev.writes);
    try std.testing.expectEqual(@as(usize, 2), dev.last_len);
    try std.testing.expectEqualSlices(u8, &.{ 0x5A, 0x5A }, &dst);
}

test "StreamBridge handles unattached, NACK/error recovery, read-overflow, and explicit bus reset" {
    const FaultyDev = struct {
        fail_write: bool = false,
        fail_read: bool = false,
        ack: bool = true,
        writes: u32 = 0,
        last_first_byte: u8 = 0,

        pub fn i2cAck(self: *const @This()) bool {
            return self.ack;
        }
        pub fn i2cWrite(self: *@This(), data: []const u8) I2cError!void {
            if (self.fail_write) return error.Nack;
            self.writes += 1;
            self.last_first_byte = data[0];
        }
        pub fn i2cRead(self: *@This(), dst: []u8) I2cError!usize {
            if (self.fail_read) return error.BusIsolated;
            @memset(dst, 0xA5);
            return dst.len;
        }
    };

    // 1. Unattached bridge fails closed cleanly.
    var br = StreamBridge(FaultyDev){};
    var dst: [4]u8 = @splat(0);
    try std.testing.expect(!StreamBridge(FaultyDev).onAck(@ptrCast(&br)));
    StreamBridge(FaultyDev).onWriteByte(@ptrCast(&br), 0x12);
    try std.testing.expectEqual(@as(usize, 0), StreamBridge(FaultyDev).onRead(@ptrCast(&br), &dst));
    StreamBridge(FaultyDev).onStop(@ptrCast(&br));

    // 2. NACK on repeated-start write clears tx_len so subsequent transfer is uncorrupted.
    var dev = FaultyDev{ .fail_write = true };
    br.bind(&dev);
    StreamBridge(FaultyDev).onWriteByte(@ptrCast(&br), 0xEE);
    try std.testing.expectEqual(@as(usize, 0), StreamBridge(FaultyDev).onRead(@ptrCast(&br), &dst));
    try std.testing.expectEqual(@as(usize, 0), br.tx_len);

    dev.fail_write = false;
    dev.fail_read = true;
    StreamBridge(FaultyDev).onWriteByte(@ptrCast(&br), 0x42);
    try std.testing.expectEqual(@as(usize, 0), StreamBridge(FaultyDev).onRead(@ptrCast(&br), &dst));
    try std.testing.expectEqual(@as(u32, 1), dev.writes);
    try std.testing.expectEqual(@as(u8, 0x42), dev.last_first_byte);

    // 3. Explicit reset() discards partial TX frame before next valid bus transfer.
    dev.fail_read = false;
    StreamBridge(FaultyDev).onWriteByte(@ptrCast(&br), 0x99);
    br.reset();
    try std.testing.expectEqual(@as(usize, 0), br.tx_len);
    StreamBridge(FaultyDev).onWriteByte(@ptrCast(&br), 0x77);
    try std.testing.expectEqual(@as(usize, 4), StreamBridge(FaultyDev).onRead(@ptrCast(&br), &dst));
    try std.testing.expectEqual(@as(u8, 0x77), dev.last_first_byte);
    try std.testing.expectEqualSlices(u8, &.{ 0xA5, 0xA5, 0xA5, 0xA5 }, &dst);
}
