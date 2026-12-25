//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! RA8P1 on-chip and ereader external memory map:
//! - 64 MiB 16-bit External SDRAM (`ISSI IS42S16320F-6BLI`, U100) on `SDCS` (`0x6800_0000`)
//! - 64 MiB Octal SPI NOR Flash (`ISSI IS25LX512M-JHLE`, U101) on `OM_0_CS1` (`0x9000_0000`)
//! - Reconciled RA8P1 CPU0 (Cortex-M85) & CPU1 (Cortex-M33) MRAM, SRAM, TCM, and cache geometry.

const std = @import("std");
const mcu = @import("mcu.zig");

pub const Access = enum(u8) { rx, rw, rwx, r };

pub const RegionKind = enum(u8) {
    internal_tcm,
    internal_mram,
    internal_sram,
    internal_noinit,
    internal_option_memory,
    external_sdram,
    external_octal_nor,
    non_secure_alias,
};

pub const Region = struct {
    name: []const u8,
    base: u32,
    size: u32,
    access: Access,
    kind: RegionKind,
    is_alias: bool = false,

    pub fn endExclusive(self: Region) u64 {
        return @as(u64, self.base) + @as(u64, self.size);
    }

    pub fn contains(self: Region, addr: u32) bool {
        const a: u64 = addr;
        return a >= self.base and a < self.endExclusive();
    }

    pub fn containsRange(self: Region, addr: u32, len: u32) bool {
        if (len == 0) return self.contains(addr);
        const start: u64 = addr;
        const end: u64 = start + @as(u64, len);
        return start >= self.base and end <= self.endExclusive();
    }

    pub fn overlaps(a: Region, b: Region) bool {
        return @as(u64, a.base) < b.endExclusive() and @as(u64, b.base) < a.endExclusive();
    }
};

pub const sdram = struct {
    pub const part_number: []const u8 = "IS42S16320F-6BLI";
    pub const designator: []const u8 = "U100";
    pub const base: u32 = 0x6800_0000;
    pub const size_bytes: u32 = 64 * 1024 * 1024;
    pub const data_width_bits: u8 = 16;
    pub const address_bits: u8 = 13;
    pub const bank_address_bits: u8 = 2;
    pub const byte_mask_count: u8 = 2;
    pub const cs_port: mcu.PortId = mcu.PortId.init(0x8, 13); // P813 / B1
    pub const min_vcc_mv: u16 = 3000;

    pub const region: Region = .{
        .name = "SDRAM_IS42S16320F",
        .base = base,
        .size = size_bytes,
        .access = .rwx,
        .kind = .external_sdram,
    };
};

pub const octal_nor = struct {
    pub const part_number: []const u8 = "IS25LX512M-JHLE";
    pub const designator: []const u8 = "U101";
    pub const base: u32 = 0x9000_0000; // OSPI0 CS1 (`OM_0_CS1` P104/M6)
    pub const size_bytes: u32 = 64 * 1024 * 1024;
    pub const ospi_channel: u8 = 0;
    pub const ospi_chip_select: u8 = 1;
    pub const io_width_bits: u8 = 8;
    pub const has_dqs: bool = true;
    pub const series_damping_ohm: u8 = 30;
    pub const cs_port: mcu.PortId = mcu.PortId.init(0x1, 4); // P104 / M6
    pub const sclk_port: mcu.PortId = mcu.PortId.init(0x8, 8); // P808 / U5
    pub const dqs_port: mcu.PortId = mcu.PortId.init(0x8, 1); // P801 / P6
    pub const ecc_irq_port: mcu.PortId = mcu.PortId.init(0x1, 5); // P105 / N7

    pub const region: Region = .{
        .name = "OSPI0_CS1_NOR_IS25LX512M",
        .base = base,
        .size = size_bytes,
        .access = .rx,
        .kind = .external_octal_nor,
    };
};

pub const on_chip = struct {
    pub const m85_itcm_floor_bytes: u32 = 64 * 1024;
    pub const m85_itcm_ecc_cap_bytes: u32 = 128 * 1024;
    pub const m85_dtcm_floor_bytes: u32 = 64 * 1024;
    pub const m85_dtcm_ecc_cap_bytes: u32 = 128 * 1024;
    pub const m85_icache_bytes: u32 = 16 * 1024;
    pub const m85_dcache_bytes: u32 = 16 * 1024;
    pub const m33_ctcm_bytes: u32 = 64 * 1024;
    pub const m33_stcm_bytes: u32 = 64 * 1024;
    pub const m33_ccache_bytes: u32 = 16 * 1024;
    pub const m33_scache_bytes: u32 = 16 * 1024;

    pub const itcm: Region = .{ .name = "ITCM", .base = 0x0000_0000, .size = m85_itcm_floor_bytes, .access = .rwx, .kind = .internal_tcm };
    pub const mram_cpu0: Region = .{ .name = "MRAM_CPU0", .base = 0x0200_0000, .size = 768 * 1024, .access = .rx, .kind = .internal_mram };
    pub const mram_cpu1: Region = .{ .name = "MRAM_CPU1", .base = 0x020C_0000, .size = 256 * 1024, .access = .rx, .kind = .internal_mram };
    pub const ofs_cfg: Region = .{ .name = "OFS_CFG", .base = 0x02C9_F000, .size = 2 * 1024, .access = .r, .kind = .internal_option_memory };
    pub const ofs_otp: Region = .{ .name = "OFS_OTP", .base = 0x02E0_7000, .size = 68 * 1024, .access = .r, .kind = .internal_option_memory };
    pub const dtcm: Region = .{ .name = "DTCM", .base = 0x2000_0000, .size = m85_dtcm_floor_bytes, .access = .rwx, .kind = .internal_tcm };
    pub const sram_cpu0: Region = .{ .name = "SRAM_CPU0", .base = 0x2200_0000, .size = (1024 * 1024) - 256, .access = .rwx, .kind = .internal_sram };
    pub const noinit_crashlog: Region = .{ .name = "NOINIT_CRASHLOG", .base = 0x220F_FF00, .size = 256, .access = .rw, .kind = .internal_noinit };
    pub const sram_cpu1: Region = .{ .name = "SRAM_CPU1", .base = 0x2219_0000, .size = 64 * 1024, .access = .rwx, .kind = .internal_sram };
    pub const ns_mram_alias: Region = .{ .name = "NS_MRAM_ALIAS", .base = 0x1208_0000, .size = 512 * 1024, .access = .rx, .kind = .non_secure_alias, .is_alias = true };
    pub const ns_sram_alias: Region = .{ .name = "NS_SRAM_ALIAS", .base = 0x3210_0000, .size = 640 * 1024, .access = .rwx, .kind = .non_secure_alias, .is_alias = true };
};

pub const physical_regions: [11]Region = .{
    on_chip.itcm,
    on_chip.mram_cpu0,
    on_chip.mram_cpu1,
    on_chip.ofs_cfg,
    on_chip.ofs_otp,
    on_chip.dtcm,
    on_chip.sram_cpu0,
    on_chip.noinit_crashlog,
    on_chip.sram_cpu1,
    sdram.region,
    octal_nor.region,
};

pub fn findPhysicalRegion(addr: u32) ?Region {
    for (physical_regions) |reg| {
        if (reg.contains(addr)) return reg;
    }
    return null;
}

test "physical memory map is strictly ordered, non-overlapping, and hosts 64 MiB SDRAM + 64 MiB NOR" {
    for (physical_regions, 0..) |reg, i| {
        try std.testing.expect(reg.size > 0);
        try std.testing.expect(!reg.is_alias);
        if (i + 1 < physical_regions.len) {
            try std.testing.expect(reg.endExclusive() <= physical_regions[i + 1].base);
        }
    }
    try std.testing.expectEqual(@as(u32, 0x6800_0000), sdram.region.base);
    try std.testing.expectEqual(@as(u32, 64 * 1024 * 1024), sdram.region.size);
    try std.testing.expectEqual(@as(u32, 0x9000_0000), octal_nor.region.base);
    try std.testing.expectEqual(@as(u32, 64 * 1024 * 1024), octal_nor.region.size);
    const sdram_reg = findPhysicalRegion(0x6800_1234) orelse return error.TestUnexpectedResult;
    const nor_reg = findPhysicalRegion(0x93FF_FFFF) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("SDRAM_IS42S16320F", sdram_reg.name);
    try std.testing.expectEqualStrings("OSPI0_CS1_NOR_IS25LX512M", nor_reg.name);
    try std.testing.expectEqual(@as(?Region, null), findPhysicalRegion(0x9400_0000));
}
