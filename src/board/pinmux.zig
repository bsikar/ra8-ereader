//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Complete 199-port RA8P1 BGA289 (`R7KA8P1KFLCAC#UC0`) board pinmux table.
//! Every port ball, signal name, peripheral function, direction, IRQ channel,
//! pull configuration, drive class, and voltage domain is derived 100% read-only
//! from `bsikar/ra8-hardware` `specs/ra8p1_pinmux.json` (v1.1.0, 2026-12-18).

const std = @import("std");
const mcu = @import("mcu.zig");

pub const Ball = mcu.Ball;
pub const PortId = mcu.PortId;
pub const IoDomain = mcu.IoDomain;
pub const ExternalDomain = mcu.ExternalDomain;

pub const Subsystem = enum(u8) {
    audio,
    buttons_sensors,
    camera,
    clocks_debug,
    epd,
    frontlight,
    i2c_pwr,
    i2c_sens,
    microsd,
    nor,
    power_2s,
    radio_esp32,
    sdram,
    spare,
    touch,
    usb,
    usb_c_pd_wetport,
};

pub const Direction = enum(u8) {
    bidirectional,
    clock,
    input,
    input_irq,
    input_irq_ds,
    nc_spare,
    output,
    output_od,
    output_pwm,
    spare,
};

/// Pull resistor contract derived from board schematic notes.
/// Entries marked `tbd_pin_config` do not specify an internal vs external pull
/// in `ra8p1_pinmux.json` and must be confirmed against schematic/silicon bringup.
pub const Pull = enum(u8) {
    none,
    external_up,
    external_down,
    open_drain_ext_up,
    tbd_pin_config,
};

/// RA8P1 PFS drive-strength class (`PmnPFS.DSCR`) matching interface speed.
pub const DriveStrength = enum(u8) {
    disabled,
    input_hi_z,
    low,
    medium,
    high,
    open_drain,
};

pub const Irq = struct {
    channel: u8,
    deep_standby_wake: bool,
};

pub const PinMuxEntry = struct {
    ball: Ball,
    port: PortId,
    signal: []const u8,
    subsystem: Subsystem,
    function: []const u8,
    direction: Direction,
    pull: Pull,
    drive: DriveStrength,
    irq: ?Irq,
    io_domain: IoDomain,
    external_domain: ExternalDomain,
};

pub const entries: [199]PinMuxEntry = .{
    .{ .ball = Ball.init('G', 2), .port = PortId.init(0xA, 3), .signal = "SDRAM_A1", .subsystem = .sdram, .function = "A2", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('F', 1), .port = PortId.init(0xA, 2), .signal = "SDRAM_A2", .subsystem = .sdram, .function = "A3", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('H', 4), .port = PortId.init(0xA, 1), .signal = "SDRAM_A3", .subsystem = .sdram, .function = "A4", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('G', 1), .port = PortId.init(0xA, 0), .signal = "SDRAM_A4", .subsystem = .sdram, .function = "A5", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('H', 2), .port = PortId.init(0x5, 3), .signal = "SDRAM_A5", .subsystem = .sdram, .function = "A6", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('H', 1), .port = PortId.init(0x5, 4), .signal = "SDRAM_A6", .subsystem = .sdram, .function = "A7", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('H', 3), .port = PortId.init(0x5, 5), .signal = "SDRAM_A7", .subsystem = .sdram, .function = "A8", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('J', 1), .port = PortId.init(0x5, 6), .signal = "SDRAM_A8", .subsystem = .sdram, .function = "A9", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('J', 2), .port = PortId.init(0x5, 7), .signal = "SDRAM_A9", .subsystem = .sdram, .function = "A10", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('J', 3), .port = PortId.init(0x5, 8), .signal = "SDRAM_A10", .subsystem = .sdram, .function = "A11", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('J', 4), .port = PortId.init(0x5, 9), .signal = "SDRAM_A11", .subsystem = .sdram, .function = "A12", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('K', 3), .port = PortId.init(0x5, 10), .signal = "SDRAM_A12", .subsystem = .sdram, .function = "A13", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('K', 2), .port = PortId.init(0x6, 8), .signal = "SDRAM_BA0", .subsystem = .sdram, .function = "A14", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('K', 4), .port = PortId.init(0xD, 0), .signal = "SDRAM_BA1", .subsystem = .sdram, .function = "A15", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('K', 1), .port = PortId.init(0xC, 15), .signal = "AUDIO_OUT_SEL", .subsystem = .audio, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('A', 5), .port = PortId.init(0x3, 2), .signal = "SDRAM_DQ0", .subsystem = .sdram, .function = "DQ0", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('C', 4), .port = PortId.init(0x3, 1), .signal = "SDRAM_DQ1", .subsystem = .sdram, .function = "DQ1", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('B', 5), .port = PortId.init(0x3, 0), .signal = "SDRAM_DQ2", .subsystem = .sdram, .function = "DQ2", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('A', 4), .port = PortId.init(0x1, 12), .signal = "SDRAM_DQ3", .subsystem = .sdram, .function = "DQ3", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('A', 2), .port = PortId.init(0x1, 13), .signal = "SDRAM_DQ4", .subsystem = .sdram, .function = "DQ4", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('B', 3), .port = PortId.init(0x1, 14), .signal = "SDRAM_DQ5", .subsystem = .sdram, .function = "DQ5", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('A', 3), .port = PortId.init(0x1, 15), .signal = "SDRAM_DQ6", .subsystem = .sdram, .function = "DQ6", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('A', 1), .port = PortId.init(0x6, 9), .signal = "SDRAM_DQ7", .subsystem = .sdram, .function = "DQ7", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('B', 4), .port = PortId.init(0xA, 11), .signal = "SDRAM_DQ8", .subsystem = .sdram, .function = "DQ8", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('B', 2), .port = PortId.init(0xA, 12), .signal = "SDRAM_DQ9", .subsystem = .sdram, .function = "DQ9", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('C', 3), .port = PortId.init(0xA, 13), .signal = "SDRAM_DQ10", .subsystem = .sdram, .function = "DQ10", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('D', 4), .port = PortId.init(0xA, 14), .signal = "SDRAM_DQ11", .subsystem = .sdram, .function = "DQ11", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('D', 3), .port = PortId.init(0x6, 10), .signal = "SDRAM_DQ12", .subsystem = .sdram, .function = "DQ12", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('D', 2), .port = PortId.init(0x6, 11), .signal = "SDRAM_DQ13", .subsystem = .sdram, .function = "DQ13", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('E', 4), .port = PortId.init(0x6, 12), .signal = "SDRAM_DQ14", .subsystem = .sdram, .function = "DQ14", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('C', 2), .port = PortId.init(0x6, 13), .signal = "SDRAM_DQ15", .subsystem = .sdram, .function = "DQ15", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('F', 5), .port = PortId.init(0xC, 14), .signal = "AUDIO_AUX_PG", .subsystem = .audio, .function = "GPIO_IN", .direction = .input, .pull = .none, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('J', 5), .port = PortId.init(0xC, 13), .signal = "SPARE_PC13", .subsystem = .spare, .function = "GPIO_SPARE", .direction = .nc_spare, .pull = .none, .drive = .disabled, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .unused },
    .{ .ball = Ball.init('G', 5), .port = PortId.init(0xC, 12), .signal = "WET_PORT_B_FAULT_N", .subsystem = .power_2s, .function = "IRQ2", .direction = .input_irq, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 2, .deep_standby_wake = false }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('H', 5), .port = PortId.init(0xC, 11), .signal = "USB_OTG_FAULT_N", .subsystem = .power_2s, .function = "IRQ3", .direction = .input_irq, .pull = .open_drain_ext_up, .drive = .input_hi_z, .irq = .{ .channel = 3, .deep_standby_wake = false }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('M', 5), .port = PortId.init(0xC, 10), .signal = "USB_PORT_SEL", .subsystem = .power_2s, .function = "GPIO_OUT", .direction = .output, .pull = .external_down, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('L', 4), .port = PortId.init(0xC, 9), .signal = "USB_OTG_A_EN", .subsystem = .power_2s, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('M', 4), .port = PortId.init(0xC, 8), .signal = "USB_OTG_B_EN", .subsystem = .power_2s, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('K', 5), .port = PortId.init(0xC, 7), .signal = "SPARE_PC07", .subsystem = .spare, .function = "GPIO_SPARE", .direction = .nc_spare, .pull = .none, .drive = .disabled, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .unused },
    .{ .ball = Ball.init('N', 4), .port = PortId.init(0xC, 6), .signal = "SPARE_PC06", .subsystem = .spare, .function = "GPIO_SPARE", .direction = .nc_spare, .pull = .none, .drive = .disabled, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .unused },
    .{ .ball = Ball.init('L', 5), .port = PortId.init(0xC, 5), .signal = "PD_B_PWR_GOOD", .subsystem = .power_2s, .function = "GPIO_IN", .direction = .input, .pull = .none, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('L', 3), .port = PortId.init(0xC, 4), .signal = "SPARE_PC04", .subsystem = .spare, .function = "GPIO_SPARE", .direction = .nc_spare, .pull = .none, .drive = .disabled, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .unused },
    .{ .ball = Ball.init('L', 1), .port = PortId.init(0xC, 3), .signal = "SPARE_PC03", .subsystem = .spare, .function = "GPIO_SPARE", .direction = .nc_spare, .pull = .none, .drive = .disabled, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .unused },
    .{ .ball = Ball.init('L', 2), .port = PortId.init(0xC, 2), .signal = "SPARE_PC02", .subsystem = .spare, .function = "GPIO_SPARE", .direction = .nc_spare, .pull = .none, .drive = .disabled, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .unused },
    .{ .ball = Ball.init('M', 3), .port = PortId.init(0xC, 1), .signal = "SPARE_PC01", .subsystem = .spare, .function = "GPIO_SPARE", .direction = .nc_spare, .pull = .none, .drive = .disabled, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .unused },
    .{ .ball = Ball.init('M', 1), .port = PortId.init(0xC, 0), .signal = "SPARE_PC00", .subsystem = .spare, .function = "GPIO_SPARE", .direction = .nc_spare, .pull = .none, .drive = .disabled, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .unused },
    .{ .ball = Ball.init('M', 2), .port = PortId.init(0x6, 7), .signal = "SPARE_P607", .subsystem = .spare, .function = "GPIO_SPARE", .direction = .nc_spare, .pull = .none, .drive = .disabled, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .unused },
    .{ .ball = Ball.init('C', 1), .port = PortId.init(0xA, 6), .signal = "SDRAM_CKE", .subsystem = .sdram, .function = "CKE", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('E', 1), .port = PortId.init(0xA, 15), .signal = "SDRAM_CLK", .subsystem = .sdram, .function = "SDCLK", .direction = .clock, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('E', 3), .port = PortId.init(0x6, 14), .signal = "SDRAM_DQM0", .subsystem = .sdram, .function = "DQM0", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('G', 3), .port = PortId.init(0xA, 5), .signal = "SDRAM_DQM1", .subsystem = .sdram, .function = "DQM1", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('E', 2), .port = PortId.init(0x6, 15), .signal = "SPARE_P615", .subsystem = .spare, .function = "GPIO_SPARE", .direction = .nc_spare, .pull = .none, .drive = .disabled, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .unused },
    .{ .ball = Ball.init('D', 1), .port = PortId.init(0xA, 4), .signal = "SDRAM_A0", .subsystem = .sdram, .function = "A1", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('F', 3), .port = PortId.init(0xA, 8), .signal = "SDRAM_WE_N", .subsystem = .sdram, .function = "WE", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('F', 4), .port = PortId.init(0xA, 9), .signal = "SDRAM_CAS_N", .subsystem = .sdram, .function = "CAS", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('F', 2), .port = PortId.init(0xA, 10), .signal = "SDRAM_RAS_N", .subsystem = .sdram, .function = "RAS", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('B', 1), .port = PortId.init(0x8, 13), .signal = "SDRAM_CS_N", .subsystem = .sdram, .function = "SDCS", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('M', 6), .port = PortId.init(0x1, 4), .signal = "NOR_CS_N", .subsystem = .nor, .function = "OM_0_CS1", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('U', 5), .port = PortId.init(0x8, 8), .signal = "NOR_CK_HOST", .subsystem = .nor, .function = "OM_0_SCLK", .direction = .clock, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('P', 6), .port = PortId.init(0x8, 1), .signal = "NOR_DS_HOST", .subsystem = .nor, .function = "OM_0_DQS", .direction = .input, .pull = .none, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('U', 6), .port = PortId.init(0x1, 0), .signal = "NOR_DQ_HOST0", .subsystem = .nor, .function = "OM_0_SIO0", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('P', 7), .port = PortId.init(0x8, 3), .signal = "NOR_DQ_HOST1", .subsystem = .nor, .function = "OM_0_SIO1", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('R', 4), .port = PortId.init(0x1, 3), .signal = "NOR_DQ_HOST2", .subsystem = .nor, .function = "OM_0_SIO2", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('R', 5), .port = PortId.init(0x1, 1), .signal = "NOR_DQ_HOST3", .subsystem = .nor, .function = "OM_0_SIO3", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('P', 5), .port = PortId.init(0x1, 2), .signal = "NOR_DQ_HOST4", .subsystem = .nor, .function = "OM_0_SIO4", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('T', 6), .port = PortId.init(0x8, 0), .signal = "NOR_DQ_HOST5", .subsystem = .nor, .function = "OM_0_SIO5", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('R', 6), .port = PortId.init(0x8, 2), .signal = "NOR_DQ_HOST6", .subsystem = .nor, .function = "OM_0_SIO6", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('R', 7), .port = PortId.init(0x8, 4), .signal = "NOR_DQ_HOST7", .subsystem = .nor, .function = "OM_0_SIO7", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('N', 7), .port = PortId.init(0x1, 5), .signal = "NOR_INT_N", .subsystem = .nor, .function = "IRQ0", .direction = .input_irq, .pull = .open_drain_ext_up, .drive = .input_hi_z, .irq = .{ .channel = 0, .deep_standby_wake = false }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('P', 17), .port = PortId.init(0x4, 0), .signal = "SD_CLK", .subsystem = .microsd, .function = "SD1CLK_B", .direction = .clock, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('N', 17), .port = PortId.init(0x4, 1), .signal = "SD_CMD", .subsystem = .microsd, .function = "SD1CMD_B", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('L', 14), .port = PortId.init(0x4, 2), .signal = "SD_DAT0", .subsystem = .microsd, .function = "SD1DAT0_B", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('H', 13), .port = PortId.init(0x4, 3), .signal = "SD_DAT1", .subsystem = .microsd, .function = "SD1DAT1_B", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('J', 13), .port = PortId.init(0x4, 4), .signal = "SD_DAT2", .subsystem = .microsd, .function = "SD1DAT2_B", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('G', 12), .port = PortId.init(0x4, 5), .signal = "SD_DAT3", .subsystem = .microsd, .function = "SD1DAT3_B", .direction = .bidirectional, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('F', 14), .port = PortId.init(0x4, 6), .signal = "SD_CD_N", .subsystem = .microsd, .function = "SD1CD", .direction = .input_irq, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 31, .deep_standby_wake = false }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('N', 6), .port = PortId.init(0x1, 6), .signal = "SD_PWR_EN", .subsystem = .microsd, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('L', 13), .port = PortId.init(0x4, 14), .signal = "SD_IO_REQ", .subsystem = .microsd, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('R', 17), .port = PortId.init(0x4, 7), .signal = "SD_READY", .subsystem = .microsd, .function = "GPIO_IN", .direction = .input, .pull = .none, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('K', 17), .port = PortId.init(0x2, 12), .signal = "OSC_EXTAL", .subsystem = .clocks_debug, .function = "EXTAL", .direction = .clock, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('K', 16), .port = PortId.init(0x2, 13), .signal = "OSC_XTAL", .subsystem = .clocks_debug, .function = "XTAL", .direction = .clock, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('L', 17), .port = PortId.init(0x2, 15), .signal = "RTC_XCIN", .subsystem = .clocks_debug, .function = "XCIN", .direction = .clock, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('L', 16), .port = PortId.init(0x2, 14), .signal = "RTC_XCOUT", .subsystem = .clocks_debug, .function = "XCOUT", .direction = .clock, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('C', 6), .port = PortId.init(0x2, 10), .signal = "DBG_SWDIO", .subsystem = .clocks_debug, .function = "TMS", .direction = .bidirectional, .pull = .external_up, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('D', 6), .port = PortId.init(0x2, 11), .signal = "DBG_SWCLK", .subsystem = .clocks_debug, .function = "TCK", .direction = .input, .pull = .external_up, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('C', 7), .port = PortId.init(0x2, 8), .signal = "DBG_TDI", .subsystem = .clocks_debug, .function = "TDI", .direction = .input, .pull = .external_up, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('E', 7), .port = PortId.init(0x2, 9), .signal = "DBG_TDO_SWO", .subsystem = .clocks_debug, .function = "TDO", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('E', 6), .port = PortId.init(0x2, 1), .signal = "MCU_BOOT_MD", .subsystem = .clocks_debug, .function = "MD", .direction = .input, .pull = .external_up, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('E', 5), .port = PortId.init(0x9, 14), .signal = "EPD_D0", .subsystem = .epd, .function = "LCD_DATA0_B", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('A', 6), .port = PortId.init(0x9, 15), .signal = "EPD_D1", .subsystem = .epd, .function = "LCD_DATA1_B", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('D', 9), .port = PortId.init(0x9, 3), .signal = "EPD_D2", .subsystem = .epd, .function = "LCD_DATA2_B", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('E', 9), .port = PortId.init(0x9, 2), .signal = "EPD_D3", .subsystem = .epd, .function = "LCD_DATA3_B", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('E', 11), .port = PortId.init(0x9, 10), .signal = "EPD_D4", .subsystem = .epd, .function = "LCD_DATA4_B", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('C', 12), .port = PortId.init(0x9, 11), .signal = "EPD_D5", .subsystem = .epd, .function = "LCD_DATA5_B", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('D', 12), .port = PortId.init(0x9, 12), .signal = "EPD_D6", .subsystem = .epd, .function = "LCD_DATA6_B", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('E', 12), .port = PortId.init(0x9, 13), .signal = "EPD_D7", .subsystem = .epd, .function = "LCD_DATA7_B", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('P', 15), .port = PortId.init(0x5, 15), .signal = "EPD_CKH", .subsystem = .epd, .function = "LCD_CLK_B", .direction = .clock, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('T', 14), .port = PortId.init(0x8, 6), .signal = "SPARE_P806", .subsystem = .spare, .function = "GPIO_SPARE", .direction = .nc_spare, .pull = .none, .drive = .disabled, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .unused },
    .{ .ball = Ball.init('P', 12), .port = PortId.init(0x8, 5), .signal = "SPARE_P805", .subsystem = .spare, .function = "GPIO_SPARE", .direction = .nc_spare, .pull = .none, .drive = .disabled, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .unused },
    .{ .ball = Ball.init('N', 11), .port = PortId.init(0x8, 7), .signal = "SPARE_P807", .subsystem = .spare, .function = "GPIO_SPARE", .direction = .nc_spare, .pull = .none, .drive = .disabled, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .unused },
    .{ .ball = Ball.init('R', 13), .port = PortId.init(0x5, 13), .signal = "EPD_SPV", .subsystem = .epd, .function = "LCD_TCON3_B", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('R', 14), .port = PortId.init(0x5, 14), .signal = "EPD_OEH", .subsystem = .epd, .function = "GTIOC13B", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('T', 15), .port = PortId.init(0x7, 15), .signal = "EPD_OEV", .subsystem = .epd, .function = "GTIOC12A", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('N', 14), .port = PortId.init(0x7, 14), .signal = "EPD_XON", .subsystem = .epd, .function = "GTIOC12B", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('N', 16), .port = PortId.init(0x7, 13), .signal = "EPD_BORDER", .subsystem = .epd, .function = "GTIOC2A", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('A', 14), .port = PortId.init(0x9, 5), .signal = "EPD_WAKEUP", .subsystem = .epd, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('A', 13), .port = PortId.init(0x9, 6), .signal = "EPD_PWRUP", .subsystem = .epd, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('A', 15), .port = PortId.init(0x9, 7), .signal = "EPD_VCOM_CTRL", .subsystem = .epd, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('U', 7), .port = PortId.init(0x5, 0), .signal = "EPD_PWRGOOD", .subsystem = .epd, .function = "GPIO_IN", .direction = .input, .pull = .none, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('T', 13), .port = PortId.init(0x0, 1), .signal = "EPD_INT_N", .subsystem = .epd, .function = "IRQ7-DS", .direction = .input_irq_ds, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 7, .deep_standby_wake = true }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('T', 7), .port = PortId.init(0x5, 2), .signal = "TP_PWR_EN", .subsystem = .touch, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('G', 14), .port = PortId.init(0x7, 3), .signal = "TP_XRES_N", .subsystem = .touch, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v1v8_translated },
    .{ .ball = Ball.init('U', 13), .port = PortId.init(0x0, 0), .signal = "TP_INT_N", .subsystem = .touch, .function = "IRQ6-DS", .direction = .input_irq_ds, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 6, .deep_standby_wake = true }, .io_domain = .v3v3_mcu, .external_domain = .v1v8_translated },
    .{ .ball = Ball.init('M', 9), .port = PortId.init(0x8, 10), .signal = "FL_COOL_PWM", .subsystem = .frontlight, .function = "GTIOC10A", .direction = .output_pwm, .pull = .external_down, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('N', 8), .port = PortId.init(0x8, 11), .signal = "FL_WARM_PWM", .subsystem = .frontlight, .function = "GTIOC10B", .direction = .output_pwm, .pull = .external_down, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('P', 13), .port = PortId.init(0x5, 12), .signal = "CAM_SCL", .subsystem = .camera, .function = "SCL1_A*1", .direction = .bidirectional, .pull = .external_up, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('U', 15), .port = PortId.init(0x5, 11), .signal = "CAM_SDA", .subsystem = .camera, .function = "SDA1_A*1", .direction = .bidirectional, .pull = .external_up, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('R', 15), .port = PortId.init(0x4, 15), .signal = "CAM_PWR_EN", .subsystem = .camera, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('B', 13), .port = PortId.init(0x9, 8), .signal = "AUDIO_ADC_INT_N", .subsystem = .audio, .function = "GPIO_IN", .direction = .input, .pull = .none, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('B', 14), .port = PortId.init(0x9, 9), .signal = "CAM_SHUTTER_N", .subsystem = .buttons_sensors, .function = "IRQ21-DS", .direction = .input_irq_ds, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 21, .deep_standby_wake = true }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('B', 15), .port = PortId.init(0x2, 6), .signal = "FLASH_STROBE", .subsystem = .camera, .function = "GPIO_OUT", .direction = .output, .pull = .external_down, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('C', 16), .port = PortId.init(0xD, 5), .signal = "RADIO_SDIO_CLK", .subsystem = .radio_esp32, .function = "SD0CLK_C", .direction = .clock, .pull = .none, .drive = .high, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('C', 14), .port = PortId.init(0xD, 4), .signal = "RADIO_SDIO_CMD", .subsystem = .radio_esp32, .function = "SD0CMD_C", .direction = .bidirectional, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('C', 15), .port = PortId.init(0xD, 3), .signal = "RADIO_SDIO_D0", .subsystem = .radio_esp32, .function = "SD0DAT0_C", .direction = .bidirectional, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('B', 17), .port = PortId.init(0xD, 2), .signal = "RADIO_SDIO_D1", .subsystem = .radio_esp32, .function = "SD0DAT1_C", .direction = .bidirectional, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('B', 16), .port = PortId.init(0xD, 1), .signal = "RADIO_SDIO_D2", .subsystem = .radio_esp32, .function = "SD0DAT2_C", .direction = .bidirectional, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('E', 8), .port = PortId.init(0x1, 11), .signal = "RADIO_SDIO_D3", .subsystem = .radio_esp32, .function = "SD0DAT3_C", .direction = .bidirectional, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('P', 1), .port = PortId.init(0x6, 3), .signal = "RADIO_UART_TX", .subsystem = .radio_esp32, .function = "TXD0_B", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('P', 2), .port = PortId.init(0x6, 2), .signal = "RADIO_UART_RX", .subsystem = .radio_esp32, .function = "RXD0_B", .direction = .input, .pull = .none, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('N', 2), .port = PortId.init(0x6, 4), .signal = "RADIO_UART_RTS", .subsystem = .radio_esp32, .function = "CTS_RTS0_B", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('N', 1), .port = PortId.init(0x6, 5), .signal = "RADIO_UART_CTS", .subsystem = .radio_esp32, .function = "CTS0_B", .direction = .input, .pull = .none, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('F', 16), .port = PortId.init(0x7, 7), .signal = "WIFI_PWR_EN", .subsystem = .radio_esp32, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('E', 17), .port = PortId.init(0x7, 6), .signal = "RADIO_RESET_REQ_N", .subsystem = .radio_esp32, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('P', 4), .port = PortId.init(0x6, 1), .signal = "RADIO_BOOT", .subsystem = .radio_esp32, .function = "GPIO_OUT", .direction = .output, .pull = .external_up, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('G', 13), .port = PortId.init(0x7, 4), .signal = "RADIO_DATA_READY", .subsystem = .radio_esp32, .function = "IRQ26", .direction = .input_irq, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 26, .deep_standby_wake = false }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('F', 17), .port = PortId.init(0x7, 5), .signal = "RADIO_HANDSHAKE", .subsystem = .radio_esp32, .function = "GPIO_OUT", .direction = .bidirectional, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('F', 12), .port = PortId.init(0x7, 0), .signal = "AUDIO_SSI_DATA", .subsystem = .audio, .function = "SSIDATA1_B", .direction = .bidirectional, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('F', 15), .port = PortId.init(0x7, 1), .signal = "AUDIO_SSI_LRCLK", .subsystem = .audio, .function = "SSILRCK1_B", .direction = .bidirectional, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('F', 13), .port = PortId.init(0x7, 2), .signal = "AUDIO_SSI_BCLK", .subsystem = .audio, .function = "SSIBCK1_B", .direction = .bidirectional, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('D', 16), .port = PortId.init(0xB, 3), .signal = "BT_UART_TX", .subsystem = .audio, .function = "TXD5_C", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('E', 13), .port = PortId.init(0xB, 2), .signal = "BT_UART_RX", .subsystem = .audio, .function = "RXD5_C", .direction = .input, .pull = .none, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('E', 14), .port = PortId.init(0xB, 6), .signal = "BT_UART_RTS", .subsystem = .audio, .function = "CTS_RTS5_C", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('D', 15), .port = PortId.init(0xB, 5), .signal = "BT_UART_CTS", .subsystem = .audio, .function = "CTS5_C", .direction = .input, .pull = .none, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('D', 14), .port = PortId.init(0xB, 7), .signal = "BT_PWR_EN", .subsystem = .audio, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('D', 13), .port = PortId.init(0xB, 4), .signal = "BT_RESET_N", .subsystem = .audio, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('D', 17), .port = PortId.init(0xB, 1), .signal = "BT_SYS_CTRL", .subsystem = .audio, .function = "GPIO_OUT", .direction = .output, .pull = .external_down, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('E', 16), .port = PortId.init(0xB, 0), .signal = "XU_CORE_EN", .subsystem = .audio, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('M', 13), .port = PortId.init(0x7, 10), .signal = "XU_RESET_N", .subsystem = .audio, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('N', 15), .port = PortId.init(0x7, 11), .signal = "XU_CLK_SEL", .subsystem = .audio, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('P', 9), .port = PortId.init(0x0, 12), .signal = "XU_INT_N", .subsystem = .audio, .function = "IRQ15", .direction = .input_irq, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 15, .deep_standby_wake = false }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('N', 13), .port = PortId.init(0x7, 12), .signal = "AUDIO_DIG_EN", .subsystem = .audio, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('N', 5), .port = PortId.init(0x1, 7), .signal = "AUDIO_AUX_EN", .subsystem = .audio, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('A', 16), .port = PortId.init(0x9, 4), .signal = "EPD_SPH", .subsystem = .epd, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3_isolated_ioff },
    .{ .ball = Ball.init('T', 5), .port = PortId.init(0x8, 9), .signal = "AUDIO_DESK_EN", .subsystem = .audio, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('P', 8), .port = PortId.init(0x8, 12), .signal = "AUDIO_HP_RAIL_SEL", .subsystem = .audio, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('N', 3), .port = PortId.init(0x6, 6), .signal = "AUDIO_GAIN_SEL", .subsystem = .audio, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('P', 3), .port = PortId.init(0x6, 0), .signal = "AUDIO_MUTE_RELAY_N", .subsystem = .audio, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('D', 10), .port = PortId.init(0x3, 4), .signal = "AUDIO_SRC_SEL0", .subsystem = .audio, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('C', 10), .port = PortId.init(0x3, 5), .signal = "AUDIO_SRC_SEL1", .subsystem = .audio, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('P', 11), .port = PortId.init(0x0, 9), .signal = "HP_JACK_DET_35_N", .subsystem = .audio, .function = "IRQ13-DS", .direction = .input_irq, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 13, .deep_standby_wake = true }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('P', 10), .port = PortId.init(0x0, 10), .signal = "HP_JACK_DET_44_N", .subsystem = .audio, .function = "IRQ14", .direction = .input_irq, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 14, .deep_standby_wake = false }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('U', 11), .port = PortId.init(0x0, 8), .signal = "AUDIO_FAULT_N", .subsystem = .audio, .function = "IRQ12-DS", .direction = .input_irq, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 12, .deep_standby_wake = true }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('P', 16), .port = PortId.init(0x7, 9), .signal = "I2C_PWR_SCL", .subsystem = .i2c_pwr, .function = "SCL2_A*1", .direction = .bidirectional, .pull = .external_up, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('N', 12), .port = PortId.init(0x7, 8), .signal = "I2C_PWR_SDA", .subsystem = .i2c_pwr, .function = "SDA2_A*1", .direction = .bidirectional, .pull = .external_up, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('K', 13), .port = PortId.init(0x4, 10), .signal = "I2C_SENS_SCL", .subsystem = .i2c_sens, .function = "SCL0_A*1", .direction = .bidirectional, .pull = .external_up, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('R', 16), .port = PortId.init(0x4, 9), .signal = "I2C_SENS_SDA", .subsystem = .i2c_sens, .function = "SDA0_A*1", .direction = .bidirectional, .pull = .external_up, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('A', 17), .port = PortId.init(0x2, 7), .signal = "POWER_KILL_N", .subsystem = .power_2s, .function = "GPIO_OD", .direction = .output_od, .pull = .open_drain_ext_up, .drive = .open_drain, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('U', 14), .port = PortId.init(0x0, 2), .signal = "PD_INT_N", .subsystem = .power_2s, .function = "IRQ8-DS", .direction = .input_irq, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 8, .deep_standby_wake = true }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('U', 12), .port = PortId.init(0x0, 6), .signal = "WET_PORT_FAULT_N", .subsystem = .power_2s, .function = "IRQ11-DS", .direction = .input_irq, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 11, .deep_standby_wake = true }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('M', 14), .port = PortId.init(0x4, 11), .signal = "PD_PWR_GOOD", .subsystem = .power_2s, .function = "GPIO_IN", .direction = .input, .pull = .none, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('T', 11), .port = PortId.init(0x0, 4), .signal = "CHG_INT_N", .subsystem = .power_2s, .function = "IRQ9-DS", .direction = .input_irq, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 9, .deep_standby_wake = true }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('M', 15), .port = PortId.init(0x4, 8), .signal = "VBUS_DET", .subsystem = .usb_c_pd_wetport, .function = "USBHS_VBUS", .direction = .input, .pull = .none, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('P', 14), .port = PortId.init(0x4, 13), .signal = "CHG_STAT", .subsystem = .power_2s, .function = "GPIO_IN", .direction = .input, .pull = .external_up, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('R', 11), .port = PortId.init(0x0, 5), .signal = "GAUGE_ALERT_N", .subsystem = .power_2s, .function = "IRQ10-DS", .direction = .input_irq, .pull = .open_drain_ext_up, .drive = .input_hi_z, .irq = .{ .channel = 10, .deep_standby_wake = true }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('R', 8), .port = PortId.init(0x5, 1), .signal = "PERIPH_5V_EN", .subsystem = .power_2s, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('E', 15), .port = PortId.init(0xD, 7), .signal = "USB_HUB_RESET_N", .subsystem = .usb, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('C', 17), .port = PortId.init(0xD, 6), .signal = "USBHS_OVRCURA", .subsystem = .usb, .function = "USBHS_OVRCURA", .direction = .input, .pull = .none, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('B', 6), .port = PortId.init(0x3, 3), .signal = "POWER_BUTTON_N", .subsystem = .buttons_sensors, .function = "IRQ29-DS", .direction = .input_irq_ds, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 29, .deep_standby_wake = true }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('A', 12), .port = PortId.init(0x3, 9), .signal = "PAGE_PREV_N", .subsystem = .buttons_sensors, .function = "IRQ25-DS", .direction = .input_irq_ds, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 25, .deep_standby_wake = true }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('E', 10), .port = PortId.init(0x3, 10), .signal = "PAGE_NEXT_N", .subsystem = .buttons_sensors, .function = "IRQ24-DS", .direction = .input_irq_ds, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 24, .deep_standby_wake = true }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('B', 12), .port = PortId.init(0x3, 11), .signal = "VOL_DOWN_N", .subsystem = .buttons_sensors, .function = "IRQ23-DS", .direction = .input_irq_ds, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 23, .deep_standby_wake = true }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('C', 11), .port = PortId.init(0x3, 7), .signal = "VOL_UP_N", .subsystem = .buttons_sensors, .function = "IRQ27-DS", .direction = .input_irq_ds, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 27, .deep_standby_wake = true }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('M', 12), .port = PortId.init(0x4, 12), .signal = "COVER_INT_N", .subsystem = .buttons_sensors, .function = "IRQ20-DS", .direction = .input_irq_ds, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 20, .deep_standby_wake = true }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('D', 11), .port = PortId.init(0x3, 6), .signal = "SENS_INT1", .subsystem = .buttons_sensors, .function = "IRQ28-DS", .direction = .input_irq_ds, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 28, .deep_standby_wake = true }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('N', 10), .port = PortId.init(0x0, 11), .signal = "ALS_INT_N", .subsystem = .buttons_sensors, .function = "IRQ16", .direction = .input_irq, .pull = .external_up, .drive = .input_hi_z, .irq = .{ .channel = 16, .deep_standby_wake = false }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('C', 5), .port = PortId.init(0x2, 0), .signal = "MCU_NMI", .subsystem = .clocks_debug, .function = "NMI", .direction = .input, .pull = .external_up, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('U', 16), .port = PortId.init(0x8, 14), .signal = "EPD_LEH", .subsystem = .epd, .function = "GTIOC8B", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3_isolated_ioff },
    .{ .ball = Ball.init('T', 16), .port = PortId.init(0x8, 15), .signal = "EPD_CKV", .subsystem = .epd, .function = "GTIOC8A", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3_isolated_ioff },
    .{ .ball = Ball.init('C', 9), .port = PortId.init(0x3, 8), .signal = "CHG_CE_N", .subsystem = .power_2s, .function = "GPIO_OUT", .direction = .output, .pull = .none, .drive = .medium, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('C', 13), .port = PortId.init(0x3, 12), .signal = "PD_B_INT_N", .subsystem = .power_2s, .function = "IRQ22-DS", .direction = .input_irq, .pull = .tbd_pin_config, .drive = .input_hi_z, .irq = .{ .channel = 22, .deep_standby_wake = true }, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('D', 8), .port = PortId.init(0x1, 8), .signal = "AUDIO_THERM_ALERT_N", .subsystem = .audio, .function = "GPIO_IN", .direction = .input, .pull = .open_drain_ext_up, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('D', 7), .port = PortId.init(0x1, 9), .signal = "SPARE_P109", .subsystem = .spare, .function = "GPIO_SPARE", .direction = .spare, .pull = .none, .drive = .disabled, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('C', 8), .port = PortId.init(0x1, 10), .signal = "SPARE_P110", .subsystem = .spare, .function = "GPIO_SPARE", .direction = .spare, .pull = .none, .drive = .disabled, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('G', 4), .port = PortId.init(0xA, 7), .signal = "SPARE_PA07", .subsystem = .spare, .function = "GPIO_SPARE", .direction = .spare, .pull = .none, .drive = .disabled, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('R', 12), .port = PortId.init(0x0, 3), .signal = "JACK35_MOIST_ADC", .subsystem = .audio, .function = "AN003", .direction = .input, .pull = .none, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('T', 12), .port = PortId.init(0x0, 7), .signal = "JACK44_MOIST_ADC", .subsystem = .audio, .function = "AN007", .direction = .input, .pull = .none, .drive = .input_hi_z, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('N', 9), .port = PortId.init(0x0, 13), .signal = "SPARE_P013", .subsystem = .spare, .function = "ANALOG/SPARE", .direction = .spare, .pull = .none, .drive = .disabled, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('T', 8), .port = PortId.init(0x0, 14), .signal = "SPARE_P014", .subsystem = .spare, .function = "ANALOG/SPARE", .direction = .spare, .pull = .none, .drive = .disabled, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
    .{ .ball = Ball.init('U', 8), .port = PortId.init(0x0, 15), .signal = "SPARE_P015", .subsystem = .spare, .function = "ANALOG/SPARE", .direction = .spare, .pull = .none, .drive = .disabled, .irq = null, .io_domain = .v3v3_mcu, .external_domain = .v3v3 },
};

pub fn findBySignal(signal: []const u8) ?PinMuxEntry {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.signal, signal)) return entry;
    }
    return null;
}

pub fn findByPort(port: PortId) ?PinMuxEntry {
    for (entries) |entry| {
        if (entry.port.eql(port)) return entry;
    }
    return null;
}

pub fn findByBall(ball: Ball) ?PinMuxEntry {
    for (entries) |entry| {
        if (entry.ball.eql(ball)) return entry;
    }
    return null;
}

pub fn findByIrq(channel: u8) ?PinMuxEntry {
    for (entries) |entry| {
        if (entry.irq) |irq| {
            if (irq.channel == channel) return entry;
        }
    }
    return null;
}

pub fn countBySubsystem(subsystem: Subsystem) usize {
    var n: usize = 0;
    for (entries) |entry| {
        if (entry.subsystem == subsystem) n += 1;
    }
    return n;
}

pub fn countActiveIrqs() usize {
    var n: usize = 0;
    for (entries) |entry| {
        if (entry.irq != null) n += 1;
    }
    return n;
}

test "pinmux has exact 199 port balls and 25 active IRQs" {
    try std.testing.expectEqual(@as(usize, mcu.port_balls), entries.len);
    try std.testing.expectEqual(@as(usize, 25), countActiveIrqs());
    try std.testing.expectEqual(@as(usize, 22), countBySubsystem(.epd));
    try std.testing.expectEqual(@as(usize, 31), countBySubsystem(.audio));
    try std.testing.expectEqual(@as(usize, 39), countBySubsystem(.sdram));
    try std.testing.expectEqual(@as(usize, 12), countBySubsystem(.nor));
    try std.testing.expectEqual(@as(usize, 19), countBySubsystem(.spare));
}
