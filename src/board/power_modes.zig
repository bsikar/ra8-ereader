//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! RA8P1 low-power mode entry/exit (Sleep, Software Standby, Deep Software Standby),
//! `WUPEN0`/`WUPEN1` and `DPSIER0..5`/`DPSWCR` wake-source routing aligned with
//! `fw_os.PowerPolicy.WakeMask`, SDRAM self-refresh (`SDSELF`/`SDSR.SRFST`), and
//! `MSTPCRA..E` peripheral clock-gate save/restore over `hal_mmio.MmioBus`.
//!
//! All register addresses match Renesas RA8P1 HUM & `ra8_hal` (`lpm.zig`, `mstp.zig`, `sdramc.zig`).

const std = @import("std");
const builtin = @import("builtin");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");
const sdram_ospi_init = @import("sdram_ospi_init.zig");

pub const sysc_base: usize = 0x4001_E000;
pub const icu_base: usize = 0x4000_C000;
pub const mstp_base: usize = 0x4020_3000;
pub const scb_scr_addr: usize = 0xE000_ED10;

pub const off_sbycr: usize = 0x00C;
pub const off_prcr: usize = 0x3FA;
pub const off_dpsbycr: usize = 0xA00;
pub const off_dpswcr: usize = 0xA04;
/// RA8P1 Deep Standby Interrupt Enable registers (`DPSIER0..3` base + `DPSIER4..5` IRQ16..31).
pub const off_dpsier: [6]usize = .{ 0xA08, 0xA0C, 0xA10, 0xA14, 0xA40, 0xA44 };
pub const off_dpsifr: [6]usize = .{ 0xA18, 0xA1C, 0xA20, 0xA24, 0xA48, 0xA4C };
pub const off_wupen0: usize = 0x1A0;
pub const off_wupen1: usize = 0x1A4;

pub const prcr_unlock_lpm: u16 = 0xA502;
pub const prcr_lock_all: u16 = 0xA500;

pub const scr_sleepdeep: u32 = 1 << 2;
pub const sbycr_ope: u8 = 1 << 6;
pub const sbycr_ssby: u8 = 1 << 7;
pub const dpsbycr_iokeep: u8 = 1 << 6;
pub const dpsbycr_dpsby: u8 = 1 << 7;
pub const dpswcr_default_wait: u8 = 0x1E;

/// `WUPEN1` wake bits for non-IRQ system wake sources (RTC alarm & USBHS VBUS).
pub const wupen1_rtc_alarm: u32 = 1 << 0;
pub const wupen1_usbhs_vbus: u32 = 1 << 11;
/// `DPSIER2` RTC alarm (`DRTCAIE` bit 3, HUM Ch 11.2.24) & `DPSIER3` USBHS (`DUSBHSIE` bit 1, HUM Ch 11.2.25).
pub const dpsier2_rtc_alarm: u8 = 1 << 3;
pub const dpsier3_usbhs_vbus: u8 = 1 << 1;

/// `MSTPCRA` bits 0..3 correspond to ECC SRAM0..3 and MUST ALWAYS remain 0 (running).
pub const mstpcra_sram_running_mask: u32 = 0x0000_000F;
pub const mstp_reg_count: usize = 5;

/// Hardware sleep state corresponding to `fw_os.PowerPolicy` sleep tiers.
pub const HardwareSleepMode = enum(u8) {
    sleep,
    software_standby,
    deep_software_standby,
};

/// Structurally aligned with `fw_os.PowerPolicy.WakeMask` (zero dependency on `fw_os`).
pub const PolicyWakeMask = packed struct(u8) {
    power_button: bool = true,
    home_button: bool = false,
    page_buttons: bool = false,
    touch: bool = false,
    usb_vbus: bool = true,
    rtc_alarm: bool = true,
    hall_cover: bool = true,
    _reserved: bool = false,

    pub const sleep_default: PolicyWakeMask = .{
        .power_button = true,
        .home_button = true,
        .page_buttons = false,
        .touch = false,
        .usb_vbus = true,
        .rtc_alarm = true,
        .hall_cover = true,
    };

    pub const deep_sleep_default: PolicyWakeMask = .{
        .power_button = true,
        .home_button = false,
        .page_buttons = false,
        .touch = false,
        .usb_vbus = true,
        .rtc_alarm = true,
        .hall_cover = true,
    };
};

pub const WakeRouting = struct {
    wupen0: u32 = 0,
    wupen1: u32 = 0,
    dpsier: [6]u8 = @splat(0),
    dpswcr: u8 = dpswcr_default_wait,

    comptime {
        const canonical_wake_signals = [_]gpio.Signal{
            gpio.buttons.power_button_n,
            gpio.buttons.cover_int_n,
            gpio.power.pd_int_n,
            gpio.power.pd_b_int_n,
            gpio.buttons.page_prev_n,
            gpio.buttons.page_next_n,
            gpio.touch.int_n,
        };
        for (canonical_wake_signals) |sig| {
            const ch = sig.irq_channel orelse @compileError("canonical wake signal missing irq_channel");
            if (ch >= 32) @compileError("canonical wake signal irq_channel out of WUPEN0/DPSIER range");
        }
    }

    /// Translate an OS `PolicyWakeMask` into exact RA8P1 `WUPEN0/1` and `DPSIER0..5` masks
    /// using the canonical IRQ assignments from `gpio.zig`.
    pub fn fromPolicyMask(mask: PolicyWakeMask, mode: HardwareSleepMode) WakeRouting {
        var r: WakeRouting = .{};
        if (mask.power_button) {
            // POWER_BUTTON_N = P303 / IRQ29-DS (DPSIER5 bit 5)
            r.enableSignalIrqDs(gpio.buttons.power_button_n);
        }
        if (mask.hall_cover) {
            // COVER_INT_N = P412 / IRQ20-DS (DPSIER4 bit 4)
            r.enableSignalIrqDs(gpio.buttons.cover_int_n);
        }
        if (mask.usb_vbus) {
            // Port A PD_INT_N (IRQ8-DS) + Port B PD_B_INT_N (IRQ22-DS) + USBHS VBUS wake
            r.enableSignalIrqDs(gpio.power.pd_int_n);
            r.enableSignalIrqDs(gpio.power.pd_b_int_n);
            r.wupen1 |= wupen1_usbhs_vbus;
            r.dpsier[3] |= dpsier3_usbhs_vbus;
        }
        if (mask.rtc_alarm) {
            r.wupen1 |= wupen1_rtc_alarm;
            r.dpsier[2] |= dpsier2_rtc_alarm;
        }
        // Page buttons & capacitive touch are allowed in Sleep / Software Standby,
        // and explicitly suppressed in Deep Software Standby to prevent pocket wakes.
        if (mode != .deep_software_standby) {
            if (mask.page_buttons) {
                r.enableSignalIrqDs(gpio.buttons.page_prev_n);
                r.enableSignalIrqDs(gpio.buttons.page_next_n);
            }
            if (mask.touch) {
                r.enableSignalIrqDs(gpio.touch.int_n);
            }
        }
        return r;
    }

    pub fn enableSignalIrqDs(self: *WakeRouting, sig: gpio.Signal) void {
        if (sig.irq_channel) |ch| self.enableIrqDs(ch);
    }

    fn enableIrqDs(self: *WakeRouting, irq_ch: u8) void {
        if (irq_ch < 32) {
            self.wupen0 |= (@as(u32, 1) << @intCast(irq_ch));
        }
        if (irq_ch < 8) {
            self.dpsier[0] |= (@as(u8, 1) << @intCast(irq_ch));
        } else if (irq_ch < 16) {
            self.dpsier[1] |= (@as(u8, 1) << @intCast(irq_ch - 8));
        } else if (irq_ch < 24) {
            self.dpsier[4] |= (@as(u8, 1) << @intCast(irq_ch - 16));
        } else if (irq_ch < 32) {
            self.dpsier[5] |= (@as(u8, 1) << @intCast(irq_ch - 24));
        }
    }
};

pub const MstpSnapshot = struct {
    regs: [mstp_reg_count]u32,
};

pub const PowerModeError = error{
    NoWakeSourceEnabled,
    SdramSelfRefreshEnterTimeout,
    SdramSelfRefreshExitTimeout,
};

pub const WaitFn = *const fn () void;

fn defaultWfi() void {
    if (builtin.cpu.arch == .thumb) {
        asm volatile ("wfi" ::: .{ .memory = true });
    }
}

pub fn saveMstp(mmio: hal_mmio.MmioBus) MstpSnapshot {
    var snap: MstpSnapshot = .{ .regs = @splat(0) };
    for (0..mstp_reg_count) |i| {
        snap.regs[i] = mmio.read32(mstp_base + i * 4);
    }
    return snap;
}

/// Gate off non-essential peripherals while preserving `MSTPCRA` bits 0..3 (SRAM0..3 = 0).
pub fn quiesceMstp(mmio: hal_mmio.MmioBus, keep_running_masks: [mstp_reg_count]u32) void {
    for (0..mstp_reg_count) |i| {
        var val: u32 = ~keep_running_masks[i];
        if (i == 0) val &= ~mstpcra_sram_running_mask;
        mmio.write32(mstp_base + i * 4, val);
    }
    mmio.barrier();
}

/// Restore saved `MSTPCRA..E` values while always guaranteeing ECC SRAM0..3 remain running.
pub fn restoreMstp(mmio: hal_mmio.MmioBus, snap: MstpSnapshot) void {
    for (0..mstp_reg_count) |i| {
        var val = snap.regs[i];
        if (i == 0) val &= ~mstpcra_sram_running_mask;
        mmio.write32(mstp_base + i * 4, val);
    }
    mmio.barrier();
}

pub fn enterSdramSelfRefresh(mmio: hal_mmio.MmioBus, poll_limit: u32) PowerModeError!void {
    const base = sdram_ospi_init.sdramc.base;
    mmio.write8(base + sdram_ospi_init.sdramc.off_sdself, 0x01);
    var i: u32 = 0;
    while (i < poll_limit) : (i += 1) {
        if ((mmio.read8(base + sdram_ospi_init.sdramc.off_sdsr) & 0x10) != 0) return;
    }
    return error.SdramSelfRefreshEnterTimeout;
}

pub fn exitSdramSelfRefresh(mmio: hal_mmio.MmioBus, poll_limit: u32) PowerModeError!void {
    const base = sdram_ospi_init.sdramc.base;
    mmio.write8(base + sdram_ospi_init.sdramc.off_sdself, 0x00);
    var i: u32 = 0;
    while (i < poll_limit) : (i += 1) {
        if ((mmio.read8(base + sdram_ospi_init.sdramc.off_sdsr) & 0x10) == 0) return;
    }
    return error.SdramSelfRefreshExitTimeout;
}

pub const TransitionOptions = struct {
    poll_limit: u32 = 10_000,
    /// Peripheral bits kept un-stopped in Software Standby (0 = stop all non-SRAM).
    standby_mstp_keep: [mstp_reg_count]u32 = @splat(0),
    /// Injectable WFI hook for deterministic host unit tests.
    wait_fn: WaitFn = defaultWfi,
};

/// Enter and cleanly exit an RA8P1 low-power mode according to `PolicyWakeMask`.
pub fn enterLowPower(
    mmio: hal_mmio.MmioBus,
    mode: HardwareSleepMode,
    mask: PolicyWakeMask,
    opts: TransitionOptions,
) PowerModeError!WakeRouting {
    const routing = WakeRouting.fromPolicyMask(mask, mode);
    if (mode != .sleep and routing.wupen0 == 0 and routing.wupen1 == 0) {
        return error.NoWakeSourceEnabled;
    }

    switch (mode) {
        .sleep => {
            const scr = mmio.read32(scb_scr_addr);
            mmio.write32(scb_scr_addr, scr & ~scr_sleepdeep);
            mmio.barrier();
            opts.wait_fn();
            return routing;
        },
        .software_standby => {
            try enterSdramSelfRefresh(mmio, opts.poll_limit);
            const saved_mstp = saveMstp(mmio);
            quiesceMstp(mmio, opts.standby_mstp_keep);

            mmio.write32(icu_base + off_wupen0, routing.wupen0);
            mmio.write32(icu_base + off_wupen1, routing.wupen1);

            mmio.write16(sysc_base + off_prcr, prcr_unlock_lpm);
            mmio.write8(sysc_base + off_sbycr, sbycr_ssby | sbycr_ope);
            mmio.write8(sysc_base + off_dpsbycr, 0x00);
            mmio.write16(sysc_base + off_prcr, prcr_lock_all);

            const scr = mmio.read32(scb_scr_addr);
            mmio.write32(scb_scr_addr, scr | scr_sleepdeep);
            mmio.barrier();
            opts.wait_fn();

            // Wake sequence: clear SLEEPDEEP and SBYCR.SSBY, restore MSTPCR, exit SDRAM self-refresh.
            mmio.write32(scb_scr_addr, scr & ~scr_sleepdeep);
            mmio.write16(sysc_base + off_prcr, prcr_unlock_lpm);
            mmio.write8(sysc_base + off_sbycr, 0x00);
            mmio.write16(sysc_base + off_prcr, prcr_lock_all);
            restoreMstp(mmio, saved_mstp);
            try exitSdramSelfRefresh(mmio, opts.poll_limit);
            return routing;
        },
        .deep_software_standby => {
            try enterSdramSelfRefresh(mmio, opts.poll_limit);
            quiesceMstp(mmio, @splat(0));

            mmio.write16(sysc_base + off_prcr, prcr_unlock_lpm);
            for (0..off_dpsier.len) |i| {
                _ = mmio.read8(sysc_base + off_dpsifr[i]);
                mmio.write8(sysc_base + off_dpsifr[i], 0);
                mmio.write8(sysc_base + off_dpsier[i], routing.dpsier[i]);
            }
            mmio.write8(sysc_base + off_dpswcr, routing.dpswcr);
            mmio.write8(sysc_base + off_sbycr, sbycr_ssby | sbycr_ope);
            mmio.write8(sysc_base + off_dpsbycr, dpsbycr_dpsby | dpsbycr_iokeep);
            mmio.write16(sysc_base + off_prcr, prcr_lock_all);

            const scr = mmio.read32(scb_scr_addr);
            mmio.write32(scb_scr_addr, scr | scr_sleepdeep);
            mmio.barrier();
            opts.wait_fn();
            return routing;
        },
    }
}

const FakeLpmHw = struct {
    scr: u32 = 0,
    sbycr: u8 = 0,
    dpsbycr: u8 = 0,
    dpswcr: u8 = 0,
    dpsier: [6]u8 = @splat(0),
    wupen0: u32 = 0,
    wupen1: u32 = 0,
    prcr: u16 = prcr_lock_all,
    mstp: [mstp_reg_count]u32 = .{ 0xFFFF_FF00, 0x1234_5678, 0xAAAA_5555, 0x00FF_00FF, 0x0F0F_0F0F },
    sdself: u8 = 0,
    sdsr: u8 = 0,
    fail_srf_enter: bool = false,
    fail_srf_exit: bool = false,
    wfi_seen_srf_active: bool = false,
    wfi_seen_sleepdeep: bool = false,
    wfi_count: usize = 0,

    fn bus(self: *FakeLpmHw) hal_mmio.MmioBus {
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
        const self: *FakeLpmHw = @ptrCast(@alignCast(ptr));
        if (addr == sdram_ospi_init.sdramc.base + sdram_ospi_init.sdramc.off_sdsr) return self.sdsr;
        return 0;
    }
    fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
        const self: *FakeLpmHw = @ptrCast(@alignCast(ptr));
        if (addr == sdram_ospi_init.sdramc.base + sdram_ospi_init.sdramc.off_sdself) {
            self.sdself = val;
            if (val != 0 and !self.fail_srf_enter) self.sdsr |= 0x10;
            if (val == 0 and !self.fail_srf_exit) self.sdsr &= ~@as(u8, 0x10);
            return;
        }
        if (addr >= sysc_base and addr < sysc_base + 0x1000) {
            const off = addr - sysc_base;
            if (off == off_sbycr) self.sbycr = val;
            if (off == off_dpsbycr) self.dpsbycr = val;
            if (off == off_dpswcr) self.dpswcr = val;
            for (off_dpsier, 0..) |doff, i| {
                if (off == doff) self.dpsier[i] = val;
            }
        }
    }
    fn r16(_: *anyopaque, _: usize) u16 {
        return 0;
    }
    fn w16(ptr: *anyopaque, addr: usize, val: u16) void {
        const self: *FakeLpmHw = @ptrCast(@alignCast(ptr));
        if (addr == sysc_base + off_prcr) self.prcr = val;
    }
    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const self: *FakeLpmHw = @ptrCast(@alignCast(ptr));
        if (addr == scb_scr_addr) return self.scr;
        if (addr >= mstp_base and addr < mstp_base + mstp_reg_count * 4) {
            return self.mstp[(addr - mstp_base) / 4];
        }
        return 0;
    }
    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *FakeLpmHw = @ptrCast(@alignCast(ptr));
        if (addr == scb_scr_addr) self.scr = val;
        if (addr == icu_base + off_wupen0) self.wupen0 = val;
        if (addr == icu_base + off_wupen1) self.wupen1 = val;
        if (addr >= mstp_base and addr < mstp_base + mstp_reg_count * 4) {
            self.mstp[(addr - mstp_base) / 4] = val;
        }
    }
    fn onBarrier(_: *anyopaque) void {}
};

var test_hw_ptr: ?*FakeLpmHw = null;
fn testWfiHook() void {
    if (test_hw_ptr) |hw| {
        hw.wfi_count += 1;
        hw.wfi_seen_srf_active = (hw.sdsr & 0x10) != 0;
        hw.wfi_seen_sleepdeep = (hw.scr & scr_sleepdeep) != 0;
    }
}

test "software standby enters SDRAM self-refresh, saves/restores MSTPCR, preserves SRAM0..3, and routes WUPEN" {
    var hw: FakeLpmHw = .{};
    test_hw_ptr = &hw;
    defer test_hw_ptr = null;

    const orig_mstp = hw.mstp;
    const routing = try enterLowPower(hw.bus(), .software_standby, PolicyWakeMask.sleep_default, .{
        .poll_limit = 8,
        .wait_fn = testWfiHook,
    });
    try std.testing.expectEqual(@as(usize, 1), hw.wfi_count);
    try std.testing.expect(hw.wfi_seen_srf_active);
    try std.testing.expect(hw.wfi_seen_sleepdeep);
    // After wake: SLEEPDEEP cleared, SDRAM exited self-refresh, MSTPCR restored verbatim, PRCR locked.
    try std.testing.expectEqual(@as(u32, 0), hw.scr & scr_sleepdeep);
    try std.testing.expectEqual(@as(u8, 0), hw.sdsr & 0x10);
    try std.testing.expectEqualSlices(u32, &orig_mstp, &hw.mstp);
    try std.testing.expectEqual(@as(u32, 0), hw.mstp[0] & mstpcra_sram_running_mask);
    try std.testing.expectEqual(prcr_lock_all, hw.prcr);
    try std.testing.expect((routing.wupen0 & (@as(u32, 1) << 29)) != 0); // POWER_BUTTON_N IRQ29
    try std.testing.expect((routing.wupen0 & (@as(u32, 1) << 20)) != 0); // COVER_INT_N IRQ20
}

test "deep software standby blocks pocket wakes, arms DPSIER/DPSWCR, and rejects empty wake mask" {
    var hw: FakeLpmHw = .{};
    test_hw_ptr = &hw;
    defer test_hw_ptr = null;

    const pocket_mask: PolicyWakeMask = .{
        .power_button = true,
        .page_buttons = true,
        .touch = true,
        .usb_vbus = true,
        .rtc_alarm = true,
        .hall_cover = true,
    };
    const routing = try enterLowPower(hw.bus(), .deep_software_standby, pocket_mask, .{
        .poll_limit = 8,
        .wait_fn = testWfiHook,
    });
    try std.testing.expectEqual(dpsbycr_dpsby | dpsbycr_iokeep, hw.dpsbycr);
    try std.testing.expectEqual(dpswcr_default_wait, hw.dpswcr);
    // Touch (IRQ6) and Page Prev/Next (IRQ25/24) MUST stay disabled in Deep Software Standby.
    try std.testing.expectEqual(@as(u8, 0), routing.dpsier[0] & (@as(u8, 1) << 6));
    try std.testing.expectEqual(@as(u8, 0), routing.dpsier[5] & ((@as(u8, 1) << 0) | (@as(u8, 1) << 1)));
    // Power button (IRQ29 -> DPSIER5 bit 5) and Hall cover (IRQ20 -> DPSIER4 bit 4) enabled.
    try std.testing.expect((hw.dpsier[5] & (@as(u8, 1) << 5)) != 0);
    try std.testing.expect((hw.dpsier[4] & (@as(u8, 1) << 4)) != 0);

    // Empty wake mask must fail closed instead of bricking the device in standby.
    const empty_mask: PolicyWakeMask = .{
        .power_button = false,
        .home_button = false,
        .page_buttons = false,
        .touch = false,
        .usb_vbus = false,
        .rtc_alarm = false,
        .hall_cover = false,
    };
    try std.testing.expectError(
        error.NoWakeSourceEnabled,
        enterLowPower(hw.bus(), .software_standby, empty_mask, .{ .wait_fn = testWfiHook }),
    );
}

test "power_modes fault injection: SDRAM self-refresh timeouts, pocket-only deep sleep rejection, and SBYCR cleanup" {
    var hw: FakeLpmHw = .{ .fail_srf_enter = true };
    test_hw_ptr = &hw;
    defer test_hw_ptr = null;

    // SDRAM self-refresh entry failure aborts before touching SBYCR/WFI.
    try std.testing.expectError(
        error.SdramSelfRefreshEnterTimeout,
        enterLowPower(hw.bus(), .software_standby, PolicyWakeMask.sleep_default, .{ .poll_limit = 4, .wait_fn = testWfiHook }),
    );
    try std.testing.expectEqual(@as(usize, 0), hw.wfi_count);
    try std.testing.expectEqual(@as(u8, 0), hw.sbycr);

    // SDRAM self-refresh exit timeout propagates cleanly after wake with SBYCR cleared.
    var hw_exit: FakeLpmHw = .{ .fail_srf_exit = true };
    test_hw_ptr = &hw_exit;
    try std.testing.expectError(
        error.SdramSelfRefreshExitTimeout,
        enterLowPower(hw_exit.bus(), .software_standby, PolicyWakeMask.sleep_default, .{ .poll_limit = 4, .wait_fn = testWfiHook }),
    );
    try std.testing.expectEqual(@as(u8, 0), hw_exit.sbycr);
    try std.testing.expectEqual(prcr_lock_all, hw_exit.prcr);

    // Deep Software Standby with ONLY touch + page buttons suppressed -> NoWakeSourceEnabled.
    const pocket_only: PolicyWakeMask = .{
        .power_button = false,
        .home_button = false,
        .page_buttons = true,
        .touch = true,
        .usb_vbus = false,
        .rtc_alarm = false,
        .hall_cover = false,
    };
    try std.testing.expectError(
        error.NoWakeSourceEnabled,
        enterLowPower(hw.bus(), .deep_software_standby, pocket_only, .{ .poll_limit = 4, .wait_fn = testWfiHook }),
    );

    // Light .sleep mode succeeds even with empty wake mask and forces SLEEPDEEP=0.
    var hw_sleep: FakeLpmHw = .{ .scr = scr_sleepdeep };
    test_hw_ptr = &hw_sleep;
    _ = try enterLowPower(hw_sleep.bus(), .sleep, .{ .power_button = false, .usb_vbus = false, .rtc_alarm = false, .hall_cover = false }, .{ .wait_fn = testWfiHook });
    try std.testing.expectEqual(@as(usize, 1), hw_sleep.wfi_count);
    try std.testing.expect(!hw_sleep.wfi_seen_sleepdeep);

    // restoreMstp always guarantees ECC SRAM0..3 bits (0..3) remain 0 (running).
    restoreMstp(hw_sleep.bus(), .{ .regs = .{ 0xFFFF_FFFF, 0, 0, 0, 0 } });
    try std.testing.expectEqual(@as(u32, 0), hw_sleep.mstp[0] & mstpcra_sram_running_mask);
}

test "WakeRouting.enableSignalIrqDs ignores null or out-of-range irq_channel safely" {
    var r: WakeRouting = .{};
    const no_irq: gpio.Signal = .{
        .name = "SYNTH_NO_IRQ",
        .port = gpio.PortId.init(0, 0),
        .ball = gpio.Ball.init('A', 1),
        .active = .active_low,
        .irq_channel = null,
    };
    const oob_irq: gpio.Signal = .{
        .name = "SYNTH_OOB_IRQ",
        .port = gpio.PortId.init(0, 1),
        .ball = gpio.Ball.init('A', 2),
        .active = .active_low,
        .irq_channel = 32,
    };
    r.enableSignalIrqDs(no_irq);
    r.enableSignalIrqDs(oob_irq);
    try std.testing.expectEqual(@as(u32, 0), r.wupen0);
    for (r.dpsier) |b| try std.testing.expectEqual(@as(u8, 0), b);

    r.enableSignalIrqDs(gpio.buttons.power_button_n);
    try std.testing.expectEqual(@as(u32, 1) << 29, r.wupen0);
    try std.testing.expectEqual(@as(u8, 1) << 5, r.dpsier[5]);
}
