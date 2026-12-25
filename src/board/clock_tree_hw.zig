//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! RA8P1 CGC clock-tree hardware bringup over `hal_mmio.MmioBus`:
//! - 24.000 MHz main crystal (`Murata XRCGB24M000F3M19R0` on `P212`/`P213`)
//! - `PLL1` configuration + `OSCSF.MOSCSF` / `OSCSF.PLL1SF` lock polling
//! - 32.768 kHz RTC sub-oscillator (`Abracon ABS07-LR`, `SOMCR.SODRV = 0b10`)
//! - Dual audio MCLK bank (`45.1584 MHz` vs `49.152 MHz`) via `XU_CLK_SEL`
//!   (`P711/N15`) with mandatory audio-mute safety check before switching.
//!
//! All `R_SYSTEM` / `PRCR` register addresses match Renesas RA8P1 HUM & `ra8_hal`.

const std = @import("std");
const clocks = @import("clocks.zig");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");

pub const system_base: usize = 0x4001_E000;
pub const off_sckdivcr: usize = 0x020;
pub const off_sckdivcr2: usize = 0x024;
pub const off_sckscr: usize = 0x026;
pub const off_pllcr: usize = 0x02A;
pub const off_mosccr: usize = 0x032;
pub const off_oscsf: usize = 0x03C;
pub const off_pllccr2: usize = 0x04C;
pub const off_moscwtcr: usize = 0x0A2;
pub const off_pllccr: usize = 0x0AC;
pub const off_prcr: usize = 0x3FA;
pub const off_sosccr: usize = 0xC00;
pub const off_somcr: usize = 0xC01;

pub const prcr_unlock_cgc: u16 = 0xA501;
pub const prcr_unlock_cgc_lpm: u16 = 0xA503;
pub const prcr_lock_all: u16 = 0xA500;

pub const oscsf_moscsf: u8 = 1 << 3;
pub const oscsf_pll1sf: u8 = 1 << 5;
pub const cksel_pll1: u8 = 5;

pub const ClockError = error{
    MainOscTimeout,
    Pll1StopTimeout,
    Pll1LockTimeout,
    AudioMustBeMutedBeforeClockSwitch,
    InvalidPllDividers,
    PllVcoOutOfRange,
    BusClockExceedsLimit,
};

/// RA8P1 PLL1 divider bounds validator (24 MHz XTAL -> VCO 160..2000 MHz -> CPU0/CPU1/SDCLK/OSPI).
pub const Pll1Dividers = struct {
    p_div: u8 = 1,
    m_mul: u16 = 40,
    q_div: u8 = 2,
    r_div: u8 = 4,
    s_div: u8 = 8,

    pub const min_pfd_hz: u32 = 8_000_000;
    pub const max_pfd_hz: u32 = 24_000_000;
    pub const min_vco_hz: u64 = 160_000_000;
    pub const max_vco_hz: u64 = 2_000_000_000;
    pub const max_cpu0_hz: u32 = 1_000_000_000;
    pub const max_cpu1_hz: u32 = 250_000_000;
    pub const max_sdclk_hz: u32 = 120_000_000;

    pub const ClocksHz = struct {
        pfd_hz: u32,
        vco_hz: u64,
        cpu0_hz: u32,
        cpu1_hz: u32,
        sdclk_hz: u32,
    };

    pub fn validate(self: Pll1Dividers) ClockError!ClocksHz {
        if (self.p_div < 1 or self.p_div > 4) return error.InvalidPllDividers;
        if (self.m_mul < 20 or self.m_mul > 532) return error.InvalidPllDividers;
        if (self.q_div < 2 or self.q_div > 16) return error.InvalidPllDividers;
        if (self.r_div < 2 or self.r_div > 16) return error.InvalidPllDividers;
        if (self.s_div < 2 or self.s_div > 16) return error.InvalidPllDividers;
        const xtal: u32 = clocks.main_osc.frequency_hz;
        if ((xtal % self.p_div) != 0) return error.InvalidPllDividers;
        const pfd_hz: u32 = xtal / self.p_div;
        if (pfd_hz < min_pfd_hz or pfd_hz > max_pfd_hz) return error.InvalidPllDividers;
        const vco_hz: u64 = @as(u64, pfd_hz) * @as(u64, self.m_mul);
        if (vco_hz < min_vco_hz or vco_hz > max_vco_hz) return error.PllVcoOutOfRange;
        const cpu0_hz: u32 = @intCast(vco_hz / self.q_div);
        const cpu1_hz: u32 = @intCast(vco_hz / self.r_div);
        const sdclk_hz: u32 = @intCast(vco_hz / self.s_div);
        if (cpu0_hz > max_cpu0_hz or cpu1_hz > max_cpu1_hz or sdclk_hz > max_sdclk_hz) {
            return error.BusClockExceedsLimit;
        }
        return .{ .pfd_hz = pfd_hz, .vco_hz = vco_hz, .cpu0_hz = cpu0_hz, .cpu1_hz = cpu1_hz, .sdclk_hz = sdclk_hz };
    }
};

pub const Pll1Config = struct {
    /// Wait-time control for 24 MHz Murata crystal (`MOSCWTCR`).
    moscwtcr: u8 = 0x09,
    /// `PLLCCR` / `PLLCCR2` register words (exact silicon bringup dividers in `tbds.zig`).
    pllccr: u16 = 0x0000,
    pllccr2: u16 = 0x0000,
    /// System clock divider words (`SCKDIVCR` / `SCKDIVCR2`).
    sckdivcr: u32 = 0x2222_2222,
    sckdivcr2: u8 = 0x00,
    poll_limit: u32 = 65_536,
};

fn waitOscsf(mmio: hal_mmio.MmioBus, mask: u8, want_set: bool, limit: u32) bool {
    var i: u32 = 0;
    while (i < limit) : (i += 1) {
        const is_set = (mmio.read8(system_base + off_oscsf) & mask) != 0;
        if (is_set == want_set) return true;
    }
    return false;
}

/// Start the 24 MHz main crystal, lock `PLL1`, and switch `SCKSCR` to `PLL1`.
pub fn initMainOscAndPll1(mmio: hal_mmio.MmioBus, cfg: Pll1Config) ClockError!void {
    mmio.write16(system_base + off_prcr, prcr_unlock_cgc);
    defer mmio.write16(system_base + off_prcr, prcr_lock_all);

    // 1. Configure main-osc wait time and start 24 MHz XTAL (`MOSCCR = 0`).
    mmio.write8(system_base + off_moscwtcr, cfg.moscwtcr);
    mmio.write8(system_base + off_mosccr, 0);
    if (!waitOscsf(mmio, oscsf_moscsf, true, cfg.poll_limit)) {
        return error.MainOscTimeout;
    }

    // 2. Stop PLL1 before updating PLLCCR/PLLCCR2, then start and await PLL1SF.
    mmio.write8(system_base + off_pllcr, 1);
    if (!waitOscsf(mmio, oscsf_pll1sf, false, cfg.poll_limit)) {
        return error.Pll1StopTimeout;
    }

    mmio.write16(system_base + off_pllccr, cfg.pllccr);
    mmio.write16(system_base + off_pllccr2, cfg.pllccr2);
    mmio.write8(system_base + off_pllcr, 0);
    if (!waitOscsf(mmio, oscsf_pll1sf, true, cfg.poll_limit)) {
        return error.Pll1LockTimeout;
    }

    // 3. Apply bus clock dividers before selecting PLL1 as system clock source.
    mmio.write32(system_base + off_sckdivcr, cfg.sckdivcr);
    mmio.write8(system_base + off_sckdivcr2, cfg.sckdivcr2);
    mmio.write8(system_base + off_sckscr, cksel_pll1);
    mmio.barrier();
}

/// Start the 32.768 kHz RTC sub-oscillator with `SOMCR.SODRV = 0b10` (low-power mode 2).
pub fn initRtcSubOsc(mmio: hal_mmio.MmioBus) void {
    mmio.write16(system_base + off_prcr, prcr_unlock_cgc_lpm);
    defer mmio.write16(system_base + off_prcr, prcr_lock_all);

    // Stop sub-osc while changing drive strength, program SODRV=0b10, then start.
    mmio.write8(system_base + off_sosccr, 1);
    mmio.write8(system_base + off_somcr, @as(u8, clocks.sub_osc.somcr_sodrv));
    mmio.write8(system_base + off_sosccr, 0);
    mmio.barrier();
}

/// Select the 45.1584 MHz (44.1 kHz family) or 49.152 MHz (48 kHz family) audio
/// master clock via `XU_CLK_SEL` (`P711/N15`), refusing live switches unless the
/// audio output path is muted (`audio_muted == true`) to prevent relay/DAC clicks.
pub fn selectAudioMclk(
    mmio: hal_mmio.MmioBus,
    family: clocks.audio_mclk.Family,
    audio_muted: bool,
) ClockError!void {
    if (!audio_muted) return error.AudioMustBeMutedBeforeClockSwitch;
    const p = gpio.audio.xu_clk_sel.port;
    const bit: u32 = @as(u32, 1) << p.pin;
    const want_high = switch (family) {
        .family_44k1 => clocks.audio_mclk.sel_44k1_level,
        .family_48k => clocks.audio_mclk.sel_48k_level,
    };
    const pcntr3_val: u32 = if (want_high) bit else (bit << 16);
    mmio.write32(hal_mmio.port_io.pcntr3Addr(p.bank), pcntr3_val);
    mmio.barrier();
}

const FakeCgc = struct {
    prcr: u16 = prcr_lock_all,
    mosccr: u8 = 1,
    moscwtcr: u8 = 0,
    pllcr: u8 = 1,
    pllccr: u16 = 0,
    pllccr2: u16 = 0,
    sckdivcr: u32 = 0,
    sckdivcr2: u8 = 0,
    sckscr: u8 = 0,
    sosccr: u8 = 1,
    somcr: u8 = 0,
    oscsf: u8 = 0,
    fail_mosc: bool = false,
    fail_pll_lock: bool = false,
    last_port7_pcntr3: u32 = 0,

    fn bus(self: *FakeCgc) hal_mmio.MmioBus {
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
        const self: *FakeCgc = @ptrCast(@alignCast(ptr));
        if (addr == system_base + off_oscsf) return self.oscsf;
        return 0;
    }
    fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
        const self: *FakeCgc = @ptrCast(@alignCast(ptr));
        switch (addr - system_base) {
            off_moscwtcr => self.moscwtcr = val,
            off_mosccr => {
                self.mosccr = val;
                if (val == 0 and !self.fail_mosc) self.oscsf |= oscsf_moscsf;
            },
            off_pllcr => {
                self.pllcr = val;
                if (val == 1) {
                    self.oscsf &= ~oscsf_pll1sf;
                } else if (!self.fail_pll_lock) {
                    self.oscsf |= oscsf_pll1sf;
                }
            },
            off_sckdivcr2 => self.sckdivcr2 = val,
            off_sckscr => self.sckscr = val,
            off_sosccr => self.sosccr = val,
            off_somcr => self.somcr = val,
            else => {},
        }
    }
    fn r16(_: *anyopaque, _: usize) u16 {
        return 0;
    }
    fn w16(ptr: *anyopaque, addr: usize, val: u16) void {
        const self: *FakeCgc = @ptrCast(@alignCast(ptr));
        switch (addr - system_base) {
            off_prcr => self.prcr = val,
            off_pllccr => self.pllccr = val,
            off_pllccr2 => self.pllccr2 = val,
            else => {},
        }
    }
    fn r32(_: *anyopaque, _: usize) u32 {
        return 0;
    }
    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *FakeCgc = @ptrCast(@alignCast(ptr));
        if (addr == system_base + off_sckdivcr) {
            self.sckdivcr = val;
        } else if (addr == hal_mmio.port_io.pcntr3Addr(7)) {
            self.last_port7_pcntr3 = val;
        }
    }
    fn onBarrier(_: *anyopaque) void {}
};

test "CGC brings up 24 MHz XTAL, PLL1, 32.768 kHz SOMCR.SODRV=0b10, and re-locks PRCR" {
    var fake: FakeCgc = .{};
    try initMainOscAndPll1(fake.bus(), .{ .poll_limit = 16 });
    try std.testing.expectEqual(@as(u8, 0), fake.mosccr);
    try std.testing.expectEqual(@as(u8, 0), fake.pllcr);
    try std.testing.expectEqual(cksel_pll1, fake.sckscr);
    try std.testing.expectEqual(prcr_lock_all, fake.prcr);

    initRtcSubOsc(fake.bus());
    try std.testing.expectEqual(@as(u8, 0b10), fake.somcr);
    try std.testing.expectEqual(@as(u8, 0), fake.sosccr);
    try std.testing.expectEqual(prcr_lock_all, fake.prcr);
}

test "CGC reports timeouts cleanly and enforces mute before XU_CLK_SEL audio MCLK switch" {
    var mosc_fail: FakeCgc = .{ .fail_mosc = true };
    try std.testing.expectError(error.MainOscTimeout, initMainOscAndPll1(mosc_fail.bus(), .{ .poll_limit = 8 }));
    try std.testing.expectEqual(prcr_lock_all, mosc_fail.prcr);

    var pll_fail: FakeCgc = .{ .fail_pll_lock = true };
    try std.testing.expectError(error.Pll1LockTimeout, initMainOscAndPll1(pll_fail.bus(), .{ .poll_limit = 8 }));
    try std.testing.expectEqual(prcr_lock_all, pll_fail.prcr);

    var audio_fake: FakeCgc = .{};
    try std.testing.expectError(
        error.AudioMustBeMutedBeforeClockSwitch,
        selectAudioMclk(audio_fake.bus(), .family_48k, false),
    );
    try std.testing.expectEqual(@as(u32, 0), audio_fake.last_port7_pcntr3);

    // Muted switch to 48 kHz family sets P711 POSR (bit 11); 44.1 kHz sets PORR (bit 11+16).
    try selectAudioMclk(audio_fake.bus(), .family_48k, true);
    try std.testing.expectEqual(@as(u32, 1 << 11), audio_fake.last_port7_pcntr3);
    try selectAudioMclk(audio_fake.bus(), .family_44k1, true);
    try std.testing.expectEqual(@as(u32, 1 << (11 + 16)), audio_fake.last_port7_pcntr3);
}

test "clock_tree_hw fault injection: PLL1 stop timeout, zero poll limit, and re-init idempotency" {
    // Stuck PLL1SF prevents stop -> Pll1StopTimeout with PRCR re-locked by defer.
    const StuckPllStop = struct {
        prcr: u16 = prcr_lock_all,
        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn r8(_: *anyopaque, addr: usize) u8 {
            return if (addr == system_base + off_oscsf) (oscsf_moscsf | oscsf_pll1sf) else 0;
        }
        fn w8(_: *anyopaque, _: usize, _: u8) void {}
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(ptr: *anyopaque, addr: usize, val: u16) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == system_base + off_prcr) s.prcr = val;
        }
        fn r32(_: *anyopaque, _: usize) u32 {
            return 0;
        }
        fn w32(_: *anyopaque, _: usize, _: u32) void {}
        fn bar(_: *anyopaque) void {}
    };
    var stuck: StuckPllStop = .{};
    try std.testing.expectError(error.Pll1StopTimeout, initMainOscAndPll1(stuck.bus(), .{ .poll_limit = 4 }));
    try std.testing.expectEqual(prcr_lock_all, stuck.prcr);

    // Zero poll_limit fails immediately with MainOscTimeout and PRCR locked.
    var fake: FakeCgc = .{};
    try std.testing.expectError(error.MainOscTimeout, initMainOscAndPll1(fake.bus(), .{ .poll_limit = 0 }));
    try std.testing.expectEqual(prcr_lock_all, fake.prcr);

    // Repeated initMainOscAndPll1 + initRtcSubOsc is cleanly idempotent.
    try initMainOscAndPll1(fake.bus(), .{ .poll_limit = 8 });
    try initMainOscAndPll1(fake.bus(), .{ .poll_limit = 8 });
    initRtcSubOsc(fake.bus());
    initRtcSubOsc(fake.bus());
    try std.testing.expectEqual(cksel_pll1, fake.sckscr);
    try std.testing.expectEqual(@as(u8, 0b10), fake.somcr);
    try std.testing.expectEqual(prcr_lock_all, fake.prcr);
}
