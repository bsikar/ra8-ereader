//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Compile-time and runtime board integrity invariants for `ra8-ereader`.
//! Verifies zero duplicate balls/ports/signals/IRQs, zero overlap with dedicated
//! (power/GND/MIPI PHY/USBHS PHY/DCDC) balls, I2C 7-bit address uniqueness per bus,
//! voltage domain validity, GPIO-to-pinmux consistency, and memory map soundness.

const std = @import("std");
const mcu = @import("mcu.zig");
const dedicated = @import("dedicated.zig");
const pinmux = @import("pinmux.zig");
const clocks = @import("clocks.zig");
const memory_map = @import("memory_map.zig");
const i2c = @import("i2c.zig");
const gpio = @import("gpio.zig");
const power = @import("power.zig");

pub const ValidationError = error{
    InvalidBallCount,
    InvalidBallCoordinate,
    DuplicatePortBall,
    DuplicateDedicatedBall,
    BallOverlapWithDedicated,
    MissingBgaBall,
    InvalidPortId,
    DuplicatePortId,
    DuplicateSignalName,
    DuplicateIrqChannel,
    InvalidVoltageDomainForSdram,
    InvalidExternalDomainForSignal,
    InvalidI2cAddress,
    DuplicateI2cAddressOnBus,
    I2cBusPinMismatch,
    PowerGatedDeviceMissingEnable,
    PowerGatedDeviceMissingIsolator,
    GpioSignalMismatch,
    ClockPinMismatch,
    MemoryRegionOverlap,
    MemoryPinMismatch,
    RailEnableSignalMissing,
    EpdPort9AtomicityBroken,
};

pub fn validateAll() ValidationError!void {
    // 1. Exact BGA289 accounting: 199 port + 90 dedicated = 289 unique balls, zero overlap.
    if (pinmux.entries.len != mcu.port_balls) return error.InvalidBallCount;
    if (dedicated.balls.len != mcu.dedicated_balls) return error.InvalidBallCount;
    if (pinmux.entries.len + dedicated.balls.len != mcu.total_balls) return error.InvalidBallCount;

    var port_balls_seen: [mcu.total_balls]bool = @splat(false);
    var ded_balls_seen: [mcu.total_balls]bool = @splat(false);
    var ports_seen: [256]bool = @splat(false);
    var irqs_seen: [64]bool = @splat(false);

    for (dedicated.balls) |d| {
        const idx = d.ball.denseIndex() orelse return error.InvalidBallCoordinate;
        if (ded_balls_seen[idx]) return error.DuplicateDedicatedBall;
        ded_balls_seen[idx] = true;
    }

    const mcu_rail = mcu.voltageSpec(.v3v3_mcu);
    if (mcu_rail.min_mv < (mcu_rail.sdram_min_mv orelse 3000)) {
        return error.InvalidVoltageDomainForSdram;
    }

    for (pinmux.entries, 0..) |entry, i| {
        const bidx = entry.ball.denseIndex() orelse return error.InvalidBallCoordinate;
        if (port_balls_seen[bidx]) return error.DuplicatePortBall;
        if (ded_balls_seen[bidx]) return error.BallOverlapWithDedicated;
        port_balls_seen[bidx] = true;

        if (!entry.port.isValid()) return error.InvalidPortId;
        const pidx = entry.port.denseIndex();
        if (ports_seen[pidx]) return error.DuplicatePortId;
        ports_seen[pidx] = true;

        for (pinmux.entries[i + 1 ..]) |other| {
            if (std.mem.eql(u8, entry.signal, other.signal)) return error.DuplicateSignalName;
        }

        if (entry.irq) |irq| {
            if (irq.channel >= irqs_seen.len) return error.DuplicateIrqChannel;
            if (irqs_seen[irq.channel]) return error.DuplicateIrqChannel;
            irqs_seen[irq.channel] = true;
        }

        // All RA8P1 GPIO banks MUST sit on +3V3_MCU for 16-bit SDRAM operation.
        if (entry.io_domain != .v3v3_mcu) return error.InvalidVoltageDomainForSdram;
        if (entry.direction == .nc_spare and entry.external_domain != .unused) {
            return error.InvalidExternalDomainForSignal;
        }
    }

    for (0..mcu.total_balls) |idx| {
        if (!port_balls_seen[idx] and !ded_balls_seen[idx]) return error.MissingBgaBall;
    }

    // 2. I2C bus pins, valid 7-bit addresses, per-bus uniqueness, and power-gate isolators.
    for (i2c.buses) |bus| {
        if (bus.kind == .mcu_hardware_iic) {
            const scl = bus.scl orelse return error.I2cBusPinMismatch;
            const sda = bus.sda orelse return error.I2cBusPinMismatch;
            const scl_entry = pinmux.findByPort(scl.port) orelse return error.I2cBusPinMismatch;
            const sda_entry = pinmux.findByPort(sda.port) orelse return error.I2cBusPinMismatch;
            if (!scl_entry.ball.eql(scl.ball) or !std.mem.eql(u8, scl_entry.function, scl.function)) {
                return error.I2cBusPinMismatch;
            }
            if (!sda_entry.ball.eql(sda.ball) or !std.mem.eql(u8, sda_entry.function, sda.function)) {
                return error.I2cBusPinMismatch;
            }
        }
    }

    for (i2c.devices, 0..) |dev, i| {
        if (!i2c.isValid7BitAddress(dev.address_7bit)) return error.InvalidI2cAddress;
        if (dev.alt_address_7bit) |alt| {
            if (!i2c.isValid7BitAddress(alt)) return error.InvalidI2cAddress;
        }
        for (i2c.devices[i + 1 ..]) |other| {
            if (dev.bus == other.bus and dev.address_7bit == other.address_7bit) {
                return error.DuplicateI2cAddressOnBus;
            }
        }
        if (dev.power_gated) {
            const en = dev.enable_signal orelse return error.PowerGatedDeviceMissingEnable;
            if (pinmux.findBySignal(en) == null) return error.PowerGatedDeviceMissingEnable;
            if (dev.isolator == null) return error.PowerGatedDeviceMissingIsolator;
        }
        if (dev.proxy_via_bus) |pbus| {
            const paddr = dev.proxy_via_addr orelse return error.InvalidI2cAddress;
            if (i2c.findDevice(pbus, paddr) == null) return error.InvalidI2cAddress;
        }
    }

    // 3. Every named GPIO signal must match its pinmux entry verbatim.
    for (gpio.all_named_signals) |sig| {
        const entry = pinmux.findBySignal(sig.name) orelse return error.GpioSignalMismatch;
        if (!entry.port.eql(sig.port) or !entry.ball.eql(sig.ball)) return error.GpioSignalMismatch;
        if (sig.irq_channel) |ch| {
            const entry_irq = entry.irq orelse return error.GpioSignalMismatch;
            if (entry_irq.channel != ch) return error.GpioSignalMismatch;
        }
    }

    // 4. Clock pin references must match pinmux & dedicated tables.
    if (!verifyPin("OSC_EXTAL", clocks.main_osc.extal_port, clocks.main_osc.extal_ball)) return error.ClockPinMismatch;
    if (!verifyPin("OSC_XTAL", clocks.main_osc.xtal_port, clocks.main_osc.xtal_ball)) return error.ClockPinMismatch;
    if (!verifyPin("RTC_XCIN", clocks.sub_osc.xcin_port, clocks.sub_osc.xcin_ball)) return error.ClockPinMismatch;
    if (!verifyPin("RTC_XCOUT", clocks.sub_osc.xcout_port, clocks.sub_osc.xcout_ball)) return error.ClockPinMismatch;
    if (!dedicated.isDedicatedBall(clocks.sub_osc.vbatt_ball)) return error.ClockPinMismatch;
    if (!verifyPin("XU_CLK_SEL", clocks.audio_mclk.selector_port, clocks.audio_mclk.selector_ball)) return error.ClockPinMismatch;

    // 5. Memory map non-overlap & external memory chip-select alignment.
    for (memory_map.physical_regions, 0..) |reg, i| {
        if (reg.size == 0) return error.MemoryRegionOverlap;
        for (memory_map.physical_regions[i + 1 ..]) |other| {
            if (reg.overlaps(other)) return error.MemoryRegionOverlap;
        }
    }
    const sdcs = pinmux.findBySignal("SDRAM_CS_N") orelse return error.MemoryPinMismatch;
    if (!sdcs.port.eql(memory_map.sdram.cs_port)) return error.MemoryPinMismatch;
    const norcs = pinmux.findBySignal("NOR_CS_N") orelse return error.MemoryPinMismatch;
    if (!norcs.port.eql(memory_map.octal_nor.cs_port) or !std.mem.eql(u8, norcs.function, "OM_0_CS1")) {
        return error.MemoryPinMismatch;
    }

    // 6. Power rail GPIO enables must reference real pinmux signals.
    for (power.rails) |rail| {
        if (rail.enable_gpio) |sig_name| {
            if (pinmux.findBySignal(sig_name) == null) return error.RailEnableSignalMissing;
        }
    }

    // 7. EPD D0..D7 + EPD_SPH must all reside on Port 9 for atomic DMAC PCNTR3 updates.
    const epd_p9 = [_]gpio.Signal{
        gpio.epd.d0,  gpio.epd.d1, gpio.epd.d2, gpio.epd.d3,
        gpio.epd.d4,  gpio.epd.d5, gpio.epd.d6, gpio.epd.d7,
        gpio.epd.sph,
    };
    for (epd_p9) |sig| {
        if (sig.port.bank != 0x9) return error.EpdPort9AtomicityBroken;
    }
}

fn verifyPin(signal: []const u8, port: mcu.PortId, ball: mcu.Ball) bool {
    const entry = pinmux.findBySignal(signal) orelse return false;
    return entry.port.eql(port) and entry.ball.eql(ball);
}

pub fn validatePinSlice(entries: []const pinmux.PinMuxEntry) ValidationError!void {
    var balls_seen: [mcu.total_balls]bool = @splat(false);
    var ports_seen: [256]bool = @splat(false);
    var irqs_seen: [64]bool = @splat(false);
    for (entries) |entry| {
        const bidx = entry.ball.denseIndex() orelse return error.InvalidBallCoordinate;
        if (balls_seen[bidx]) return error.DuplicatePortBall;
        if (dedicated.isDedicatedBall(entry.ball)) return error.BallOverlapWithDedicated;
        balls_seen[bidx] = true;
        if (!entry.port.isValid()) return error.InvalidPortId;
        const pidx = entry.port.denseIndex();
        if (ports_seen[pidx]) return error.DuplicatePortId;
        ports_seen[pidx] = true;
        if (entry.irq) |irq| {
            if (irq.channel >= irqs_seen.len) return error.DuplicateIrqChannel;
            if (irqs_seen[irq.channel]) return error.DuplicateIrqChannel;
            irqs_seen[irq.channel] = true;
        }
        if (entry.io_domain != .v3v3_mcu) return error.InvalidVoltageDomainForSdram;
        if (entry.direction == .nc_spare and entry.external_domain != .unused) {
            return error.InvalidExternalDomainForSignal;
        }
    }
    for (entries, 0..) |entry, i| {
        for (entries[i + 1 ..]) |other| {
            if (std.mem.eql(u8, entry.signal, other.signal)) return error.DuplicateSignalName;
        }
    }
}

pub fn validateI2cDevices(devs: []const i2c.DeviceSpec) ValidationError!void {
    for (devs, 0..) |dev, i| {
        if (!i2c.isValid7BitAddress(dev.address_7bit)) return error.InvalidI2cAddress;
        if (dev.alt_address_7bit) |alt| {
            if (!i2c.isValid7BitAddress(alt)) return error.InvalidI2cAddress;
        }
        for (devs[i + 1 ..]) |other| {
            if (dev.bus == other.bus and dev.address_7bit == other.address_7bit) {
                return error.DuplicateI2cAddressOnBus;
            }
        }
        if (dev.power_gated) {
            const en = dev.enable_signal orelse return error.PowerGatedDeviceMissingEnable;
            if (pinmux.findBySignal(en) == null) return error.PowerGatedDeviceMissingEnable;
            if (dev.isolator == null) return error.PowerGatedDeviceMissingIsolator;
        }
        if (dev.proxy_via_bus) |pbus| {
            const paddr = dev.proxy_via_addr orelse return error.InvalidI2cAddress;
            if (i2c.findDevice(pbus, paddr) == null) return error.InvalidI2cAddress;
        }
    }
}

test "compile-time and runtime board validation passes with zero defects" {
    @setEvalBranchQuota(100_000);
    comptime {
        validateAll() catch |err| @compileError("board BSP validation failed: " ++ @errorName(err));
    }
    try validateAll();
}

test "negative invariant checks reject reserved I2C addresses and dedicated PHY overlaps" {
    try std.testing.expect(!i2c.isValid7BitAddress(0x00));
    try std.testing.expect(!i2c.isValid7BitAddress(0x07));
    try std.testing.expect(i2c.isValid7BitAddress(0x08));
    try std.testing.expect(i2c.isValid7BitAddress(0x77));
    try std.testing.expect(!i2c.isValid7BitAddress(0x78));

    // Confirm MIPI CSI-2 and USBHS PHY dedicated balls never appear in GPIO pinmux.
    const phy_balls = [_]mcu.Ball{
        mcu.Ball.init('T', 1), mcu.Ball.init('U', 1), // MIPI_DL0_P/N
        mcu.Ball.init('T', 2), mcu.Ball.init('U', 2), // MIPI_CL_P/N
        mcu.Ball.init('T', 3), mcu.Ball.init('U', 3), // MIPI_DL1_P/N
        mcu.Ball.init('H', 16), mcu.Ball.init('H', 17), mcu.Ball.init('J', 15), // USBHS PHY
    };
    for (phy_balls) |b| {
        try std.testing.expect(dedicated.isDedicatedBall(b));
        try std.testing.expectEqual(@as(?pinmux.PinMuxEntry, null), pinmux.findByBall(b));
    }
}

test "negative validator rejects duplicate balls, duplicate ports, dedicated overlap, and bad voltage domains" {
    const base = pinmux.entries[0];
    try std.testing.expectError(error.DuplicatePortBall, validatePinSlice(&.{ base, base }));

    var dup_port = base;
    dup_port.ball = pinmux.entries[1].ball;
    try std.testing.expectError(error.DuplicatePortId, validatePinSlice(&.{ base, dup_port }));

    var ded_overlap = base;
    ded_overlap.ball = mcu.Ball.init('T', 1); // MIPI_DL0_P dedicated ball
    try std.testing.expectError(error.BallOverlapWithDedicated, validatePinSlice(&.{ded_overlap}));

    var bad_domain = base;
    bad_domain.io_domain = .v1v8_mipi_host;
    try std.testing.expectError(error.InvalidVoltageDomainForSdram, validatePinSlice(&.{bad_domain}));
}

test "negative validator rejects duplicate I2C addresses on same bus and unisolated power-gated ICs" {
    const dev_a = i2c.devices[2]; // 0x20 on I2C_PWR
    try std.testing.expectError(error.DuplicateI2cAddressOnBus, validateI2cDevices(&.{ dev_a, dev_a }));

    // Same 7-bit address on two distinct physical buses (0x50 on I2C_PD_LOCAL vs I2C_PDB_LOCAL) is valid.
    try validateI2cDevices(&.{ i2c.devices[0], i2c.devices[16] });

    var bad_addr = dev_a;
    bad_addr.address_7bit = 0x04;
    try std.testing.expectError(error.InvalidI2cAddress, validateI2cDevices(&.{bad_addr}));

    var no_iso = i2c.devices[7]; // TPS651851 power-gated
    no_iso.isolator = null;
    try std.testing.expectError(error.PowerGatedDeviceMissingIsolator, validateI2cDevices(&.{no_iso}));
}

test "critical board signals resolve cleanly across pinmux, gpio, and irq tables" {
    const key_signals = [_][]const u8{
        "EPD_D0",          "EPD_D7",        "EPD_SPH",
        "EPD_WAKEUP",      "EPD_PWRUP",     "EPD_VCOM_CTRL",
        "TP_PWR_EN",       "TP_XRES_N",     "TP_INT_N",
        "CAM_PWR_EN",      "FLASH_STROBE",  "CAM_SHUTTER_N",
        "USB_HUB_RESET_N", "AUDIO_OUT_SEL", "AUDIO_MUTE_RELAY_N",
        "AUDIO_AUX_EN",    "AUDIO_DESK_EN", "AUDIO_HP_RAIL_SEL",
        "FL_COOL_PWM",     "FL_WARM_PWM",   "SD_CD_N",
        "POWER_BUTTON_N",  "PAGE_PREV_N",   "PAGE_NEXT_N",
        "VOL_DOWN_N",      "VOL_UP_N",      "COVER_INT_N",
        "SDRAM_CS_N",      "NOR_CS_N",      "NOR_INT_N",
    };
    for (key_signals) |name| {
        const entry = pinmux.findBySignal(name) orelse return error.GpioSignalMismatch;
        const by_ball = pinmux.findByBall(entry.ball) orelse return error.TestUnexpectedResult;
        const by_port = pinmux.findByPort(entry.port) orelse return error.TestUnexpectedResult;
        try std.testing.expect(by_ball.port.eql(entry.port));
        try std.testing.expect(by_port.ball.eql(entry.ball));
        if (entry.irq) |irq| {
            const by_irq = pinmux.findByIrq(irq.channel) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(name, by_irq.signal);
        }
    }
}

test "validate fault injection: pin-mux signal/IRQ/coordinate conflicts and I2C alt/proxy/enable guards" {
    const base_a = pinmux.entries[0];
    var base_b = pinmux.entries[1];

    // Duplicate signal name across distinct balls/ports rejected.
    base_b.signal = base_a.signal;
    try std.testing.expectError(error.DuplicateSignalName, validatePinSlice(&.{ base_a, base_b }));

    // Duplicate IRQ channel and OOB IRQ channel (>= 64) rejected.
    var irq_a = pinmux.entries[0];
    var irq_b = pinmux.entries[1];
    irq_a.irq = .{ .channel = 12, .deep_standby_wake = false };
    irq_b.irq = .{ .channel = 12, .deep_standby_wake = false };
    try std.testing.expectError(error.DuplicateIrqChannel, validatePinSlice(&.{ irq_a, irq_b }));
    irq_a.irq = .{ .channel = 64, .deep_standby_wake = false };
    try std.testing.expectError(error.DuplicateIrqChannel, validatePinSlice(&.{irq_a}));

    // Invalid BGA ball coordinate and nc_spare external domain mismatch rejected.
    var bad_ball = base_a;
    bad_ball.ball = mcu.Ball.init('Z', 99);
    try std.testing.expectError(error.InvalidBallCoordinate, validatePinSlice(&.{bad_ball}));
    var bad_spare = base_a;
    bad_spare.direction = .nc_spare;
    bad_spare.external_domain = .v3v3;
    try std.testing.expectError(error.InvalidExternalDomainForSignal, validatePinSlice(&.{bad_spare}));

    // I2C validator rejects reserved alt address, missing enable signal, unknown enable signal, and bad proxy target.
    var bad_alt = i2c.devices[2];
    bad_alt.alt_address_7bit = 0x79;
    try std.testing.expectError(error.InvalidI2cAddress, validateI2cDevices(&.{bad_alt}));

    var no_en = i2c.devices[7];
    no_en.enable_signal = null;
    try std.testing.expectError(error.PowerGatedDeviceMissingEnable, validateI2cDevices(&.{no_en}));
    var fake_en = i2c.devices[7];
    fake_en.enable_signal = "NONEXISTENT_RAIL_EN";
    try std.testing.expectError(error.PowerGatedDeviceMissingEnable, validateI2cDevices(&.{fake_en}));

    var bad_proxy = i2c.devices[1];
    bad_proxy.proxy_via_addr = null;
    try std.testing.expectError(error.InvalidI2cAddress, validateI2cDevices(&.{bad_proxy}));
    bad_proxy.proxy_via_addr = 0x77; // valid 7-bit address but no device registered on I2C_PWR at 0x77
    try std.testing.expectError(error.InvalidI2cAddress, validateI2cDevices(&.{bad_proxy}));
}
