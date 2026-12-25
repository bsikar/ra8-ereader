//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Track D deep bringup, register-sequence, power-tree rail-sequencing,
//! DMA/OSPI/SDRAM timing, clock-tree PLL bounds, and dual-core handoff
//! fault-injection property tests for `src/board/`.

const std = @import("std");
const board_init = @import("board_init.zig");
const board_selftest = @import("board_selftest.zig");
const bringup = @import("bringup.zig");
const bsp_bindings = @import("bsp_bindings.zig");
const clock_tree_hw = @import("clock_tree_hw.zig");
const clocks = @import("clocks.zig");
const dma_channels = @import("dma_channels.zig");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");
const i2c = @import("i2c.zig");
const ipc_layout = @import("ipc_layout.zig");
const linker_contract = @import("linker_contract.zig");
const memory_map = @import("memory_map.zig");
const pinmux = @import("pinmux.zig");
const power = @import("power.zig");
const power_modes = @import("power_modes.zig");
const sdram_ospi_init = @import("sdram_ospi_init.zig");
const startup = @import("startup.zig");

test "register sequence property: PRCR, PWPR, GTWP, RIIC, MPU, and exhaustive Port 9 EPD PCNTR3" {
    // 1. Exhaustive 512-state Port 9 EPD strobe property: all 256 data bytes x SPH in {0, 1}.
    const p9_non_epd: u16 =
        (@as(u16, 1) << 5) | (@as(u16, 1) << 6) | (@as(u16, 1) << 7) |
        (@as(u16, 1) << 8) | (@as(u16, 1) << 9);
    for (0..256) |d| {
        for ([_]bool{ false, true }) |sph| {
            const word = hal_mmio.port_io.encodePort9EpdPcntr3(@intCast(d), sph);
            const posr: u16 = @truncate(word);
            const porr: u16 = @truncate(word >> 16);
            try std.testing.expectEqual(@as(u16, 0), posr & porr);
            try std.testing.expectEqual(gpio.epd.port9_data_and_sph_mask, posr | porr);
            try std.testing.expectEqual(@as(u16, 0), (posr | porr) & p9_non_epd);
            const sph_bit: u16 = @as(u16, 1) << gpio.epd.sph.port.pin;
            try std.testing.expectEqual(sph, (posr & sph_bit) != 0);
        }
    }

    // 2. PWPR 5-write unlock/write/lock sequence property.
    var trace: TraceMmio = .{};
    hal_mmio.port_io.writePfs(trace.bus(), gpio.epd.d0.port, 0x0001_0004);
    try std.testing.expectEqual(@as(usize, 5), trace.len);
    try std.testing.expectEqual(hal_mmio.port_io.pwpr_addr, trace.ops[0].addr);
    try std.testing.expectEqual(@as(u32, 0), trace.ops[0].val);
    try std.testing.expectEqual(@as(u32, hal_mmio.port_io.pwpr_pfswe), trace.ops[1].val);
    try std.testing.expectEqual(hal_mmio.port_io.pfsAddr(gpio.epd.d0.port), trace.ops[2].addr);
    try std.testing.expectEqual(@as(u32, 0), trace.ops[3].val);
    try std.testing.expectEqual(@as(u32, hal_mmio.port_io.pwpr_b0wi), trace.ops[4].val);

    // 3. GPT10 cool & warm frontlight channels NEVER clobber each other across duty/freq updates.
    var pwm_trace: TraceMmio = .{};
    var fl_cool = bsp_bindings.HardwareFrontlightPwm.init(pwm_trace.bus(), .cool);
    var fl_warm = bsp_bindings.HardwareFrontlightPwm.init(pwm_trace.bus(), .warm);
    try std.testing.expect(fl_cool.setDutyBps(4000));
    try std.testing.expect(fl_warm.setDutyBps(7500));
    const gpt10 = hal_mmio.timers.gptBase(10) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 4000), pwm_trace.gtccra);
    try std.testing.expectEqual(@as(u32, 7500), pwm_trace.gtccrb);
    // Changing cool channel again must leave GTCCRB (warm) completely untouched!
    try std.testing.expect(fl_cool.setDutyBps(2000));
    try std.testing.expectEqual(@as(u32, 2000), pwm_trace.gtccra);
    try std.testing.expectEqual(@as(u32, 7500), pwm_trace.gtccrb);
    // First write unlocked GTWP (0xA500), last write re-locked GTWP (0xA501).
    try std.testing.expectEqual(gpt10 + hal_mmio.timers.off_gtwp, pwm_trace.ops[0].addr);
    try std.testing.expectEqual(hal_mmio.timers.gtwp_unlock, pwm_trace.ops[0].val);
    try std.testing.expectEqual(gpt10 + hal_mmio.timers.off_gtwp, pwm_trace.ops[pwm_trace.len - 1].addr);
    try std.testing.expectEqual(hal_mmio.timers.gtwp_lock, pwm_trace.ops[pwm_trace.len - 1].val);

    // Bound PwmOut frequency rescale & over-limit frequency rejection.
    const PwmTrait = struct {
        ptr: *anyopaque,
        vtable: *const struct {
            setFrequencyHz: *const fn (*anyopaque, u32) error{ InvalidFrequency, InvalidDuty }!void,
            setDutyBps: *const fn (*anyopaque, u16) error{ InvalidFrequency, InvalidDuty }!void,
        },
    };
    const bound_cool = fl_cool.bind(PwmTrait);
    try std.testing.expectError(error.InvalidFrequency, bound_cool.vtable.setFrequencyHz(bound_cool.ptr, 0));
    try std.testing.expectError(error.InvalidFrequency, bound_cool.vtable.setFrequencyHz(bound_cool.ptr, bsp_bindings.HardwareFrontlightPwm.max_freq_hz + 1));
    try bound_cool.vtable.setFrequencyHz(bound_cool.ptr, 25_000); // period = 5000, 20% = 1000
    try std.testing.expectEqual(@as(u32, 5000), fl_cool.period_counts);
    try std.testing.expectEqual(@as(u32, 1000), pwm_trace.gtccra);
    try std.testing.expectEqual(@as(u32, 7500), pwm_trace.gtccrb);

    // 4. RIIC HUM Ch 39.3.2 reset/config ordering + read-address NACK detection & STOP.
    var riic_trace: TraceMmio = .{};
    try std.testing.expect(hal_mmio.riic.configureController(riic_trace.bus(), 2, 1, 0x10, 0x0F, true));
    const riic2 = hal_mmio.riic.base(2) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(riic2 + hal_mmio.riic.off_iccr1, riic_trace.ops[0].addr);
    try std.testing.expectEqual(@as(u32, 0), riic_trace.ops[0].val);
    try std.testing.expectEqual(@as(u32, hal_mmio.riic.iccr1_iicrst), riic_trace.ops[1].val);
    try std.testing.expectEqual(@as(u32, hal_mmio.riic.iccr1_ice | hal_mmio.riic.iccr1_iicrst), riic_trace.ops[2].val);
    try std.testing.expectEqual(@as(u32, hal_mmio.riic.iccr1_ice), riic_trace.ops[riic_trace.len - 1].val);

    var nack_read_trace: TraceMmio = .{ .riic_icsr2_after_tx = hal_mmio.riic.icsr2_nackf };
    var pwr_bus = bsp_bindings.HardwareRiicBus.init(nack_read_trace.bus(), .i2c_pwr) orelse return error.TestUnexpectedResult;
    var rx_buf: [2]u8 = undefined;
    try std.testing.expectError(error.Nack, pwr_bus.read(i2c.addr.tps25751_port_a, &rx_buf));
    try std.testing.expectEqual(hal_mmio.riic.iccr2_sp, @as(u8, @truncate(nack_read_trace.ops[nack_read_trace.len - 1].val)));

    // 5. HardwareRegBus rejects usize addition overflow cleanly without panicking.
    const RegBusTrait = struct {
        ptr: *anyopaque,
        vtable: *const struct {
            read8: *const fn (*anyopaque, usize) error{IoError}!u8,
            write8: *const fn (*anyopaque, usize, u8) error{IoError}!void,
            read16: *const fn (*anyopaque, usize) error{IoError}!u16,
            write16: *const fn (*anyopaque, usize, u16) error{IoError}!void,
            read32: *const fn (*anyopaque, usize) error{IoError}!u32,
            write32: *const fn (*anyopaque, usize, u32) error{IoError}!void,
        },
    };
    var reg_bus = bsp_bindings.HardwareRegBus.init(trace.bus(), 0x4001_E000);
    const bound_reg = reg_bus.bind(RegBusTrait);
    try std.testing.expectError(error.IoError, bound_reg.vtable.read32(bound_reg.ptr, std.math.maxInt(usize)));
    try std.testing.expectError(error.IoError, bound_reg.vtable.write8(bound_reg.ptr, std.math.maxInt(usize), 1));
}

test "power-tree rail-sequencing DAG and pinmux enable-GPIO contract" {
    // Every rail with an enable_gpio in power.rails must exist in pinmux.pins.
    for (power.rails) |rail| {
        if (rail.enable_gpio) |sig_name| {
            try std.testing.expect(pinmux.findBySignal(sig_name) != null);
        }
    }

    // Valid full bringup power-on ordering succeeds.
    const valid_on = [_][]const u8{
        "VSYS",
        "+3V3_AON",
        "+3V3_SYS",
        "+3V3_MCU",
        "+3V3_USB",
        "+1V8_SYS",
        "+1V8_MIPI_HOST",
        "CAM_3V3",
        "+5V0_PERIPH",
        "+3V3_EPD",
        "EPD_HV_RAILS",
        "+3V3_AUDIO_DIG",
        "+5V5_AUDIO_PRE",
        "-5V5_AUDIO_PRE",
        "+5V0_AUDIO",
        "-5V0_AUDIO",
        "+12V0_HP",
        "-12V0_HP",
    };
    try power.validateRailPowerOnOrder(&valid_on);

    // Every parent-before-child violation is rejected.
    try std.testing.expectError(error.ParentRailNotEnabled, power.validateRailPowerOnOrder(&.{ "VSYS", "+3V3_EPD" }));
    try std.testing.expectError(error.ParentRailNotEnabled, power.validateRailPowerOnOrder(&.{ "VSYS", "+5V0_PERIPH", "EPD_HV_RAILS" }));
    try std.testing.expectError(error.ParentRailNotEnabled, power.validateRailPowerOnOrder(&.{ "VSYS", "+3V3_SYS", "+3V3_AUDIO_DIG", "+12V0_HP" }));
    try std.testing.expectError(error.ParentRailNotEnabled, power.validateRailPowerOnOrder(&.{ "VSYS", "+3V3_SYS", "CAM_3V3" }));
    try std.testing.expectError(error.DuplicateRail, power.validateRailPowerOnOrder(&.{ "VSYS", "VSYS" }));
    try std.testing.expectError(error.UnknownRail, power.validateRailPowerOnOrder(&.{"+99V_BOGUS"}));

    // Power-off MUST disable children before parents.
    const audio_up = [_][]const u8{ "VSYS", "+3V3_SYS", "+3V3_AUDIO_DIG", "+5V5_AUDIO_PRE", "+5V0_AUDIO", "+12V0_HP" };
    try power.validateRailPowerOffOrder(&audio_up, &.{ "+12V0_HP", "+5V0_AUDIO", "+5V5_AUDIO_PRE", "+3V3_AUDIO_DIG" });
    try std.testing.expectError(
        error.ChildRailStillEnabled,
        power.validateRailPowerOffOrder(&audio_up, &.{"+5V0_AUDIO"}),
    );
    try std.testing.expectError(
        error.ChildRailStillEnabled,
        power.validateRailPowerOffOrder(&audio_up, &.{"+3V3_AUDIO_DIG"}),
    );
}

test "DMA, SDRAM, and OSPI0 CS1 timing and window-bounds property tests" {
    // 1. DMA channel ownership & alignment contract.
    try dma_channels.validateAll();
    var seen_cpu1: u8 = 0;
    for (dma_channels.dmac_channels) |ch| {
        if (ch.owner == .cpu1_m33) {
            try std.testing.expect(ch.channel == 1 or ch.channel == 2);
            seen_cpu1 += 1;
        }
    }
    try std.testing.expectEqual(@as(u8, 2), seen_cpu1);

    // 2. SDRAMC IS42S16320F-6BLI timing envelope validation.
    const good_sdram: sdram_ospi_init.SdramTimingSpec = .{ .sdclk_hz = 120_000_000 };
    try good_sdram.validate();
    try std.testing.expectError(error.InvalidSdramTiming, (sdram_ospi_init.SdramTimingSpec{ .sdclk_hz = 0 }).validate());
    try std.testing.expectError(error.InvalidSdramTiming, (sdram_ospi_init.SdramTimingSpec{ .sdclk_hz = 120_000_001 }).validate());
    try std.testing.expectError(error.InvalidSdramTiming, (sdram_ospi_init.SdramTimingSpec{ .sdclk_hz = 100_000_000, .cas_latency = 1 }).validate());
    try std.testing.expectError(error.InvalidSdramTiming, (sdram_ospi_init.SdramTimingSpec{ .sdclk_hz = 100_000_000, .trc_cycles = 8 }).validate());
    try std.testing.expectError(error.InvalidSdramTiming, (sdram_ospi_init.SdramTimingSpec{ .sdclk_hz = 100_000_000, .refresh_interval_ns = 7_813 }).validate());

    // 3. runSdramWalkingOnes strictly rejects out-of-window, unaligned, and overflowing windows.
    var mem_trace: TraceMmio = .{};
    try std.testing.expectError(error.InvalidSdramTestWindow, sdram_ospi_init.runSdramWalkingOnes(mem_trace.bus(), memory_map.sdram.base - 4, 64));
    try std.testing.expectError(error.InvalidSdramTestWindow, sdram_ospi_init.runSdramWalkingOnes(mem_trace.bus(), memory_map.sdram.base + 2, 64));
    try std.testing.expectError(error.InvalidSdramTestWindow, sdram_ospi_init.runSdramWalkingOnes(mem_trace.bus(), memory_map.sdram.base + memory_map.sdram.size_bytes, 4));
    try std.testing.expectError(error.InvalidSdramTestWindow, sdram_ospi_init.runSdramWalkingOnes(mem_trace.bus(), memory_map.sdram.base + memory_map.sdram.size_bytes - 16, 32));
    try std.testing.expectError(error.InvalidSdramTestWindow, sdram_ospi_init.runSdramWalkingOnes(mem_trace.bus(), memory_map.sdram.base, std.math.maxInt(usize)));
    // Zero MMIO writes must have occurred when rejected!
    try std.testing.expectEqual(@as(usize, 0), mem_trace.len);

    // 4. OSPI0 CS1 IS25LX512M-JHLE SDR & DTR timing envelope validation.
    try (sdram_ospi_init.OspiTimingSpec{ .sclk_hz = 133_000_000, .dtr_mode = false, .dummy_cycles = 8 }).validate();
    try (sdram_ospi_init.OspiTimingSpec{ .sclk_hz = 100_000_000, .dtr_mode = true, .dummy_cycles = 16 }).validate();
    try std.testing.expectError(error.InvalidOspiTiming, (sdram_ospi_init.OspiTimingSpec{ .sclk_hz = 100_000_001, .dtr_mode = true, .dummy_cycles = 16 }).validate());
    try std.testing.expectError(error.InvalidOspiTiming, (sdram_ospi_init.OspiTimingSpec{ .sclk_hz = 80_000_000, .dtr_mode = true, .dummy_cycles = 8 }).validate());
    try std.testing.expectError(error.InvalidOspiAddrBytes, (sdram_ospi_init.OspiTimingSpec{ .sclk_hz = 80_000_000, .addr_bytes = 2 }).validate());

    // 5. JEDEC ID single-byte corruption matrix across manufacturer, type, and capacity.
    for ([_]u32{ 0x001A_5A00, 0x001A_009D, 0x0000_5A9D }) |bad_jedec| {
        var ospi_trace: TraceMmio = .{ .ospi_jedec_word = bad_jedec };
        try std.testing.expectError(
            error.UnexpectedJedecId,
            sdram_ospi_init.initOspi0Cs1NorXip(ospi_trace.bus(), sdram_ospi_init.nor_xip.cmd_fast_read_4b, 4, false),
        );
    }
}

test "clock-tree PLL1 bounds, PRCR relock-on-error, and audio MCLK safety" {
    // 1. Valid RA8P1 PLL1 targets: 24 MHz / 1 * 40 = 960 MHz VCO -> 480 MHz CPU0, 240 MHz CPU1, 120 MHz SDCLK.
    const c_480 = try (clock_tree_hw.Pll1Dividers{ .p_div = 1, .m_mul = 40, .q_div = 2, .r_div = 4, .s_div = 8 }).validate();
    try std.testing.expectEqual(@as(u32, 24_000_000), c_480.pfd_hz);
    try std.testing.expectEqual(@as(u64, 960_000_000), c_480.vco_hz);
    try std.testing.expectEqual(@as(u32, 480_000_000), c_480.cpu0_hz);
    try std.testing.expectEqual(@as(u32, 240_000_000), c_480.cpu1_hz);
    try std.testing.expectEqual(@as(u32, 120_000_000), c_480.sdclk_hz);

    // 2. Boundary rejections: bad P/M/Q, VCO < 160 MHz, VCO > 2000 MHz, CPU1 > 250 MHz, SDCLK > 120 MHz.
    try std.testing.expectError(error.InvalidPllDividers, (clock_tree_hw.Pll1Dividers{ .p_div = 0 }).validate());
    try std.testing.expectError(error.InvalidPllDividers, (clock_tree_hw.Pll1Dividers{ .p_div = 4 }).validate()); // PFD = 6 MHz < 8 MHz
    try std.testing.expectError(error.InvalidPllDividers, (clock_tree_hw.Pll1Dividers{ .m_mul = 19 }).validate());
    const c_min = try (clock_tree_hw.Pll1Dividers{ .p_div = 3, .m_mul = 20, .q_div = 2, .r_div = 2, .s_div = 2 }).validate();
    try std.testing.expectEqual(@as(u64, 160_000_000), c_min.vco_hz);
    try std.testing.expectError(error.PllVcoOutOfRange, (clock_tree_hw.Pll1Dividers{ .p_div = 1, .m_mul = 84 }).validate()); // 24 * 84 = 2016 MHz > 2000 MHz
    try std.testing.expectError(error.BusClockExceedsLimit, (clock_tree_hw.Pll1Dividers{ .p_div = 1, .m_mul = 40, .q_div = 2, .r_div = 3, .s_div = 8 }).validate()); // CPU1 = 320 MHz > 250 MHz
    try std.testing.expectError(error.BusClockExceedsLimit, (clock_tree_hw.Pll1Dividers{ .p_div = 1, .m_mul = 40, .q_div = 2, .r_div = 4, .s_div = 7 }).validate()); // SDCLK = 137 MHz > 120 MHz

    // 3. PRCR ALWAYS re-locks on every CGC failure path.
    var fail_mosc: TraceMmio = .{ .fail_mosc = true };
    try std.testing.expectError(error.MainOscTimeout, clock_tree_hw.initMainOscAndPll1(fail_mosc.bus(), .{ .poll_limit = 2 }));
    try std.testing.expectEqual(clock_tree_hw.prcr_lock_all, fail_mosc.prcr);

    var fail_pll: TraceMmio = .{ .fail_pll_lock = true };
    try std.testing.expectError(error.Pll1LockTimeout, clock_tree_hw.initMainOscAndPll1(fail_pll.bus(), .{ .poll_limit = 2 }));
    try std.testing.expectEqual(clock_tree_hw.prcr_lock_all, fail_pll.prcr);

    // 4. Audio MCLK sample-rate family mapping & mute-enforcement.
    for ([_]u32{ 44_100, 88_200, 176_400, 352_800 }) |sr| {
        try std.testing.expectEqual(@as(?clocks.audio_mclk.Family, .family_44k1), clocks.audio_mclk.familyForSampleRate(sr));
    }
    for ([_]u32{ 48_000, 96_000, 192_000, 384_000 }) |sr| {
        try std.testing.expectEqual(@as(?clocks.audio_mclk.Family, .family_48k), clocks.audio_mclk.familyForSampleRate(sr));
    }
    var mclk_trace: TraceMmio = .{};
    try std.testing.expectError(error.AudioMustBeMutedBeforeClockSwitch, clock_tree_hw.selectAudioMclk(mclk_trace.bus(), .family_48k, false));
    try std.testing.expectEqual(@as(usize, 0), mclk_trace.len);
}

test "dual-core handoff fault injection and HUM DPSIER2/DPSIER3 wake-bit verification" {
    // 1. Verify HUM Ch 11.2.24-25 DPSIER2.DRTCAIE (bit 3) and DPSIER3.DUSBHSIE (bit 1).
    const r = power_modes.WakeRouting.fromPolicyMask(power_modes.PolicyWakeMask.deep_sleep_default, .deep_software_standby);
    try std.testing.expectEqual(@as(u8, 1 << 3), r.dpsier[2] & power_modes.dpsier2_rtc_alarm);
    try std.testing.expectEqual(@as(u8, 1 << 1), r.dpsier[3] & power_modes.dpsier3_usbhs_vbus);

    // 2. CoreId mismatch fails closed on both CPU0 and CPU1 init entrypoints.
    var hw: TraceMmio = .{};
    try std.testing.expectError(
        error.StartupFailed,
        board_init.initCpu0Board(hw.bus(), .{ .core_config = startup.defaultCpu1Config() }),
    );
    try std.testing.expectError(
        error.StartupFailed,
        board_init.initCpu1Board(hw.bus(), .{ .core_config = startup.defaultCpu0Config() }),
    );

    // 3. Aligned but out-of-partition CPU1 VTOR (0x0000_0000 and 0x2200_0000) fails closed with rollback.
    for ([_]u32{ 0x0000_0000, 0x2200_0000, linker_contract.mram_cpu1_audio_dsp.base + linker_contract.mram_cpu1_audio_dsp.size }) |bad_vtor| {
        var bhw: TraceMmio = .{ .auto_board_ready = true };
        const res = try board_init.initCpu0Board(bhw.bus(), .{ .cpu1_vtor_addr = bad_vtor, .run_selftest = false });
        try std.testing.expectEqual(bringup.Phase.safe_halted, res.bringup_phase);
        const fr = res.fault_report orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(bringup.FaultCode.cpu1_boot_timeout, fr.fault_code);
        try std.testing.expectEqual(board_init.cpu_ctrl.waitcr_cpuwait, bhw.cpu1_waitcr);
    }

    // 4. CPU1 boot orders safe-mute GPIO writes STRICTLY BEFORE XU_CLK_SEL MCLK switch.
    var cpu1_hw: TraceMmio = .{ .auto_board_ready = true };
    cpu1_hw.mailbox_words[0] = ipc_layout.mailbox_magic;
    const cpu1 = try board_init.initCpu1Board(cpu1_hw.bus(), .{ .initial_mclk_family = .family_48k });
    try std.testing.expect(cpu1.audio_muted);
    try std.testing.expectEqual(ipc_layout.mailbox_magic, cpu1_hw.mailbox_words[8]);
    try std.testing.expectEqual(@as(u32, 1), cpu1_hw.mailbox_words[9]);

    const mute_addr = hal_mmio.port_io.pcntr3Addr(gpio.audio.mute_relay_n.port.bank);
    const clk_addr = hal_mmio.port_io.pcntr3Addr(gpio.audio.xu_clk_sel.port.bank);
    var mute_idx: ?usize = null;
    var clk_idx: ?usize = null;
    for (cpu1_hw.ops[0..cpu1_hw.len], 0..) |op, idx| {
        if (mute_idx == null and op.addr == mute_addr) mute_idx = idx;
        if (clk_idx == null and op.addr == clk_addr) clk_idx = idx;
    }
    const m_idx = mute_idx orelse return error.TestUnexpectedResult;
    const c_idx = clk_idx orelse return error.TestUnexpectedResult;
    try std.testing.expect(m_idx < c_idx);
}

const TraceOp = struct {
    addr: usize = 0,
    val: u32 = 0,
    width: u8 = 0,
};

const TraceMmio = struct {
    ops: [512]TraceOp = @splat(.{}),
    len: usize = 0,
    gtccra: u32 = 0,
    gtccrb: u32 = 0,
    prcr: u16 = clock_tree_hw.prcr_lock_all,
    oscsf: u8 = 0,
    fail_mosc: bool = false,
    fail_pll_lock: bool = false,
    riic_icsr2_after_tx: u8 = hal_mmio.riic.icsr2_tdre,
    riic_tx_seen: bool = false,
    ospi_jedec_word: u32 = 0x001A_5A9D,
    auto_board_ready: bool = false,
    cpu1_waitcr: u8 = board_init.cpu_ctrl.waitcr_cpuwait,
    cpu1_actcsr: u16 = 0,
    mailbox_words: [64]u32 = @splat(0),
    vbtbkr: [32]u32 = @splat(0),

    fn bus(self: *TraceMmio) hal_mmio.MmioBus {
        return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = onBarrier };
    }

    fn record(self: *TraceMmio, addr: usize, val: u32, width: u8) void {
        if (self.len < self.ops.len) {
            self.ops[self.len] = .{ .addr = addr, .val = val, .width = width };
            self.len += 1;
        }
    }

    fn r8(ptr: *anyopaque, addr: usize) u8 {
        const s: *TraceMmio = @ptrCast(@alignCast(ptr));
        if (addr == clock_tree_hw.system_base + clock_tree_hw.off_oscsf) return s.oscsf;
        if (addr == board_init.cpu_ctrl.base + board_init.cpu_ctrl.off_cpu1_waitcr) return s.cpu1_waitcr;
        for (0..3) |ch| {
            const rb = hal_mmio.riic.base(@intCast(ch)) orelse continue;
            if (addr == rb + hal_mmio.riic.off_icsr2) {
                return if (s.riic_tx_seen) s.riic_icsr2_after_tx else hal_mmio.riic.icsr2_tdre;
            }
        }
        return 0;
    }

    fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
        const s: *TraceMmio = @ptrCast(@alignCast(ptr));
        s.record(addr, val, 1);
        if (addr == clock_tree_hw.system_base + clock_tree_hw.off_mosccr) {
            if (val == 0 and !s.fail_mosc) s.oscsf |= clock_tree_hw.oscsf_moscsf;
        } else if (addr == clock_tree_hw.system_base + clock_tree_hw.off_pllcr) {
            if (val == 1) {
                s.oscsf &= ~clock_tree_hw.oscsf_pll1sf;
            } else if (!s.fail_pll_lock) {
                s.oscsf |= clock_tree_hw.oscsf_pll1sf;
            }
        } else if (addr == board_init.cpu_ctrl.base + board_init.cpu_ctrl.off_cpu1_waitcr) {
            s.cpu1_waitcr = val & board_init.cpu_ctrl.waitcr_cpuwait;
        }
        for (0..3) |ch| {
            const rb = hal_mmio.riic.base(@intCast(ch)) orelse continue;
            if (addr == rb + hal_mmio.riic.off_icdrt) s.riic_tx_seen = true;
        }
    }

    fn r16(ptr: *anyopaque, addr: usize) u16 {
        const s: *TraceMmio = @ptrCast(@alignCast(ptr));
        if (addr == board_init.cpu_ctrl.base + board_init.cpu_ctrl.off_cpu1_actcsr) return s.cpu1_actcsr;
        return 0;
    }

    fn w16(ptr: *anyopaque, addr: usize, val: u16) void {
        const s: *TraceMmio = @ptrCast(@alignCast(ptr));
        s.record(addr, val, 2);
        if (addr == clock_tree_hw.system_base + clock_tree_hw.off_prcr) s.prcr = val;
        if (addr == board_init.cpu_ctrl.base + board_init.cpu_ctrl.off_cpu1_actcsr and val == board_init.cpu_ctrl.actcsr_key_actreq) {
            s.cpu1_actcsr |= board_init.cpu_ctrl.actcsr_act;
        }
    }

    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const s: *TraceMmio = @ptrCast(@alignCast(ptr));
        if (addr == hal_mmio.ospi0.base_addr + hal_mmio.ospi0.off_cdbuf0) return s.ospi_jedec_word;
        if (addr >= ipc_layout.mailbox_header.base and addr < ipc_layout.mailbox_header.base + 256) {
            return s.mailbox_words[(addr - ipc_layout.mailbox_header.base) / 4];
        }
        const vb = board_init.sysc_regs.base + board_init.sysc_regs.off_vbtbkr0;
        if (addr >= vb and addr < vb + 128) return s.vbtbkr[(addr - vb) / 4];
        return 0;
    }

    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const s: *TraceMmio = @ptrCast(@alignCast(ptr));
        s.record(addr, val, 4);
        const gpt10 = hal_mmio.timers.gptBase(10) orelse return;
        if (addr == gpt10 + hal_mmio.timers.off_gtccra) s.gtccra = val;
        if (addr == gpt10 + hal_mmio.timers.off_gtccrb) s.gtccrb = val;
        if (addr >= ipc_layout.mailbox_header.base and addr < ipc_layout.mailbox_header.base + 256) {
            s.mailbox_words[(addr - ipc_layout.mailbox_header.base) / 4] = val;
        }
        const vb = board_init.sysc_regs.base + board_init.sysc_regs.off_vbtbkr0;
        if (addr >= vb and addr < vb + 128) s.vbtbkr[(addr - vb) / 4] = val;
    }

    fn onBarrier(_: *anyopaque) void {}
};
