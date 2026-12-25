//! TI TPS25751SRSMR virtual USB-C PD + Wet-Port Controller (`I2C_PWR` @ 0x20
//! Port A, 0x21 Port B; always-on `+3V3_AON`).
//!
//! Provides an ergonomic PD contract knob (portable vs desktop power mode),
//! wet-port SBU liquid-detection fault latch (`WET_PORT_FAULT_N`), USB PD 3.0
//! Active Contract PDO/RDO register encoding, and live `I2Cr`/`I2Cw` 4CC proxy
//! forwarding to the private `BQ25798` (`0x6B`) on `I2C_PD_LOCAL`.
const std = @import("std");
const i2c = @import("i2c_bus.zig");
const bq25798 = @import("bq25798.zig");

pub const port_a_address: u7 = 0x20;
pub const port_b_address: u7 = 0x21;

pub const reg = struct {
    pub const mode: u8 = 0x03;
    pub const dev_type: u8 = 0x04;
    pub const cmd1: u8 = 0x08;
    pub const data1: u8 = 0x09;
    pub const version: u8 = 0x0F;
    pub const int_event1: u8 = 0x14;
    pub const int_mask1: u8 = 0x16;
    pub const int_clear1: u8 = 0x18;
    pub const status: u8 = 0x1A;
    pub const power_path_status: u8 = 0x26;
    pub const active_contract_pdo: u8 = 0x34;
    pub const active_contract_rdo: u8 = 0x35;
};

pub const PowerMode = enum {
    battery_only,
    usb_5v_portable,
    pd_desktop_ready,
    wet_port_locked,

    pub fn label(self: PowerMode) []const u8 {
        return switch (self) {
            .battery_only => "battery_only",
            .usb_5v_portable => "usb_5v_portable",
            .pd_desktop_ready => "pd_desktop_ready",
            .wet_port_locked => "wet_port_locked",
        };
    }
};

pub const Telemetry = struct {
    port_address: u7,
    connected: bool,
    voltage_mv: u16,
    current_ma: u16,
    power_mw: u32,
    pd_pwr_good: bool,
    wet_port_fault: bool,
    power_mode: PowerMode,
    proxy_ops: u32,
};

pub const Tps25751s = struct {
    i2c_addr: u7 = port_a_address,
    connected: bool = false,
    contract_mv: u16 = 0,
    contract_ma: u16 = 0,
    wet_port_fault: bool = false,

    /// Optional private `I2C_PD_LOCAL` charger behind Port A `I2Cr`/`I2Cw` proxy.
    local_charger: ?*bq25798.Bq25798 = null,

    cmd1: [4]u8 = .{ 0, 0, 0, 0 },
    data1: [64]u8 = @splat(0),
    data1_len: usize = 0,
    int_event1: u32 = 0,
    int_mask1: u32 = 0xFFFF_FFFF,
    reg_ptr: u8 = 0,
    proxy_ops: u32 = 0,

    pub fn i2cAck(_: *const Tps25751s) bool {
        return true;
    }

    pub fn attachLocalCharger(self: *Tps25751s, chg: *bq25798.Bq25798) void {
        self.local_charger = chg;
    }

    /// Emulator knob: establish a USB-C PD contract (e.g., 5000mV/1500mA for
    /// portable USB-C, 15000mV/3000mA or 20000mV/3000mA for desktop mode).
    pub fn setPdContract(self: *Tps25751s, voltage_mv: u16, current_ma: u16) void {
        self.connected = voltage_mv >= 4500 and current_ma > 0 and !self.wet_port_fault;
        self.contract_mv = if (self.connected) voltage_mv else 0;
        self.contract_ma = if (self.connected) current_ma else 0;
        self.int_event1 |= 0x0000_0008; // PlugInsertOrRemoval / NewContract
        if (self.local_charger) |chg| {
            chg.setInputSupply(self.contract_mv, self.contract_ma);
        }
    }

    pub fn disconnect(self: *Tps25751s) void {
        self.connected = false;
        self.contract_mv = 0;
        self.contract_ma = 0;
        self.int_event1 |= 0x0000_0008;
        if (self.local_charger) |chg| {
            chg.setInputSupply(0, 0);
        }
    }

    pub fn setWetPortFault(self: *Tps25751s, wet: bool) void {
        self.wet_port_fault = wet;
        if (wet) {
            self.disconnect();
            self.int_event1 |= 0x0001_0000;
        }
    }

    /// Hardware `PD_PWR_GOOD` / `PD_B_PWR_GOOD`: asserted when valid >= 9V PD contract.
    pub fn pdPwrGoodPin(self: *const Tps25751s) bool {
        return self.connected and !self.wet_port_fault and self.contract_mv >= 9000;
    }

    /// Active-low `WET_PORT_FAULT_N` / `WET_PORT_B_FAULT_N`.
    pub fn wetPortFaultNPin(self: *const Tps25751s) bool {
        return !self.wet_port_fault;
    }

    /// Active-low `PD_INT_N` / `PD_B_INT_N`.
    pub fn intNPin(self: *const Tps25751s) bool {
        return (self.int_event1 & self.int_mask1) == 0;
    }

    pub fn powerMode(self: *const Tps25751s) PowerMode {
        if (self.wet_port_fault) return .wet_port_locked;
        if (!self.connected) return .battery_only;
        if (self.contract_mv >= 9000 and self.powerMilliWatts() >= 15_000) return .pd_desktop_ready;
        return .usb_5v_portable;
    }

    pub fn powerMilliWatts(self: *const Tps25751s) u32 {
        return (@as(u32, self.contract_mv) * @as(u32, self.contract_ma)) / 1000;
    }

    pub fn activeContractPdo(self: *const Tps25751s) u32 {
        if (!self.connected) return 0;
        const v_units: u32 = @min(self.contract_mv / 50, 0x3FF);
        const i_units: u32 = @min(self.contract_ma / 10, 0x3FF);
        return (v_units << 10) | i_units;
    }

    /// Direct helper for host/firmware testing of the `I2Cr` / `I2Cw` 4CC proxy.
    pub fn proxyWriteReg(self: *Tps25751s, target_addr: u7, reg_addr: u8, payload: []const u8) i2c.I2cError!void {
        if (target_addr != bq25798.address) return error.Nack;
        const chg = self.local_charger orelse return error.Nack;
        var buf: [32]u8 = undefined;
        if (payload.len > buf.len - 1) return error.InvalidLength;
        buf[0] = reg_addr;
        @memcpy(buf[1 .. 1 + payload.len], payload);
        try chg.i2cWrite(buf[0 .. 1 + payload.len]);
        self.proxy_ops +|= 1;
    }

    pub fn proxyReadReg(self: *Tps25751s, target_addr: u7, reg_addr: u8, out: []u8) i2c.I2cError!usize {
        if (target_addr != bq25798.address) return error.Nack;
        const chg = self.local_charger orelse return error.Nack;
        try chg.i2cWrite(&.{reg_addr});
        const n = try chg.i2cRead(out);
        self.proxy_ops +|= 1;
        return n;
    }

    pub fn i2cWrite(self: *Tps25751s, data: []const u8) i2c.I2cError!void {
        if (data.len == 0) return error.InvalidLength;
        self.reg_ptr = data[0];
        if (data.len == 1) return;
        // TI TPS25751 SMBus block-write format: [reg, byte_count, payload...]
        const body = if (data.len >= 2 and data[1] <= data.len - 2) data[2 .. 2 + data[1]] else data[1..];
        switch (self.reg_ptr) {
            reg.data1 => {
                const n = @min(body.len, self.data1.len);
                @memcpy(self.data1[0..n], body[0..n]);
                self.data1_len = n;
            },
            reg.cmd1 => {
                if (body.len >= 4) {
                    @memcpy(&self.cmd1, body[0..4]);
                    self.execute4cc();
                }
            },
            reg.int_mask1 => {
                if (body.len >= 4) {
                    self.int_mask1 = std.mem.readInt(u32, body[0..4], .little);
                }
            },
            reg.int_clear1 => {
                if (body.len >= 4) {
                    const clr = std.mem.readInt(u32, body[0..4], .little);
                    self.int_event1 &= ~clr;
                }
            },
            else => {},
        }
    }

    pub fn i2cRead(self: *Tps25751s, out: []u8) i2c.I2cError!usize {
        if (out.len == 0) return 0;
        var tmp: [65]u8 = @splat(0);
        const total: usize = switch (self.reg_ptr) {
            reg.mode => blk: {
                tmp[0] = 4;
                @memcpy(tmp[1..5], "APP ");
                break :blk 5;
            },
            reg.dev_type => blk: {
                tmp[0] = 4;
                @memcpy(tmp[1..5], "TPS2");
                break :blk 5;
            },
            reg.cmd1 => blk: {
                tmp[0] = 4;
                @memcpy(tmp[1..5], &self.cmd1);
                break :blk 5;
            },
            reg.data1 => blk: {
                const n = @min(self.data1_len, 64);
                tmp[0] = @intCast(n);
                @memcpy(tmp[1 .. 1 + n], self.data1[0..n]);
                break :blk 1 + n;
            },
            reg.version => blk: {
                tmp[0] = 4;
                std.mem.writeInt(u32, tmp[1..5], 0xF707_1008, .little);
                break :blk 5;
            },
            reg.int_event1 => blk: {
                tmp[0] = 4;
                std.mem.writeInt(u32, tmp[1..5], self.int_event1, .little);
                break :blk 5;
            },
            reg.int_mask1 => blk: {
                tmp[0] = 4;
                std.mem.writeInt(u32, tmp[1..5], self.int_mask1, .little);
                break :blk 5;
            },
            reg.status => blk: {
                var st: u32 = 0;
                if (self.connected) st |= 0x0000_0001 | 0x0000_0020; // PlugPresent | PortRole=Sink
                if (self.wet_port_fault) st |= 0x0000_0400;
                tmp[0] = 4;
                std.mem.writeInt(u32, tmp[1..5], st, .little);
                break :blk 5;
            },
            reg.power_path_status => blk: {
                const pp: u32 = if (self.connected) 0x0000_000C else 0x0000_0000;
                tmp[0] = 4;
                std.mem.writeInt(u32, tmp[1..5], pp, .little);
                break :blk 5;
            },
            reg.active_contract_pdo => blk: {
                tmp[0] = 4;
                std.mem.writeInt(u32, tmp[1..5], self.activeContractPdo(), .little);
                break :blk 5;
            },
            reg.active_contract_rdo => blk: {
                const i_units: u32 = @min(self.contract_ma / 10, 0x3FF);
                const rdo: u32 = if (self.connected) ((1 << 28) | (i_units << 10) | i_units) else 0;
                tmp[0] = 4;
                std.mem.writeInt(u32, tmp[1..5], rdo, .little);
                break :blk 5;
            },
            else => 1,
        };
        const copy_len = @min(out.len, total);
        @memcpy(out[0..copy_len], tmp[0..copy_len]);
        return copy_len;
    }

    fn execute4cc(self: *Tps25751s) void {
        if (std.mem.eql(u8, &self.cmd1, "I2Cr")) {
            // DATA1: [target_7bit, reg_addr, read_len]
            if (self.data1_len >= 3) {
                const target: u7 = @truncate(self.data1[0] & 0x7F);
                const reg_addr = self.data1[1];
                const read_len: usize = @min(self.data1[2], 60);
                var resp: [60]u8 = @splat(0);
                if (self.proxyReadReg(target, reg_addr, resp[0..read_len])) |n| {
                    self.data1[0] = 0x00; // success
                    @memcpy(self.data1[1 .. 1 + n], resp[0..n]);
                    self.data1_len = 1 + n;
                } else |_| {
                    self.data1[0] = 0x01; // NACK / error
                    self.data1_len = 1;
                }
            } else {
                self.data1[0] = 0x01;
                self.data1_len = 1;
            }
            self.cmd1 = .{ 0, 0, 0, 0 };
        } else if (std.mem.eql(u8, &self.cmd1, "I2Cw")) {
            // DATA1: [target_7bit, write_len, reg_addr, payload...]
            if (self.data1_len >= 3) {
                const target: u7 = @truncate(self.data1[0] & 0x7F);
                const declared_wlen: usize = self.data1[1];
                if (declared_wlen >= 1 and declared_wlen <= self.data1_len - 2) {
                    const reg_addr = self.data1[2];
                    const payload = self.data1[3 .. 2 + declared_wlen];
                    if (self.proxyWriteReg(target, reg_addr, payload)) |_| {
                        self.data1[0] = 0x00;
                    } else |_| {
                        self.data1[0] = 0x01;
                    }
                    self.data1_len = 1;
                } else {
                    self.data1[0] = 0x01;
                    self.data1_len = 1;
                }
            } else {
                self.data1[0] = 0x01;
                self.data1_len = 1;
            }
            self.cmd1 = .{ 0, 0, 0, 0 };
        } else {
            self.cmd1 = .{ 0, 0, 0, 0 };
        }
    }

    pub fn telemetry(self: *const Tps25751s) Telemetry {
        return .{
            .port_address = self.i2c_addr,
            .connected = self.connected,
            .voltage_mv = self.contract_mv,
            .current_ma = self.contract_ma,
            .power_mw = self.powerMilliWatts(),
            .pd_pwr_good = self.pdPwrGoodPin(),
            .wet_port_fault = self.wet_port_fault,
            .power_mode = self.powerMode(),
            .proxy_ops = self.proxy_ops,
        };
    }
};

test "TPS25751S toggles portable vs desktop PD contracts and proxies BQ25798 over I2Cr/I2Cw" {
    var chg = bq25798.Bq25798{};
    var pd = Tps25751s{};
    pd.attachLocalCharger(&chg);

    pd.setPdContract(5000, 1500);
    try std.testing.expectEqual(PowerMode.usb_5v_portable, pd.powerMode());
    try std.testing.expect(!pd.pdPwrGoodPin());

    pd.setPdContract(15000, 3000);
    try std.testing.expectEqual(PowerMode.pd_desktop_ready, pd.powerMode());
    try std.testing.expect(pd.pdPwrGoodPin());
    try std.testing.expectEqual(@as(u16, 15000), chg.vbus_mv);

    // Read BQ25798 PART_INFO (0x48) through TPS25751 I2Cr 4CC proxy
    try pd.i2cWrite(&.{ reg.data1, 3, bq25798.address, bq25798.reg.part_info, 1 });
    try pd.i2cWrite(&.{ reg.cmd1, 4, 'I', '2', 'C', 'r' });
    try pd.i2cWrite(&.{reg.data1});
    var buf: [4]u8 = undefined;
    _ = try pd.i2cRead(&buf);
    try std.testing.expectEqual(@as(u8, 0x00), buf[1]); // status OK
    try std.testing.expectEqual(bq25798.default_part_info, buf[2]);

    // Wet-port fault disconnects power and asserts WET_PORT_FAULT_N low
    pd.setWetPortFault(true);
    try std.testing.expect(!pd.wetPortFaultNPin());
    try std.testing.expectEqual(PowerMode.wet_port_locked, pd.powerMode());
}

test "TPS25751S INT_MASK1 readback, INT_CLEAR1, malformed 4CC errors, and wet-port lockout" {
    var pd = Tps25751s{};

    // INT_MASK1 write + readback round-trip (bit 3 = PlugInsertOrRemoval / NewContract).
    try pd.i2cWrite(&.{ reg.int_mask1, 4, 0x08, 0x00, 0x00, 0x00 });
    try pd.i2cWrite(&.{reg.int_mask1});
    var mask_buf: [5]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 5), try pd.i2cRead(&mask_buf));
    try std.testing.expectEqual(@as(u8, 4), mask_buf[0]);
    try std.testing.expectEqual(@as(u32, 0x0000_0008), std.mem.readInt(u32, mask_buf[1..5], .little));

    // Contract sets int_event1 bit 3; mask bit 3 asserts PD_INT_N until INT_CLEAR1 clears it.
    pd.setPdContract(15_000, 3_000);
    try std.testing.expect(!pd.intNPin());
    try pd.i2cWrite(&.{ reg.int_clear1, 4, 0x08, 0x00, 0x00, 0x00 });
    try std.testing.expect(pd.intNPin());

    // Malformed short 4CC I2Cr and zero-length I2Cw must report error status 0x01 in DATA1.
    try pd.i2cWrite(&.{ reg.data1, 1, 0x6B });
    try pd.i2cWrite(&.{ reg.cmd1, 4, 'I', '2', 'C', 'r' });
    try pd.i2cWrite(&.{reg.data1});
    var d1: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), try pd.i2cRead(&d1));
    try std.testing.expectEqual(@as(u8, 0x01), d1[1]);

    try pd.i2cWrite(&.{ reg.data1, 3, 0x6B, 0x00, 0x01 });
    try pd.i2cWrite(&.{ reg.cmd1, 4, 'I', '2', 'C', 'w' });
    try pd.i2cWrite(&.{reg.data1});
    try std.testing.expectEqual(@as(usize, 2), try pd.i2cRead(&d1));
    try std.testing.expectEqual(@as(u8, 0x01), d1[1]);

    // Wet-port fault disconnects contract and blocks PD_PWR_GOOD; invalid reg returns 1 byte [0].
    pd.setWetPortFault(true);
    try std.testing.expect(!pd.connected);
    try std.testing.expect(!pd.pdPwrGoodPin());
    try pd.i2cWrite(&.{0x7E});
    var inv: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try pd.i2cRead(&inv));
    try std.testing.expectEqual(@as(u8, 0x00), inv[0]);
    try std.testing.expectError(error.InvalidLength, pd.i2cWrite(&.{}));
}

test "TPS25751S fails closed on truncated I2Cw, enforces IRQ mask/clear latching, and saturates proxy_ops" {
    var chg = bq25798.Bq25798{};
    var pd = Tps25751s{};
    pd.attachLocalCharger(&chg);

    // 1. Truncated I2Cw (declares write_len=5 when only 2 bytes follow) must fail with status 0x01.
    const before_ops = pd.proxy_ops;
    try pd.i2cWrite(&.{ reg.data1, 4, bq25798.address, 5, bq25798.reg.vreg_hi, 0x20 });
    try pd.i2cWrite(&.{ reg.cmd1, 4, 'I', '2', 'C', 'w' });
    try pd.i2cWrite(&.{reg.data1});
    var resp: [8]u8 = @splat(0xFF);
    _ = try pd.i2cRead(&resp);
    try std.testing.expectEqual(@as(u8, 1), resp[0]);
    try std.testing.expectEqual(@as(u8, 0x01), resp[1]);
    try std.testing.expectEqual(before_ops, pd.proxy_ops);

    // 2. IRQ latching, masking, and write-1-to-clear semantics on PD_INT_N.
    try std.testing.expect(pd.intNPin());
    pd.setPdContract(15000, 3000);
    try std.testing.expect(!pd.intNPin());

    // Mask out PlugInsertOrRemoval (bit 3) -> PD_INT_N returns HIGH while int_event1 stays latched.
    try pd.i2cWrite(&.{ reg.int_mask1, 4, 0x00, 0x00, 0x00, 0x00 });
    try std.testing.expect(pd.intNPin());
    try pd.i2cWrite(&.{ reg.int_mask1, 4, 0x08, 0x00, 0x00, 0x00 });
    try std.testing.expect(!pd.intNPin());

    // Write-1-to-clear bit 3 clears latch and releases PD_INT_N.
    try pd.i2cWrite(&.{ reg.int_clear1, 4, 0x08, 0x00, 0x00, 0x00 });
    try std.testing.expect(pd.intNPin());

    // 3. Unknown target returns Nack; proxy_ops saturates cleanly.
    var rx: [2]u8 = undefined;
    try std.testing.expectError(error.Nack, pd.proxyReadReg(0x55, 0x00, &rx));
    pd.proxy_ops = std.math.maxInt(u32);
    _ = try pd.proxyReadReg(bq25798.address, bq25798.reg.part_info, &rx);
    try std.testing.expectEqual(std.math.maxInt(u32), pd.proxy_ops);
}

test "TPS25751S proxyWriteReg rejects payloads exceeding 31-byte local buffer" {
    var chg = bq25798.Bq25798{};
    var pd = Tps25751s{};
    pd.attachLocalCharger(&chg);
    const oversized: [32]u8 = @splat(0x55);
    try std.testing.expectError(error.InvalidLength, pd.proxyWriteReg(bq25798.address, 0x00, &oversized));
    try std.testing.expectEqual(@as(u64, 0), pd.proxy_ops);
}
