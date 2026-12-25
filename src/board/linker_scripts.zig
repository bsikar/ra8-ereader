//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Comptime-verified GNU ld / LLD linker script generator and contract for
//! dual-core RA8P1 ereader firmware (`ra8p1_cpu0_m85.ld` & `ra8p1_cpu1_m33.ld`).
//!
//! Every `ORIGIN` and `LENGTH` is synthesized directly from `linker_contract.zig`
//! and `memory_map.zig` so linker scripts and Zig partition constants cannot drift.
//! Strictly forbids `.heap`, `end`, and `_end` anchors per freestanding policy.

const std = @import("std");
const memory_map = @import("memory_map.zig");
const linker_contract = @import("linker_contract.zig");
const ipc_layout = @import("ipc_layout.zig");

pub const cpu0_default_stack_bytes: u32 = 16 * 1024;
pub const cpu1_default_stack_bytes: u32 = 8 * 1024;

pub const MemoryEntry = struct {
    ld_name: []const u8,
    attrs: []const u8,
    base: u32,
    size: u32,
};

pub const cpu0_memory_entries = [_]MemoryEntry{
    .{ .ld_name = "ITCM", .attrs = "rwx", .base = linker_contract.itcm_fast_isr.base, .size = linker_contract.itcm_fast_isr.size },
    .{ .ld_name = "DTCM", .attrs = "rwx", .base = linker_contract.dtcm_stack_hot.base, .size = linker_contract.dtcm_stack_hot.size },
    .{ .ld_name = "MRAM_APP_A", .attrs = "rx", .base = linker_contract.mram_app_slot_a.base, .size = linker_contract.mram_app_slot_a.size },
    .{ .ld_name = "OFS_CFG", .attrs = "r", .base = memory_map.on_chip.ofs_cfg.base, .size = memory_map.on_chip.ofs_cfg.size },
    .{ .ld_name = "OFS_OTP", .attrs = "r", .base = memory_map.on_chip.ofs_otp.base, .size = memory_map.on_chip.ofs_otp.size },
    .{ .ld_name = "SRAM_CPU0", .attrs = "rwx", .base = linker_contract.sram_cpu0_os.base, .size = linker_contract.sram_cpu0_os.size },
    .{ .ld_name = "NOINIT", .attrs = "rw", .base = linker_contract.sram_noinit_crashlog.base, .size = linker_contract.sram_noinit_crashlog.size },
    .{ .ld_name = "SRAM_FWAPP", .attrs = "rwx", .base = linker_contract.sram_fwapp_sandbox.base, .size = linker_contract.sram_fwapp_sandbox.size },
    .{ .ld_name = "SRAM_IPC", .attrs = "rw", .base = linker_contract.sram_ipc_mailbox.base, .size = linker_contract.sram_ipc_mailbox.size },
    .{ .ld_name = "SDRAM_EPD_FB_FRONT", .attrs = "rw", .base = linker_contract.sdram_epd_fb_front.base, .size = linker_contract.sdram_epd_fb_front.size },
    .{ .ld_name = "SDRAM_EPD_FB_BACK", .attrs = "rw", .base = linker_contract.sdram_epd_fb_back.base, .size = linker_contract.sdram_epd_fb_back.size },
    .{ .ld_name = "SDRAM_EPD_FB_PREV", .attrs = "rw", .base = linker_contract.sdram_epd_fb_prev.base, .size = linker_contract.sdram_epd_fb_prev.size },
    .{ .ld_name = "SDRAM_CAMERA", .attrs = "rw", .base = linker_contract.sdram_camera_capture.base, .size = linker_contract.sdram_camera_capture.size },
    .{ .ld_name = "SDRAM_FWAPP", .attrs = "rw", .base = linker_contract.sdram_fwapp_arena.base, .size = linker_contract.sdram_fwapp_arena.size },
    .{ .ld_name = "SDRAM_CACHE", .attrs = "rw", .base = linker_contract.sdram_app_assets_cache.base, .size = linker_contract.sdram_app_assets_cache.size },
    .{ .ld_name = "NOR_WAVEFORMS", .attrs = "rx", .base = linker_contract.nor_epd_waveforms.base, .size = linker_contract.nor_epd_waveforms.size },
    .{ .ld_name = "NOR_FONTS_UI", .attrs = "rx", .base = linker_contract.nor_fonts_ui.base, .size = linker_contract.nor_fonts_ui.size },
    .{ .ld_name = "NOR_NPU_MODELS", .attrs = "rx", .base = linker_contract.nor_npu_models.base, .size = linker_contract.nor_npu_models.size },
    .{ .ld_name = "NOR_FWAPP", .attrs = "rx", .base = linker_contract.nor_fwapp_bundles.base, .size = linker_contract.nor_fwapp_bundles.size },
};

pub const cpu1_memory_entries = [_]MemoryEntry{
    .{ .ld_name = "MRAM_CPU1", .attrs = "rx", .base = linker_contract.mram_cpu1_audio_dsp.base, .size = linker_contract.mram_cpu1_audio_dsp.size },
    .{ .ld_name = "SRAM_IPC", .attrs = "rw", .base = linker_contract.sram_ipc_mailbox.base, .size = linker_contract.sram_ipc_mailbox.size },
    .{ .ld_name = "SRAM_CPU1", .attrs = "rwx", .base = linker_contract.sram_cpu1_audio.base, .size = linker_contract.sram_cpu1_audio.size },
    .{ .ld_name = "SDRAM_AUDIO_DMA", .attrs = "rw", .base = linker_contract.sdram_audio_dma_rings.base, .size = linker_contract.sdram_audio_dma_rings.size },
};

fn hex8(comptime val: u32) *const [10]u8 {
    const digits = "0123456789ABCDEF";
    comptime var out: [10]u8 = .{ '0', 'x', '0', '0', '0', '0', '0', '0', '0', '0' };
    inline for (0..8) |i| {
        const shift: u5 = @intCast((7 - i) * 4);
        out[2 + i] = digits[(val >> shift) & 0xF];
    }
    const final = out;
    return &final;
}

fn formatMemoryLine(comptime entry: MemoryEntry) []const u8 {
    return "    " ++ entry.ld_name ++ " (" ++ entry.attrs ++ ") : ORIGIN = " ++ hex8(entry.base) ++ ", LENGTH = " ++ hex8(entry.size) ++ "\n";
}

fn formatMemoryBlock(comptime entries: []const MemoryEntry) []const u8 {
    comptime var text: []const u8 = "MEMORY\n{\n";
    inline for (entries) |entry| {
        text = text ++ formatMemoryLine(entry);
    }
    return text ++ "}\n";
}

/// Generated Cortex-M85 (CPU0) GNU ld / LLD linker script matching `linker_contract.zig`.
pub const ra8p1_cpu0_m85_ld: []const u8 = blk: {
    @setEvalBranchQuota(50_000);
    break :blk
    \\/* SPDX-License-Identifier: MIT
    \\ * Copyright (c) 2026 Brighton Sikarskie
    \\ * Generated from src/board/linker_contract.zig (RA8P1 CPU0 Cortex-M85).
    \\ */
    \\
    \\ENTRY(_start)
    \\
    ++ formatMemoryBlock(&cpu0_memory_entries) ++
        \\
        \\g_ra8_cpu0_stack_size = DEFINED(g_ra8_cpu0_stack_size) ? g_ra8_cpu0_stack_size : 0x00004000;
        \\g_ra8_cpu0_stack_top  = ORIGIN(DTCM) + LENGTH(DTCM);
        \\g_ra8_ipc_mailbox_base = ORIGIN(SRAM_IPC);
        \\g_ra8_ipc_mailbox_size = LENGTH(SRAM_IPC);
        \\
        \\SECTIONS
        \\{
        \\    .vectors ORIGIN(MRAM_APP_A) :
        \\    {
        \\        KEEP(*(.vectors))
        \\    } > MRAM_APP_A
        \\
        \\    .text : ALIGN(4)
        \\    {
        \\        *(.text*)
        \\        *(.rodata*)
        \\    } > MRAM_APP_A
        \\
        \\    .itcm_code : ALIGN(4)
        \\    {
        \\        g_ra8_itcm_start = .;
        \\        *(.itcm_code*)
        \\        g_ra8_itcm_end = .;
        \\    } > ITCM AT > MRAM_APP_A
        \\    g_ra8_itcm_load = LOADADDR(.itcm_code);
        \\
        \\    .data : ALIGN(4)
        \\    {
        \\        g_ra8_cpu0_data_start = .;
        \\        *(.data*)
        \\        g_ra8_cpu0_data_end = .;
        \\    } > SRAM_CPU0 AT > MRAM_APP_A
        \\    g_ra8_cpu0_data_load = LOADADDR(.data);
        \\
        \\    .bss (NOLOAD) : ALIGN(4)
        \\    {
        \\        g_ra8_cpu0_bss_start = .;
        \\        *(.bss*)
        \\        *(COMMON)
        \\        g_ra8_cpu0_bss_end = .;
        \\    } > SRAM_CPU0
        \\
        \\    .noinit (NOLOAD) : ALIGN(4)
        \\    {
        \\        KEEP(*(.noinit*))
        \\    } > NOINIT
        \\
        \\    .ipc_mailbox (NOLOAD) : ALIGN(32)
        \\    {
        \\        KEEP(*(.ipc_mailbox*))
        \\    } > SRAM_IPC
        \\
        \\    .epd_fb_front (NOLOAD) : ALIGN(32)
        \\    {
        \\        KEEP(*(.epd_fb_front*))
        \\    } > SDRAM_EPD_FB_FRONT
        \\
        \\    .epd_fb_back (NOLOAD) : ALIGN(32)
        \\    {
        \\        KEEP(*(.epd_fb_back*))
        \\    } > SDRAM_EPD_FB_BACK
        \\
        \\    .stack (NOLOAD) : ALIGN(8)
        \\    {
        \\        . = ORIGIN(DTCM) + LENGTH(DTCM) - g_ra8_cpu0_stack_size;
        \\        . = . + g_ra8_cpu0_stack_size;
        \\    } > DTCM
        \\}
        \\
    ;
};

/// Generated Cortex-M33 (CPU1) GNU ld / LLD linker script matching `linker_contract.zig`.
pub const ra8p1_cpu1_m33_ld: []const u8 = blk: {
    @setEvalBranchQuota(50_000);
    break :blk
    \\/* SPDX-License-Identifier: MIT
    \\ * Copyright (c) 2026 Brighton Sikarskie
    \\ * Generated from src/board/linker_contract.zig (RA8P1 CPU1 Cortex-M33).
    \\ */
    \\
    \\ENTRY(_start)
    \\
    ++ formatMemoryBlock(&cpu1_memory_entries) ++
        \\
        \\g_ra8_cpu1_stack_size = DEFINED(g_ra8_cpu1_stack_size) ? g_ra8_cpu1_stack_size : 0x00002000;
        \\g_ra8_cpu1_stack_top  = ORIGIN(SRAM_CPU1) + LENGTH(SRAM_CPU1);
        \\g_ra8_ipc_mailbox_base = ORIGIN(SRAM_IPC);
        \\g_ra8_ipc_mailbox_size = LENGTH(SRAM_IPC);
        \\
        \\SECTIONS
        \\{
        \\    .cpu1_vectors ORIGIN(MRAM_CPU1) :
        \\    {
        \\        KEEP(*(.cpu1_vectors))
        \\    } > MRAM_CPU1
        \\
        \\    .text : ALIGN(4)
        \\    {
        \\        *(.text*)
        \\        *(.rodata*)
        \\    } > MRAM_CPU1
        \\
        \\    .data : ALIGN(4)
        \\    {
        \\        g_ra8_cpu1_data_start = .;
        \\        *(.data*)
        \\        g_ra8_cpu1_data_end = .;
        \\    } > SRAM_CPU1 AT > MRAM_CPU1
        \\    g_ra8_cpu1_data_load = LOADADDR(.data);
        \\
        \\    .bss (NOLOAD) : ALIGN(4)
        \\    {
        \\        g_ra8_cpu1_bss_start = .;
        \\        *(.bss*)
        \\        *(COMMON)
        \\        g_ra8_cpu1_bss_end = .;
        \\    } > SRAM_CPU1
        \\
        \\    .ipc_mailbox (NOLOAD) : ALIGN(32)
        \\    {
        \\        KEEP(*(.ipc_mailbox*))
        \\    } > SRAM_IPC
        \\
        \\    .audio_dma_rings (NOLOAD) : ALIGN(32)
        \\    {
        \\        KEEP(*(.audio_dma_rings*))
        \\    } > SDRAM_AUDIO_DMA
        \\
        \\    .stack (NOLOAD) : ALIGN(8)
        \\    {
        \\        . = ORIGIN(SRAM_CPU1) + LENGTH(SRAM_CPU1) - g_ra8_cpu1_stack_size;
        \\        . = . + g_ra8_cpu1_stack_size;
        \\    } > SRAM_CPU1
        \\}
        \\
    ;
};

pub const ScriptError = error{
    MissingMemoryLine,
    ForbiddenHeapSection,
    ForbiddenHeapAnchor,
    DuplicateRegionInScript,
    RegionOverlapInScript,
    SharedIpcMismatch,
};

fn formatRuntimeHex8(val: u32, buf: *[10]u8) []const u8 {
    const digits = "0123456789ABCDEF";
    buf[0] = '0';
    buf[1] = 'x';
    for (0..8) |i| {
        const shift: u5 = @intCast((7 - i) * 4);
        buf[2 + i] = digits[(val >> shift) & 0xF];
    }
    return buf[0..10];
}

pub fn verifyScript(script: []const u8, entries: []const MemoryEntry) ScriptError!void {
    if (std.mem.indexOf(u8, script, ".heap") != null) return error.ForbiddenHeapSection;
    var lines = std.mem.splitScalar(u8, script, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.startsWith(u8, line, "_end ") or
            std.mem.startsWith(u8, line, "_end=") or
            std.mem.startsWith(u8, line, "end ") or
            std.mem.startsWith(u8, line, "end=") or
            std.mem.indexOf(u8, line, "PROVIDE(_end") != null or
            std.mem.indexOf(u8, line, "PROVIDE(end") != null)
        {
            return error.ForbiddenHeapAnchor;
        }
    }

    for (entries, 0..) |e, i| {
        var b_buf: [10]u8 = undefined;
        var s_buf: [10]u8 = undefined;
        const base_hex = formatRuntimeHex8(e.base, &b_buf);
        const size_hex = formatRuntimeHex8(e.size, &s_buf);

        var needle_buf: [128]u8 = undefined;
        var len: usize = 0;
        const parts = [_][]const u8{
            "    ", e.ld_name, " (", e.attrs, ") : ORIGIN = ", base_hex, ", LENGTH = ", size_hex, "\n",
        };
        for (parts) |part| {
            @memcpy(needle_buf[len .. len + part.len], part);
            len += part.len;
        }
        if (std.mem.indexOf(u8, script, needle_buf[0..len]) == null) {
            return error.MissingMemoryLine;
        }

        const e_end: u64 = @as(u64, e.base) + @as(u64, e.size);
        for (entries[i + 1 ..]) |o| {
            if (std.mem.eql(u8, e.ld_name, o.ld_name)) return error.DuplicateRegionInScript;
            const o_end: u64 = @as(u64, o.base) + @as(u64, o.size);
            if (@as(u64, e.base) < o_end and @as(u64, o.base) < e_end) {
                return error.RegionOverlapInScript;
            }
        }
    }
}

pub fn validateAll() ScriptError!void {
    try verifyScript(ra8p1_cpu0_m85_ld, &cpu0_memory_entries);
    try verifyScript(ra8p1_cpu1_m33_ld, &cpu1_memory_entries);

    // Both CPU0 and CPU1 scripts must agree identically on the shared IPC window.
    var cpu0_ipc: ?MemoryEntry = null;
    for (cpu0_memory_entries) |e| {
        if (std.mem.eql(u8, e.ld_name, "SRAM_IPC")) cpu0_ipc = e;
    }
    var cpu1_ipc: ?MemoryEntry = null;
    for (cpu1_memory_entries) |e| {
        if (std.mem.eql(u8, e.ld_name, "SRAM_IPC")) cpu1_ipc = e;
    }
    const c0 = cpu0_ipc orelse return error.SharedIpcMismatch;
    const c1 = cpu1_ipc orelse return error.SharedIpcMismatch;
    if (c0.base != ipc_layout.region_base or c0.size != ipc_layout.region_size or
        c1.base != c0.base or c1.size != c0.size)
    {
        return error.SharedIpcMismatch;
    }
}

comptime {
    @setEvalBranchQuota(200_000);
    validateAll() catch |err| @compileError("linker_scripts invariant failed: " ++ @errorName(err));
}

test "generated CPU0 M85 and CPU1 M33 linker scripts match linker_contract byte-for-byte" {
    try validateAll();
    try std.testing.expect(std.mem.indexOf(u8, ra8p1_cpu0_m85_ld, "MRAM_APP_A (rx) : ORIGIN = 0x02010000, LENGTH = 0x00058000") != null);
    try std.testing.expect(std.mem.indexOf(u8, ra8p1_cpu0_m85_ld, "SRAM_IPC (rw) : ORIGIN = 0x22180000, LENGTH = 0x00010000") != null);
    try std.testing.expect(std.mem.indexOf(u8, ra8p1_cpu0_m85_ld, "SDRAM_EPD_FB_FRONT (rw) : ORIGIN = 0x68000000, LENGTH = 0x00100000") != null);
    try std.testing.expect(std.mem.indexOf(u8, ra8p1_cpu0_m85_ld, "NOR_WAVEFORMS (rx) : ORIGIN = 0x90440000, LENGTH = 0x00200000") != null);
    try std.testing.expect(std.mem.indexOf(u8, ra8p1_cpu1_m33_ld, "MRAM_CPU1 (rx) : ORIGIN = 0x020C0000, LENGTH = 0x00040000") != null);
    try std.testing.expect(std.mem.indexOf(u8, ra8p1_cpu1_m33_ld, "SRAM_CPU1 (rwx) : ORIGIN = 0x22190000, LENGTH = 0x00010000") != null);
    try std.testing.expect(std.mem.indexOf(u8, ra8p1_cpu1_m33_ld, "SDRAM_AUDIO_DMA (rw) : ORIGIN = 0x68300000, LENGTH = 0x00100000") != null);
}

test "negative script verifier rejects heap sections, heap anchors, and drifted origins" {
    try std.testing.expectError(error.ForbiddenHeapSection, verifyScript("SECTIONS { .heap : {} }", &.{}));
    try std.testing.expectError(error.ForbiddenHeapAnchor, verifyScript("_end = .;", &.{}));
    const drifted = [_]MemoryEntry{.{
        .ld_name = "MRAM_CPU1",
        .attrs = "rx",
        .base = 0x020D_0000,
        .size = 0x0004_0000,
    }};
    try std.testing.expectError(error.MissingMemoryLine, verifyScript(ra8p1_cpu1_m33_ld, &drifted));
}
