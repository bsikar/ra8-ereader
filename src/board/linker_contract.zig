//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Dual-core Flash/MRAM, ITCM, DTCM, SRAM, 64 MiB SDRAM (`IS42S16320F-6BLI`),
//! and 64 MiB Octal SPI NOR (`IS25LX512M-JHLE`) partition contract for `ra8-ereader`.
//!
//! Enforces compile-time non-overlap, alignment, parent-window containment,
//! A/B slot symmetry, EPD framebuffer capacity, and IPC mailbox agreement.

const std = @import("std");
const memory_map = @import("memory_map.zig");
const ipc_layout = @import("ipc_layout.zig");
const power = @import("power.zig");

pub const MemorySpace = enum(u8) {
    itcm,
    dtcm,
    mram,
    sram,
    sdram,
    octal_nor,
};

pub const Owner = enum(u8) {
    bootloader,
    cpu0_m85,
    cpu1_m33,
    shared_ipc,
    fwapp_sandbox,
    shared_storage,
};

pub const Partition = struct {
    name: []const u8,
    space: MemorySpace,
    owner: Owner,
    base: u32,
    size: u32,
    min_align: u32,
    access: memory_map.Access,

    pub fn endExclusive(self: Partition) u64 {
        return @as(u64, self.base) + @as(u64, self.size);
    }

    pub fn overlaps(a: Partition, b: Partition) bool {
        return @as(u64, a.base) < b.endExclusive() and @as(u64, b.base) < a.endExclusive();
    }

    pub fn contains(self: Partition, addr: u32) bool {
        const a: u64 = addr;
        return a >= self.base and a < self.endExclusive();
    }
};

/// Erase/page alignment constants for RA8P1 MRAM and IS25LX512M Octal NOR.
pub const mram_align_bytes: u32 = 4 * 1024;
pub const nor_sector_bytes: u32 = 4 * 1024;
pub const nor_block_bytes: u32 = 64 * 1024;
pub const dma_align_bytes: u32 = 32;
pub const epd_fb_align_bytes: u32 = 1024 * 1024;

/// On-chip TCM partitions (Cortex-M85 64 KiB floor; 128 KiB ECC cap).
pub const itcm_fast_isr: Partition = .{
    .name = "ITCM_FAST_ISR",
    .space = .itcm,
    .owner = .cpu0_m85,
    .base = 0x0000_0000,
    .size = 64 * 1024,
    .min_align = 4 * 1024,
    .access = .rwx,
};

pub const dtcm_stack_hot: Partition = .{
    .name = "DTCM_STACK_HOT",
    .space = .dtcm,
    .owner = .cpu0_m85,
    .base = 0x2000_0000,
    .size = 64 * 1024,
    .min_align = 4 * 1024,
    .access = .rwx,
};

/// On-chip MRAM partitions (1 MiB total: Bootloader + A/B M85 slots + M33 DSP slot).
pub const mram_bootloader: Partition = .{
    .name = "MRAM_BOOTLOADER",
    .space = .mram,
    .owner = .bootloader,
    .base = 0x0200_0000,
    .size = 64 * 1024,
    .min_align = mram_align_bytes,
    .access = .rx,
};

pub const mram_app_slot_a: Partition = .{
    .name = "MRAM_APP_SLOT_A",
    .space = .mram,
    .owner = .cpu0_m85,
    .base = 0x0201_0000,
    .size = 352 * 1024,
    .min_align = mram_align_bytes,
    .access = .rx,
};

pub const mram_app_slot_b: Partition = .{
    .name = "MRAM_APP_SLOT_B",
    .space = .mram,
    .owner = .cpu0_m85,
    .base = 0x0206_8000,
    .size = 352 * 1024,
    .min_align = mram_align_bytes,
    .access = .rx,
};

pub const mram_cpu1_audio_dsp: Partition = .{
    .name = "MRAM_CPU1_AUDIO_DSP",
    .space = .mram,
    .owner = .cpu1_m33,
    .base = 0x020C_0000,
    .size = 256 * 1024,
    .min_align = mram_align_bytes,
    .access = .rx,
};

/// On-chip SRAM partitions (CPU0 OS, crashlog, .fwapp MPU sandbox, shared IPC, CPU1 audio).
pub const sram_cpu0_os: Partition = .{
    .name = "SRAM_CPU0_OS",
    .space = .sram,
    .owner = .cpu0_m85,
    .base = 0x2200_0000,
    .size = (1024 * 1024) - 256,
    .min_align = dma_align_bytes,
    .access = .rwx,
};

pub const sram_noinit_crashlog: Partition = .{
    .name = "SRAM_NOINIT_CRASHLOG",
    .space = .sram,
    .owner = .cpu0_m85,
    .base = 0x220F_FF00,
    .size = 256,
    .min_align = dma_align_bytes,
    .access = .rw,
};

pub const sram_fwapp_sandbox: Partition = .{
    .name = "SRAM_FWAPP_SANDBOX",
    .space = .sram,
    .owner = .fwapp_sandbox,
    .base = 0x2210_0000,
    .size = 512 * 1024,
    .min_align = ipc_layout.pmsav8_granularity_bytes,
    .access = .rwx,
};

pub const sram_ipc_mailbox: Partition = .{
    .name = "SRAM_IPC_MAILBOX",
    .space = .sram,
    .owner = .shared_ipc,
    .base = ipc_layout.region_base,
    .size = ipc_layout.region_size,
    .min_align = ipc_layout.pmsav8_granularity_bytes,
    .access = .rw,
};

pub const sram_cpu1_audio: Partition = .{
    .name = "SRAM_CPU1_AUDIO",
    .space = .sram,
    .owner = .cpu1_m33,
    .base = 0x2219_0000,
    .size = 64 * 1024,
    .min_align = dma_align_bytes,
    .access = .rwx,
};

/// External 64 MiB SDRAM (`IS42S16320F-6BLI`, `0x6800_0000..0x6C00_0000`) partitions.
pub const sdram_epd_fb_front: Partition = .{
    .name = "SDRAM_EPD_FB_FRONT",
    .space = .sdram,
    .owner = .cpu0_m85,
    .base = 0x6800_0000,
    .size = 1 * 1024 * 1024,
    .min_align = epd_fb_align_bytes,
    .access = .rw,
};

pub const sdram_epd_fb_back: Partition = .{
    .name = "SDRAM_EPD_FB_BACK",
    .space = .sdram,
    .owner = .cpu0_m85,
    .base = 0x6810_0000,
    .size = 1 * 1024 * 1024,
    .min_align = epd_fb_align_bytes,
    .access = .rw,
};

pub const sdram_epd_fb_prev: Partition = .{
    .name = "SDRAM_EPD_FB_PREV",
    .space = .sdram,
    .owner = .cpu0_m85,
    .base = 0x6820_0000,
    .size = 1 * 1024 * 1024,
    .min_align = epd_fb_align_bytes,
    .access = .rw,
};

pub const sdram_audio_dma_rings: Partition = .{
    .name = "SDRAM_AUDIO_DMA_RINGS",
    .space = .sdram,
    .owner = .cpu1_m33,
    .base = 0x6830_0000,
    .size = 1 * 1024 * 1024,
    .min_align = dma_align_bytes,
    .access = .rw,
};

pub const sdram_camera_capture: Partition = .{
    .name = "SDRAM_CAMERA_CAPTURE",
    .space = .sdram,
    .owner = .cpu0_m85,
    .base = 0x6840_0000,
    .size = 16 * 1024 * 1024,
    .min_align = dma_align_bytes,
    .access = .rw,
};

pub const sdram_fwapp_arena: Partition = .{
    .name = "SDRAM_FWAPP_ARENA",
    .space = .sdram,
    .owner = .fwapp_sandbox,
    .base = 0x6940_0000,
    .size = 8 * 1024 * 1024,
    .min_align = ipc_layout.pmsav8_granularity_bytes,
    .access = .rw,
};

pub const sdram_app_assets_cache: Partition = .{
    .name = "SDRAM_APP_ASSETS_CACHE",
    .space = .sdram,
    .owner = .cpu0_m85,
    .base = 0x69C0_0000,
    .size = 36 * 1024 * 1024,
    .min_align = dma_align_bytes,
    .access = .rw,
};

/// External 64 MiB Octal SPI NOR (`IS25LX512M-JHLE`, `OSPI0 CS1`, `0x9000_0000..0x9400_0000`).
pub const nor_boot_meta: Partition = .{
    .name = "NOR_BOOT_META",
    .space = .octal_nor,
    .owner = .bootloader,
    .base = 0x9000_0000,
    .size = 256 * 1024,
    .min_align = nor_block_bytes,
    .access = .rw,
};

pub const nor_ota_staging_a: Partition = .{
    .name = "NOR_OTA_STAGING_A",
    .space = .octal_nor,
    .owner = .shared_storage,
    .base = 0x9004_0000,
    .size = 2 * 1024 * 1024,
    .min_align = nor_block_bytes,
    .access = .rw,
};

pub const nor_ota_staging_b: Partition = .{
    .name = "NOR_OTA_STAGING_B",
    .space = .octal_nor,
    .owner = .shared_storage,
    .base = 0x9024_0000,
    .size = 2 * 1024 * 1024,
    .min_align = nor_block_bytes,
    .access = .rw,
};

pub const nor_epd_waveforms: Partition = .{
    .name = "NOR_EPD_WAVEFORMS",
    .space = .octal_nor,
    .owner = .cpu0_m85,
    .base = 0x9044_0000,
    .size = 2 * 1024 * 1024,
    .min_align = nor_block_bytes,
    .access = .rx,
};

pub const nor_state_store: Partition = .{
    .name = "NOR_STATE_STORE",
    .space = .octal_nor,
    .owner = .shared_storage,
    .base = 0x9064_0000,
    .size = 1 * 1024 * 1024,
    .min_align = nor_block_bytes,
    .access = .rw,
};

pub const nor_fonts_ui: Partition = .{
    .name = "NOR_FONTS_UI",
    .space = .octal_nor,
    .owner = .cpu0_m85,
    .base = 0x9074_0000,
    .size = 8 * 1024 * 1024,
    .min_align = nor_block_bytes,
    .access = .rx,
};

pub const nor_npu_models: Partition = .{
    .name = "NOR_NPU_MODELS",
    .space = .octal_nor,
    .owner = .cpu0_m85,
    .base = 0x90F4_0000,
    .size = 32 * 1024 * 1024,
    .min_align = nor_block_bytes,
    .access = .rx,
};

pub const nor_fwapp_bundles: Partition = .{
    .name = "NOR_FWAPP_BUNDLES",
    .space = .octal_nor,
    .owner = .fwapp_sandbox,
    .base = 0x92F4_0000,
    .size = (16 * 1024 * 1024) + (768 * 1024),
    .min_align = nor_block_bytes,
    .access = .rx,
};

pub const all_partitions: [26]Partition = .{
    itcm_fast_isr,
    dtcm_stack_hot,
    mram_bootloader,
    mram_app_slot_a,
    mram_app_slot_b,
    mram_cpu1_audio_dsp,
    sram_cpu0_os,
    sram_noinit_crashlog,
    sram_fwapp_sandbox,
    sram_ipc_mailbox,
    sram_cpu1_audio,
    sdram_epd_fb_front,
    sdram_epd_fb_back,
    sdram_epd_fb_prev,
    sdram_audio_dma_rings,
    sdram_camera_capture,
    sdram_fwapp_arena,
    sdram_app_assets_cache,
    nor_boot_meta,
    nor_ota_staging_a,
    nor_ota_staging_b,
    nor_epd_waveforms,
    nor_state_store,
    nor_fonts_ui,
    nor_npu_models,
    nor_fwapp_bundles,
};

pub const ContractError = error{
    ZeroSize,
    InvalidAlignment,
    PartitionOverlap,
    DuplicatePartitionName,
    OutOfParentSpace,
    SpaceCapacityMismatch,
    AsymmetricAbSlots,
    InsufficientEpdFramebuffer,
    IpcMailboxMismatch,
    StateStoreSectorCountInvalid,
};

pub fn spaceBounds(space: MemorySpace) struct { base: u32, size: u32 } {
    return switch (space) {
        .itcm => .{ .base = memory_map.on_chip.itcm.base, .size = memory_map.on_chip.itcm.size },
        .dtcm => .{ .base = memory_map.on_chip.dtcm.base, .size = memory_map.on_chip.dtcm.size },
        .mram => .{
            .base = memory_map.on_chip.mram_cpu0.base,
            .size = memory_map.on_chip.mram_cpu0.size + memory_map.on_chip.mram_cpu1.size,
        },
        .sram => .{
            .base = memory_map.on_chip.sram_cpu0.base,
            .size = (memory_map.on_chip.sram_cpu1.base + memory_map.on_chip.sram_cpu1.size) - memory_map.on_chip.sram_cpu0.base,
        },
        .sdram => .{ .base = memory_map.sdram.base, .size = memory_map.sdram.size_bytes },
        .octal_nor => .{ .base = memory_map.octal_nor.base, .size = memory_map.octal_nor.size_bytes },
    };
}

pub fn validatePartitions(parts: []const Partition) ContractError!void {
    for (parts, 0..) |p, i| {
        if (p.size == 0) return error.ZeroSize;
        if (p.min_align == 0 or !std.math.isPowerOfTwo(p.min_align)) return error.InvalidAlignment;
        if (p.base % p.min_align != 0 or p.size % p.min_align != 0) return error.InvalidAlignment;

        const bounds = spaceBounds(p.space);
        const bounds_end: u64 = @as(u64, bounds.base) + @as(u64, bounds.size);
        if (@as(u64, p.base) < bounds.base or p.endExclusive() > bounds_end) {
            return error.OutOfParentSpace;
        }

        for (parts[i + 1 ..]) |other| {
            if (p.overlaps(other)) return error.PartitionOverlap;
            if (std.mem.eql(u8, p.name, other.name)) return error.DuplicatePartitionName;
        }
    }
}

pub fn totalBytesForSpace(space: MemorySpace) u64 {
    var total: u64 = 0;
    for (all_partitions) |p| {
        if (p.space == space) total += p.size;
    }
    return total;
}

pub fn findByName(name: []const u8) ?Partition {
    for (all_partitions) |p| {
        if (std.mem.eql(u8, p.name, name)) return p;
    }
    return null;
}

pub fn validateAll() ContractError!void {
    try validatePartitions(&all_partitions);

    const all_spaces = [_]MemorySpace{ .itcm, .dtcm, .mram, .sram, .sdram, .octal_nor };
    for (all_spaces) |space| {
        const bounds = spaceBounds(space);
        if (totalBytesForSpace(space) != bounds.size) return error.SpaceCapacityMismatch;
    }

    if (mram_app_slot_a.size != mram_app_slot_b.size) return error.AsymmetricAbSlots;
    if (nor_ota_staging_a.size != nor_ota_staging_b.size) return error.AsymmetricAbSlots;

    const min_fb = power.display.gray4_framebuffer_bytes;
    if (sdram_epd_fb_front.size < min_fb or sdram_epd_fb_back.size < min_fb or sdram_epd_fb_prev.size < min_fb) {
        return error.InsufficientEpdFramebuffer;
    }

    if (sram_ipc_mailbox.base != ipc_layout.region_base or sram_ipc_mailbox.size != ipc_layout.region_size) {
        return error.IpcMailboxMismatch;
    }

    if (nor_state_store.size / nor_sector_bytes != 256) return error.StateStoreSectorCountInvalid;
}

comptime {
    @setEvalBranchQuota(50_000);
    validateAll() catch |err| @compileError("linker_contract invariant failed: " ++ @errorName(err));
}

test "linker contract accounts for 100% of MRAM, TCM, SRAM, 64 MiB SDRAM, and 64 MiB OSPI NOR" {
    try validateAll();
    try std.testing.expectEqual(@as(u64, 1024 * 1024), totalBytesForSpace(.mram));
    try std.testing.expectEqual(@as(u64, 64 * 1024 * 1024), totalBytesForSpace(.sdram));
    try std.testing.expectEqual(@as(u64, 64 * 1024 * 1024), totalBytesForSpace(.octal_nor));
    try std.testing.expectEqual(@as(u32, 0x020C_0000), mram_cpu1_audio_dsp.base);
    try std.testing.expectEqual(@as(u32, 0x2219_0000), sram_cpu1_audio.base);
    const nor_region = findByName("NOR_STATE_STORE") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("NOR_STATE_STORE", nor_region.name);
    try std.testing.expectEqual(@as(u32, 256), nor_state_store.size / nor_sector_bytes);
}

test "linker negative checks reject overlap, misalignment, duplicate names, and out-of-bounds" {
    const overlap = [_]Partition{ sdram_epd_fb_front, .{
        .name = "BAD_OVERLAP",
        .space = .sdram,
        .owner = .cpu0_m85,
        .base = sdram_epd_fb_front.base + 0x0008_0000,
        .size = 0x0010_0000,
        .min_align = 4096,
        .access = .rw,
    } };
    try std.testing.expectError(error.PartitionOverlap, validatePartitions(&overlap));

    const misaligned = [_]Partition{.{
        .name = "BAD_ALIGN",
        .space = .octal_nor,
        .owner = .shared_storage,
        .base = 0x9000_1000,
        .size = nor_block_bytes,
        .min_align = nor_block_bytes,
        .access = .rw,
    }};
    try std.testing.expectError(error.InvalidAlignment, validatePartitions(&misaligned));

    const oob = [_]Partition{.{
        .name = "BAD_OOB",
        .space = .sdram,
        .owner = .cpu0_m85,
        .base = 0x6BF0_0000,
        .size = 2 * 1024 * 1024,
        .min_align = 1024 * 1024,
        .access = .rw,
    }};
    try std.testing.expectError(error.OutOfParentSpace, validatePartitions(&oob));

    const dup_name = [_]Partition{
        .{ .name = "SAME", .space = .sdram, .owner = .cpu0_m85, .base = 0x6800_0000, .size = 4096, .min_align = 4096, .access = .rw },
        .{ .name = "SAME", .space = .sdram, .owner = .cpu0_m85, .base = 0x6800_1000, .size = 4096, .min_align = 4096, .access = .rw },
    };
    try std.testing.expectError(error.DuplicatePartitionName, validatePartitions(&dup_name));
}
