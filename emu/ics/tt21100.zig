//! Parade TT21100-56LQI44 virtual capacitive multi-touch controller (`I2C_SENS`
//! @ 0x24, isolated via U304 PCA9306DCUR gated by `TP_PWR_EN`).
//!
//! Clamps coordinates to the 1072x1448 Carta 1300 display, supports up to 10
//! simultaneous touch slots, asserts active-low `TP_INT_N` (`P000` / IRQ6-DS)
//! whenever a touch report is pending, and serializes TT21100 HID touch
//! packets on I2C read.
const std = @import("std");
const i2c = @import("i2c_bus.zig");

pub const address: u7 = 0x24;
pub const max_contacts: usize = 10;
pub const panel_width: u16 = 1072;
pub const panel_height: u16 = 1448;

pub const TouchSlot = struct {
    active: bool = false,
    id: u8 = 0,
    x: u16 = 0,
    y: u16 = 0,
    pressure: u8 = 0,
};

pub const Tt21100 = struct {
    tp_pwr_en: bool = true,
    tp_xres_n: bool = true,
    slots: [max_contacts]TouchSlot = @splat(.{}),
    report_pending: bool = false,
    timestamp: u16 = 0,
    total_events: u32 = 0,

    pub fn setPowerPins(self: *Tt21100, pwr_en: bool, xres_n: bool) void {
        self.tp_pwr_en = pwr_en;
        self.tp_xres_n = xres_n;
        if (!pwr_en or !xres_n) {
            self.slots = @splat(.{});
            self.report_pending = false;
        }
    }

    pub fn i2cAck(self: *const Tt21100) bool {
        return self.tp_pwr_en and self.tp_xres_n;
    }

    /// Active-low `TP_INT_N` (P000 / IRQ6-DS).
    pub fn intNPin(self: *const Tt21100) bool {
        return !(self.i2cAck() and self.report_pending);
    }

    pub fn activeCount(self: *const Tt21100) usize {
        var count: usize = 0;
        for (self.slots) |slot| {
            if (slot.active) count += 1;
        }
        return count;
    }

    pub fn injectTouch(self: *Tt21100, id: u8, x: u16, y: u16, pressure: u8, active: bool) bool {
        if (!self.i2cAck()) return false;
        const idx: usize = @min(id, max_contacts - 1);
        self.slots[idx] = .{
            .active = active,
            .id = id,
            .x = @min(x, panel_width - 1),
            .y = @min(y, panel_height - 1),
            .pressure = if (active) pressure else 0,
        };
        self.timestamp +%= 1;
        self.total_events +|= 1;
        self.report_pending = true;
        return true;
    }

    pub fn clearAll(self: *Tt21100) void {
        self.slots = @splat(.{});
        self.report_pending = true;
    }

    pub fn i2cWrite(self: *Tt21100, data: []const u8) i2c.I2cError!void {
        if (!self.tp_pwr_en) return error.BusIsolated;
        if (!self.tp_xres_n) return error.Nack;
        if (data.len == 0) return error.InvalidLength;
    }

    /// Serializes a TT21100 touch report packet:
    /// [len_lo, len_hi, report_id=0x01, ts_lo, ts_hi, lo_record_hdr, record_count,
    ///  10-byte records: (0, id, x_lo, x_hi, y_lo, y_hi, pressure, major, minor, orient)]
    pub fn i2cRead(self: *Tt21100, out: []u8) i2c.I2cError!usize {
        if (!self.tp_pwr_en) return error.BusIsolated;
        if (!self.tp_xres_n) return error.Nack;
        if (out.len < 7) return error.InvalidLength;

        if (!self.report_pending) {
            out[0] = 0;
            out[1] = 0;
            return 2;
        }

        var count: u8 = 0;
        var pos: usize = 7;
        for (self.slots) |slot| {
            if (!slot.active) continue;
            if (out.len - pos < 10) break;
            out[pos + 0] = 0x00;
            out[pos + 1] = slot.id & 0x1F;
            out[pos + 2] = @truncate(slot.x & 0xFF);
            out[pos + 3] = @truncate(slot.x >> 8);
            out[pos + 4] = @truncate(slot.y & 0xFF);
            out[pos + 5] = @truncate(slot.y >> 8);
            out[pos + 6] = slot.pressure;
            out[pos + 7] = 8;
            out[pos + 8] = 8;
            out[pos + 9] = 0;
            pos += 10;
            count += 1;
        }

        const total_len: u16 = @intCast(@min(pos, std.math.maxInt(u16)));
        out[0] = @truncate(total_len & 0xFF);
        out[1] = @truncate(total_len >> 8);
        out[2] = 0x01; // TT21100 touch report ID
        out[3] = @truncate(self.timestamp & 0xFF);
        out[4] = @truncate(self.timestamp >> 8);
        out[5] = count & 0x1F;
        out[6] = count;
        self.report_pending = false;
        return pos;
    }
};

test "TT21100 clamps 1072x1448 multi-touch, drives TP_INT_N, and serializes I2C reports" {
    var tp = Tt21100{};
    try std.testing.expect(tp.intNPin());
    try std.testing.expect(tp.injectTouch(0, 520, 910, 200, true));
    try std.testing.expect(tp.injectTouch(1, 2000, 2000, 180, true));
    try std.testing.expect(!tp.intNPin());
    try std.testing.expectEqual(@as(usize, 2), tp.activeCount());

    var pkt: [64]u8 = @splat(0);
    const n = try tp.i2cRead(&pkt);
    try std.testing.expectEqual(@as(usize, 27), n);
    try std.testing.expectEqual(@as(u8, 0x01), pkt[2]);
    try std.testing.expectEqual(@as(u8, 2), pkt[6]);
    const x0: u16 = @as(u16, pkt[9]) | (@as(u16, pkt[10]) << 8);
    const y0: u16 = @as(u16, pkt[11]) | (@as(u16, pkt[12]) << 8);
    const x1: u16 = @as(u16, pkt[19]) | (@as(u16, pkt[20]) << 8);
    const y1: u16 = @as(u16, pkt[21]) | (@as(u16, pkt[22]) << 8);
    try std.testing.expectEqual(@as(u16, 520), x0);
    try std.testing.expectEqual(@as(u16, 910), y0);
    try std.testing.expectEqual(@as(u16, panel_width - 1), x1);
    try std.testing.expectEqual(@as(u16, panel_height - 1), y1);
    try std.testing.expect(tp.intNPin());
}

test "TT21100 enforces power/reset I2C faults, empty reads, IRQ clear, and event saturation" {
    var tp = Tt21100{};
    var short_buf: [4]u8 = undefined;
    try std.testing.expectError(error.InvalidLength, tp.i2cRead(&short_buf));

    // No pending report returns 2-byte zero length header without asserting TP_INT_N.
    var pkt: [16]u8 = @splat(0xAA);
    try std.testing.expectEqual(@as(usize, 2), try tp.i2cRead(&pkt));
    try std.testing.expectEqual(@as(u8, 0), pkt[0]);
    try std.testing.expectEqual(@as(u8, 0), pkt[1]);

    // Held in reset -> Nack; powered off -> BusIsolated and clears pending contacts/IRQ.
    tp.total_events = std.math.maxInt(u32);
    try std.testing.expect(tp.injectTouch(0, 100, 100, 90, true));
    try std.testing.expectEqual(std.math.maxInt(u32), tp.total_events);
    try std.testing.expect(!tp.intNPin());

    tp.setPowerPins(true, false);
    try std.testing.expect(tp.intNPin());
    try std.testing.expectEqual(@as(usize, 0), tp.activeCount());
    try std.testing.expectError(error.Nack, tp.i2cWrite(&.{0x00}));
    try std.testing.expectError(error.Nack, tp.i2cRead(&pkt));

    tp.setPowerPins(false, true);
    try std.testing.expectError(error.BusIsolated, tp.i2cWrite(&.{0x00}));
    try std.testing.expectError(error.BusIsolated, tp.i2cRead(&pkt));
    try std.testing.expect(!tp.injectTouch(0, 50, 50, 50, true));
}

test "TT21100 truncates touch records cleanly when caller output buffer is tight" {
    var tp = Tt21100{};
    try std.testing.expect(tp.injectTouch(0, 100, 200, 150, true));
    try std.testing.expect(tp.injectTouch(1, 300, 400, 160, true));

    var hdr_only: [7]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 7), try tp.i2cRead(&hdr_only));
    try std.testing.expectEqual(@as(u8, 0), hdr_only[6]);

    tp.report_pending = true;
    var one_slot: [17]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 17), try tp.i2cRead(&one_slot));
    try std.testing.expectEqual(@as(u8, 1), one_slot[6]);
}
