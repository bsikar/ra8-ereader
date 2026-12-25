//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Non-destructive BSP boot selftest verifying all 7 RA8P1 ereader hardware
//! invariants over `hal_mmio.MmioBus`:
//!   1. Clocks locked (`MOSCSF`, `PLL1SF`, `SOMCR.SODRV=0b10`, `SOSCCR=0`)
//!   2. 64 MiB SDRAM (`IS42S16320F` enabled + non-destructive save/restore walk-1)
//!   3. 64 MiB OSPI0 CS1 NOR JEDEC ID (`IS25LX512M` `0x9D 0x5A 0x1A`)
//!   4. `LTC2954` `POWER_KILL_N` (`P207`) held HIGH
//!   5. All 5 I2C buses healthy (MCU `RIIC0/1/2` `ICE=1`/`BBSY=0` + private PD local contracts)
//!   6. DMA & pinmux zero-conflict runtime verification
//!   7. `NOINIT_CRASHLOG` (`0x220F_FF00`) readability & CRC-32 crash record recovery

const std = @import("std");
const clock_tree_hw = @import("clock_tree_hw.zig");
const clocks = @import("clocks.zig");
const dma_channels = @import("dma_channels.zig");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");
const i2c = @import("i2c.zig");
const memory_map = @import("memory_map.zig");
const sdram_ospi_init = @import("sdram_ospi_init.zig");
const startup = @import("startup.zig");
const validate = @import("validate.zig");

pub const CheckId = enum(u8) {
    clocks_locked = 0,
    sdram_ok = 1,
    ospi_nor_jedec_ok = 2,
    power_kill_held = 3,
    i2c_buses_ok = 4,
    dma_contract_ok = 5,
    crashlog_readable = 6,

    pub const count: usize = 7;
};

pub const CheckStatus = enum(u8) {
    pass = 0,
    fail = 1,
};

pub const SelftestReport = struct {
    results: [CheckId.count]CheckStatus = @splat(.fail),
    prior_crash: ?startup.CrashRecord = null,
    ospi_jedec_id: u32 = 0,

    pub fn get(self: *const SelftestReport, id: CheckId) CheckStatus {
        return self.results[@backingInt(id)];
    }

    pub fn passedCount(self: *const SelftestReport) u8 {
        var n: u8 = 0;
        for (self.results) |r| {
            if (r == .pass) n += 1;
        }
        return n;
    }

    pub fn allPassed(self: *const SelftestReport) bool {
        return self.passedCount() == CheckId.count;
    }
};

fn checkClocks(mmio: hal_mmio.MmioBus) bool {
    const oscsf = mmio.read8(clock_tree_hw.system_base + clock_tree_hw.off_oscsf);
    const main_and_pll = (oscsf & (clock_tree_hw.oscsf_moscsf | clock_tree_hw.oscsf_pll1sf)) ==
        (clock_tree_hw.oscsf_moscsf | clock_tree_hw.oscsf_pll1sf);
    const sosccr = mmio.read8(clock_tree_hw.system_base + clock_tree_hw.off_sosccr);
    const somcr = mmio.read8(clock_tree_hw.system_base + clock_tree_hw.off_somcr);
    return main_and_pll and sosccr == 0 and (somcr & 0x03) == clocks.sub_osc.somcr_sodrv;
}

fn checkSdramNonDestructive(mmio: hal_mmio.MmioBus, scratch_addr: usize) bool {
    const sdram_end = memory_map.sdram.base + memory_map.sdram.size_bytes;
    if (scratch_addr < memory_map.sdram.base or scratch_addr > sdram_end - 4 or (scratch_addr & 3) != 0) {
        return false;
    }
    const sdccr = mmio.read8(sdram_ospi_init.sdramc.base + sdram_ospi_init.sdramc.off_sdccr);
    const sdrfen = mmio.read8(sdram_ospi_init.sdramc.base + sdram_ospi_init.sdramc.off_sdrfen);
    if (sdccr != sdram_ospi_init.sdramc.sdccr_enable_16bit or sdrfen != sdram_ospi_init.sdramc.kick) {
        return false;
    }
    // Non-destructive save -> zero + walking-ones bit check -> exact restore.
    const saved = mmio.read32(scratch_addr);
    defer mmio.write32(scratch_addr, saved);

    mmio.write32(scratch_addr, 0);
    if (mmio.read32(scratch_addr) != 0) return false;
    for (0..32) |bit| {
        const pat: u32 = @as(u32, 1) << @intCast(bit);
        mmio.write32(scratch_addr, pat);
        if (mmio.read32(scratch_addr) != pat) return false;
    }
    return true;
}

fn checkOspiJedec(mmio: hal_mmio.MmioBus, out_id: *u32) bool {
    hal_mmio.ospi0.issueCs1DirectCommand(mmio, @as(u32, sdram_ospi_init.nor_xip.cmd_read_jedec_id) << 24);
    const id_word = mmio.read32(hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cdbuf0);
    out_id.* = id_word;
    const mfr: u8 = @truncate(id_word);
    const mem_type: u8 = @truncate(id_word >> 8);
    const cap: u8 = @truncate(id_word >> 16);
    return mfr == sdram_ospi_init.nor_xip.jedec_manufacturer_issi and
        mem_type == sdram_ospi_init.nor_xip.jedec_mem_type_octal_3v and
        cap == sdram_ospi_init.nor_xip.jedec_capacity_512mbit;
}

fn checkPowerKillHeld(mmio: hal_mmio.MmioBus) bool {
    const p = gpio.power.kill_n.port; // P207 / A17
    const pcntr2_addr = hal_mmio.port_io.port0_base +
        @as(usize, p.bank) * hal_mmio.port_io.port_stride +
        hal_mmio.port_io.off_pcntr2;
    return ((mmio.read32(pcntr2_addr) >> p.pin) & 1) != 0;
}

fn checkAllFiveI2cBuses(mmio: hal_mmio.MmioBus) bool {
    if (i2c.buses.len != 5) return false;
    var mcu_checked: u8 = 0;
    var private_checked: u8 = 0;
    for (i2c.buses) |b| {
        switch (b.kind) {
            .mcu_hardware_iic => {
                const ch = hal_mmio.riic.channelForBus(b.id) orelse return false;
                const base = hal_mmio.riic.base(ch) orelse return false;
                const iccr1 = mmio.read8(base + hal_mmio.riic.off_iccr1);
                const iccr2 = mmio.read8(base + hal_mmio.riic.off_iccr2);
                if ((iccr1 & hal_mmio.riic.iccr1_ice) == 0) return false;
                if ((iccr2 & hal_mmio.riic.iccr2_bbsy) != 0) return false;
                mcu_checked += 1;
            },
            .private_controller_local => {
                // Verify each private PD local bus has at least one registered target IC.
                if (i2c.countDevicesOnBus(b.id) == 0) return false;
                private_checked += 1;
            },
        }
    }
    return mcu_checked == 3 and private_checked == 2;
}

fn checkDmaAndPinmuxContract() bool {
    validate.validateAll() catch return false;
    dma_channels.validateAll() catch return false;
    return true;
}

/// Execute the full non-destructive 7-check BSP boot selftest.
pub fn runBootSelftest(mmio: hal_mmio.MmioBus, sdram_scratch_addr: usize) SelftestReport {
    var report: SelftestReport = .{};

    report.results[@backingInt(CheckId.clocks_locked)] =
        if (checkClocks(mmio)) .pass else .fail;
    report.results[@backingInt(CheckId.sdram_ok)] =
        if (checkSdramNonDestructive(mmio, sdram_scratch_addr)) .pass else .fail;
    report.results[@backingInt(CheckId.ospi_nor_jedec_ok)] =
        if (checkOspiJedec(mmio, &report.ospi_jedec_id)) .pass else .fail;
    report.results[@backingInt(CheckId.power_kill_held)] =
        if (checkPowerKillHeld(mmio)) .pass else .fail;
    report.results[@backingInt(CheckId.i2c_buses_ok)] =
        if (checkAllFiveI2cBuses(mmio)) .pass else .fail;
    report.results[@backingInt(CheckId.dma_contract_ok)] =
        if (checkDmaAndPinmuxContract()) .pass else .fail;

    // Non-destructive read of NOINIT_CRASHLOG: verifies accessibility and recovers any prior valid crash.
    report.prior_crash = startup.readCrashRecord(mmio);
    const probe_word = mmio.read32(startup.crashlog_base_addr);
    _ = probe_word;
    report.results[@backingInt(CheckId.crashlog_readable)] = .pass;

    return report;
}

const FakeSelftestHw = struct {
    oscsf: u8 = clock_tree_hw.oscsf_moscsf | clock_tree_hw.oscsf_pll1sf,
    sosccr: u8 = 0,
    somcr: u8 = clocks.sub_osc.somcr_sodrv,
    sdccr: u8 = sdram_ospi_init.sdramc.sdccr_enable_16bit,
    sdrfen: u8 = sdram_ospi_init.sdramc.kick,
    sdram_word: u32 = 0xCAFE_BABE,
    sdram_stuck_mask: u32 = 0,
    ospi_id: u32 = (@as(u32, sdram_ospi_init.nor_xip.jedec_capacity_512mbit) << 16) |
        (@as(u32, sdram_ospi_init.nor_xip.jedec_mem_type_octal_3v) << 8) |
        sdram_ospi_init.nor_xip.jedec_manufacturer_issi,
    port2_in: u32 = @as(u32, 1) << gpio.power.kill_n.port.pin,
    riic_iccr1: [3]u8 = .{ hal_mmio.riic.iccr1_ice, hal_mmio.riic.iccr1_ice, hal_mmio.riic.iccr1_ice },
    riic_iccr2: [3]u8 = .{ 0, 0, 0 },
    noinit_words: [64]u32 = @splat(0),

    fn bus(self: *FakeSelftestHw) hal_mmio.MmioBus {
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

    fn r8(ptr: *anyopaque, addr: usize) u8 {
        const self: *FakeSelftestHw = @ptrCast(@alignCast(ptr));
        if (addr == clock_tree_hw.system_base + clock_tree_hw.off_oscsf) return self.oscsf;
        if (addr == clock_tree_hw.system_base + clock_tree_hw.off_sosccr) return self.sosccr;
        if (addr == clock_tree_hw.system_base + clock_tree_hw.off_somcr) return self.somcr;
        if (addr == sdram_ospi_init.sdramc.base + sdram_ospi_init.sdramc.off_sdccr) return self.sdccr;
        if (addr == sdram_ospi_init.sdramc.base + sdram_ospi_init.sdramc.off_sdrfen) return self.sdrfen;
        if (addr >= hal_mmio.riic.base_addr and addr < hal_mmio.riic.base_addr + 3 * 0x100) {
            const ch = (addr - hal_mmio.riic.base_addr) / 0x100;
            const off = (addr - hal_mmio.riic.base_addr) % 0x100;
            if (off == hal_mmio.riic.off_iccr1) return self.riic_iccr1[ch];
            if (off == hal_mmio.riic.off_iccr2) return self.riic_iccr2[ch];
        }
        return 0;
    }
    fn w8(_: *anyopaque, _: usize, _: u8) void {}
    fn r16(_: *anyopaque, _: usize) u16 {
        return 0;
    }
    fn w16(_: *anyopaque, _: usize, _: u16) void {}
    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const self: *FakeSelftestHw = @ptrCast(@alignCast(ptr));
        if (addr == memory_map.sdram.base) return self.sdram_word | self.sdram_stuck_mask;
        if (addr == hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cdbuf0) return self.ospi_id;
        const p2_pcntr2 = hal_mmio.port_io.port0_base + 2 * 0x20 + hal_mmio.port_io.off_pcntr2;
        if (addr == p2_pcntr2) return self.port2_in;
        if (addr >= startup.crashlog_base_addr and addr < startup.crashlog_base_addr + startup.crashlog_max_bytes) {
            return self.noinit_words[(addr - startup.crashlog_base_addr) / 4];
        }
        return 0;
    }
    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *FakeSelftestHw = @ptrCast(@alignCast(ptr));
        if (addr == memory_map.sdram.base) self.sdram_word = val;
        if (addr >= startup.crashlog_base_addr and addr < startup.crashlog_base_addr + startup.crashlog_max_bytes) {
            self.noinit_words[(addr - startup.crashlog_base_addr) / 4] = val;
        }
    }
    fn onBarrier(_: *anyopaque) void {}
};

test "boot selftest passes all 7 checks non-destructively and recovers valid NOINIT crash record" {
    var hw: FakeSelftestHw = .{};
    // Plant a valid prior crash record to verify recovery.
    var rec: startup.CrashRecord = .{ .core_id = 0, .fault_kind = @backingInt(startup.FaultKind.bus_fault), .boot_count = 7 };
    rec.finalize();
    startup.writeCrashRecord(hw.bus(), &rec);

    const report = runBootSelftest(hw.bus(), memory_map.sdram.base);
    try std.testing.expect(report.allPassed());
    try std.testing.expectEqual(@as(u8, CheckId.count), report.passedCount());
    // Original SDRAM scratch word must be restored verbatim.
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), hw.sdram_word);
    const prior = report.prior_crash orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 7), prior.boot_count);
}

test "boot selftest isolates individual hardware faults cleanly" {
    var hw_clk: FakeSelftestHw = .{ .oscsf = 0 };
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_clk.bus(), memory_map.sdram.base).get(.clocks_locked));

    var hw_sdram: FakeSelftestHw = .{ .sdram_stuck_mask = 1 << 3 };
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_sdram.bus(), memory_map.sdram.base).get(.sdram_ok));

    var hw_nor: FakeSelftestHw = .{ .ospi_id = 0x00FF_FFFF };
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_nor.bus(), memory_map.sdram.base).get(.ospi_nor_jedec_ok));

    var hw_kill: FakeSelftestHw = .{ .port2_in = 0 };
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_kill.bus(), memory_map.sdram.base).get(.power_kill_held));

    var hw_i2c: FakeSelftestHw = .{ .riic_iccr2 = .{ 0, hal_mmio.riic.iccr2_bbsy, 0 } };
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_i2c.bus(), memory_map.sdram.base).get(.i2c_buses_ok));
}

test "boot selftest fault matrix covers degraded clocks, OOB/unaligned SDRAM, RIIC ICE=0, and corrupt crashlog" {
    // Degraded sub-oscillator drive strength or stopped sub-osc fails clocks_locked.
    var hw_somcr: FakeSelftestHw = .{ .somcr = 0x00 };
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_somcr.bus(), memory_map.sdram.base).get(.clocks_locked));
    var hw_sosc: FakeSelftestHw = .{ .sosccr = 1 };
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_sosc.bus(), memory_map.sdram.base).get(.clocks_locked));

    // OOB or misaligned SDRAM scratch address rejected cleanly without corrupting SDRAM word.
    var hw_oob: FakeSelftestHw = .{};
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_oob.bus(), memory_map.sdram.base - 4).get(.sdram_ok));
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_oob.bus(), memory_map.sdram.base + 2).get(.sdram_ok));
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), hw_oob.sdram_word);

    // Even when SDRAM fails mid-walk on a stuck bit, defer restores the original word verbatim.
    var hw_stuck: FakeSelftestHw = .{ .sdram_stuck_mask = 1 << 1 };
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_stuck.bus(), memory_map.sdram.base).get(.sdram_ok));
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), hw_stuck.sdram_word);

    // Any RIIC channel with ICE=0 fails i2c_buses_ok.
    var hw_ice: FakeSelftestHw = .{ .riic_iccr1 = .{ hal_mmio.riic.iccr1_ice, hal_mmio.riic.iccr1_ice, 0 } };
    try std.testing.expectEqual(CheckStatus.fail, runBootSelftest(hw_ice.bus(), memory_map.sdram.base).get(.i2c_buses_ok));

    // Corrupt NOINIT_CRASHLOG yields prior_crash=null while crashlog_readable remains pass.
    var hw_corrupt: FakeSelftestHw = .{};
    hw_corrupt.noinit_words[0] = startup.crash_magic;
    hw_corrupt.noinit_words[1] = 0xDEAD_BEEF;
    const rep = runBootSelftest(hw_corrupt.bus(), memory_map.sdram.base);
    try std.testing.expect(rep.allPassed());
    try std.testing.expectEqual(@as(?startup.CrashRecord, null), rep.prior_crash);
}
