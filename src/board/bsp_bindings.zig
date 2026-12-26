//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Comptime hardware-trait adapters mapping `hal_mmio.MmioBus` + `pinmux` +
//! `gpio` + `i2c` + `dma_channels` directly to the exact `I2cBus`, `GpioPin`,
//! `Clock`, `PwmOut`, `UartBus`, and `RegBus` contracts of
//! `fw_drv_{power,display,audio,camera,sensors,comms,rtc}` with zero production mocks.
//!
//! Hardware safety guards enforced directly at the bus binding layer:
//! - Power-gated I2C isolators (`PCA9306DCUR` on `IIC1_CAM` via `CAM_PWR_EN`,
//!   `U301` `TPS651851` via `PERIPH_5V_EN`, `U304` `TT21100` via `TP_PWR_EN`,
//!   `U404` audio ICs via `AUDIO_DIG_EN`) block transfers while their enable GPIO is LOW.
//! - Direct MCU access to `BQ25798` (`0x6B`) on `I2C_PWR` is rejected; callers
//!   MUST route through `Tps25751ProxyI2cBus` (`I2Cr`/`I2Cw` 4CC proxy on `0x20`).

const std = @import("std");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");
const i2c = @import("i2c.zig");
const mcu = @import("mcu.zig");
const pinmux = @import("pinmux.zig");

pub const TransferError = error{
    Nack,
    BusBusy,
    ArbitrationLost,
    Timeout,
    IoError,
    InvalidLength,
    IsolatorDisabled,
    ProxyRequired,
};

fn readPortPinHigh(mmio: hal_mmio.MmioBus, p: mcu.PortId) bool {
    const pcntr2_addr = hal_mmio.port_io.port0_base +
        @as(usize, p.bank) * hal_mmio.port_io.port_stride +
        hal_mmio.port_io.off_pcntr2;
    const pcntr2 = mmio.read32(pcntr2_addr);
    return ((pcntr2 >> p.pin) & 1) != 0;
}

fn writePortPinHigh(mmio: hal_mmio.MmioBus, p: mcu.PortId, high: bool) void {
    const bit: u32 = @as(u32, 1) << p.pin;
    const pcntr1_addr = hal_mmio.port_io.port0_base +
        @as(usize, p.bank) * hal_mmio.port_io.port_stride +
        hal_mmio.port_io.off_pcntr1;
    const cur = mmio.read32(pcntr1_addr);
    if ((cur & bit) == 0) {
        mmio.write32(pcntr1_addr, cur | bit);
    }
    const val: u32 = if (high) bit else (bit << 16);
    mmio.write32(hal_mmio.port_io.pcntr3Addr(p.bank), val);
}

/// Freestanding RA8P1 GPIO pin backed by `hal_mmio.MmioBus` (`PCNTR2`/`PCNTR3`).
pub const HardwareGpioPin = struct {
    mmio: hal_mmio.MmioBus,
    signal: gpio.Signal,

    pub fn init(mmio: hal_mmio.MmioBus, signal: gpio.Signal) HardwareGpioPin {
        return .{ .mmio = mmio, .signal = signal };
    }

    pub fn readHigh(self: *const HardwareGpioPin) bool {
        return readPortPinHigh(self.mmio, self.signal.port);
    }

    pub fn writeHigh(self: *HardwareGpioPin, high: bool) void {
        writePortPinHigh(self.mmio, self.signal.port, high);
    }

    /// Comptime binder producing any `fw_drv_*` `GpioPin` trait struct.
    pub fn bind(self: *HardwareGpioPin, comptime TargetGpio: type) TargetGpio {
        if (@hasField(TargetGpio, "setHigh") and @hasField(TargetGpio, "readHigh")) {
            // `fw_drv_comms.GpioPin` inline fn-ptr layout.
            const Glue = struct {
                fn setHigh(raw: *anyopaque, high: bool) void {
                    const p: *HardwareGpioPin = @ptrCast(@alignCast(raw));
                    p.writeHigh(high);
                }
                fn readHighFn(raw: *anyopaque) bool {
                    const p: *const HardwareGpioPin = @ptrCast(@alignCast(raw));
                    return p.readHigh();
                }
            };
            return .{ .ptr = self, .setHigh = Glue.setHigh, .readHigh = Glue.readHighFn };
        }

        const VTable = @typeInfo(@FieldType(TargetGpio, "vtable")).pointer.child;
        const ReadFn = @typeInfo(@FieldType(VTable, "read")).pointer.child;
        const ReadRet = @typeInfo(ReadFn).@"fn".return_type orelse @compileError("missing read return type");
        const ReadPayload = @typeInfo(ReadRet).error_union.payload;

        const Glue = struct {
            fn read(raw: *anyopaque) ReadRet {
                const p: *const HardwareGpioPin = @ptrCast(@alignCast(raw));
                const high = p.readHigh();
                if (ReadPayload == bool) return high;
                return if (high) .high else .low;
            }
            const WriteRet = @typeInfo(@typeInfo(@FieldType(VTable, "write")).pointer.child).@"fn".return_type orelse @compileError("missing write return type");
            fn write(raw: *anyopaque, level: ReadPayload) WriteRet {
                const p: *HardwareGpioPin = @ptrCast(@alignCast(raw));
                const high = if (ReadPayload == bool) level else (level == .high);
                p.writeHigh(high);
            }
            const vt: VTable = .{ .read = read, .write = write };
        };

        if (@hasField(TargetGpio, "ctx")) {
            return .{ .ctx = self, .vtable = &Glue.vt };
        }
        return .{ .ptr = self, .vtable = &Glue.vt };
    }
};

/// Freestanding monotonic millisecond clock backed by hardware counter / AGT0 ticks.
pub const HardwareClock = struct {
    now_ms_fn: *const fn (*anyopaque) u64,
    delay_ms_fn: *const fn (*anyopaque, u32) void,
    ctx: *anyopaque,

    pub fn init(
        ctx: *anyopaque,
        now_ms_fn: *const fn (*anyopaque) u64,
        delay_ms_fn: *const fn (*anyopaque, u32) void,
    ) HardwareClock {
        return .{ .now_ms_fn = now_ms_fn, .delay_ms_fn = delay_ms_fn, .ctx = ctx };
    }

    pub fn nowMs(self: *const HardwareClock) u64 {
        return self.now_ms_fn(self.ctx);
    }

    pub fn delayMs(self: *HardwareClock, ms: u32) void {
        self.delay_ms_fn(self.ctx, ms);
    }

    /// Comptime binder producing any `fw_drv_*` `Clock` trait struct.
    pub fn bind(self: *HardwareClock, comptime TargetClock: type) TargetClock {
        if (@hasField(TargetClock, "sleepMs")) {
            const Glue = struct {
                fn now(raw: *anyopaque) u64 {
                    const c: *const HardwareClock = @ptrCast(@alignCast(raw));
                    return c.nowMs();
                }
                fn sleep(raw: *anyopaque, ms: u32) void {
                    const c: *HardwareClock = @ptrCast(@alignCast(raw));
                    c.delayMs(ms);
                }
            };
            return .{ .ptr = self, .nowMs = Glue.now, .sleepMs = Glue.sleep };
        }
        const VTable = @typeInfo(@FieldType(TargetClock, "vtable")).pointer.child;
        const Glue = struct {
            fn now(raw: *anyopaque) u64 {
                const c: *const HardwareClock = @ptrCast(@alignCast(raw));
                return c.nowMs();
            }
            fn delay(raw: *anyopaque, ms: u32) void {
                const c: *HardwareClock = @ptrCast(@alignCast(raw));
                c.delayMs(ms);
            }
            const vt: VTable = .{ .nowMs = now, .delayMs = delay };
        };
        if (@hasField(TargetClock, "ctx")) {
            return .{ .ctx = self, .vtable = &Glue.vt };
        }
        return .{ .ptr = self, .vtable = &Glue.vt };
    }
};

/// Freestanding RA8P1 RIIC0/1/2 controller enforcing Rev 1.1 `PCA9306` isolator
/// enable checks and blocking direct MCU access to private `BQ25798` (`0x6B`).
pub const HardwareRiicBus = struct {
    mmio: hal_mmio.MmioBus,
    bus_id: i2c.BusId,
    channel: u8,
    poll_limit: u32 = 4096,

    pub fn init(mmio: hal_mmio.MmioBus, bus_id: i2c.BusId) ?HardwareRiicBus {
        const ch = hal_mmio.riic.channelForBus(bus_id) orelse return null;
        return .{ .mmio = mmio, .bus_id = bus_id, .channel = ch };
    }

    /// Enforce Rev 1.1 hardware safety rules before issuing START on the physical bus.
    pub fn checkAccessPolicy(self: *const HardwareRiicBus, addr: u7) TransferError!void {
        if (!i2c.isValid7BitAddress(addr)) return error.Nack;
        if (self.bus_id == .i2c_pwr and addr == i2c.addr.bq25798) {
            return error.ProxyRequired;
        }
        if (i2c.findDevice(self.bus_id, addr)) |dev| {
            if (dev.power_gated) {
                const en_name = dev.enable_signal orelse return error.IsolatorDisabled;
                const entry = pinmux.findBySignal(en_name) orelse return error.IsolatorDisabled;
                if (!readPortPinHigh(self.mmio, entry.port)) {
                    return error.IsolatorDisabled;
                }
            }
        }
    }

    fn waitIcsr2(self: *const HardwareRiicBus, base: usize, mask: u8) TransferError!void {
        var i: u32 = 0;
        while (i < self.poll_limit) : (i += 1) {
            const sr = self.mmio.read8(base + hal_mmio.riic.off_icsr2);
            if ((sr & hal_mmio.riic.icsr2_nackf) != 0) return error.Nack;
            if ((sr & hal_mmio.riic.icsr2_al) != 0) return error.ArbitrationLost;
            if ((sr & mask) != 0) return;
        }
        return error.Timeout;
    }

    pub fn write(self: *HardwareRiicBus, addr: u7, data: []const u8) TransferError!void {
        try self.checkAccessPolicy(addr);
        const base = hal_mmio.riic.base(self.channel) orelse return error.IoError;
        if ((self.mmio.read8(base + hal_mmio.riic.off_iccr2) & hal_mmio.riic.iccr2_bbsy) != 0) {
            return error.BusBusy;
        }
        self.mmio.write8(base + hal_mmio.riic.off_iccr2, hal_mmio.riic.iccr2_st);
        errdefer self.mmio.write8(base + hal_mmio.riic.off_iccr2, hal_mmio.riic.iccr2_sp);
        try self.waitIcsr2(base, hal_mmio.riic.icsr2_tdre);
        self.mmio.write8(base + hal_mmio.riic.off_icdrt, (@as(u8, addr) << 1) | 0);
        for (data) |byte| {
            try self.waitIcsr2(base, hal_mmio.riic.icsr2_tdre);
            self.mmio.write8(base + hal_mmio.riic.off_icdrt, byte);
        }
        self.mmio.write8(base + hal_mmio.riic.off_iccr2, hal_mmio.riic.iccr2_sp);
    }

    pub fn read(self: *HardwareRiicBus, addr: u7, out: []u8) TransferError!void {
        try self.checkAccessPolicy(addr);
        const base = hal_mmio.riic.base(self.channel) orelse return error.IoError;
        if ((self.mmio.read8(base + hal_mmio.riic.off_iccr2) & hal_mmio.riic.iccr2_bbsy) != 0) {
            return error.BusBusy;
        }
        self.mmio.write8(base + hal_mmio.riic.off_iccr2, hal_mmio.riic.iccr2_st);
        errdefer self.mmio.write8(base + hal_mmio.riic.off_iccr2, hal_mmio.riic.iccr2_sp);
        try self.waitIcsr2(base, hal_mmio.riic.icsr2_tdre);
        self.mmio.write8(base + hal_mmio.riic.off_icdrt, (@as(u8, addr) << 1) | 1);
        const sr = self.mmio.read8(base + hal_mmio.riic.off_icsr2);
        if ((sr & hal_mmio.riic.icsr2_nackf) != 0) return error.Nack;
        if ((sr & hal_mmio.riic.icsr2_al) != 0) return error.ArbitrationLost;
        for (out) |*slot| {
            slot.* = self.mmio.read8(base + hal_mmio.riic.off_icdrr);
        }
        self.mmio.write8(base + hal_mmio.riic.off_iccr2, hal_mmio.riic.iccr2_sp);
    }

    pub fn writeRead(self: *HardwareRiicBus, addr: u7, tx: []const u8, rx: []u8) TransferError!void {
        try self.write(addr, tx);
        try self.read(addr, rx);
    }

    pub fn bind(self: *HardwareRiicBus, comptime TargetI2c: type) TargetI2c {
        return bindGenericI2c(HardwareRiicBus, self, TargetI2c);
    }
};

/// `TPS25751S` (`0x20` on `I2C_PWR`) `I2Cr`/`I2Cw` 4CC proxy adapter providing
/// safe MCU access to `BQ25798` (`0x6B`) on private `I2C_PD_LOCAL`.
pub const Tps25751ProxyI2cBus = struct {
    pub const reg_cmd1: u8 = 0x08;
    pub const reg_data1: u8 = 0x09;
    pub const pd_port_a_addr: u7 = i2c.addr.tps25751_port_a;

    upstream: *HardwareRiicBus,
    max_payload: usize = 16,

    pub fn init(i2c_pwr_bus: *HardwareRiicBus) Tps25751ProxyI2cBus {
        return .{ .upstream = i2c_pwr_bus };
    }

    fn verifyTargetAllowed(addr: u7) TransferError!void {
        if (addr != i2c.addr.bq25798 and addr != i2c.addr.cat24c512_port_a) {
            return error.Nack;
        }
    }

    pub fn write(self: *Tps25751ProxyI2cBus, addr: u7, data: []const u8) TransferError!void {
        try verifyTargetAllowed(addr);
        var frame: [20]u8 = undefined;
        const cap = @min(self.max_payload, frame.len - 3);
        if (data.len == 0 or data.len > cap) return error.InvalidLength;
        // Write DATA1 payload: [reg_data1, len, target_addr, tx_bytes...]
        frame[0] = reg_data1;
        frame[1] = @intCast(data.len + 1);
        frame[2] = addr;
        @memcpy(frame[3 .. 3 + data.len], data);
        try self.upstream.write(pd_port_a_addr, frame[0 .. 3 + data.len]);
        // Trigger 4CC command "I2Cw" on CMD1.
        try self.upstream.write(pd_port_a_addr, &.{ reg_cmd1, 4, 'I', '2', 'C', 'w' });
    }

    pub fn read(self: *Tps25751ProxyI2cBus, addr: u7, out: []u8) TransferError!void {
        try verifyTargetAllowed(addr);
        const cap = @min(self.max_payload, 17);
        if (out.len == 0 or out.len > cap) return error.InvalidLength;
        try self.upstream.write(pd_port_a_addr, &.{ reg_data1, 2, addr, @intCast(out.len) });
        try self.upstream.write(pd_port_a_addr, &.{ reg_cmd1, 4, 'I', '2', 'C', 'r' });
        try self.upstream.writeRead(pd_port_a_addr, &.{reg_data1}, out);
    }

    pub fn writeRead(self: *Tps25751ProxyI2cBus, addr: u7, tx: []const u8, rx: []u8) TransferError!void {
        try self.write(addr, tx);
        try self.read(addr, rx);
    }

    pub fn bind(self: *Tps25751ProxyI2cBus, comptime TargetI2c: type) TargetI2c {
        return bindGenericI2c(Tps25751ProxyI2cBus, self, TargetI2c);
    }
};

fn hasError(comptime ErrSet: type, comptime name: []const u8) bool {
    if (@typeInfo(ErrSet).error_set.error_names) |names| {
        inline for (names) |en| {
            if (std.mem.eql(u8, en, name)) return true;
        }
    }
    return false;
}

fn errOrFallback(comptime ErrSet: type, comptime name: []const u8, comptime fallback: []const u8) ErrSet {
    if (comptime hasError(ErrSet, name)) return @field(ErrSet, name);
    return @field(ErrSet, fallback);
}

fn mapI2cErr(comptime ErrSet: type, err: TransferError) ErrSet {
    return switch (err) {
        error.Nack, error.IsolatorDisabled, error.ProxyRequired => errOrFallback(ErrSet, "Nack", "Timeout"),
        error.BusBusy => errOrFallback(ErrSet, "BusBusy", "Timeout"),
        error.ArbitrationLost => errOrFallback(ErrSet, "ArbitrationLost", "Timeout"),
        error.Timeout => errOrFallback(ErrSet, "Timeout", "Nack"),
        error.InvalidLength => errOrFallback(ErrSet, "InvalidLength", "Timeout"),
        error.IoError => errOrFallback(ErrSet, "IoError", "Timeout"),
    };
}

fn bindGenericI2c(comptime Impl: type, self: *Impl, comptime TargetI2c: type) TargetI2c {
    const VTable = @typeInfo(@FieldType(TargetI2c, "vtable")).pointer.child;
    const WriteFn = @typeInfo(@FieldType(VTable, "write")).pointer.child;
    const WriteRet = @typeInfo(WriteFn).@"fn".return_type orelse @compileError("missing write return type");
    const ErrSet = @typeInfo(WriteRet).error_union.error_set;

    const Glue = struct {
        fn w(raw: *anyopaque, addr: u7, data: []const u8) ErrSet!void {
            const p: *Impl = @ptrCast(@alignCast(raw));
            p.write(addr, data) catch |e| return mapI2cErr(ErrSet, e);
        }
        fn r(raw: *anyopaque, addr: u7, buf: []u8) ErrSet!void {
            const p: *Impl = @ptrCast(@alignCast(raw));
            p.read(addr, buf) catch |e| return mapI2cErr(ErrSet, e);
        }
        fn wr(raw: *anyopaque, addr: u7, tx: []const u8, rx: []u8) ErrSet!void {
            const p: *Impl = @ptrCast(@alignCast(raw));
            p.writeRead(addr, tx, rx) catch |e| return mapI2cErr(ErrSet, e);
        }
        const vt: VTable = .{ .write = w, .read = r, .writeRead = wr };
    };

    if (@hasField(TargetI2c, "ctx")) {
        return .{ .ctx = self, .vtable = &Glue.vt };
    }
    return .{ .ptr = self, .vtable = &Glue.vt };
}

/// Freestanding `fw_drv_rtc.RegBus` adapter backed by `hal_mmio.MmioBus` + base offset.
pub const HardwareRegBus = struct {
    mmio: hal_mmio.MmioBus,
    base_addr: usize,

    pub fn init(mmio: hal_mmio.MmioBus, base_addr: usize) HardwareRegBus {
        return .{ .mmio = mmio, .base_addr = base_addr };
    }

    pub fn bind(self: *HardwareRegBus, comptime TargetRegBus: type) TargetRegBus {
        const VTable = @typeInfo(@FieldType(TargetRegBus, "vtable")).pointer.child;
        const R8Ret = @typeInfo(@typeInfo(@FieldType(VTable, "read8")).pointer.child).@"fn".return_type orelse @compileError("missing read8 return type");
        const ErrSet = @typeInfo(R8Ret).error_union.error_set;
        const Glue = struct {
            fn checkedAlignedAddr(base_addr: usize, off: usize, comptime align_bytes: usize) ErrSet!usize {
                const addr = std.math.add(usize, base_addr, off) catch return errOrFallback(ErrSet, "IoError", "BusError");
                if (addr == 0 or (addr & (align_bytes - 1)) != 0) {
                    return errOrFallback(ErrSet, "IoError", "BusError");
                }
                return addr;
            }
            fn r8(raw: *anyopaque, off: usize) ErrSet!u8 {
                const p: *const HardwareRegBus = @ptrCast(@alignCast(raw));
                return p.mmio.read8(try checkedAlignedAddr(p.base_addr, off, 1));
            }
            fn w8(raw: *anyopaque, off: usize, v: u8) ErrSet!void {
                const p: *const HardwareRegBus = @ptrCast(@alignCast(raw));
                p.mmio.write8(try checkedAlignedAddr(p.base_addr, off, 1), v);
            }
            fn r16(raw: *anyopaque, off: usize) ErrSet!u16 {
                const p: *const HardwareRegBus = @ptrCast(@alignCast(raw));
                return p.mmio.read16(try checkedAlignedAddr(p.base_addr, off, 2));
            }
            fn w16(raw: *anyopaque, off: usize, v: u16) ErrSet!void {
                const p: *const HardwareRegBus = @ptrCast(@alignCast(raw));
                p.mmio.write16(try checkedAlignedAddr(p.base_addr, off, 2), v);
            }
            fn r32(raw: *anyopaque, off: usize) ErrSet!u32 {
                const p: *const HardwareRegBus = @ptrCast(@alignCast(raw));
                return p.mmio.read32(try checkedAlignedAddr(p.base_addr, off, 4));
            }
            fn w32(raw: *anyopaque, off: usize, v: u32) ErrSet!void {
                const p: *const HardwareRegBus = @ptrCast(@alignCast(raw));
                p.mmio.write32(try checkedAlignedAddr(p.base_addr, off, 4), v);
            }
            const vt: VTable = .{
                .read8 = r8,
                .write8 = w8,
                .read16 = r16,
                .write16 = w16,
                .read32 = r32,
                .write32 = w32,
            };
        };
        return .{ .ptr = self, .vtable = &Glue.vt };
    }
};

/// Freestanding `fw_drv_display.PwmOut` adapter backed by GPT10 Cool/Warm frontlight channels.
pub const HardwareFrontlightPwm = struct {
    pub const Channel = enum(u1) { cool = 0, warm = 1 };

    pub const gpt_clock_hz: u32 = 125_000_000;
    pub const min_period_counts: u32 = 100;
    pub const max_freq_hz: u32 = gpt_clock_hz / min_period_counts;

    mmio: hal_mmio.MmioBus,
    channel: Channel,
    period_counts: u32 = 10_000,
    duty_counts: u32 = 0,
    last_duty_bps: u16 = 0,

    pub fn init(mmio: hal_mmio.MmioBus, channel: Channel) HardwareFrontlightPwm {
        return .{ .mmio = mmio, .channel = channel };
    }

    pub fn setDutyBps(self: *HardwareFrontlightPwm, duty_bps: u16) bool {
        if (duty_bps > 10_000) return false;
        self.last_duty_bps = duty_bps;
        self.duty_counts = @intCast((@as(u64, self.period_counts) * duty_bps) / 10_000);
        return hal_mmio.timers.setFrontlightChannelPwm(
            self.mmio,
            self.channel == .warm,
            self.period_counts,
            self.duty_counts,
        );
    }

    pub fn bind(self: *HardwareFrontlightPwm, comptime TargetPwm: type) TargetPwm {
        const VTable = @typeInfo(@FieldType(TargetPwm, "vtable")).pointer.child;
        const DutyRet = @typeInfo(@typeInfo(@FieldType(VTable, "setDutyBps")).pointer.child).@"fn".return_type orelse @compileError("missing setDutyBps return type");
        const ErrSet = @typeInfo(DutyRet).error_union.error_set;
        const Glue = struct {
            fn setFreq(raw: *anyopaque, freq_hz: u32) ErrSet!void {
                if (freq_hz == 0 or freq_hz > max_freq_hz) return error.InvalidFrequency;
                const p: *HardwareFrontlightPwm = @ptrCast(@alignCast(raw));
                p.period_counts = gpt_clock_hz / freq_hz;
                _ = p.setDutyBps(p.last_duty_bps);
            }
            fn setDuty(raw: *anyopaque, duty_bps: u16) ErrSet!void {
                const p: *HardwareFrontlightPwm = @ptrCast(@alignCast(raw));
                if (!p.setDutyBps(duty_bps)) return error.InvalidDuty;
            }
            const vt: VTable = .{ .setFrequencyHz = setFreq, .setDutyBps = setDuty };
        };
        return .{ .ptr = self, .vtable = &Glue.vt };
    }
};

/// Freestanding `fw_drv_audio.UartBus` adapter backed by RA8P1 `SCI5` (`FSC-BT1058`) or `SCI0`.
pub const HardwareSciUart = struct {
    mmio: hal_mmio.MmioBus,
    channel: u8,
    poll_limit: u32 = 4096,

    pub fn init(mmio: hal_mmio.MmioBus, channel: u8) ?HardwareSciUart {
        if (hal_mmio.sci.base(channel) == null) return null;
        return .{ .mmio = mmio, .channel = channel };
    }

    pub fn bind(self: *HardwareSciUart, comptime TargetUart: type) TargetUart {
        const VTable = @typeInfo(@FieldType(TargetUart, "vtable")).pointer.child;
        const WRet = @typeInfo(@typeInfo(@FieldType(VTable, "write")).pointer.child).@"fn".return_type orelse @compileError("missing write return type");
        const ErrSet = @typeInfo(WRet).error_union.error_set;
        const Glue = struct {
            fn w(raw: *anyopaque, data: []const u8) ErrSet!usize {
                const u: *HardwareSciUart = @ptrCast(@alignCast(raw));
                var written: usize = 0;
                for (data) |byte| {
                    if (!hal_mmio.sci.writeByteBlocking(u.mmio, u.channel, byte, u.poll_limit)) {
                        return if (written > 0) written else error.Timeout;
                    }
                    written += 1;
                }
                return written;
            }
            fn r(raw: *anyopaque, out: []u8) ErrSet!usize {
                const u: *HardwareSciUart = @ptrCast(@alignCast(raw));
                const base = hal_mmio.sci.base(u.channel) orelse return errOrFallback(ErrSet, "IoError", "Timeout");
                var n: usize = 0;
                while (n < out.len and (u.mmio.read32(base + hal_mmio.sci.off_csr) & hal_mmio.sci.csr_rdrf) != 0) : (n += 1) {
                    out[n] = @truncate(u.mmio.read32(base + hal_mmio.sci.off_rdr));
                }
                return n;
            }
            const vt: VTable = .{ .write = w, .read = r };
        };
        return .{ .ptr = self, .vtable = &Glue.vt };
    }
};

const TestMmio = struct {
    port_in: [16]u32 = @splat(0),
    last_tx_addr: u8 = 0,
    tx_log: [32]u8 = @splat(0),
    tx_len: usize = 0,
    rx_byte: u8 = 0x5A,
    now_val: u64 = 1234,

    fn bus(self: *TestMmio) hal_mmio.MmioBus {
        return .{
            .ptr = self,
            .read8Fn = r8,
            .write8Fn = w8,
            .read16Fn = r16,
            .write16Fn = w16,
            .read32Fn = r32,
            .write32Fn = w32,
            .barrierFn = onBarrier,
        };
    }

    fn setPin(self: *TestMmio, p: mcu.PortId, high: bool) void {
        const bit: u32 = @as(u32, 1) << p.pin;
        if (high) self.port_in[p.bank] |= bit else self.port_in[p.bank] &= ~bit;
    }

    fn r8(ptr: *anyopaque, addr: usize) u8 {
        const self: *TestMmio = @ptrCast(@alignCast(ptr));
        if ((addr & 0xFF) == hal_mmio.riic.off_icsr2) return hal_mmio.riic.icsr2_tdre;
        if ((addr & 0xFF) == hal_mmio.riic.off_iccr2) return 0;
        if ((addr & 0xFF) == hal_mmio.riic.off_icdrr) return self.rx_byte;
        return 0;
    }
    fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
        const self: *TestMmio = @ptrCast(@alignCast(ptr));
        if ((addr & 0xFF) == hal_mmio.riic.off_icdrt and self.tx_len < self.tx_log.len) {
            self.tx_log[self.tx_len] = val;
            self.tx_len += 1;
        }
    }
    fn r16(_: *anyopaque, _: usize) u16 {
        return 0;
    }
    fn w16(_: *anyopaque, _: usize, _: u16) void {}
    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const self: *TestMmio = @ptrCast(@alignCast(ptr));
        if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * 0x20) {
            const bank = (addr - hal_mmio.port_io.port0_base) / 0x20;
            return self.port_in[bank];
        }
        return 0;
    }
    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *TestMmio = @ptrCast(@alignCast(ptr));
        if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * 0x20) {
            const bank = (addr - hal_mmio.port_io.port0_base) / 0x20;
            self.port_in[bank] |= (val & 0xFFFF);
            self.port_in[bank] &= ~(val >> 16);
        }
    }
    fn onBarrier(_: *anyopaque) void {}
    fn nowMs(ptr: *anyopaque) u64 {
        const self: *TestMmio = @ptrCast(@alignCast(ptr));
        return self.now_val;
    }
    fn delayMs(ptr: *anyopaque, ms: u32) void {
        const self: *TestMmio = @ptrCast(@alignCast(ptr));
        self.now_val += ms;
    }
};

test "PCA9306 camera isolation blocks IMX708 while CAM_PWR_EN=0 and allows when CAM_PWR_EN=1" {
    var hw: TestMmio = .{};
    var cam_i2c = HardwareRiicBus.init(hw.bus(), .iic1_cam) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?HardwareRiicBus, null), HardwareRiicBus.init(hw.bus(), .i2c_pd_local));

    // CAM_PWR_EN is LOW -> transfer to IMX708 (0x1A) must fail closed with IsolatorDisabled.
    try std.testing.expectError(error.IsolatorDisabled, cam_i2c.write(i2c.addr.imx708, &.{ 0x00, 0x16 }));

    // Assert CAM_PWR_EN via HardwareGpioPin -> transfer succeeds cleanly.
    var cam_en = HardwareGpioPin.init(hw.bus(), gpio.camera.pwr_en);
    cam_en.writeHigh(true);
    try std.testing.expect(cam_en.readHigh());
    try cam_i2c.write(i2c.addr.imx708, &.{ 0x00, 0x16 });
    try std.testing.expectEqual(@as(u8, (@as(u8, i2c.addr.imx708) << 1)), hw.tx_log[0]);
}

test "BQ25798 direct I2C_PWR access is rejected and routed through TPS25751S 4CC proxy" {
    var hw: TestMmio = .{};
    var pwr_i2c = HardwareRiicBus.init(hw.bus(), .i2c_pwr) orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.ProxyRequired, pwr_i2c.write(i2c.addr.bq25798, &.{ 0x00, 0x10 }));

    var proxy = Tps25751ProxyI2cBus.init(&pwr_i2c);
    var rx: [1]u8 = .{0};
    try proxy.writeRead(i2c.addr.bq25798, &.{0x10}, &rx);
    try std.testing.expectEqual(@as(u8, 0x5A), rx[0]);
    // First address byte on wire must target TPS25751 Port A (0x20), never BQ25798 directly.
    try std.testing.expectEqual(@as(u8, (@as(u8, i2c.addr.tps25751_port_a) << 1)), hw.tx_log[0]);
}

test "comptime trait binders adapt cleanly to all fw_drv_* GpioPin, Clock, I2cBus, and RegBus shapes" {
    const PowerErr = error{ Nack, BusBusy, ArbitrationLost, Timeout, IoError, InvalidLength };
    const PowerGpioErr = error{ IoError, UnsupportedMode };
    const PowerLevel = enum(u1) { low = 0, high = 1 };
    const PowerI2c = struct {
        ctx: *anyopaque,
        vtable: *const struct {
            write: *const fn (*anyopaque, u7, []const u8) PowerErr!void,
            read: *const fn (*anyopaque, u7, []u8) PowerErr!void,
            writeRead: *const fn (*anyopaque, u7, []const u8, []u8) PowerErr!void,
        },
    };
    const PowerGpio = struct {
        ctx: *anyopaque,
        vtable: *const struct {
            read: *const fn (*anyopaque) PowerGpioErr!PowerLevel,
            write: *const fn (*anyopaque, PowerLevel) PowerGpioErr!void,
        },
    };
    const CommsGpio = struct {
        ptr: *anyopaque,
        setHigh: *const fn (*anyopaque, bool) void,
        readHigh: *const fn (*anyopaque) bool,
    };
    const CommsClock = struct {
        ptr: *anyopaque,
        nowMs: *const fn (*anyopaque) u64,
        sleepMs: *const fn (*anyopaque, u32) void,
    };

    var hw: TestMmio = .{};
    var pwr_bus = HardwareRiicBus.init(hw.bus(), .i2c_pwr) orelse return error.TestUnexpectedResult;
    const bound_i2c = pwr_bus.bind(PowerI2c);
    try bound_i2c.vtable.write(bound_i2c.ctx, i2c.addr.tmp1075, &.{0x00});

    var pin = HardwareGpioPin.init(hw.bus(), gpio.power.periph_5v_en);
    const bound_pg = pin.bind(PowerGpio);
    try bound_pg.vtable.write(bound_pg.ctx, .high);
    try std.testing.expectEqual(PowerLevel.high, try bound_pg.vtable.read(bound_pg.ctx));

    const bound_cg = pin.bind(CommsGpio);
    try std.testing.expect(bound_cg.readHigh(bound_cg.ptr));

    var clk = HardwareClock.init(&hw, TestMmio.nowMs, TestMmio.delayMs);
    const bound_clk = clk.bind(CommsClock);
    try std.testing.expectEqual(@as(u64, 1234), bound_clk.nowMs(bound_clk.ptr));
    bound_clk.sleepMs(bound_clk.ptr, 50);
    try std.testing.expectEqual(@as(u64, 1284), bound_clk.nowMs(bound_clk.ptr));
}

test "bsp_bindings fault injection: invalid I2C/SCI IDs, isolator gates, bus errors with STOP, and proxy bounds" {
    var hw: TestMmio = .{};
    // Private PD local buses and invalid SCI channels return null cleanly.
    try std.testing.expectEqual(@as(?HardwareRiicBus, null), HardwareRiicBus.init(hw.bus(), .i2c_pdb_local));
    try std.testing.expectEqual(@as(?HardwareSciUart, null), HardwareSciUart.init(hw.bus(), hal_mmio.sci.channel_count));

    // Reserved 7-bit I2C addresses rejected before touching hardware; direct BQ25798 blocked with ProxyRequired.
    var pwr_bus = HardwareRiicBus.init(hw.bus(), .i2c_pwr) orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.Nack, pwr_bus.write(0x00, &.{0x01}));
    try std.testing.expectError(error.Nack, pwr_bus.write(0x78, &.{0x01}));
    try std.testing.expectError(error.ProxyRequired, pwr_bus.write(i2c.addr.bq25798, &.{0x00}));
    try std.testing.expectError(error.IsolatorDisabled, pwr_bus.write(i2c.addr.tps651851, &.{0x01}));

    // Sensor bus power-gated ICs fail closed while TP_PWR_EN / AUDIO_DIG_EN are LOW.
    var sens_bus = HardwareRiicBus.init(hw.bus(), .i2c_sens) orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.IsolatorDisabled, sens_bus.write(i2c.addr.tt21100, &.{0x00}));
    try std.testing.expectError(error.IsolatorDisabled, sens_bus.write(i2c.addr.es9039q2m, &.{0x00}));

    // Proxy rejects disallowed targets, empty slices, and payloads past stack frame cap even if max_payload is raised.
    var proxy = Tps25751ProxyI2cBus.init(&pwr_bus);
    proxy.max_payload = 64;
    var big: [24]u8 = @splat(0xAA);
    try std.testing.expectError(error.Nack, proxy.write(i2c.addr.tmp1075, &.{0x00}));
    try std.testing.expectError(error.InvalidLength, proxy.write(i2c.addr.bq25798, &.{}));
    try std.testing.expectError(error.InvalidLength, proxy.write(i2c.addr.bq25798, &big));
    try std.testing.expectError(error.InvalidLength, proxy.read(i2c.addr.bq25798, &big));

    // NACK/AL/Timeout mid-transfer issues STOP via errdefer so RIIC never hangs in BBSY=1.
    const FaultRiicHw = struct {
        iccr2_val: u8 = 0,
        icsr2_val: u8 = 0,
        stop_issued: bool = false,
        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn r8(ptr: *anyopaque, addr: usize) u8 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if ((addr & 0xFF) == hal_mmio.riic.off_iccr2) return s.iccr2_val;
            if ((addr & 0xFF) == hal_mmio.riic.off_icsr2) return s.icsr2_val;
            return 0;
        }
        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if ((addr & 0xFF) == hal_mmio.riic.off_iccr2 and (val & hal_mmio.riic.iccr2_sp) != 0) s.stop_issued = true;
        }
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(_: *anyopaque, _: usize) u32 {
            return 0;
        }
        fn w32(_: *anyopaque, _: usize, _: u32) void {}
        fn bar(_: *anyopaque) void {}
    };

    var busy_hw: FaultRiicHw = .{ .iccr2_val = hal_mmio.riic.iccr2_bbsy };
    var busy_bus = HardwareRiicBus.init(busy_hw.bus(), .i2c_pwr) orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.BusBusy, busy_bus.write(i2c.addr.tmp1075, &.{0x00}));

    var nack_hw: FaultRiicHw = .{ .icsr2_val = hal_mmio.riic.icsr2_nackf };
    var nack_bus = HardwareRiicBus.init(nack_hw.bus(), .i2c_pwr) orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.Nack, nack_bus.write(i2c.addr.tmp1075, &.{0x00}));
    try std.testing.expect(nack_hw.stop_issued);

    var al_hw: FaultRiicHw = .{ .icsr2_val = hal_mmio.riic.icsr2_al };
    var al_bus = HardwareRiicBus.init(al_hw.bus(), .i2c_pwr) orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.ArbitrationLost, al_bus.read(i2c.addr.tmp1075, big[0..1]));
    try std.testing.expect(al_hw.stop_issued);

    var to_hw: FaultRiicHw = .{ .icsr2_val = 0 };
    var to_bus = HardwareRiicBus.init(to_hw.bus(), .i2c_pwr) orelse return error.TestUnexpectedResult;
    to_bus.poll_limit = 4;
    try std.testing.expectError(error.Timeout, to_bus.write(i2c.addr.tmp1075, &.{0x00}));
    try std.testing.expect(to_hw.stop_issued);

    // Frontlight PWM rejects duty > 10_000 bps and zero period_counts.
    var pwm = HardwareFrontlightPwm.init(hw.bus(), .cool);
    try std.testing.expect(!pwm.setDutyBps(10_001));
    pwm.period_counts = 0;
    try std.testing.expect(!pwm.setDutyBps(5_000));
}

test "HardwareRegBus rejects null, overflow, and misaligned 16/32-bit offsets cleanly" {
    const TestErr = error{IoError};
    const TestRegBus = struct {
        ptr: *anyopaque,
        vtable: *const VTable,
        pub const VTable = struct {
            read8: *const fn (*anyopaque, usize) TestErr!u8,
            write8: *const fn (*anyopaque, usize, u8) TestErr!void,
            read16: *const fn (*anyopaque, usize) TestErr!u16,
            write16: *const fn (*anyopaque, usize, u16) TestErr!void,
            read32: *const fn (*anyopaque, usize) TestErr!u32,
            write32: *const fn (*anyopaque, usize, u32) TestErr!void,
        };
    };
    const CountingMmio = struct {
        reads: usize = 0,
        writes: usize = 0,
        last_addr: usize = 0,
        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = noop };
        }
        fn r8(ptr: *anyopaque, addr: usize) u8 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.reads += 1;
            s.last_addr = addr;
            return 0xAA;
        }
        fn w8(ptr: *anyopaque, addr: usize, _: u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.writes += 1;
            s.last_addr = addr;
        }
        fn r16(ptr: *anyopaque, addr: usize) u16 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.reads += 1;
            s.last_addr = addr;
            return 0xBEEF;
        }
        fn w16(ptr: *anyopaque, addr: usize, _: u16) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.writes += 1;
            s.last_addr = addr;
        }
        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.reads += 1;
            s.last_addr = addr;
            return 0x1234_5678;
        }
        fn w32(ptr: *anyopaque, addr: usize, _: u32) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.writes += 1;
            s.last_addr = addr;
        }
        fn noop(_: *anyopaque) void {}
    };

    var hw: CountingMmio = .{};
    var reg_bus = HardwareRegBus.init(hw.bus(), 0x4008_0000);
    const bound = reg_bus.bind(TestRegBus);
    try std.testing.expectError(error.IoError, bound.vtable.read16(bound.ptr, 1));
    try std.testing.expectError(error.IoError, bound.vtable.write16(bound.ptr, 3, 0x1234));
    try std.testing.expectError(error.IoError, bound.vtable.read32(bound.ptr, 2));
    try std.testing.expectError(error.IoError, bound.vtable.write32(bound.ptr, 1, 0xCAFE_BABE));
    try std.testing.expectError(error.IoError, bound.vtable.read32(bound.ptr, std.math.maxInt(usize)));
    try std.testing.expectEqual(@as(usize, 0), hw.reads);
    try std.testing.expectEqual(@as(usize, 0), hw.writes);

    var zero_bus = HardwareRegBus.init(hw.bus(), 0);
    const zbound = zero_bus.bind(TestRegBus);
    try std.testing.expectError(error.IoError, zbound.vtable.read8(zbound.ptr, 0));
    try std.testing.expectError(error.IoError, zbound.vtable.write8(zbound.ptr, 0, 1));
    try std.testing.expectEqual(@as(usize, 0), hw.reads);
    try std.testing.expectEqual(@as(usize, 0), hw.writes);

    try bound.vtable.write32(bound.ptr, 4, 0x1234_5678);
    try std.testing.expectEqual(@as(usize, 1), hw.writes);
    try std.testing.expectEqual(@as(usize, 0x4008_0004), hw.last_addr);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try bound.vtable.read32(bound.ptr, 8));
    try std.testing.expectEqual(@as(usize, 1), hw.reads);
}
