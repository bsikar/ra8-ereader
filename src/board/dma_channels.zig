//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Static zero-conflict RA8P1 DMAC0 (8 hardware channels, `0x4000_A000`) and
//! DTC0 (96 vector table slots, `0x4000_AC00`) channel assignment table covering
//! EPD, SSI1 audio, OSPI0 NOR, SDHI0 Wi-Fi, SDHI1 microSD, VIN0 Camera, SPI/blit,
//! RIIC0/1/2 I2C, SCI0/SCI5 UARTs, and GPT10 frontlight PWM.
//!
//! Enforces strict compile-time zero-conflict channel/slot/priority invariants
//! and dual-core CPU0 (M85) vs CPU1 (M33) ownership isolation.

const std = @import("std");
const hal_mmio = @import("hal_mmio.zig");

pub const dmac0_base_addr: usize = 0x4000_A000;
pub const dmac_channel_stride: usize = 0x40;
pub const dmac_channel_count: u8 = 8;

pub const dtc0_base_addr: usize = 0x4000_AC00;
pub const dtc_vector_slots: u16 = 96;

pub const CoreOwner = enum(u8) {
    cpu0_m85,
    cpu1_m33,
};

pub const Direction = enum(u8) {
    memory_to_periph,
    periph_to_memory,
    bidirectional,
    memory_to_memory,
};

pub const TransferWidth = enum(u8) {
    byte = 1,
    halfword = 2,
    word = 4,
};

pub const DmacAssignment = struct {
    channel: u8,
    priority: u8,
    name: []const u8,
    subsystem: []const u8,
    owner: CoreOwner,
    direction: Direction,
    width: TransferWidth,
    /// Target peripheral MMIO register address (0 for memory-to-memory / multi-target).
    periph_reg_addr: usize,

    pub fn channelRegBase(self: DmacAssignment) usize {
        return dmac0_base_addr + @as(usize, self.channel) * dmac_channel_stride;
    }
};

pub const DtcAssignment = struct {
    vector_slot: u16,
    name: []const u8,
    subsystem: []const u8,
    owner: CoreOwner,
    direction: Direction,
    width: TransferWidth,
    periph_reg_addr: usize,
};

/// Canonical 8-channel RA8P1 DMAC0 static table (channels 0..7, strictly unique).
/// CPU1 (M33) exclusively owns channels 1 & 2 for zero-jitter real-time SSI1 audio.
pub const dmac_channels: [8]DmacAssignment = .{
    .{
        .channel = 0,
        .priority = 0,
        .name = "EPD_PORT9_STROBE",
        .subsystem = "epd",
        .owner = .cpu0_m85,
        .direction = .memory_to_periph,
        .width = .word,
        .periph_reg_addr = hal_mmio.port_io.port9_pcntr3_addr,
    },
    .{
        .channel = 1,
        .priority = 1,
        .name = "AUDIO_SSI1_TX",
        .subsystem = "audio",
        .owner = .cpu1_m33,
        .direction = .memory_to_periph,
        .width = .word,
        .periph_reg_addr = 0x4025_D118, // SSIE1 SSIFTDR
    },
    .{
        .channel = 2,
        .priority = 2,
        .name = "AUDIO_SSI1_RX",
        .subsystem = "audio",
        .owner = .cpu1_m33,
        .direction = .periph_to_memory,
        .width = .word,
        .periph_reg_addr = 0x4025_D11C, // SSIE1 SSIFRDR
    },
    .{
        .channel = 3,
        .priority = 3,
        .name = "OSPI0_NOR_BURST",
        .subsystem = "nor",
        .owner = .cpu0_m85,
        .direction = .bidirectional,
        .width = .word,
        .periph_reg_addr = hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cdbuf0,
    },
    .{
        .channel = 4,
        .priority = 4,
        .name = "SDHI0_ESP32_SDIO",
        .subsystem = "radio_esp32",
        .owner = .cpu0_m85,
        .direction = .bidirectional,
        .width = .word,
        .periph_reg_addr = 0x4033_2030, // SDHI0 SD_BUF0
    },
    .{
        .channel = 5,
        .priority = 5,
        .name = "SDHI1_MICROSD",
        .subsystem = "microsd",
        .owner = .cpu0_m85,
        .direction = .bidirectional,
        .width = .word,
        .periph_reg_addr = 0x4033_2430, // SDHI1 SD_BUF0
    },
    .{
        .channel = 6,
        .priority = 6,
        .name = "VIN0_CAMERA_IMX708",
        .subsystem = "camera",
        .owner = .cpu0_m85,
        .direction = .periph_to_memory,
        .width = .word,
        .periph_reg_addr = 0x4034_7000, // MIPI CSI-2 / VIN0 base
    },
    .{
        .channel = 7,
        .priority = 7,
        .name = "SPI_MEM_BLIT",
        .subsystem = "spi_mem",
        .owner = .cpu0_m85,
        .direction = .memory_to_memory,
        .width = .word,
        .periph_reg_addr = 0,
    },
};

/// Canonical DTC0 static vector slots for low-rate serial & control peripherals (I2C, UART, PWM).
pub const dtc_slots: [11]DtcAssignment = .{
    .{ .vector_slot = 10, .name = "RIIC0_SENS_TX", .subsystem = "i2c_sens", .owner = .cpu0_m85, .direction = .memory_to_periph, .width = .byte, .periph_reg_addr = hal_mmio.riic.base_addr + hal_mmio.riic.off_icdrt },
    .{ .vector_slot = 11, .name = "RIIC0_SENS_RX", .subsystem = "i2c_sens", .owner = .cpu0_m85, .direction = .periph_to_memory, .width = .byte, .periph_reg_addr = hal_mmio.riic.base_addr + hal_mmio.riic.off_icdrr },
    .{ .vector_slot = 12, .name = "RIIC1_CAM_TX", .subsystem = "camera", .owner = .cpu0_m85, .direction = .memory_to_periph, .width = .byte, .periph_reg_addr = hal_mmio.riic.base_addr + hal_mmio.riic.channel_stride + hal_mmio.riic.off_icdrt },
    .{ .vector_slot = 13, .name = "RIIC1_CAM_RX", .subsystem = "camera", .owner = .cpu0_m85, .direction = .periph_to_memory, .width = .byte, .periph_reg_addr = hal_mmio.riic.base_addr + hal_mmio.riic.channel_stride + hal_mmio.riic.off_icdrr },
    .{ .vector_slot = 14, .name = "RIIC2_PWR_TX", .subsystem = "i2c_pwr", .owner = .cpu0_m85, .direction = .memory_to_periph, .width = .byte, .periph_reg_addr = hal_mmio.riic.base_addr + 2 * hal_mmio.riic.channel_stride + hal_mmio.riic.off_icdrt },
    .{ .vector_slot = 15, .name = "RIIC2_PWR_RX", .subsystem = "i2c_pwr", .owner = .cpu0_m85, .direction = .periph_to_memory, .width = .byte, .periph_reg_addr = hal_mmio.riic.base_addr + 2 * hal_mmio.riic.channel_stride + hal_mmio.riic.off_icdrr },
    .{ .vector_slot = 20, .name = "SCI0_ESP32_TX", .subsystem = "radio_esp32", .owner = .cpu0_m85, .direction = .memory_to_periph, .width = .byte, .periph_reg_addr = hal_mmio.sci.base_addr + hal_mmio.sci.off_tdr },
    .{ .vector_slot = 21, .name = "SCI0_ESP32_RX", .subsystem = "radio_esp32", .owner = .cpu0_m85, .direction = .periph_to_memory, .width = .byte, .periph_reg_addr = hal_mmio.sci.base_addr + hal_mmio.sci.off_rdr },
    .{ .vector_slot = 22, .name = "SCI5_BT_TX", .subsystem = "audio", .owner = .cpu0_m85, .direction = .memory_to_periph, .width = .byte, .periph_reg_addr = hal_mmio.sci.base_addr + 5 * hal_mmio.sci.channel_stride + hal_mmio.sci.off_tdr },
    .{ .vector_slot = 23, .name = "SCI5_BT_RX", .subsystem = "audio", .owner = .cpu0_m85, .direction = .periph_to_memory, .width = .byte, .periph_reg_addr = hal_mmio.sci.base_addr + 5 * hal_mmio.sci.channel_stride + hal_mmio.sci.off_rdr },
    .{ .vector_slot = 30, .name = "GPT10_FRONTLIGHT_RAMP", .subsystem = "frontlight", .owner = .cpu0_m85, .direction = .memory_to_periph, .width = .word, .periph_reg_addr = hal_mmio.timers.gpt_base_addr + 10 * hal_mmio.timers.gpt_stride + hal_mmio.timers.off_gtccra },
};

pub const DmaError = error{
    DmacChannelOutOfRange,
    DuplicateDmacChannel,
    DuplicateDmacPriority,
    DuplicateAssignmentName,
    UnalignedPeripheralAddress,
    DtcSlotOutOfRange,
    DuplicateDtcSlot,
};

pub fn validateDmac(list: []const DmacAssignment) DmaError!void {
    var seen_ch: [dmac_channel_count]bool = @splat(false);
    var seen_prio: [dmac_channel_count]bool = @splat(false);
    for (list, 0..) |entry, i| {
        if (entry.channel >= dmac_channel_count) return error.DmacChannelOutOfRange;
        if (entry.priority >= dmac_channel_count) return error.DuplicateDmacPriority;
        if (seen_ch[entry.channel]) return error.DuplicateDmacChannel;
        if (seen_prio[entry.priority]) return error.DuplicateDmacPriority;
        seen_ch[entry.channel] = true;
        seen_prio[entry.priority] = true;

        const align_bytes: usize = @backingInt(entry.width);
        if (entry.periph_reg_addr != 0 and (entry.periph_reg_addr % align_bytes) != 0) {
            return error.UnalignedPeripheralAddress;
        }
        for (list[i + 1 ..]) |other| {
            if (std.mem.eql(u8, entry.name, other.name)) return error.DuplicateAssignmentName;
        }
    }
}

pub fn validateDtc(list: []const DtcAssignment) DmaError!void {
    var seen_slot: [dtc_vector_slots]bool = @splat(false);
    for (list, 0..) |entry, i| {
        if (entry.vector_slot >= dtc_vector_slots) return error.DtcSlotOutOfRange;
        if (seen_slot[entry.vector_slot]) return error.DuplicateDtcSlot;
        seen_slot[entry.vector_slot] = true;

        const align_bytes: usize = @backingInt(entry.width);
        if (entry.periph_reg_addr != 0 and (entry.periph_reg_addr % align_bytes) != 0) {
            return error.UnalignedPeripheralAddress;
        }
        for (list[i + 1 ..]) |other| {
            if (std.mem.eql(u8, entry.name, other.name)) return error.DuplicateAssignmentName;
        }
    }
}

pub fn findDmacByName(name: []const u8) ?DmacAssignment {
    for (dmac_channels) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

pub fn findDtcByName(name: []const u8) ?DtcAssignment {
    for (dtc_slots) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

pub fn countDmacByOwner(owner: CoreOwner) usize {
    var n: usize = 0;
    for (dmac_channels) |entry| {
        if (entry.owner == owner) n += 1;
    }
    return n;
}

pub fn validateAll() DmaError!void {
    try validateDmac(&dmac_channels);
    try validateDtc(&dtc_slots);
}

comptime {
    validateAll() catch |err| @compileError("dma_channels invariant failed: " ++ @errorName(err));
}

test "static DMAC0 and DTC0 tables have zero conflicts and clean M85/M33 ownership split" {
    try validateAll();
    try std.testing.expectEqual(@as(usize, 6), countDmacByOwner(.cpu0_m85));
    try std.testing.expectEqual(@as(usize, 2), countDmacByOwner(.cpu1_m33));

    const epd = findDmacByName("EPD_PORT9_STROBE") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), epd.channel);
    try std.testing.expectEqual(hal_mmio.port_io.port9_pcntr3_addr, epd.periph_reg_addr);
    try std.testing.expectEqual(@as(usize, 0x4000_A000), epd.channelRegBase());

    const ssi_tx = findDmacByName("AUDIO_SSI1_TX") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(CoreOwner.cpu1_m33, ssi_tx.owner);
    try std.testing.expectEqual(@as(usize, 0x4000_A040), ssi_tx.channelRegBase());

    const pwr_i2c_tx = findDtcByName("RIIC2_PWR_TX") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0x4025_E212), pwr_i2c_tx.periph_reg_addr);
}

test "negative DMAC and DTC validators reject duplicate channels, OOB slots, and misaligned regs" {
    const dup_ch = [_]DmacAssignment{ dmac_channels[0], .{
        .channel = 0,
        .priority = 1,
        .name = "CONFLICT",
        .subsystem = "test",
        .owner = .cpu0_m85,
        .direction = .memory_to_periph,
        .width = .word,
        .periph_reg_addr = 0x4000_0000,
    } };
    try std.testing.expectError(error.DuplicateDmacChannel, validateDmac(&dup_ch));

    var oob_ch = dmac_channels[0];
    oob_ch.channel = 8;
    try std.testing.expectError(error.DmacChannelOutOfRange, validateDmac(&.{oob_ch}));

    var bad_align = dmac_channels[0];
    bad_align.periph_reg_addr = 0x4040_012A;
    try std.testing.expectError(error.UnalignedPeripheralAddress, validateDmac(&.{bad_align}));

    const dup_dtc = [_]DtcAssignment{ dtc_slots[0], .{
        .vector_slot = dtc_slots[0].vector_slot,
        .name = "DTC_DUP",
        .subsystem = "test",
        .owner = .cpu0_m85,
        .direction = .memory_to_periph,
        .width = .byte,
        .periph_reg_addr = 0x4025_E012,
    } };
    try std.testing.expectError(error.DuplicateDtcSlot, validateDtc(&dup_dtc));

    var oob_dtc = dtc_slots[0];
    oob_dtc.vector_slot = 96;
    try std.testing.expectError(error.DtcSlotOutOfRange, validateDtc(&.{oob_dtc}));
}
